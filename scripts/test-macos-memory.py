#!/usr/bin/env python3
"""Measure the App + Host + PtyHost after visiting 14 populated local terminals.

Run from the repo root on macOS. Keep the test window visible during sampling.
The optimized Debug build has an isolated bundle ID and uses a temporary host.
"""
import json
import os
from pathlib import Path
import plistlib
import re
import ssl
import statistics
import subprocess
import tempfile
import time
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[1]
DERIVED = ROOT / ".build/memory/dd"
BUNDLE = "cn.charsdavy.tentacle.memorybench"
APP = DERIVED / "Build/Products/Debug/Tentacle.app/Contents"
HOST = APP / "Helpers/tentacle-host"
ROWS = [50000, 22259, 7681, 123, 21016, 12052, 20190, 9651, 16233, 50000, 0, 18133, 7785, 24]


def build():
    subprocess.run([
        "xcodebuild", "-quiet", "-project", "Tentacle.xcodeproj", "-scheme", "Tentacle-macOS",
        "-configuration", "Debug", "-destination", "platform=macOS", "-derivedDataPath", DERIVED,
        "CODE_SIGN_IDENTITY=-", "CODE_SIGN_STYLE=Manual", "CODE_SIGN_ENTITLEMENTS=",
        "ENABLE_HARDENED_RUNTIME=NO", "PRODUCT_BUNDLE_IDENTIFIER=" + BUNDLE,
        "SWIFT_OPTIMIZATION_LEVEL=-O", "ARCHS=" + os.uname().machine, "build",
    ], cwd=ROOT, check=True)
    with (APP / "Info.plist").open("rb") as info:
        if plistlib.load(info)["CFBundleIdentifier"] != BUNDLE:
            raise RuntimeError("Expected the isolated benchmark build")


def sample(pids):
    output = subprocess.check_output(
        ["footprint", "--noCategories", "-f", "bytes", *map(str, pids)], text=True)
    values = {int(p): int(v) for p, v in re.findall(r"\[(\d+)\].*?Footprint:\s*(\d+) B", output)}
    sizes = [values[p] / 1_000_000 for p in pids]
    print("App %.1f  Host %.1f  PtyHost %.1f  Total %.1f MB" % (*sizes, sum(sizes)), flush=True)
    return sum(sizes)


def populate(state, env, proc):
    runtime = state / "runtime.json"
    deadline = time.monotonic() + 20
    while not runtime.exists():
        if proc.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError("Fixture host did not start")
        time.sleep(0.1)
    base = json.loads(runtime.read_text())["baseURL"]
    pairing = subprocess.check_output([HOST, "pair", "--state-dir", state, "--base-url", base], env=env)
    Path(env["TENTACLE_UI_TEST_CONNECTION_FILE"]).write_bytes(pairing)
    context = ssl.create_default_context(cafile=str(state / "certificate.pem"))
    headers = {"Authorization": "Bearer " + json.loads(pairing)["token"], "Content-Type": "application/json"}

    def sessions(body=None):
        data = json.dumps(body).encode() if body else None
        req = urllib.request.Request(base + "/v1/sessions", data=data, headers=headers)
        with urllib.request.urlopen(req, context=context, timeout=20) as response:
            return json.load(response)

    for i, count in enumerate(ROWS):
        cmd = (f"""awk 'BEGIN {{for (i=1;i<={count};i++) """
               r"""printf "%06d 0123456789 abcdefghijklmnopqrstuvwxyz test\n",i}'; """
               f"echo ready-{i}; exec /bin/sh -i")
        sessions(dict(requestId=str(uuid.uuid4()), title=f"Bench-{i:02}", cwd=env["HOME"],
                      cols=147, rows=50, command=["/bin/sh", "-c", cmd]))
        time.sleep(0.2)
    time.sleep(3)
    live = sessions()["sessions"]
    if len(live) != len(ROWS) or any(s["state"] != "running" for s in live):
        raise RuntimeError("Failed to populate all 14 sessions")


def measure(gui, host, log):
    pty = int(subprocess.check_output(["pgrep", "-P", str(host.pid), "-f", "tentacle-pty-host"]))
    pids = (gui.pid, host.pid, pty)
    switching = []
    for _ in range(45):
        time.sleep(1)
        if gui.poll() is not None:
            raise RuntimeError("Test app exited")
        switching.append(sample(pids))
        trace = log.read_text()
        if "MemoryBench complete" in trace:
            break
        if "MemoryBench missing" in trace or "MemoryBench replay mismatch" in trace:
            raise RuntimeError("Terminal verification failed")
    else:
        raise RuntimeError("Tab cycle timed out")
    visits = re.findall(r"MemoryBench visited (\d+)", trace)
    if len(visits) != 15 or int(visits[0]) < 2_000_000:
        raise RuntimeError("Incomplete tab cycle or missing scrollback")
    print("Settled samples", flush=True)
    settled = []
    for _ in range(6):
        time.sleep(3)
        settled.append(sample(pids))
    trace = log.read_text()
    if "MemoryBench visible 0" in trace or trace.count("MemoryBench visible 1") < 16:
        raise RuntimeError("Visibility check failed. Keep the test window visible. " + str(re.findall(r"MemoryBench visible (.)", trace)))
    print(f"Switching sample max {max(switching):.1f} MB, settled mean {statistics.mean(settled):.1f} MB")
    if max(settled) > 300:
        raise RuntimeError("Settled footprint exceeded 300 MB")


def run(temp):
    state = temp / "Host"
    state.mkdir(mode=0o700)
    log = temp / "client.log"
    env = dict(os.environ, HOME=str(temp), TENTACLE_UI_TEST_HOST_STATE=str(state),
               TENTACLE_UI_TEST_OPEN_SCREEN="memory_bench", TENTACLE_UI_TEST_CONNECTION_FILE=str(temp / "pair.json"))
    host = subprocess.Popen([HOST, "serve", "--state-dir", state, "--listen", "127.0.0.1:0",
                             "--shell", "/bin/sh", "--ephemeral", "--parent-pid", str(os.getpid())], env=env)
    gui = None
    try:
        populate(state, env, host)
        with log.open("w") as out:
            gui = subprocess.Popen([APP / "MacOS/Tentacle"], env=env, stdout=out, stderr=subprocess.STDOUT)
        measure(gui, host, log)
    finally:
        try:
            if (state / "runtime.json").exists():
                subprocess.run([HOST, "quit", "--state-dir", state, "--mode", "kill"],
                               env=env, timeout=30, check=True)
        finally:
            for proc in (gui, host):
                if proc and proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()


if __name__ == "__main__":
    build()
    with tempfile.TemporaryDirectory(prefix="tentacle-memory-") as directory:
        run(Path(directory))
