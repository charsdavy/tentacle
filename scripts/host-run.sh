#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ ! -x "$ROOT/.build/host/tentacle-host" || ! -x "$ROOT/.build/host/tentacle-pty-host" ]]; then "$ROOT/scripts/host-build.sh"; fi
exec "$ROOT/.build/host/tentacle-host" serve --pty-host "$ROOT/.build/host/tentacle-pty-host" "$@"
