#!/usr/bin/env python3
"""Start a disposable runtime, exercise its real IPC, restart and verify state."""
import json
from pathlib import Path
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time


def exchange(path, request):
    envelope = json.dumps(dict(protocolVersion=1, request=request), separators=(',', ':')).encode()
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(4)
        sock.connect(str(path))
        sock.sendall(struct.pack('!I', len(envelope)) + envelope)
        with sock.makefile('rb') as stream:
            header = stream.read(4)
            assert len(header) == 4
            size = struct.unpack('!I', header)[0]
            assert 0 < size <= 1024 * 1024
            return json.loads(stream.read(size))


def start(executable, directory):
    process = subprocess.Popen([str(executable), '--observe', '--state-directory', str(directory)])
    deadline = time.monotonic() + 8
    try:
        while time.monotonic() < deadline and process.poll() is None:
            try:
                exchange(directory / 'runtime.sock', {'status': {}})
                return process
            except OSError:
                time.sleep(.1)
        raise RuntimeError('Test runtime failed to open IPC')
    except BaseException:
        stop(process)
        raise


def stop(process):
    if process.poll() is None:
        process.terminate()
    return process.wait(timeout=10)


if len(sys.argv) != 2:
    raise SystemExit('Usage: test-runtime-ipc.py /path/to/lazymount-runtime')
executable = Path(sys.argv[1]).resolve(strict=True)
with tempfile.TemporaryDirectory(prefix='lazymount-runtime-test.', dir='/private/tmp') as name:
    directory = Path(name)
    directory.rmdir()
    address = directory / 'runtime.sock'
    first = start(executable, directory)
    try:
        before = exchange(address, {'status': {}})['status']
        assert before['mode'] == 'observe' and before['automaticMounting']
        assert before['recovery'] == {}
        assert not exchange(address, {'setAutomaticMounting': {'_0': False}})
        original = exchange(address, {'configuration': {}})
        activation = {'activateFreshInstallation': {'expectedRevision': original['revision']}}
        assert exchange(address, activation)['error'] == 'activationUnavailable'
        proposed = {'schemaVersion': 2, 'mounts': [], 'profiles': {}}
        changed = exchange(address, {'commit': {'_0': proposed, 'expectedRevision': original['revision']}})
        assert changed['configuration'] == proposed and changed['revision'] != original['revision']
        assert exchange(address, {'status': {}})['revision'] == changed['revision']
        stale = exchange(address, {'commit': {'_0': proposed, 'expectedRevision': original['revision']}})
        assert stale['error'] == 'configurationRejectedOrChanged'
        attempted = exchange(address, {'operation': {'_0': {'rawValue': 'test'}, '_1': 'mount'}})
        assert attempted['error'] == 'observeOnly'
        credential = exchange(address, {'beginSMBCredentialVerification': {
            '_0': {'rawValue': 'test'}, 'revision': changed['revision'],
            'reference': {'service': 'fixture', 'account': 'fixture'},
        }})
        assert credential['error'] == 'credentialCheckUnavailable'
        image = exchange(address, {'beginDiskImageCreation': {'_0': {
            'destination': str(directory / 'test.sparsebundle'), 'volumeName': 'Fixture',
            'capacityBytes': 134217728,
        }}})
        assert image['error'] == 'observeOnly' and not (directory / 'test.sparsebundle').exists()
        migration = exchange(address, {'importLegacy': {'expectedRevision': changed['revision'], 'installations': []}})
        assert migration['error'] == 'migrationUnavailable'
    finally:
        assert stop(first) == 0
    journal = directory / 'runtime-state.json'
    journal.write_text(json.dumps(dict(json.loads(journal.read_text()), freshActivation=True,
                                       activationRevision=changed['revision'])))
    second = start(executable, directory)
    try:
        persisted = exchange(address, {'status': {}})['status']
        assert persisted['mode'] == 'observe' and not persisted['automaticMounting']
        assert persisted['recovery'] == {}
        duplicate = subprocess.run(second.args, capture_output=True, timeout=8)
        assert duplicate.returncode == 1 and second.poll() is None
        assert exchange(address, {'configuration': {}})['revision'] == changed['revision']
        # This is our private, empty observer. Leave its socket behind as a
        # crashed process would. Never target a service by name or PID lookup.
        second.kill()
        assert second.wait(timeout=8) == -signal.SIGKILL
    finally:
        stop(second)
    third = start(executable, directory)
    try:
        restored = exchange(address, {'status': {}})
        assert restored['revision'] == changed['revision']
        assert restored['status']['mode'] == 'observe' and not restored['status']['automaticMounting']
    finally:
        assert stop(third) == 0
print(json.dumps(dict(ipcRoundTrip=True, statusTracksRevision=True, observeOnlyMutationRejected=True, staleRevisionRejected=True,
                      cleanStateDirectoryCreated=True, credentialCheckOnTestStateRejected=True,
                      imageCreationInObserveRejected=True, migrationOnTestStateRejected=True,
                      explicitObserveOverridesActivation=True, persistedPause=True, journalRestart=True, twoNormalExits=True,
                      duplicateOwnerRejected=True, crashRestartRetainedPause=True), indent=2))
