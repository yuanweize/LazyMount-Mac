#!/usr/bin/env python3
"""Sample CPU, footprint and wakeups for the installed LazyMount processes."""
import argparse
import ctypes
import json
from pathlib import Path
import socket
import struct
import subprocess
import time

parser = argparse.ArgumentParser()
parser.add_argument('--seconds', default=60, type=int)
args = parser.parse_args()
if not 1 <= args.seconds <= 86400:
    parser.error('sampling window must be between 1 second and 24 hours')

FIELDS = ('user_time', 'system_time', 'package_idle_wakeups', 'interrupt_wakeups',
          'pageins', 'wired_size', 'resident_size', 'footprint', 'start', 'exit')


class Usage(ctypes.Structure):
    _fields_ = [('uuid', ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in FIELDS]


rusage = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True).proc_pid_rusage
rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
rusage.restype = ctypes.c_int
home = Path.home()
bundle = home / 'Applications/LazyMount.app/Contents/MacOS'
socket_path = home / 'Library/Application Support/LazyMount Native/runtime.sock'


def ipc_latency():
    payload = b'{"protocolVersion":1,"request":{"status":{}}}'
    start = time.monotonic_ns()
    try:
        with socket.socket(socket.AF_UNIX) as channel:
            channel.settimeout(3)
            channel.connect(str(socket_path))
            channel.sendall(struct.pack('!I', len(payload)) + payload)
            with channel.makefile('rb') as stream:
                marker = stream.read(4)
                if len(marker) != 4:
                    return None
                size = struct.unpack('!I', marker)[0]
                if not 0 < size <= 1024 * 1024 or len(stream.read(size)) != size:
                    return None
    except OSError:
        return None
    return (time.monotonic_ns() - start) / 1e6


def job(label):
    output = subprocess.run(['/bin/launchctl', 'list', label], capture_output=True, text=True)
    for line in output.stdout.splitlines():
        if line.strip().startswith('"PID"'):
            return int(line.split('=')[1].strip().rstrip(';'))
    return None


def table():
    rows = subprocess.check_output(['/bin/ps', '-axo', 'pid=,ppid=,comm='], text=True).splitlines()
    result = {}
    runtime = job('org.lazymount.native') or job('org.lazymount.native.bundled')
    legacy = job('com.lazymount')
    if runtime:
        result[runtime] = 'nativeRuntime'
    if legacy:
        result[legacy] = 'legacyRuntime'
    for row in rows:
        parsed = row.strip().split(maxsplit=2)
        if len(parsed) != 3:
            continue
        pid, parent, executable = int(parsed[0]), int(parsed[1]), Path(parsed[2])
        if executable == bundle / 'lazymount-menu':
            result[pid] = 'nativeGUI'
        elif executable == bundle / 'lazymount-io' and parent == runtime:
            result[pid] = 'nativeWorker'
        elif executable.name == 'rclone':
            result[pid] = 'rcloneProcess'
    return result


def snapshot(pid):
    us = Usage()
    if rusage(pid, 0, ctypes.byref(us)) != 0:
        return None
    return {name: getattr(us, name) for name in FIELDS}


processes = table()
begin = {pid: (name, snapshot(pid)) for pid, name in processes.items() if name != 'nativeWorker'}
seen_workers = {pid for pid, role in processes.items() if role == 'nativeWorker'}
latencies = []
start = time.monotonic()
while time.monotonic() - start < args.seconds:
    time.sleep(min(2, max(0, args.seconds + start - time.monotonic())))
    seen_workers.update(pid for pid, role in table().items() if role == 'nativeWorker')
    if len(latencies) < 1200:
        latency = ipc_latency()
        if latency is not None:
            latencies.append(latency)
elapsed = time.monotonic() - start
entries = {}
for pid, (name, before) in begin.items():
    after = snapshot(pid)
    if not before or not after or before['start'] != after['start']:
        continue
    cpu = sum(after[key] - before[key] for key in ('user_time', 'system_time')) / 1e9
    role = name if name not in entries else name + str(len(entries))
    entries[role] = dict(cpuSeconds=round(cpu, 5), cpuPercentOfOneCore=round(100 * cpu / elapsed, 4),
                         residentBytes=after['resident_size'], physicalFootprintBytes=after['footprint'],
                         packageIdleWakeups=after['package_idle_wakeups'] - before['package_idle_wakeups'],
                         interruptWakeups=after['interrupt_wakeups'] - before['interrupt_wakeups'])
ordered = sorted(latencies)
latency_report = {
    'samples': len(ordered),
    **({'p50Ms': round(ordered[(len(ordered) - 1) // 2], 3),
        'p95Ms': round(ordered[int((len(ordered) - 1) * .95)], 3)} if ordered else {}),
}
print(json.dumps(dict(windowSeconds=round(elapsed, 2), samples=entries, workerPIDsSeen=len(seen_workers),
                      ipcStatusLatency=latency_report,
                      workerSampleIntervalSeconds=2, workload='installed processes during status polling'), indent=2))
