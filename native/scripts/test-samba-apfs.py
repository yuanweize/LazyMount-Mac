#!/usr/bin/env python3
"""Build a disposable loopback Samba share and test APFS through the macOS worker."""
import argparse
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time
import threading
import uuid


DOCKERFILE = """\
FROM debian:bookworm-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends samba \\
    && rm -rf /var/lib/apt/lists/*
RUN useradd --system --no-create-home --shell /usr/sbin/nologin lazymountfixture \\
    && mkdir /fixture && chown lazymountfixture:lazymountfixture /fixture && chmod 0700 /fixture
COPY smb.conf /etc/samba/smb.conf
COPY start.sh /start.sh
CMD ["/bin/sh", "/start.sh"]
"""

SAMBA_CONFIG = """\
[global]
  server role = standalone server
  disable netbios = yes
  smb ports = 445
  load printers = no
  map to guest = never
  server min protocol = SMB2
  log level = 1
  logging = file
  ea support = yes
[lazymountfixture]
  path = /fixture
  read only = no
  valid users = lazymountfixture
  force create mode = 0600
  force directory mode = 0700
  create mask = 0600
  directory mask = 0700
"""

START = """\
set -eu
IFS= read -r password
printf '%s\\n%s\\n' "$password" "$password" | smbpasswd -s -a lazymountfixture >/dev/null
unset password
exec /usr/sbin/smbd --foreground --no-process-group
"""


def docker(*args, **kwargs):
    return subprocess.run(['docker', *args], check=True, **kwargs)


def local_port(identifier):
    details = json.loads(docker('inspect', identifier, text=True, capture_output=True, timeout=10).stdout)[0]
    bindings = (details['NetworkSettings']['Ports'] or {}).get('445/tcp')
    if bindings is None:
        return None
    if len(bindings) != 1 or bindings[0]['HostIp'] != '127.0.0.1':
        raise RuntimeError('Samba is not bound to loopback only')
    port = int(bindings[0]['HostPort'])
    if port <= 1024:
        raise RuntimeError('Samba must be bound to a disposable high port')
    return port


def await_listener(port):
    until = time.monotonic() + 10
    while time.monotonic() < until:
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=0.25):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError('The disposable Samba listener did not start')


def local_fixture_mount_exists(port):
    output = subprocess.run(['/sbin/mount'], check=True, text=True, capture_output=True, timeout=10).stdout
    return any(f'127.0.0.1:{port}/lazymountfixture' in row for row in output.splitlines())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--image', help='Reuse this previously built local fixture image')
    parser.add_argument('--interruptions', action='store_true', help='Exercise disposable worker exits and session loss')
    parser.add_argument('--mounted-drop', action='store_true', help='Drop the isolated smbd client after full sync')
    parser.add_argument('--restart', action='store_true', help='Restart disposable Samba twice after client loss')
    parser.add_argument('--preflight', action='store_true', help='Restart Samba without mounting')
    options = parser.parse_args()
    if options.restart:
        options.mounted_drop = True
    context = json.loads(docker('context', 'inspect', text=True, capture_output=True, timeout=10).stdout)[0]
    if not context['Endpoints']['docker']['Host'].startswith('unix://') or os.environ.get('DOCKER_HOST'):
        raise SystemExit('A local Docker Unix socket is required for the Samba fixture')
    identifier = 'lazymount-samba-apfs-' + uuid.uuid4().hex[:12]
    image = options.image or identifier + ':fixture'
    password = str(uuid.uuid4())
    port = None
    container = None
    ready = False
    package = Path(__file__).resolve().parents[1]
    try:
        if options.image is None:
            with tempfile.TemporaryDirectory(prefix='lazymount-samba-build-') as name:
                root = Path(name)
                for path, data in [('Dockerfile', DOCKERFILE), ('smb.conf', SAMBA_CONFIG), ('start.sh', START)]:
                    root.joinpath(path).write_text(data)
                docker('build', '--tag', image, str(root), timeout=600)
        else:
            docker('image', 'inspect', image, timeout=10, capture_output=True)
        # Keep the endpoint and Samba database across restarts. Docker owns the
        # loopback binding for the lifetime of this disposable server.
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1', 0))
            binding = f'127.0.0.1:{reservation.getsockname()[1]}:445'
        docker('run', '-di', '--name', identifier, '-p', binding, image,
               '/usr/sbin/smbd', '--foreground', '--no-process-group', timeout=15, capture_output=True)
        container = identifier
        docker('exec', '-i', identifier, 'smbpasswd', '-s', '-a', 'lazymountfixture',
               input=(password + '\n') * 2, text=True, timeout=10, capture_output=True)
        until = time.monotonic() + 10
        while port is None and time.monotonic() < until:
            port = local_port(identifier)
            if port is None:
                time.sleep(0.1)
        if port is None:
            raise RuntimeError('Docker did not publish the loopback port')
        await_listener(port)
        def restart():
            docker('restart', '-t', '3', identifier, timeout=20, capture_output=True)
            if port != local_port(identifier):
                raise RuntimeError('Samba endpoint changed')
            await_listener(port)
            for _ in range(3):
                time.sleep(1)
                docker('exec', identifier, 'smbcontrol', 'smbd', 'ping', timeout=5, capture_output=True)
        if options.preflight:
            for cycle in range(3):
                restart()
                print(f'preflight restart {cycle + 1} passed', flush=True)
            return 0
        ready = True
        samba = docker('exec', identifier, 'smbd', '--version', text=True,
                       capture_output=True, timeout=10).stdout.strip()
        print(f'SAMBA_APFS_EVIDENCE server={samba}', flush=True)
        env = dict(os.environ, LAZYMOUNT_SAMBA_FIXTURE_PORT=str(port), LAZYMOUNT_SAMBA_FIXTURE_PASSWORD=password)
        env['LAZYMOUNT_SAMBA_INTERRUPTION_TEST'] = '1' if options.interruptions else '0'
        with tempfile.TemporaryDirectory(prefix='lazymount-drop-') as channel:
            marker = Path(channel) / 'ready'
            stop = threading.Event()
            def disconnect():
                while not stop.wait(0.1):
                    if marker.is_file():
                        rows = docker('exec', identifier, 'smbstatus', '-S', text=True,
                                      capture_output=True, timeout=10).stdout.splitlines()
                        clients = [r.split()[1] for r in rows if r.startswith('lazymountfixture ')]
                        if len(clients) != 1 or not clients[0].isdigit() or int(clients[0]) <= 1:
                            raise RuntimeError('No unique loopback share client')
                        docker('exec', identifier, 'smbcontrol', clients[0], 'shutdown', timeout=10)
                        Path(str(marker) + '.up').touch()
                        if options.restart:
                            for cycle in (1, 2):
                                trigger = Path(str(marker) + str(cycle))
                                while not trigger.is_file():
                                    if stop.wait(0.1):
                                        return
                                restart()
                                Path(str(trigger) + '.up').touch()
                                print(f'SAMBA_APFS_EVIDENCE serverRestart={cycle}', flush=True)
                        disconnected.set()
                        print('SAMBA_APFS_EVIDENCE isolatedClientDisconnected', flush=True)
                        return
            if options.mounted_drop:
                env['LAZYMOUNT_RESTART_FIXTURE'] = '1' if options.restart else '0'
                env['LAZYMOUNT_SAMBA_DROP_MARKER'] = str(marker)
                disconnected = threading.Event()
                thread = threading.Thread(target=disconnect, daemon=True)
                thread.start()
            try:
                test = subprocess.run(['swift', 'test', '--package-path', str(package), '--filter', 'DiskImageSambaTests'],
                              env=env, timeout=600 if options.restart else 300, check=False, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True)
            finally:
                stop.set()
                if options.mounted_drop:
                    thread.join(timeout=22)
        print(test.stdout, flush=True)
        if options.mounted_drop and (not disconnected.is_set() or 'SAMBA_APFS_EVIDENCE reconnect=' not in test.stdout):
            return 1
        if test.returncode or 'SAMBA_APFS_EVIDENCE completed fullSync=passed' not in test.stdout:
            return 1
        if options.interruptions and test.stdout.count('SAMBA_APFS_EVIDENCE interruption=') != 3:
            return 1
        return 0
    finally:
        safe = True
        try:
            safe = not ready or not local_fixture_mount_exists(port)
        except (OSError, subprocess.SubprocessError):
            safe = False
        if safe:
            if container is not None:
                docker('rm', '--force', identifier, timeout=20, capture_output=True)
            if options.image is None:
                subprocess.run(['docker', 'image', 'rm', image], capture_output=True, timeout=20, check=False)
        else:
            print(f'Isolated fixture retained for ordinary mount cleanup: {identifier}', flush=True)


if __name__ == '__main__':
    raise SystemExit(main())
