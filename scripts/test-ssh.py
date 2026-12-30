#!/usr/bin/env python3
"""Exercise native SSH bootstrap, pinned TLS/WSS and PTY persistence in isolation.
Uses an unprivileged loopback sshd, temporary keys/config/known_hosts, and a private Host.
Does not enable Remote Login or change ~/.ssh. Requires macOS, Go and Xcode.
"""
import getpass
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import threading

ROOT = Path(__file__).resolve().parents[1]


def run():
    with tempfile.TemporaryDirectory(prefix='tentacle-ssh-e2e-', dir='/tmp') as temporary:
        scratch = Path(temporary)
        processes, logs = [], []
        stalled = socket.socket()
        stalled.bind(('127.0.0.1', 0)); stalled.listen(4)
        blocked_port = stalled.getsockname()[1]
        stopped = threading.Event()
        def stall_connections():
            while not stopped.is_set():
                try:
                    connection, _ = stalled.accept()
                    with connection:
                        (scratch / 'blocked-ready').touch()
                        while connection.recv(1024): pass
                        (scratch / 'blocked-closed').touch()
                except OSError: return
        threading.Thread(target=stall_connections, daemon=True).start()
        env = dict(os.environ, TMPDIR=str(scratch))
        try:
            binary = scratch / 'tentacle-host'
            pty_host = scratch / 'tentacle-pty-host'
            subprocess.run(['go', 'build', '-o', str(binary), '.'], cwd=ROOT / 'Services/Host', check=True)
            subprocess.run(['go', 'build', '-o', str(pty_host), '.'], cwd=ROOT / 'Services/PtyHost', check=True)
            def start(command, name):
                log = open(scratch / (name + '.log'), 'w+')
                logs.append(log)
                child = subprocess.Popen(command, stdout=log, stderr=log, env=env)
                processes.append(child)
                return child
            state = scratch / 'host-state'
            start([str(binary), 'serve', '--state-dir', str(state), '--listen', '127.0.0.1:0', '--pty-host', str(pty_host), '--shell', '/bin/sh'], 'host')
            deadline = time.monotonic() + 10
            while not (state / 'runtime.json').exists():
                assert time.monotonic() < deadline and all(p.poll() is None for p in processes), 'Host startup failed'
                time.sleep(.05)
            for name in ('host-key', 'client-key'):
                subprocess.run(['/usr/bin/ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(scratch / name)], check=True)
            with socket.socket() as sock:
                sock.bind(('127.0.0.1', 0)); port = sock.getsockname()[1]
            (scratch / 'authorized_keys').write_bytes((scratch / 'client-key.pub').read_bytes())
            (scratch / 'authorized_keys').chmod(0o600)
            (scratch / 'known_hosts').write_text(f'[127.0.0.1]:{port} ' + (scratch / 'host-key.pub').read_text())
            (scratch / 'sshd_config').write_text(f'''Port {port}
ListenAddress 127.0.0.1
HostKey {scratch}/host-key
PidFile {scratch}/sshd.pid
AuthorizedKeysFile {scratch}/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowUsers {getpass.getuser()}
AllowTcpForwarding yes
LogLevel ERROR
''')
            (scratch / 'ssh_config').write_text(f'''Host fixture
 HostName 127.0.0.1
 Port {port}
 User {getpass.getuser()}
 IdentityFile {scratch}/client-key
 IdentitiesOnly yes
 UserKnownHostsFile {scratch}/known_hosts
 GlobalKnownHostsFile /dev/null
''')
            start(['/usr/sbin/sshd', '-D', '-e', '-f', str(scratch / 'sshd_config')], 'sshd')
            deadline = time.monotonic() + 5
            while True:
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=.2): break
                except OSError:
                    assert time.monotonic() < deadline and all(p.poll() is None for p in processes), 'sshd startup failed'
                    time.sleep(.05)
            fixture = scratch / 'fixture.json'
            fixture.write_text(json.dumps({'address': 'fixture', 'configurationFile': str(scratch / 'ssh_config'), 'remoteExecutable': str(binary), 'stateDirectory': str(state), 'blockedAddress': f'ssh://127.0.0.1:{blocked_port}', 'blockedReadyPath': str(scratch / 'blocked-ready'), 'blockedClosedPath': str(scratch / 'blocked-closed')}))
            fixture.chmod(0o600)
            env['TENTACLE_SSH_FIXTURE'] = str(fixture)
            subprocess.run(['swift', 'test', '--package-path', str(ROOT / 'Packages/TentacleModules'), '--filter', 'SSH'], env=env, check=True, timeout=150)
            print('PASS: native SSH identity, encrypted Host REST/WSS, detach persistence and TLS pin rejection', flush=True)
        finally:
            stopped.set(); stalled.close()
            if (scratch / 'host-state/runtime.json').exists() and (scratch / 'tentacle-host').exists():
                subprocess.run([str(scratch / 'tentacle-host'), 'stop', '--state-dir', str(scratch / 'host-state')], env=env, capture_output=True, timeout=15)
            for child in reversed(processes):
                if child.poll() is None:
                    child.terminate()
                    try: child.wait(timeout=5)
                    except subprocess.TimeoutExpired: child.kill(); child.wait(timeout=5)
            for log in logs: log.close()
            # Host stop deliberately preserves terminals; shut down the private pty-host cleanly.
            if (scratch / 'tentacle-host').exists():
                subprocess.run([str(scratch / 'tentacle-host'), 'quit', '--state-dir', str(scratch / 'host-state')], env=env, capture_output=True, timeout=15)
            socket_directory = Path('/tmp') / f'tentacle-{os.getuid()}-{hashlib.sha256(str(scratch / "host-state").encode()).hexdigest()[:16]}'
            if socket_directory.exists(): shutil.rmtree(socket_directory)


if __name__ == '__main__':
    run()
