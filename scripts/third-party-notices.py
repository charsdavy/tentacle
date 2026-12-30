#!/usr/bin/env python3
"""Collect notices from modules selected for the native binaries on macOS."""
import os
import re
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[1]
kit = root / ".build/libtailscale-src"
go_version = subprocess.check_output(["go", "env", "GOVERSION"], cwd=root/"Services/Host", text=True).strip()
env = dict(os.environ, GOTOOLCHAIN=go_version, CGO_ENABLED="1")
go_root = Path(subprocess.check_output(["go", "env", "GOROOT"], env=env, text=True).strip())
modules = {"Go " + go_version: go_root, "github.com/tailscale/libtailscale " +
           subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=kit, text=True).strip(): kit}
for directory in (root / "Services/Host", root / "Services/PtyHost", kit):
    for system, arch in [("darwin", "arm64"), ("darwin", "amd64")] + ([("ios", "arm64"), ("ios", "amd64")] if directory == kit else []):
        flags = ["-modfile=tentacle.mod"] if directory == kit else []
        output = subprocess.check_output(
            ["go", "list", "-deps", *flags, "-f", "{{with .Module}}{{if not .Main}}{{.Path}} {{.Version}}|{{.Dir}}{{end}}{{end}}", "."],
            cwd=directory, env=dict(env, GOOS=system, GOARCH=arch, CGO_ENABLED="1" if directory == kit else "0"), text=True)
        for line in output.splitlines():
            if line:
                name, path = line.split("|")
                modules[name] = Path(path)

def notice(name, text):
    return name + "\n" + "=" * len(name) + "\n\n" + text.strip() + "\n"

parts = [notice("SwiftTerm 1.99.4 (modified for Tentacle)", (root / "Vendor/SwiftTerm/LICENSE").read_text())]
for name, directory in sorted(modules.items()):
    files = sorted(f for f in directory.iterdir() if f.is_file() and
                   re.fullmatch(r"(license|copying|notice)([.-].*)?", f.name, re.I))
    if not files:
        raise RuntimeError("Missing license for " + name)
    parts.append(notice(name, "\n\n".join(f.read_text() for f in files)))
target = root / "Packages/TentacleModules/Sources/TerminalUI/Resources/ThirdPartyNotices.txt"
target.write_text("\n".join(parts))
print("Collected", len(parts), "notices")
