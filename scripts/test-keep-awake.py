#!/usr/bin/env python3
"""macOS keep-awake lifecycle smoke test; uses only isolated Host state."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time


root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--helpers', type=Path, default=root / '.build/host')
args = parser.parse_args()
if sys.platform != 'darwin':
    parser.error('this smoke test requires macOS')
helpers = args.helpers.resolve()
exe = helpers / 'tentacle-host'
pty_host = helpers / 'tentacle-pty-host'
run = Path(tempfile.mkdtemp(prefix='tentacle-awake-check-', dir='/tmp'))
state = run / 'host'
p = None
results = []


def wait(fn):
    end = time.monotonic() + 12
    while time.monotonic() < end:
        value = fn()
        if value:
            return value
        time.sleep(0.15)
    raise AssertionError('timed out')


def runtime():
    try:
        return json.loads((state / 'runtime.json').read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return {}


def children():
    rows = subprocess.check_output(['/bin/ps', '-axo', 'pid=,ppid=,comm='], text=True).splitlines()
    return [int(row.split()[0]) for row in rows if len(row.split()) >= 3 and int(row.split()[1]) == p.pid and (row.split()[2] == '/usr/bin/caffeinate')]


def absent(pid):
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True


def start(address):
    global p
    p = subprocess.Popen([str(exe), 'serve', '--state-dir', str(state), '--listen', address, '--pty-host', str(pty_host)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait(lambda: runtime().get('pid') == p.pid)


def mode(value):
    subprocess.run([str(exe), 'power-settings', '--state-dir', str(state), '--mode', value], check=True, stdout=subprocess.DEVNULL)


def active():
    return runtime().get('power', {}).get('state') == 'active' and children()


try:
    start('0.0.0.0:0')
    mode('always')
    first = wait(active)[0]
    assertions = subprocess.check_output(['/usr/bin/pmset', '-g', 'assertions'], text=True)
    assert any((f'pid {first}(' in line and 'PreventUserIdleSystemSleep' in line for line in assertions.splitlines()))
    results.append('real macOS idle-sleep assertion created')
    mode('off')
    wait(lambda: runtime().get('power', {}).get('state') == 'off')
    wait(lambda: absent(first))
    results.append('disabling releases assertion without restarting Host')
    mode('always')
    second = wait(active)[0]
    os.kill(second, signal.SIGKILL)
    third = wait(lambda: next((pid for pid in children() if pid != second), None))
    results.append('unexpected caffeinate exit automatically recovers')
    p.kill()
    p.wait()
    wait(lambda: absent(third))
    results.append('SIGKILL of Host releases assertion via PID watcher')
    start('0.0.0.0:0')
    fourth = wait(active)[0]
    results.append('policy persists across Host restart')
    p.terminate()
    p.wait(timeout=10)
    wait(lambda: absent(fourth))
    results.append('normal Host stop releases assertion')
    start('127.0.0.1:0')
    assert runtime()['power']['state'] == 'localOnly'
    assert not children()
    results.append('loopback-only Host does not prevent sleep')
    print(json.dumps({'passed': results}, indent=2))
finally:
    if p is not None and p.poll() is None:
        p.terminate()
        p.wait(timeout=10)
    subprocess.run([str(exe), 'quit', '--state-dir', str(state)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    socket = Path('/tmp') / f'tentacle-{os.getuid()}-{hashlib.sha256(str(state).encode()).hexdigest()[:16]}'
    if socket.exists():
        shutil.rmtree(socket)
    shutil.rmtree(run)
