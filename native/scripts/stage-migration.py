#!/usr/bin/env python3
"""Validate legacy storage and atomically stage operational native settings."""
import ctypes
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


class Blocked(Exception):
    pass


ASSIGNMENT = re.compile(r'^\s*(?:export\s+)?([A-Z][A-Z_0-9]*)=(.*)$')
VARIABLE = re.compile(r'\$\{([A-Z][A-Z_0-9]*)\}|\$([A-Z][A-Z_0-9]*)')
FIELDS = {
    'SMB_ENABLED', 'SMB_IP', 'SMB_USER', 'SMB_SHARE', 'SMB_PORT', 'SMB_EXPECTED_SOURCE',
    'RCLONE_ENABLED', 'RCLONE_REMOTE', 'RCLONE_MOUNT_POINT', 'RCLONE_EXPECTED_SOURCE', 'RCLONE_IP',
    'RCLONE_CACHE_DIR', 'RCLONE_CONFIG', 'BUNDLE_PATH', 'BUNDLE_VOLUME_NAME', 'BUNDLE_VOLUME_UUID',
    'BUNDLE_REPAIR_APPROVED_UUID', 'BUNDLE_CHECK_INTERVAL', 'BUNDLE_RECOVERY_COOLDOWN', 'AUTO_UPDATE_ENABLED',
    'RCLONE_BIN', 'LAZYMOUNT_PYTHON',
}
ARRAY_FLAGS = {
    '--vfs-cache-mode', '--vfs-cache-max-size', '--vfs-cache-max-age', '--vfs-read-chunk-size',
    '--vfs-read-chunk-size-limit', '--buffer-size', '--dir-cache-time', '--attr-timeout',
    '--vfs-cache-poll-interval', '--contimeout', '--timeout', '--retries', '--low-level-retries',
    '--vfs-fast-fingerprint', '--no-checksum', '--no-modtime', '--async-read', '--exclude', '--log-level',
    '--vfs-write-back', '--cache-dir', '--config', '--volname',
}
BOOL_FLAGS = {'--vfs-fast-fingerprint', '--no-checksum', '--no-modtime', '--async-read'}
EXTERNALIZED_FLAGS = {'--config', '--cache-dir'}


def current_rclone(home, expected_remote, expected_point, include_identity=False):
    """Read kernel argv. ps command strings cannot preserve argument boundaries."""
    snapshot = run(['/bin/ps', '-axo', 'pid=,ppid=,comm=']).decode()
    parents = {}
    for row in snapshot.splitlines():
        fields = row.strip().split(maxsplit=2)
        if len(fields) == 3:
            parents[int(fields[0])] = (int(fields[1]), fields[2])
    candidates = []
    for pid, (parent, executable) in parents.items():
        if Path(executable).name != 'rclone':
            continue
        image, argv, environment = process_arguments(pid)
        if len(argv) < 4 or argv[1] not in ('mount', 'nfsmount'):
            continue
        if argv[3] != expected_point:
            continue
        if argv[2] != expected_remote:
            raise Blocked('The running Rclone remote differs from the stored profile')
        # Rclone flags supplied via environment need an explicit migration rule.
        allowed = {'RCLONE_CONFIG', 'RCLONE_CACHE_DIR'}
        if any(key.startswith('RCLONE_') and key not in allowed for key in environment):
            raise Blocked('The Rclone mount uses environment overrides that require verified migration')
        # Trust only the expected product mount. The old Bash worker can outlive
        # its service, so record ancestry independently of the launchd label.
        shell = parents.get(parent, (0, ''))[1]
        if Path(shell).name != 'bash':
            raise Blocked('The running Rclone process does not have a recognized legacy owner')
        _, supervisor, _ = process_arguments(parent)
        if len(supervisor) < 2 or supervisor[1] != str(home / 'Scripts/mount_manager.sh'):
            raise Blocked('The running Rclone process uses a different legacy supervisor')
        identity = (pid, parent, parents[parent][0]) if include_identity else ()
        candidates.append((image, argv[1], argv[4:], environment) + identity)
    if len(candidates) != 1:
        raise Blocked('The configured Rclone mount is not owned by one exact live process')
    return candidates[0]


def process_arguments(pid):
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t()
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or not 8 <= size.value <= 16 * 1024 * 1024:
        raise Blocked('Cannot read exact launch arguments for a candidate process')
    buffer = ctypes.create_string_buffer(size.value)
    if libc.sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0:
        raise Blocked('A candidate process changed while reading launch arguments')
    data = buffer.raw[:size.value]
    count = struct.unpack_from('=i', data)[0]
    executable, tail = data[4:].split(b'\0', 1)
    values = tail.lstrip(b'\0').split(b'\0')
    if not 1 <= count <= len(values):
        raise Blocked('A candidate process has ambiguous launch arguments')
    argv = [value.decode() for value in values[:count]]
    environment = {}
    for row in values[count:]:
        if not row:
            break
        key, sep, value = row.partition(b'=')
        if sep:
            environment[key.decode()] = value.decode()
    return executable.decode(), argv, environment


def operational_arguments(arguments):
    retained = []
    overrides = {}
    cursor = iter(arguments)
    for token in cursor:
        flag, equal, value = token.partition('=')
        if flag not in ARRAY_FLAGS:
            raise Blocked('The running Rclone process uses an unsupported launch option')
        if flag in BOOL_FLAGS:
            if equal and value.lower() not in ('true', 'false'):
                raise Blocked('The running Rclone process has an invalid boolean mount option')
            retained.append(token)
            continue
        if not equal:
            value = next(cursor, '')
        if not value or value.startswith('--') or any(ord(char) < 32 for char in value):
            raise Blocked('The running Rclone process has an invalid mount option')
        if flag in EXTERNALIZED_FLAGS:
            if flag in overrides:
                raise Blocked('The running Rclone process supplies a duplicate path override')
            overrides[flag] = value
        else:
            retained.extend([token] if equal else [token, value])
    return retained, overrides


def local_paths(executable, environment, overrides):
    supplied = {key: value for key, value in environment.items()
                if key in {'HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_RUNTIME_DIR', 'RCLONE_CONFIG', 'RCLONE_CACHE_DIR'}}
    paths = run([executable, 'config', 'paths'], env=supplied).decode()
    roots = {}
    for name in ('Config file', 'Cache dir'):
        field = re.search(r'^' + name + r':[ \t]*(?:\n[ \t]*)?([^\n]+)', paths, re.MULTILINE)
        if not field:
            raise Blocked('Cannot determine the live Rclone configuration and cache paths')
        roots[name] = field[1].strip()
    config = Path(overrides.get('--config') or roots['Config file'])
    cache = Path(overrides.get('--cache-dir') or roots['Cache dir'])
    if not config.is_absolute() or not cache.is_absolute():
        raise Blocked('The live Rclone process uses relative configuration or cache paths')
    # Keep the verified original references. Resolve the parent and final
    # symlink to avoid aliasing the same cache as two unrelated locations.
    config = config.resolve(strict=True)
    cache = cache.resolve()
    owned_regular(config)
    with config.open('rb') as contents:
        if contents.read(17).startswith(b'RCLONE_ENCRYPT_V'):
            raise Blocked('Encrypted Rclone configuration needs an existing non-interactive credential reference')
    return str(config), str(cache)


def run(args, timeout=15, env=None, input_bytes=None):
    result = subprocess.run(args, timeout=timeout, capture_output=True, env=env, input=input_bytes)
    if result.returncode:
        raise Blocked(f'{Path(args[0]).name} returned exit {result.returncode}')
    return result.stdout


def owned_regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise Blocked('A legacy input is symlinked, non-regular or writable by another account')
    return info


def parse_scalar(raw, values):
    words = shlex.split(raw, comments=True, posix=True)
    if len(words) != 1 or any(c in words[0] for c in ('`', '$(', '\n', '\x00')):
        raise Blocked('A selected legacy setting requires manual literal conversion')
    if raw.lstrip().startswith("'"):
        return words[0]
    value = VARIABLE.sub(lambda match: values.get(match[1] or match[2], match[0]), words[0])
    if '$' in value:
        raise Blocked('A selected legacy setting references an unsupported variable')
    return value


def parse_config(script, local, home, rclone):
    values = {'HOME': str(home), 'RCLONE_BIN': rclone}
    args = []
    for path, is_local in ((script, False), (local, True)):
        in_array = False
        for line_num, line in enumerate(path.read_text().splitlines(), start=1):
            if line.strip() == ')':
                in_array = False
                continue
            if line.strip() == 'RCLONE_MOUNT_ARGS=(':
                in_array = True
                args = []
                continue
            if in_array:
                values_in_line = shlex.split(line, comments=True)
                if not values_in_line:
                    continue
                flag = values_in_line[0].split('=', 1)[0]
                if (flag not in ARRAY_FLAGS or len(values_in_line) > 2
                        or any('$' in v or '`' in v for v in values_in_line)):
                    raise Blocked(f'Unsupported Rclone mount option at line {line_num}')
                args.extend(values_in_line)
                continue
            match = ASSIGNMENT.fullmatch(line)
            if not match:
                if is_local and line.strip() and not line.lstrip().startswith('#'):
                    raise Blocked(f'Unsupported local shell syntax at line {line_num}')
                if not is_local and line.startswith('# ====================') and 'RCLONE_ENABLED' in values:
                    # Defaults were already read. The operational script follows.
                    if 'BUNDLE_RECOVERY_COOLDOWN' in values:
                        break
                continue
            key, raw = match.groups()
            if key not in FIELDS or (not is_local and key == 'RCLONE_BIN'):
                continue
            values[key] = parse_scalar(raw, values)
        if in_array:
            raise Blocked('Unterminated Rclone options array')
    return values, args


def inventory():
    rows = {}
    for line in run(['/sbin/mount']).decode().splitlines():
        record = re.fullmatch(r'(.+) on (.*) \((.*)\)', line)
        if record:
            source, point, flags = record.groups()
            rows.setdefault(point, []).append((source, flags.split(', ')[0]))
    return rows


def mount(rows, point, filesystems):
    matches = rows.get(point, [])
    if len(matches) != 1 or matches[0][1] not in filesystems:
        raise Blocked('A configured mount is missing, ambiguous or has the wrong filesystem')
    return matches[0]


def storage_profile(name, engine, provider, composition='network', check_interval=60,
                    recovery_interval=3600, **options):
    return dict(displayName=name, enabled=True, autoMount=True, engine=engine, provider=provider,
                composition=composition, checkIntervalSeconds=check_interval,
                recoveryIntervalSeconds=recovery_interval, **options)


def read_private_json(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        mode = os.fstat(stream.fileno())
        if (not stat.S_ISREG(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077
                or mode.st_size > 256 * 1024):
            raise Blocked('A native configuration file is not private or exceeds its size limit')
        data = stream.read(256 * 1024 + 1)
        if len(data) > 256 * 1024:
            raise Blocked('A native configuration file exceeds its size limit')
    return json.loads(data)


def write_private_json(path, content):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'w') as stream:
        json.dump(content, stream, indent=2)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())


def ensure_snapshot(folder, originals, changing_legacy_state, metadata):
    expected_names = {item.name for item in originals}
    existing = sorted(folder.glob('rollback-*'))
    if existing:
        if len(existing) != 1:
            raise Blocked('Multiple legacy rollback snapshots require a provenance check')
        saved = existing[0]
        mode = saved.lstat()
        if not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077:
            raise Blocked('The existing rollback snapshot is not in an owned private directory')
        checksums = read_private_json(saved / 'sha256.json')
        if not isinstance(checksums, dict) or set(checksums) != expected_names:
            raise Blocked('The existing rollback snapshot has a different file inventory')
        for original in originals:
            copy = saved / original.name
            mode = owned_regular(copy)
            actual = hashlib.sha256(copy.read_bytes()).hexdigest()
            if actual != checksums[original.name] or stat.S_IMODE(mode.st_mode) != stat.S_IMODE(original.stat().st_mode):
                raise Blocked('The original rollback snapshot failed verification')
            # The live APFS state carries an updated timestamp. Verify pinned
            # identity while preserving the original snapshot bytes.
            if original == changing_legacy_state:
                if json.loads(copy.read_bytes())['uuid'] != json.loads(original.read_bytes())['uuid']:
                    raise Blocked('The existing rollback snapshot has a different APFS pin')
            elif actual != hashlib.sha256(original.read_bytes()).hexdigest():
                raise Blocked('A legacy input changed since the only rollback snapshot was made')
        return True

    staged = Path(tempfile.mkdtemp(prefix='.rollback-stage-', dir=folder))
    try:
        checksums = {}
        for original in originals:
            mode = owned_regular(original)
            copy = staged / original.name
            shutil.copy2(original, copy, follow_symlinks=False)
            original_hash = hashlib.sha256(original.read_bytes()).hexdigest()
            if (hashlib.sha256(copy.read_bytes()).hexdigest() != original_hash
                    or stat.S_IMODE(copy.stat().st_mode) != stat.S_IMODE(mode.st_mode)):
                raise Blocked('Rollback snapshot verification failed')
            checksums[original.name] = original_hash
        write_private_json(staged / 'sha256.json', checksums)
        write_private_json(staged / 'migration-metadata.json', metadata)
        date = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
        staged.rename(folder / f'rollback-{date}')
    finally:
        if staged.exists():
            # Only the fresh staging directory created above is cleaned up.
            shutil.rmtree(staged)
    return False


def mount_index(mounts):
    indexed = {}
    for spec in mounts:
        normalized = dict(spec)
        if not normalized.get('expectedUUID'):
            normalized.pop('expectedUUID', None)
        normalized['dependencies'] = sorted(item['rawValue'] for item in spec['dependencies'])
        identifier = spec['id']['rawValue']
        if identifier in indexed:
            raise Blocked('Current native configuration has duplicate mount identifiers')
        indexed[identifier] = normalized
    return indexed


def endpoint_for(remote, existing):
    previous = ((existing or {}).get('rcloneEndpoints') or {}).get('rclone')
    if previous:
        if previous.get('vfs') != remote:
            raise Blocked('Current native Rclone control profile refers to a different remote')
        return previous
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as endpoint:
        endpoint.bind(('127.0.0.1', 0))
        return dict(port=endpoint.getsockname()[1], vfs=remote, keychainAccount='legacy-rclone')


def write_atomic_configuration(path, config, existing):
    if existing == config:
        return False
    if existing and existing['schemaVersion'] == 2:
        raise Blocked('Operational configuration differs from legacy imports and requires conflict resolution')
    if existing and (existing['schemaVersion'] != 1 or
                     mount_index(existing['mounts']) != mount_index(config['mounts'])):
        raise Blocked('Existing native configuration differs from the verified legacy profiles')
    fd, temporary = tempfile.mkstemp(prefix='.config-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(config, stream, indent=2)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        try:
            current = read_private_json(path)
        except FileNotFoundError:
            current = None
        if current != existing:
            raise Blocked('The native configuration changed during migration')
        if current is not None:
            os.replace(temporary, path)
        else:
            os.link(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)
    return True


def run_home(home, install_operational):
    source_dir = home / 'Scripts'
    script, runtime, local = (source_dir / x for x in ('mount_manager.sh', 'lazymount_runtime.py', 'mount_manager.local.sh'))
    legacy_state = home / 'Library/Application Support/LazyMount'
    plist = home / 'Library/LaunchAgents/com.lazymount.plist'
    for path in (script, runtime, local, plist):
        owned_regular(path)
    raw_agent = plistlib.loads(plist.read_bytes())
    if (raw_agent.get('Label') != 'com.lazymount' or
            raw_agent.get('ProgramArguments') != ['/bin/bash', str(script)]):
        raise Blocked('The installed legacy LaunchAgent differs from the supported layout')

    rclone = shutil.which('rclone') or ''
    values, args = parse_config(script, local, home, rclone)
    configured = []
    profiles = {}
    rows = inventory()
    smb_id = {'rawValue': 'smb'}
    image_id = {'rawValue': 'apfs'}
    rclone_id = {'rawValue': 'rclone'}
    smb_profile = rclone_profile = image_profile = None
    if values.get('SMB_ENABLED') == 'true':
        point = '/Volumes/' + values['SMB_SHARE']
        source, _ = mount(rows, point, {'smbfs'})
        parsed = urlsplit('smb:' + source)
        port = int(values.get('SMB_PORT', 445))
        if (parsed.hostname != values['SMB_IP'].casefold() or (parsed.port or 445) != port or
                parsed.username != values['SMB_USER'] or parsed.path != '/' + values['SMB_SHARE'] or
                parsed.password not in ('', None)):
            raise Blocked('Live SMB identity does not match the reviewed legacy profile')
        configured.append(dict(id=smb_id, backend='smb', mountPoint=point, expectedSource=source, dependencies=[]))
        smb_profile = dict(host=values['SMB_IP'], port=port, share=values['SMB_SHARE'],
                           account=values['SMB_USER'])
        profiles['smb'] = storage_profile(values['SMB_SHARE'], 'netFS', 'smb', smb=smb_profile)
    if values.get('RCLONE_ENABLED') == 'true':
        point = values['RCLONE_MOUNT_POINT']
        source, fstype = mount(rows, point, {'nfs', 'macfuse', 'fuse', 'fusefs', 'osxfuse'})
        if values.get('RCLONE_EXPECTED_SOURCE', source) != source:
            raise Blocked('Live Rclone source does not match the explicit source')
        if any(s in values['RCLONE_REMOTE'] for s in ('@', '=', '\n', '\r')) or values['RCLONE_REMOTE'].startswith(':'):
            raise Blocked('Inline Rclone connection settings require manual migration')
        executable, command, running_args, environment = current_rclone(home, values['RCLONE_REMOTE'], point)
        retained, overrides = operational_arguments(running_args)
        config, cache = local_paths(executable, dict(HOME=str(home), **{
            key: value for key, value in environment.items() if key != 'HOME'}), overrides)
        if values.get('RCLONE_CONFIG') and Path(values['RCLONE_CONFIG']).resolve() != Path(config):
            raise Blocked('Stored and live Rclone configuration locations differ')
        if values.get('RCLONE_CACHE_DIR') and Path(values['RCLONE_CACHE_DIR']).resolve() != Path(cache):
            raise Blocked('Stored and live Rclone cache locations differ')
        configured.append(dict(id=rclone_id, backend='rclone', mountPoint=point,
                               expectedSource=source, dependencies=[]))
        rclone_profile = dict(executable=str(Path(executable).resolve(strict=True)), remote=values['RCLONE_REMOTE'],
                              configPath=config, cachePath=cache, arguments=retained,
                              reachabilityHint=values.get('RCLONE_IP'))
        profiles['rclone'] = storage_profile(Path(point).name,
            'rcloneNFS' if command == 'nfsmount' else 'rcloneFUSE', 'rclone', rclone=rclone_profile)
    pinned_state = None
    if values.get('BUNDLE_PATH') and values.get('BUNDLE_VOLUME_NAME'):
        point = '/Volumes/' + values['BUNDLE_VOLUME_NAME']
        image = str(Path(values['BUNDLE_PATH']).resolve(strict=True))
        device, _ = mount(rows, point, {'apfs'})
        pinned_state = legacy_state / (hashlib.sha256(image.encode()).hexdigest() + '.json')
        owned_regular(pinned_state)
        pinned_uuid = json.loads(pinned_state.read_text())['uuid']
        if (values.get('BUNDLE_VOLUME_UUID') or pinned_uuid).upper() != pinned_uuid.upper():
            raise Blocked('Configured and stored APFS pin differ')
        live_info = plistlib.loads(run(['/usr/sbin/diskutil', 'info', '-plist', device]))
        images = plistlib.loads(run(['/usr/bin/hdiutil', 'info', '-plist']))['images']
        matching = [i for i in images if i.get('image-path') == image]
        if (len(matching) != 1 or matching[0].get('owner-uid') != os.getuid() or
                matching[0].get('diskimages2') is not True or live_info.get('VolumeUUID') != pinned_uuid):
            raise Blocked('Live DiskImages2 identity does not match the stored APFS pin')
        entities = {e.get('dev-entry', '').removeprefix('/dev/') for e in matching[0].get('system-entities', [])}
        containers = plistlib.loads(run(['/usr/sbin/diskutil', 'apfs', 'list', '-plist']))['Containers']
        mappings = [c for c in containers if any(v.get('APFSVolumeUUID') == pinned_uuid
                                                 for v in c.get('Volumes', []))]
        if len(mappings) != 1:
            raise Blocked('Pinned APFS UUID is ambiguous')
        stores = {s['DeviceIdentifier'] for s in mappings[0].get('PhysicalStores', [])}
        if not stores or not stores <= entities:
            raise Blocked('APFS physical stores differ from the attached backing image')
        parents = [x['id'] for x in configured if image.startswith(x['mountPoint'] + '/')]
        if rclone_id in parents:
            raise Blocked('Rclone is not a supported writable APFS backing store')
        configured.append(dict(id=image_id, backend='apfsImage', mountPoint=point, expectedSource=image,
                               expectedUUID=pinned_uuid, dependencies=parents))
        image_profile = dict(backend='DiskImages2', checkInterval=values['BUNDLE_CHECK_INTERVAL'],
                             recoveryCooldown=values['BUNDLE_RECOVERY_COOLDOWN'])
        profiles['apfs'] = storage_profile(values['BUNDLE_VOLUME_NAME'], 'diskImages2', 'local',
            'apfsSparsebundle', int(values['BUNDLE_CHECK_INTERVAL']), int(values['BUNDLE_RECOVERY_COOLDOWN']))

    folder = home / 'Library/Application Support/LazyMount Native'
    folder.mkdir(mode=0o700, exist_ok=True)
    mode = folder.lstat()
    if not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077:
        raise Blocked('Native settings directory is not private and owned')
    lock = folder / 'config.lock'
    lock_fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        attributes = os.fstat(lock_fd)
        if (not stat.S_ISREG(attributes.st_mode) or attributes.st_uid != os.getuid()
                or attributes.st_mode & 0o077):
            raise Blocked('Native settings lock is not private and owned')
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        path = folder / 'config.json'
        try:
            existing = read_private_json(path)
        except FileNotFoundError:
            existing = None
        endpoints = {'rclone': endpoint_for(rclone_profile['remote'], existing)} if rclone_profile else {}
        config = dict(schemaVersion=2, mounts=configured, profiles=profiles, rcloneEndpoints=endpoints)
        # Use the same Core validator as the service before any publish. IPC
        # does not need to be running to validate a private config over stdin.
        if install_operational:
            observer = Path(__file__).resolve().parents[1] / '.build/release/lazymount-observe'
            if not observer.is_file():
                raise Blocked('Build the release Swift configuration validator before committing migration')
            run([str(observer), '--validate-configuration'], input_bytes=json.dumps(config).encode())
        inputs = [script, runtime, local, plist] + ([pinned_state] if pinned_state else [])
        reused = ensure_snapshot(folder, inputs, pinned_state,
            dict(smb=smb_profile, rclone=rclone_profile, apfs=image_profile, legacyScriptRcloneFlags=args))
        migrated = write_atomic_configuration(path, config, existing) if install_operational else False
    finally:
        os.close(lock_fd)
    print(json.dumps({'profileCount': len(configured), 'snapshotVerified': True, 'snapshotReused': reused,
                      'configurationUpdated': migrated, 'cutover': 'not-attempted',
                      'rcloneWriteState': 'requires-live-quiescence' if rclone_profile else 'unused'}))


if __name__ == '__main__':
    os.umask(0o077)
    if sys.platform != 'darwin' or os.getuid() == 0 or sys.argv[1:] not in (
            [], ['--install-operational-config'], ['--install-shadow-config']):
        sys.exit('Run as the macOS login user. Optional flag: --install-operational-config')
    try:
        run_home(Path.home(), bool(sys.argv[1:]))
    except Blocked as error:
        sys.exit(str(error))
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        sys.exit('Migration staging blocked: ' + type(error).__name__)
