#!/usr/bin/env python3
"""Read-only preflight for the currently configured legacy Rclone mount."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time

spec = importlib.util.spec_from_file_location('legacy_migration', Path(__file__).with_name('stage-migration.py'))
migration = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migration)


def inspect_tree(root, metadata=False):
    items = {}
    dirty = 0
    result = dict(present=False, complete=False, items=items, dirty=dirty)
    examined = 0
    try:
        root_fd = os.open(root, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_DIRECTORY)
    except FileNotFoundError:
        return result
    except OSError:
        # A symlink, permission refusal or other error proves nothing about the cache.
        return result
    result['present'] = True
    complete = True
    try:
        root_info = os.fstat(root_fd)
        if root_info.st_uid != os.getuid():
            return result
        deadline = time.monotonic() + 2
        for folder, dirs, files, parent_fd in os.fwalk('.', dir_fd=root_fd, follow_symlinks=False):
            examined += len(dirs) + len(files)
            if examined > 10000 or time.monotonic() > deadline:
                complete = False
                break
            for directory in tuple(dirs):
                mode = os.stat(directory, dir_fd=parent_fd, follow_symlinks=False)
                if (not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.getuid() or
                        mode.st_dev != root_info.st_dev or len(Path(folder).parts) >= 32):
                    dirs.remove(directory)
                    complete = False
            for leaf in files:
                if time.monotonic() > deadline:
                    complete = False
                    break
                fd = os.open(leaf, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=parent_fd)
                with os.fdopen(fd, 'rb') as stream:
                    info = os.fstat(stream.fileno())
                    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                            info.st_dev != root_info.st_dev or (metadata and info.st_size > 1024 * 1024)):
                        complete = False
                        continue
                    state = (info.st_ino, info.st_size, info.st_mtime_ns)
                    if metadata:
                        try:
                            data = stream.read(1024 * 1024 + 1)
                            values = json.loads(data)
                            dirty_flag = values.get('Dirty')
                            if not isinstance(dirty_flag, bool):
                                complete = False
                            else:
                                dirty += int(dirty_flag)
                            state += (hashlib.sha256(data).digest(),)
                        except (ValueError, AttributeError):
                            complete = False
                    after = os.fstat(stream.fileno())
                    if (after.st_ino, after.st_size, after.st_mtime_ns) != state[:3]:
                        complete = False
                    items[(Path(folder) / leaf).as_posix()] = state
        latest = root.lstat()
        complete &= (latest.st_ino == root_info.st_ino and latest.st_dev == root_info.st_dev)
    except OSError:
        complete = False
    finally:
        os.close(root_fd)
    return dict(present=True, complete=complete, items=items, dirty=dirty)


def handles(args):
    result = subprocess.run(['/usr/sbin/lsof', '-nP'] + args, capture_output=True, timeout=10)
    if result.stderr or result.returncode not in (0, 1):
        return None
    return result.stdout.decode(errors='replace').splitlines()


def requested_cache_policy(args, environment, overrides, version):
    """The command requests this policy. The running VFS can reject it."""
    modes = []
    delays = []
    for index, token in enumerate(args):
        key, separator, value = token.partition('=')
        if key in ('--vfs-cache-mode', '--vfs-write-back'):
            value = value if separator else args[index + 1]
            (modes if key == '--vfs-cache-mode' else delays).append(value)
    if len(modes) > 1 or len(delays) > 1:
        raise migration.Blocked('Legacy Rclone repeats a VFS write policy flag')
    if modes and modes[0] not in ('off', 'minimal', 'writes', 'full'):
        raise migration.Blocked('Legacy Rclone requests an unrecognized VFS cache mode')
    if delays and re.fullmatch(r'(?:[0-9.]+(?:ns|us|µs|ms|s|m|h|d|w|M|y))+|0', delays[0]) is None:
        raise migration.Blocked('Legacy Rclone requests an unrecognized write-back duration')
    if '--cache-dir' in overrides:
        cache_source = 'commandLine'
    elif 'RCLONE_CACHE_DIR' in environment:
        cache_source = 'processEnvironment'
    elif environment.get('HOME'):
        cache_source = 'platformDefaultFromProcessHome'
    else:
        cache_source = 'unverifiedPlatformDefault'
    defaults_known = version == 'rclone v1.72.1'
    mode = modes[0] if modes else 'off' if defaults_known else 'unknown'
    delay = delays[0] if delays else '5s' if defaults_known else 'unknown'
    return dict(requestedMode=mode, writeBackDelay=delay, cachePathSource=cache_source,
                requestedDiskWriteCache=mode in ('minimal', 'writes', 'full'),
                effectiveLiveMode='unverified')


def process_stamp(pid):
    result = migration.run(['/bin/ps', '-p', str(pid), '-o', 'lstart=']).decode().strip()
    if not result:
        raise migration.Blocked('The legacy process start time could not be verified')
    return result


def log_evidence(pid, home):
    """Read only bounded tails and only when stdout/stderr's vnode still matches."""
    fields = handles(['-a', '-p', str(pid), '-d', '1,2', '-Ffin'])
    if fields is None:
        return dict(state='descriptorInspectionUnavailable', cacheInitializationFailureSeen=False,
                    failedUploadSeen=False)
    targets = {}
    descriptor = None
    for field in fields:
        if field.startswith('f'):
            descriptor = {}
        elif descriptor is not None and field.startswith('i'):
            descriptor['inode'] = field[1:]
        elif descriptor is not None and field.startswith('n') and 'inode' in descriptor:
            targets[field[1:]] = descriptor['inode']
    matched = False
    disabled = False
    failed = False
    log_root = home / 'Library/Logs/LazyMount'
    for name, inode in targets.items():
        path = Path(name)
        if not (path == Path('/tmp/mount_manager.log') or path == Path('/private/tmp/mount_manager.log')
                or path.parent == log_root):
            continue
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        except OSError:
            continue
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not (str(info.st_ino) == inode and stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()):
                continue
            matched = True
            stream.seek(max(0, info.st_size - 1024 * 1024))
            tail = stream.read(1024 * 1024).decode(errors='replace')
            disabled |= 'Failed to create vfs cache - disabling:' in tail
            failed |= re.search(r'writeback failed|failed to upload', tail, re.IGNORECASE) is not None
    return dict(state='boundedMatchingVnodeTail' if matched else 'noMatchingReadableLogVnode',
                cacheInitializationFailureSeen=disabled, failedUploadSeen=failed)


def handoff_blockers(samples, unchanged, orphan, cache_policy, logs):
    reasons = ['liveUploadQueueUnattributed', 'supervisorInhibitionUnverified']
    if orphan:
        reasons.append('orphanedSupervisorMustBeAccountedFor')
    if cache_policy['requestedDiskWriteCache'] and not all(s['cacheScanComplete'] for s in samples):
        reasons.append('requestedDiskWriteCacheCannotBeReconciled')
    if not unchanged:
        reasons.append('cacheChangedDuringSampling')
    if any(s['filesystemHandles'] is None or s['openCacheDescriptors'] is None for s in samples):
        reasons.append('filesystemOrCacheHandleInspectionUnavailable')
    if any(s['filesystemHandles'] or s['openCacheDescriptors'] for s in samples):
        reasons.append('openFilesystemOrCacheHandles')
    if any(s['dirtyMetadata'] or s['dataWithoutMetadata'] or s['metadataWithoutData'] for s in samples):
        reasons.append('dirtyOrUnpairedCacheEntries')
    if logs['state'] != 'boundedMatchingVnodeTail':
        reasons.append('currentRcloneLogVnodeUnavailable')
    if logs['failedUploadSeen'] or logs['cacheInitializationFailureSeen']:
        reasons.append('rcloneLogContainsRelevantErrors')
    return reasons


def run():
    home = Path.home()
    source = home / 'Scripts'
    values, _ = migration.parse_config(source / 'mount_manager.sh', source / 'mount_manager.local.sh',
                                       home, shutil.which('rclone') or '')
    remote, point = values['RCLONE_REMOTE'], values['RCLONE_MOUNT_POINT']
    inventory = migration.inventory()
    mount_row = migration.mount(inventory, point, {'nfs', 'macfuse', 'fuse', 'fusefs', 'osxfuse'})
    _, filesystem = mount_row
    executable, command, running, environment, pid, parent, grandparent = migration.current_rclone(
        home, remote, point, include_identity=True)
    started = process_stamp(pid), process_stamp(parent)
    arguments, overrides = migration.operational_arguments(running)
    _, cache = migration.local_paths(executable, environment, overrides)
    version = migration.run([executable, 'version']).decode().splitlines()[0]
    if not re.fullmatch(r'rclone v[0-9.]+', version):
        raise migration.Blocked('Rclone version is not a recognized release')
    policy = requested_cache_policy(arguments, environment, overrides, version)
    name, path = remote.split(':', 1)
    if not re.fullmatch(r'[A-Za-z0-9_. /-]*', path) or not re.fullmatch(r'[A-Za-z0-9_. -]+', name) or any(
            part in ('.', '..') for part in path.split('/')):
        raise migration.Blocked('Remote path cannot be safely matched to an on-disk cache tree')
    cache_root = Path(cache)
    data_root = cache_root / 'vfs' / name / path.lstrip('/')
    meta_root = cache_root / 'vfsMeta' / name / path.lstrip('/')
    for root in (data_root, meta_root):
        if root.resolve() != root or not root.is_relative_to(cache_root):
            raise migration.Blocked('Cache root is not the expected canonical path')
    samples = []
    private_states = []
    for index in range(2):
        data = inspect_tree(data_root)
        meta = inspect_tree(meta_root, metadata=True)
        open_mount = handles(['-Ff', '+f', '--', point])
        process_files = handles(['-Fn', '-p', str(pid)])
        open_cache = None if process_files is None else sum(
            line.startswith('n' + str(root) + '/') for root in (data_root, meta_root) for line in process_files)
        samples.append(dict(
            cacheDataRootPresent=data['present'], cacheMetadataRootPresent=meta['present'],
            cacheScanComplete=data['complete'] and meta['complete'],
            dataFiles=len(data['items']), metadataFiles=len(meta['items']),
            dataWithoutMetadata=len(data['items'].keys() - meta['items'].keys()),
            metadataWithoutData=len(meta['items'].keys() - data['items'].keys()),
            dirtyMetadata=meta['dirty'],
            filesystemHandles=None if open_mount is None else sum(line.startswith('f') for line in open_mount),
            openCacheDescriptors=open_cache))
        private_states.append((data['items'], meta['items']))
        if index == 0:
            time.sleep(3)
    current = migration.current_rclone(home, remote, point, include_identity=True)
    if (current[-3:] != (pid, parent, grandparent) or current[:4] != (executable, command, running, environment)
            or started != (process_stamp(pid), process_stamp(parent))
            or migration.inventory().get(point) != [mount_row]):
        raise migration.Blocked('Legacy mount ownership changed during sampling')
    text_mappings = handles(['-a', '-p', str(pid), '-d', 'txt', '-Fn'])
    fuse_implementation = 'unverified'
    if command == 'nfsmount':
        fuse_implementation = 'built-in-nfs-command'
    elif text_mappings is not None:
        mapped = [line.lower() for line in text_mappings if line.startswith('n')]
        fuse_t = any('/fuse-t/' in line or '/fuse-t.framework/' in line or
                     re.search(r'/libfuse-t(?:-[0-9.]+)?[.]dylib$', line) for line in mapped)
        macfuse = any('/macfuse/' in line or '/macfuse.framework/' in line or
                      re.search(r'/libmacfuse(?:[.][0-9]+)*[.]dylib$', line) for line in mapped)
        if fuse_t != macfuse:
            fuse_implementation = 'fuse-t' if fuse_t else 'macfuse'
    logs = log_evidence(pid, home)
    unchanged = private_states[0] == private_states[1]
    orphan = grandparent == 1
    print(json.dumps(dict(version=version, mode=command, filesystem=filesystem,
                          fuseImplementation=fuse_implementation,
                          orphanSupervisor=orphan, sampleIntervalSeconds=3,
                          cachePolicy=policy, configuredCacheBasePresent=cache_root.is_dir(),
                          samples=samples, sameCacheEntries=unchanged, processLog=logs,
                          liveUploadQueue='unverified', readiness='blocked',
                          blockers=handoff_blockers(samples, unchanged, orphan, policy, logs)), indent=2))


if __name__ == '__main__':
    try:
        run()
    except migration.Blocked as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit('Legacy Rclone audit unavailable: ' + type(error).__name__)
