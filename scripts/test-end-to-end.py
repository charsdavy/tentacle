#!/usr/bin/env python3
"""Real direct Host/PTY contract verification; no account service or AI credentials.

Requires Go and `python3 -m pip install websocket-client==1.9.0`.
All state, binaries, ports, shell sessions and subprocesses belong to this run.
"""

import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import tempfile
import time
from urllib.parse import urlsplit
import uuid

import websocket


ROOT = Path(__file__).resolve().parents[1]


def available_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def wait_for(probe, processes, description):
    deadline = time.monotonic() + 15
    last = None
    while time.monotonic() < deadline:
        if any(process.poll() is not None for process in processes):
            raise RuntimeError(f"service exited while waiting for {description}")
        try:
            result = probe()
            if result:
                return result
        except (OSError, ValueError, http.client.HTTPException) as error:
            last = error
        time.sleep(0.05)
    raise RuntimeError(f"timed out waiting for {description}: {last}")


def request(base, method, path, token=None, body=None, context=None, pin=None):
    url = urlsplit(base)
    if url.scheme == "https":
        connection = http.client.HTTPSConnection(url.hostname, url.port, timeout=10, context=context)
    else:
        assert url.hostname in ("127.0.0.1", "localhost")
        connection = http.client.HTTPConnection(url.hostname, url.port, timeout=10)
    try:
        connection.connect()
        if pin:
            assert hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest() == pin
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = "Bearer " + token
        connection.request(method, path, body=None if body is None else json.dumps(body), headers=headers)
        response = connection.getresponse()
        raw = response.read()
        return response.status, json.loads(raw) if raw else None
    finally:
        connection.close()


def receive(connection, kind):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        connection.settimeout(max(0.1, deadline - time.monotonic()))
        raw = connection.recv()
        if not raw:
            raise RuntimeError(f"socket closed while waiting for {kind}")
        message = json.loads(raw)
        if message["type"] == kind:
            return message
        if message["type"] == "error":
            raise RuntimeError(f"terminal rejected operation: {message['code']}")
    raise RuntimeError(f"no {kind} message")


def send(connection, **message):
    connection.send(json.dumps(message))


def observe_output(connection, marker):
    output = b""
    while marker not in output:
        message = receive(connection, "output")
        output += base64.b64decode(message["data"])
        assert len(output) < 1024 * 1024, "unexpected terminal flood"


def expect_closed(connection):
    connection.settimeout(10)
    try:
        while connection.recv():
            pass
    except (websocket.WebSocketConnectionClosedException, ConnectionError, ssl.SSLError):
        pass


def run():
    with tempfile.TemporaryDirectory(prefix="tentacle-e2e-", dir="/tmp") as temporary:
        scratch = Path(temporary).resolve()
        host_state = scratch / "host"
        processes, connections, logs = [], [], []
        env = dict(os.environ, TMPDIR=str(scratch))
        host_binary = scratch / "tentacle-host"
        pty_host_binary = scratch / "tentacle-pty-host"
        subprocess.run(["go", "build", "-o", str(host_binary), "."], cwd=ROOT / "Services/Host", check=True)
        subprocess.run(["go", "build", "-o", str(pty_host_binary), "."], cwd=ROOT / "Services/PtyHost", check=True)

        def start(command, label):
            log = open(scratch / (label + ".log"), "w+")
            logs.append(log)
            process = subprocess.Popen(command, stdout=log, stderr=log, env=env)
            processes.append(process)
            return process

        def stop(process):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)

        host_command = [str(host_binary), "serve", "--state-dir", str(host_state), "--listen", "127.0.0.1:0", "--pty-host", str(pty_host_binary), "--shell", "/bin/sh"]
        try:
            host_process = start(host_command, "host-initial")
            runtime = wait_for(lambda: json.loads((host_state / "runtime.json").read_text()), [host_process], "Host startup")
            direct_base = runtime["baseURL"]
            pairing = json.loads(subprocess.check_output([str(host_binary), "pair", "--state-dir", str(host_state), "--base-url", direct_base], text=True, env=env))
            context = ssl.create_default_context(cafile=str(host_state / "certificate.pem"))
            token, pin = pairing["token"], pairing["certificateSHA256"]

            def host_request(method, path, body=None, base=direct_base, bearer=None):
                return request(base, method, path, bearer or token, body, context, pin)

            wait_for(lambda: host_request("GET", "/v1/sessions")[0] == 200, [host_process], "paired Host authentication")
            print("PASS: direct connection with pinned TLS Host identity", flush=True)
            local_token = uuid.uuid4().hex + uuid.uuid4().hex
            local_descriptor = json.loads(subprocess.check_output(
                [str(host_binary), "local-authorize", "--state-dir", str(host_state)],
                input=json.dumps({"tokenSHA256": hashlib.sha256(local_token.encode()).hexdigest()}), text=True, env=env))
            assert local_descriptor["hostId"] == runtime["hostId"]
            assert local_descriptor["certificateSHA256"] == pin
            assert urlsplit(local_descriptor["baseURL"]).hostname == "127.0.0.1"
            assert host_request("GET", "/v1/info", base=local_descriptor["baseURL"], bearer=local_token)[0] == 200
            assert host_request("GET", "/v1/info")[0] == 200, "local authorization rotated remote pairing"
            local_status, local_created = host_request("POST", "/v1/sessions", {"requestId": str(uuid.uuid4()), "title": "Local shell", "cwd": str(scratch), "cols": 80, "rows": 24, "command": ["/bin/sh", "-i"]}, base=local_descriptor["baseURL"], bearer=local_token)
            assert local_status == 201
            local_path = "/v1/sessions/" + local_created["session"]["id"]
            local_socket = websocket.create_connection(local_descriptor["baseURL"].replace("https://", "wss://") + local_path + "/terminal", header={"Authorization": "Bearer " + local_token}, sslopt={"context": context}, suppress_origin=True, timeout=10)
            connections.append(local_socket)
            receive(local_socket, "ready")
            send(local_socket, type="writer.acquire")
            local_lease = receive(local_socket, "writer")["writer"]["leaseEpoch"]
            send(local_socket, type="input", leaseEpoch=local_lease, data=base64.b64encode(b"printf 'LOCAL_SHELL_OK\\n'\n").decode())
            observe_output(local_socket, b"LOCAL_SHELL_OK")
            local_socket.close()
            assert host_request("GET", local_path + "/history", base=local_descriptor["baseURL"], bearer=local_token)[0] == 200
            assert host_request("DELETE", local_path, {"requestId": str(uuid.uuid4())}, base=local_descriptor["baseURL"], bearer=local_token)[0] == 200
            print("PASS: local authorization, real local PTY input/output, detach persistence, remote pairing preserved", flush=True)
            client_token = uuid.uuid4().hex + uuid.uuid4().hex
            invitation = json.loads(subprocess.check_output([str(host_binary), "pair-invite", "--state-dir", str(host_state), "--base-url", direct_base], text=True, env=env))
            invitation_token = invitation["token"]
            assert host_request("GET", "/v1/info", bearer=invitation_token)[0] == 401
            pairing_request = {"id": str(uuid.uuid4()), "clientId": "e2e-phone", "name": "E2E Phone", "tokenSHA256": hashlib.sha256(client_token.encode()).hexdigest()}
            status, pending = host_request("POST", "/v1/pairing", pairing_request, bearer=invitation_token)
            assert status == 201 and pending["status"] == "pending"
            assert host_request("GET", "/v1/info", bearer=client_token)[0] == 401
            subprocess.run([str(host_binary), "access-approve", "--state-dir", str(host_state), "--request-id", pending["id"]], check=True, env=env)
            status, approved = host_request("GET", "/v1/pairing/" + pending["id"], bearer=invitation_token)
            assert status == 200 and approved["status"] == "approved" and approved["hostId"] == runtime["hostId"]
            assert host_request("GET", "/v1/info", bearer=client_token)[0] == 200
            # Exercise the Swift invitation exchange against this real TLS Host.
            fixture_path = scratch / "direct-fixture.json"
            fixture_path.write_text(json.dumps(invitation))
            swift_env = dict(env, TENTACLE_DIRECT_HOST_FIXTURE=str(fixture_path), TENTACLE_PAIRING_LIVE="1")
            swift_log = open(scratch / "swift.log", "w+")
            logs.append(swift_log)
            swift_process = subprocess.Popen(["swift", "test", "--package-path", str(ROOT / "Packages/TentacleModules"), "--filter", "DirectHostLiveTests"], env=swift_env, stdout=swift_log, stderr=swift_log)
            processes.append(swift_process)
            deadline = time.monotonic() + 180
            while swift_process.poll() is None and time.monotonic() < deadline:
                for path in (host_state / "access-requests").glob("*.json"):
                    grant = json.loads(path.read_text())
                    if grant["status"] == "pending":
                        subprocess.run([str(host_binary), "access-approve", "--state-dir", str(host_state), "--request-id", grant["id"]], check=True, env=env)
                time.sleep(0.1)
            assert swift_process.poll() == 0, "Swift direct pairing tests failed or timed out"
            print("PASS: Swift invitation exchange and TLS pin rejection against real Host", flush=True)
            grant_status, grant_created = host_request("POST", "/v1/sessions", {"requestId": str(uuid.uuid4()), "title": "grant revocation test", "command": ["/bin/sh", "-i"]})
            assert grant_status == 201
            grant_path = "/v1/sessions/" + grant_created["session"]["id"]
            grant_socket = websocket.create_connection(direct_base.replace("https://", "wss://") + grant_path + "/terminal", header={"Authorization": "Bearer " + client_token}, sslopt={"context": context}, suppress_origin=True, timeout=10)
            paired_socket = websocket.create_connection(direct_base.replace("https://", "wss://") + grant_path + "/terminal", header={"Authorization": "Bearer " + token}, sslopt={"context": context}, suppress_origin=True, timeout=10)
            connections.extend([grant_socket, paired_socket])
            receive(grant_socket, "ready")
            receive(paired_socket, "ready")
            subprocess.run([str(host_binary), "access-revoke", "--state-dir", str(host_state), "--client-id", "e2e-phone"], env=env, check=True)
            assert host_request("GET", "/v1/info", bearer=client_token)[0] == 401
            assert host_request("GET", "/v1/info")[0] == 200
            expect_closed(grant_socket)
            send(paired_socket, type="writer.acquire")
            assert receive(paired_socket, "writer")["writer"] is not None
            paired_socket.close()
            assert host_request("DELETE", grant_path, {"requestId": str(uuid.uuid4())})[0] == 200

            print("PASS: client-selected secret, explicit Host approval, independent device revocation", flush=True)

            status, response = host_request("POST", "/v1/sessions", {"requestId": str(uuid.uuid4()), "title": "E2E shell", "cwd": str(scratch), "cols": 80, "rows": 24, "command": ["/bin/sh", "-i"]})
            assert status == 201, response
            session_id = response["session"]["id"]
            session_path = "/v1/sessions/" + session_id

            def terminal(base=direct_base):
                connection = websocket.create_connection(base.replace("https://", "wss://") + session_path + "/terminal", header={"Authorization": "Bearer " + token}, sslopt={"context": context}, suppress_origin=True, timeout=10)
                connections.append(connection)
                assert hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest() == pin
                return connection, receive(connection, "ready")

            first, ready = terminal()
            assert ready["writer"] is None
            send(first, type="writer.acquire")
            lease = receive(first, "writer")["writer"]["leaseEpoch"]
            send(first, type="input", leaseEpoch=lease, data=base64.b64encode(b"printf '\\124\\105\\116\\124\\101\\103\\114\\105_DIRECT_OK\\n'\n").decode())
            observe_output(first, b"TENTACLE_DIRECT_OK")
            second, _ = terminal()
            send(second, type="writer.acquire")
            assert receive(second, "error")["code"] == "WRITER_CONFLICT"
            send(second, type="writer.acquire", takeover=True)
            new_lease = receive(second, "writer")["writer"]["leaseEpoch"]
            assert new_lease != lease
            send(first, type="input", leaseEpoch=lease, data=base64.b64encode(b"echo STALE_WRITER\n").decode())
            assert receive(first, "error")["code"] == "WRITER_CONFLICT"
            send(second, type="resize", leaseEpoch=new_lease, cols=100, rows=30)
            receive(second, "resized")
            send(second, type="input", leaseEpoch=new_lease, data=base64.b64encode(b"stty size\n").decode())
            observe_output(second, b"30 100")
            print("PASS: actual shell output, single-writer fencing/takeover, PTY resize", flush=True)
            second.close()
            first.close()
            third, reconnected = terminal()
            assert reconnected["attachmentId"] != ready["attachmentId"]
            receive(third, "scrollback")
            status, history = host_request("GET", session_path + "/history")
            assert status == 200 and "TENTACLE_DIRECT_OK" in history["text"] and "STALE_WRITER" not in history["text"]
            assert any(s["id"] == session_id for s in host_request("GET", "/v1/sessions")[1]["sessions"])
            print("PASS: disconnect/reconnect keeps original PTY session and history", flush=True)
            direct, _ = terminal(runtime["baseURL"])
            rotated = json.loads(subprocess.check_output([str(host_binary), "pair", "--state-dir", str(host_state)], text=True, env=env))
            expect_closed(direct)
            assert host_request("GET", "/v1/sessions", base=runtime["baseURL"])[0] == 401
            token = rotated["token"]
            assert host_request("DELETE", session_path, {"requestId": str(uuid.uuid4())}, base=runtime["baseURL"])[0] == 200
            print("PASS: local token rotation closes old direct clients", flush=True)
        finally:
            for connection in connections:
                connection.close()
            for process in reversed(processes):
                stop(process)
            if host_binary.exists():
                subprocess.run([str(host_binary), "quit", "--state-dir", str(host_state)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
            digest = hashlib.sha256(str(host_state).encode()).hexdigest()[:16]
            socket_dir = Path("/tmp") / f"tentacle-{os.getuid()}-{digest}"
            if socket_dir.exists():
                shutil.rmtree(socket_dir)
            for log in logs:
                log.close()
    print("E2E passed; owned processes, isolated pty-host and temporary state cleaned.")


if __name__ == "__main__":
    run()
