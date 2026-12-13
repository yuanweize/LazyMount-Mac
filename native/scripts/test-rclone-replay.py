#!/usr/bin/env python3
"""Prove actual Rclone cache replay using a disposable local remote."""
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.request
import uuid


def unused_port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


rclone = shutil.which('rclone')
if not rclone:
    raise SystemExit('Rclone is required for the replay test')
version = subprocess.check_output([rclone, 'version'], text=True).splitlines()[0]
with tempfile.TemporaryDirectory(prefix='lazymount-replay.', dir='/private/tmp') as directory:
    root = Path(directory)
    backing = root / 'remote'
    backing.mkdir()
    port, web_port = unused_port(), unused_port()
    while port == web_port:
        web_port = unused_port()
    account, password = 'lazymount-replay', str(uuid.uuid4())
    env = dict(os.environ, RCLONE_RC_USER=account, RCLONE_RC_PASS=password)
    options = [rclone, 'serve', 'webdav', str(backing), '--addr', f'127.0.0.1:{web_port}',
               '--rc', '--rc-addr', f'127.0.0.1:{port}', '--vfs-cache-mode', 'full',
               '--vfs-write-back', '8s', '--cache-dir', str(root / 'cache'), '--config', '/dev/null']
    auth = 'Basic ' + base64.b64encode(f'{account}:{password}'.encode()).decode()
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def rc(action):
        request = urllib.request.Request(f'http://127.0.0.1:{port}/vfs/{action}',
                                         data=json.dumps({'fs': str(backing)}).encode(),
                                         headers={'Content-Type': 'application/json', 'Authorization': auth})
        with opener.open(request, timeout=1) as response:
            return json.load(response)

    def start():
        process = subprocess.Popen(options, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline and process.poll() is None:
                try:
                    rc('stats')
                    return process
                except OSError:
                    time.sleep(.1)
            raise RuntimeError('Local RC did not become ready')
        except BaseException:
            stop(process)
            raise

    def stop(process):
        if process.poll() is None:
            process.terminate()
        return process.wait(timeout=10)

    expected = os.urandom(4096)
    first = start()
    try:
        upload = urllib.request.Request(f'http://127.0.0.1:{web_port}/fixture.bin', method='PUT', data=expected)
        with opener.open(upload, timeout=2) as response:
            assert response.status == 201
        stats = rc('stats')['diskCache']
        assert stats['uploadsQueued'] == 1 and not (backing / 'fixture.bin').exists()
    finally:
        initial_exit = stop(first)
    dirty = 0
    for candidate in (root / 'cache/vfsMeta').rglob('*'):
        if candidate.is_file():
            dirty += json.loads(candidate.read_bytes()).get('Dirty') is True
    assert dirty == 1
    started = time.monotonic()
    second = start()
    try:
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            stats = rc('stats')['diskCache']
            if ((backing / 'fixture.bin').exists() and stats['uploadsQueued'] == 0
                    and stats['uploadsInProgress'] == 0):
                break
            time.sleep(.25)
        else:
            raise RuntimeError('Cached payload was not replayed within the deadline')
        assert (backing / 'fixture.bin').read_bytes() == expected
        replay_seconds = time.monotonic() - started
    finally:
        recovery_exit = stop(second)
    print(json.dumps(dict(version=version, protocol='WebDAV local fixture', beforeStopQueued=1,
                          persistedDirtyEntries=dirty, afterRestartQueued=0, sha256=hashlib.sha256(expected).hexdigest(),
                          replaySeconds=round(replay_seconds, 3), initialExit=initial_exit,
                          restartedExit=recovery_exit, bytes=len(expected)), indent=2))
