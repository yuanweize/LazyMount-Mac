#!/usr/bin/env python3
"""Manage the observation job or launch an explicitly retired migration."""
import hashlib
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


def check_update(home):
    # The launchd runtime owns Network Volumes access. The I/O helper owns
    # the Keychain ACL. A silent identity change breaks unattended recovery.
    installed = home / 'Applications/LazyMount.app'
    staged = Path(__file__).resolve().parents[1] / '.build/preview/LazyMount.app'
    for app in (installed, staged):
        call(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)])
    for name in ('lazymount-menu', 'lazymount-runtime', 'lazymount-io'):
        relative = 'Contents/MacOS/' + name
        info = call(['/usr/bin/codesign', '-d', '-r-', str(installed / relative)])
        prefix = 'designated => '
        rules = [line[len(prefix):] for line in (info.stdout + info.stderr).decode().splitlines()
                 if line.startswith(prefix)]
        if len(rules) != 1 or 'certificate' not in rules[0]:
            raise InstallerError('Active upgrades need a stable signing identity')
        call(['/usr/bin/codesign', '--verify', '-R=' + rules[0], str(staged / relative)])
    if call(['/usr/bin/pgrep', '-x', 'lazymount-menu'], check=False).returncode == 0:
        raise InstallerError('Quit the menu app before replacing it')


def require_idle(status, active):
    if status.get('inProgress') != 0:
        raise InstallerError('Wait for pending operations')
    if not active:
        return
    checks = status.get('checks')
    if not isinstance(checks, list) or not checks:
        raise InstallerError('No verified storage checks available')
    for item in checks:
        if item.get('pending') != 'idle':
            raise InstallerError('Wait for confirmed idle write-back')
        queue = item.get('transfers')
        if queue is not None and (queue.get('cacheFull') is not False or any(
                queue.get(field) != 0 for field in ('errors', 'queued', 'uploads'))):
            raise InstallerError('Resolve outstanding transfers before maintenance')


def main(home, mode, revision=None):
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
            if mode not in ('status', 'restart', 'upgrade'):
                raise InstallerError('Active job requires an explicit maintenance window')
            revision = args[2]
    active = revision is not None
    expected = launch_agent(home, revision)
    if path.exists() or path.is_symlink():
        verify_agent(path, expected)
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
    if mode in ('restart', 'upgrade'):
        if not path.exists():
            raise InstallerError('Install the LaunchAgent first')
        if mode == 'upgrade':
            check_update(home)
        status = runtime_status(home, active)
        require_idle(status, active)
        stop_agent(job, home)
        try:
            if mode == 'upgrade':
                installer = Path(__file__).resolve().with_name('install-preview.sh')
                result = call(['/bin/bash', str(installer), 'install'], timeout=90)
                print(result.stdout.decode().strip())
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
    handoff = len(sys.argv) == 3 and sys.argv[1] == 'handoff'
    if sys.platform != 'darwin' or os.getuid() == 0 or (not handoff and sys.argv[1:] not in (
            ['install'], ['status'], ['restart'], ['upgrade'], ['uninstall'])):
        sys.exit('Usage: install-runtime.py install|status|restart|upgrade|uninstall|handoff SHA256')
    try:
        main(Path.home(), sys.argv[1], sys.argv[2] if handoff else None)
    except InstallerError as error:
        sys.exit(str(error))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit('Runtime installer failed: ' + type(error).__name__)
