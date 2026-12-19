#!/usr/bin/env python3
"""Manage the observation job or launch an explicitly retired migration."""
import hashlib
import shutil
import zipfile
import re
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import time

LABEL = 'org.lazymount.native'
BUNDLE = 'org.lazymount.native.preview'


class InstallerError(Exception):
    pass


def call(args, check=True, timeout=16):
    result = subprocess.run(args, capture_output=True, timeout=timeout)
    if check and result.returncode:
        raise InstallerError(f'{Path(args[0]).name} exit {result.returncode}')
    return result


def launch_agent(home, revision=None):
    executable = home / 'Applications/LazyMount.app/Contents/MacOS/lazymount-runtime'
    args = ['--observe'] if revision is None else ['--handoff', revision]
    return dict(Label=LABEL, ProgramArguments=[str(executable), *args], RunAtLoad=True,
                KeepAlive={'SuccessfulExit': False}, ThrottleInterval=20, ExitTimeOut=120,
                AbandonProcessGroup=True)


def runtime_status(home, active=False):
    executable = home / 'Applications/LazyMount.app/Contents/MacOS/lazymountctl'
    result = call([str(executable), 'status'])
    status = json.loads(result.stdout)
    if status.get('mode') != ('active' if active else 'observe'):
        raise InstallerError('Runtime mode does not match its LaunchAgent')
    return status


def wait_ready(home, active=False, expected_checks=0):
    deadline = time.monotonic() + (65 if active else 15)
    while time.monotonic() < deadline:
        try:
            status = runtime_status(home, active)
            # launchd can expose IPC before the first storage inventory arrives.
            if not expected_checks or len(status.get('checks', [])) >= expected_checks:
                return status
        except (InstallerError, FileNotFoundError):
            pass
        time.sleep(.25)
    raise InstallerError('Startup incomplete. Inspect service status and storage checks before retrying')


def verify_agent(path, expected):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
            or plistlib.loads(path.read_bytes()) != expected):
        raise InstallerError('Existing LaunchAgent differs from the managed job')


def write_agent(path, expected):
    fd, name = tempfile.mkstemp(prefix='.lazymount-observe-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            plistlib.dump(expected, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.link(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def stop_agent(job, home):
    # bootout can return before launchd releases the label and the old
    # process releases its writer lock. Never signal the Rclone child.
    call(['/bin/launchctl', 'bootout', job])
    deadline = time.monotonic() + 125
    binary = str(home / 'Applications/LazyMount.app/Contents/MacOS/lazymount-runtime')
    while time.monotonic() < deadline:
        job_gone = call(['/bin/launchctl', 'print', job], check=False).returncode != 0
        commands = call(['/bin/ps', '-axo', 'comm=']).stdout.decode().splitlines()
        if job_gone and binary not in commands:
            return
        time.sleep(.2)
    raise InstallerError('Runtime shutdown is still pending')


def bootstrap(domain, path):
    deadline = time.monotonic() + 8
    while True:
        result = call(['/bin/launchctl', 'bootstrap', domain, str(path)], check=False)
        if result.returncode == 0:
            return
        if result.returncode != 5 or time.monotonic() >= deadline:
            raise InstallerError(f'LaunchAgent bootstrap failed with status {result.returncode}')
        time.sleep(.4)


def check_update(home, staged=None, allow_menu=False):
    # The launchd runtime owns Network Volumes access. The I/O helper owns
    # the Keychain ACL. A silent identity change breaks unattended recovery.
    installed = home / 'Applications/LazyMount.app'
    staged = staged or Path(__file__).resolve().parents[1] / '.build/preview/LazyMount.app'
    for app in (installed, staged):
        if app.is_symlink() or plistlib.loads((app / 'Contents/Info.plist').read_bytes()).get('CFBundleIdentifier') != BUNDLE:
            raise InstallerError('Wrong application')
        call(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)])
    for name in ('lazymount-menu', 'lazymount-runtime', 'lazymount-io', 'lazymountctl',
                 'lazymount-observe', 'libAMSMB2.dylib'):
        relative = 'Contents/MacOS/' + name
        info = call(['/usr/bin/codesign', '-d', '-r-', str(installed / relative)])
        prefix = 'designated => '
        rules = [line[len(prefix):] for line in (info.stdout + info.stderr).decode().splitlines()
                 if line.startswith(prefix)]
        if len(rules) != 1 or 'certificate' not in rules[0]:
            raise InstallerError('Active upgrades need a stable signing identity')
        call(['/usr/bin/codesign', '--verify', '-R=' + rules[0], str(staged / relative)])
    if not allow_menu and call(['/usr/bin/pgrep', '-x', 'lazymount-menu'], check=False).returncode == 0:
        raise InstallerError('Quit the menu app before replacing it')


def verify_candidate_access(home, candidate, *, authorize=False):
    # A matching designated requirement does not prove login Keychain access.
    # Check the exact signed candidate without prompts before bootout.
    state = home / 'Library/Application Support/LazyMount Native'
    raw = (state / 'config.json').read_bytes()
    config = json.loads(raw)
    worker = candidate / 'Contents/MacOS/lazymount-io'
    verified_queues = 0
    for mount in config['mounts']:
        key = mount['id']['rawValue']
        profile = config.get('profiles', {}).get(key, {})
        if not profile.get('enabled') or mount['backend'] not in ('smb', 'rclone'):
            continue
        read = dict(id=mount['id'], directory=str(state), revision=hashlib.sha256(raw).hexdigest())
        # Older workers only support credentialAvailability for SMB. Require
        # authenticated queue evidence from a mounted Rclone, also on rollback.
        queue = mount['backend'] == 'rclone'
        def probe(action):
            payload = json.dumps({action: {'_0': read}}).encode()
            response = subprocess.run([str(worker)], input=payload, capture_output=True,
                                      timeout=90 if action == 'authorizeExisting' else 12, check=True)
            reply = json.loads(response.stdout)
            if not isinstance(reply, dict):
                raise InstallerError('Invalid worker reply')
            return reply

        result = probe('credentialAvailability').get('production')
        approval = dict(error='keychainAuthorizationRequired')
        if authorize and result == approval:
            if probe('authorizeExisting').get('production') != {}:
                raise InstallerError('Keychain authorization was not granted')
            result = probe('credentialAvailability').get('production')
        if result == approval:
            raise InstallerError('Candidate needs a user-approved Keychain grant. Run authorize-upgrade in the foreground.')
        if result == dict(error='authenticationUnavailable'):
            kind = 'Rclone control' if queue else 'SMB'
            raise InstallerError(f'Candidate cannot read the saved {kind} credential. Check Security diagnostics.')
        if result != {} and not (queue and result == dict(error='unsupported')):
            raise InstallerError('Candidate lacks verified unattended access. Check Security diagnostics.')
        if queue:
            sample = probe('productionRead').get('observation')
            if isinstance(sample, dict) and sample.get('presence') == 'absent':
                # An installed worker that can no longer read the credential
                # cannot restore the mount itself. Hand off only when no
                # writer is alive: the candidate reuses the same cache.
                if (sample.get('failure') != 'none' or sample.get('dirtyWrites') != 'idle' or
                        sample.get('handles') != 'idle' or live_rclone(config, key)):
                    raise InstallerError('Rclone is offline with unconfirmed writes. Restore the existing mount first.')
                continue
            if (not isinstance(sample, dict) or sample.get('presence') != 'mounted' or
                    sample.get('failure') != 'none' or not isinstance(sample.get('transfers'), dict)):
                raise InstallerError('Candidate could not verify the Rclone queue')
            require_idle(dict(inProgress=0, checks=[dict(pending=sample.get('dirtyWrites'),
                                                         transfers=sample['transfers'])]), True)
            verified_queues += 1
    if raw != (state / 'config.json').read_bytes():
        raise InstallerError('Configuration changed during preflight')
    return verified_queues


def live_rclone(config, key):
    # Any rclone still serving this remote or cache may hold queued uploads.
    settings = config.get('profiles', {}).get(key, {}).get('rclone', {})
    markers = [value for value in (settings.get('remote'), settings.get('cachePath')) if value]
    result = call(['/bin/ps', '-axww', '-o', 'command='], check=False)
    for line in result.stdout.decode(errors='replace').splitlines():
        executable = line.split(' ', 1)[0]
        if Path(executable).name == 'rclone' and (not markers or any(marker in line for marker in markers)):
            return True
    return False


def require_idle(status, active, expected_queues=0):
    if status.get('inProgress') != 0:
        raise InstallerError('Wait for pending operations')
    if not active:
        return
    checks = status.get('checks')
    if not isinstance(checks, list) or not checks:
        raise InstallerError('No verified storage checks available')
    observed_queues = 0
    for item in checks:
        if item.get('pending') != 'idle':
            raise InstallerError('Wait for confirmed idle write-back')
        queue = item.get('transfers')
        if queue is None:
            continue
        if not isinstance(queue, dict) or queue.get('cacheFull') is not False or any(
                type(queue.get(field)) is not int or queue[field] != 0 for field in ('errors', 'queued', 'uploads')):
            raise InstallerError('Resolve outstanding transfers before maintenance')
        observed_queues += 1
    # Older public status responses omit mount IDs. Require at least as many
    # idle queues as the individually authenticated candidate probes.
    if observed_queues < expected_queues:
        raise InstallerError('Installed service cannot confirm every required Rclone queue')


def unpack_update(archive, destination):
    # No external extractor, executable hooks, symlinks or paths outside staging.
    with zipfile.ZipFile(archive) as package:
        if len(package.infolist()) > 2048 or sum(x.file_size for x in package.infolist()) > 300_000_000:
            raise InstallerError('Oversized package')
        for entry in package.infolist():
            path = Path(entry.filename)
            mode = entry.external_attr >> 16
            if (path.parts[:1] != ('LazyMount.app',) or '..' in path.parts or
                    stat.S_IFMT(mode) not in (0, stat.S_IFREG, stat.S_IFDIR)):
                raise InstallerError('Invalid archive entry')
            if entry.is_dir():
                continue
            target = destination / path
            target.parent.mkdir(parents=True, exist_ok=True)
            with package.open(entry) as source, target.open('xb') as output:
                shutil.copyfileobj(source, output)
            target.chmod(0o755 if mode & 0o111 else 0o644)


def version(app, *, include_build=False):
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    value = info['CFBundleShortVersionString']
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', value):
        raise InstallerError('Invalid version')
    release = tuple(map(int, value.split('.')))
    if not include_build:
        return release
    build = info.get('CFBundleVersion')
    if not isinstance(build, str) or not re.fullmatch(r'[0-9]{1,10}', build):
        raise InstallerError('Invalid build number')
    return (*release, int(build))


def staged_update(home, archive, tag, digest):
    apps = home / 'Applications'
    current = apps / 'LazyMount.app'
    receipt = apps / '.lazymount-rollback'
    if apps.is_symlink() or apps.stat().st_uid != os.getuid() or apps.stat().st_mode & 0o022:
        raise InstallerError('Unsafe installation directory')
    if archive == 'rollback':
        name = receipt.read_text()
        if not re.fullmatch(r'\.lazymount-[a-zA-Z0-9_-]+', name) or (apps / name).is_symlink():
            raise InstallerError('Invalid rollback receipt')
        staged = apps / name / 'Previous.app'
        # Local candidate upgrades can retain the same public release number.
        if version(staged, include_build=True) >= version(current, include_build=True):
            raise InstallerError('No previous release')
    else:
        path = Path(archive)
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 100_000_000:
            raise InstallerError('Invalid download')
        with path.open('rb') as source, tempfile.TemporaryDirectory(dir=apps) as folder:
            if 'sha256:' + hashlib.sha256(source.read()).hexdigest() != digest:
                raise InstallerError('Download changed')
            staged = Path(folder) / 'LazyMount.app'
            unpack_update(source, Path(folder))
            if version(staged) <= version(current) or tag != 'v' + '.'.join(map(str, version(staged))):
                raise InstallerError('Unexpected release version')
            check_update(home, staged, allow_menu=True)
            return replace_update(home, staged, receipt)
    check_update(home, staged, allow_menu=True)
    return replace_update(home, staged, receipt, rollback=True)


def replace_update(home, staged, receipt, rollback=False):
    # Keep the running UI until staging, signature and readiness checks pass.
    plist = home / 'Library/LaunchAgents' / (LABEL + '.plist')
    args = plistlib.loads(plist.read_bytes())['ProgramArguments']
    revision = args[2] if len(args) == 3 and args[1] == '--handoff' else None
    verify_agent(plist, launch_agent(home, revision))
    queues = verify_candidate_access(home, staged) if revision is not None else 0
    require_idle(runtime_status(home, revision is not None), revision is not None, queues)
    print('ready', flush=True)
    if sys.stdin.readline().strip() != 'install':
        raise InstallerError('Cancelled')
    with open(os.devnull, 'w') as sink:
        os.dup2(sink.fileno(), sys.stdout.fileno())
    try:
        for _ in range(100):
            if call(['/usr/bin/pgrep', '-x', 'lazymount-menu'], check=False).returncode:
                break
            time.sleep(.1)
        main(home, 'upgrade', candidate=staged, receipt=receipt, rollback=rollback)
    finally:
        call(['/usr/bin/open', str(home / 'Applications/LazyMount.app')], check=False)


def swap(home, staged, receipt, rollback):
    app = home / 'Applications/LazyMount.app'
    stash = Path(tempfile.mkdtemp(prefix='.lazymount-', dir=app.parent))
    previous = stash / 'Previous.app'
    copy = stash / 'Staged.app'
    call(['/usr/bin/ditto', str(staged), str(copy)], timeout=90)
    check_update(home, copy)
    marker = stash / 'receipt'
    if not rollback:
        marker.write_text(stash.name)
    app.rename(previous)
    try:
        copy.rename(app)
        if rollback:
            receipt.unlink(missing_ok=True)
        else:
            marker.replace(receipt)
    except OSError:
        # No new service has been launched here. Restore the original bundle
        # before the caller's finally block bootstraps the dedicated job.
        if not copy.exists():
            app.rename(copy)
        previous.rename(app)
        raise
    print('Rollback bundle:', previous)


def main(home, mode, revision=None, candidate=None, receipt=None, rollback=False):
    path = home / 'Library/LaunchAgents' / (LABEL + '.plist')
    domain = f'gui/{os.getuid()}'
    job = domain + '/' + LABEL
    if mode == 'handoff':
        if path.exists() or path.is_symlink() or not re.fullmatch('[a-f0-9]{64}', revision or ''):
            raise InstallerError('Stop and remove the observation job and supply the verified SHA-256 revision')
        config = home / 'Library/Application Support/LazyMount Native/config.json'
        if config.is_symlink() or hashlib.sha256(config.read_bytes()).hexdigest() != revision:
            raise InstallerError('Configuration changed')
    elif path.is_file() and not path.is_symlink():
        args = plistlib.loads(path.read_bytes()).get('ProgramArguments', [])
        if len(args) == 3 and args[1] == '--handoff' and re.fullmatch('[a-f0-9]{64}', args[2]):
            if mode not in ('status', 'restart', 'upgrade', 'check-upgrade', 'authorize-upgrade'):
                raise InstallerError('Active job requires an explicit maintenance window')
            revision = args[2]
    active = revision is not None
    expected = launch_agent(home, revision)
    if path.exists() or path.is_symlink():
        verify_agent(path, expected)
    if mode == 'authorize-upgrade':
        candidate = Path(__file__).resolve().parents[1] / '.build/preview/LazyMount.app'
        check_update(home, candidate, allow_menu=True)
        verify_candidate_access(home, candidate, authorize=True)
        print('Candidate background checks passed. Installed service unchanged.')
        return
    if mode == 'status':
        print(json.dumps(runtime_status(home, active), sort_keys=True))
        return
    if mode == 'uninstall':
        if not path.exists():
            if call(['/bin/launchctl', 'print', job], check=False).returncode == 0:
                raise InstallerError('Running native job has no matching installed plist')
            return
        if call(['/bin/launchctl', 'print', job], check=False).returncode == 0:
            runtime_status(home, active)
            stop_agent(job, home)
        path.unlink()
        print('Native observation LaunchAgent removed')
        return
    if mode in ('restart', 'upgrade', 'check-upgrade'):
        queues = 0
        if not path.exists():
            raise InstallerError('Install the LaunchAgent first')
        if mode in ('upgrade', 'check-upgrade'):
            applications = home / 'Applications'
            if applications.is_symlink() or applications.stat().st_uid != os.getuid() or applications.stat().st_mode & 0o022:
                raise InstallerError('Unsafe installation directory')
            check_update(home, candidate)
            if active:
                queues = verify_candidate_access(home, candidate or Path(__file__).resolve().parents[1] / '.build/preview/LazyMount.app')
        status = runtime_status(home, active)
        require_idle(status, active, queues)
        if mode == 'check-upgrade':
            print('Upgrade preflight passed. Installed service unchanged.')
            return
        stop_agent(job, home)
        try:
            if mode == 'upgrade':
                staged = candidate or Path(__file__).resolve().parents[1] / '.build/preview/LazyMount.app'
                swap(home, staged, receipt or home / 'Applications/.lazymount-rollback', rollback)
        finally:
            bootstrap(domain, path)
        check_count = len(status['checks']) if active else 0
        print(json.dumps(wait_ready(home, active, check_count), sort_keys=True))
        return

    app = home / 'Applications/LazyMount.app'
    metadata = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if app.is_symlink() or metadata.get('CFBundleIdentifier') != BUNDLE:
        raise InstallerError('Installed LazyMount app bundle does not match this installer')
    call(['/usr/bin/codesign', '--verify', '--strict', str(app)])
    private = home / 'Library/Application Support/LazyMount Native'
    private.mkdir(mode=0o700, exist_ok=True)
    state = private.lstat()
    if not stat.S_ISDIR(state.st_mode) or state.st_uid != os.getuid() or state.st_mode & 0o777 != 0o700:
        raise InstallerError('Native state directory must be owned and mode 0700')
    path.parent.mkdir(mode=0o700, exist_ok=True)
    parent = path.parent.lstat()
    if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid() or parent.st_mode & 0o022:
        raise InstallerError('LaunchAgents directory has unsafe permissions')
    if call(['/bin/launchctl', 'print', job], check=False).returncode == 0:
        if not path.exists():
            raise InstallerError('Running native job has no matching installed plist')
        print(json.dumps(runtime_status(home, active), sort_keys=True))
        return

    created = not path.exists()
    if created:
        write_agent(path, expected)
    bootstrapped = False
    try:
        call(['/usr/bin/plutil', '-lint', str(path)])
        bootstrap(domain, path)
        bootstrapped = True
        print(json.dumps(wait_ready(home, active), sort_keys=True))
    except Exception:
        if bootstrapped:
            stop_agent(job, home)
        if created:
            verify_agent(path, expected)
            path.unlink()
        raise


if __name__ == '__main__':
    os.umask(0o077)
    if sys.platform == 'darwin' and os.getuid() and len(sys.argv) == 5 and sys.argv[1] == 'update':
        try:
            staged_update(Path.home(), *sys.argv[2:])
        except (InstallerError, OSError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
            sys.exit(str(error))
        sys.exit(0)
    handoff = len(sys.argv) == 3 and sys.argv[1] == 'handoff'
    if sys.platform != 'darwin' or os.getuid() == 0 or (not handoff and sys.argv[1:] not in (
            ['install'], ['status'], ['restart'], ['upgrade'], ['check-upgrade'], ['authorize-upgrade'], ['uninstall'])):
        sys.exit('Usage: install-runtime.py install|status|restart|upgrade|check-upgrade|authorize-upgrade|uninstall|handoff SHA256')
    try:
        main(Path.home(), sys.argv[1], sys.argv[2] if handoff else None)
    except InstallerError as error:
        sys.exit(str(error))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit('Runtime installer failed: ' + type(error).__name__)
