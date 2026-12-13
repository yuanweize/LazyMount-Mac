#!/usr/bin/env python3
"""Verify authenticated vfs/stats and vfs/queue on a disposable local remote."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import uuid


def free_port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


rclone = shutil.which('rclone')
if not rclone:
    raise SystemExit('Install Rclone to run the local VFS integration test')
with tempfile.TemporaryDirectory(prefix='lazymount-rc.', dir='/private/tmp') as directory:
    root = Path(directory)
    backing = root / 'data'
    backing.mkdir()
    port, web = free_port(), free_port()
    while port == web:
        web = free_port()
    password = str(uuid.uuid4())
    test_env = dict(os.environ, LAZYMOUNT_RC_TEST_PORT=str(port), LAZYMOUNT_RC_TEST_WEBDAV_PORT=str(web),
                    LAZYMOUNT_RC_TEST_VFS=str(backing), LAZYMOUNT_RC_TEST_PASSWORD=password)
    rclone_env = dict(os.environ, RCLONE_RC_USER='lazymount-fixture', RCLONE_RC_PASS=password)
    proc = subprocess.Popen([rclone, 'serve', 'webdav', str(backing), '--addr', f'127.0.0.1:{web}',
                             '--rc', '--rc-addr', f'127.0.0.1:{port}', '--vfs-cache-mode', 'full',
                             '--vfs-write-back', '300s', '--cache-dir', str(root / 'cache'),
                             '--config', '/dev/null'],
                            env=rclone_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                with socket.create_connection(('127.0.0.1', port), timeout=.2):
                    break
            except OSError:
                time.sleep(.1)
        else:
            raise RuntimeError('Disposable Rclone instance failed to open the RC endpoint')
        subprocess.run(['swift', 'test', '--package-path', str(Path(__file__).resolve().parents[1]),
                        '--filter', 'RcloneStatusTests'], env=test_env, check=True)
    finally:
        proc.terminate()
        proc.wait(timeout=15)
