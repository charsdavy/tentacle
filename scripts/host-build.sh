#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/.build/host}"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

RAW_ARCHS="${ARCHS:-$(uname -m)}"
case "$RAW_ARCHS" in
  universal|arm64+x86_64|x86_64+arm64) RAW_ARCHS="arm64 x86_64" ;;
esac

TARGET_ARCHS=()
for arch in $RAW_ARCHS; do
  case "$arch" in
    arm64|x86_64)
      duplicate=0
      for existing in "${TARGET_ARCHS[@]+"${TARGET_ARCHS[@]}"}"; do
        if [[ "$existing" == "$arch" ]]; then duplicate=1; break; fi
      done
      if [[ "$duplicate" -eq 0 ]]; then TARGET_ARCHS+=("$arch"); fi
      ;;
    *)
      echo "Unsupported host helper architecture: $arch (expected arm64, x86_64, or universal)" >&2
      exit 1
      ;;
  esac
done

if [[ "${#TARGET_ARCHS[@]}" -eq 0 ]]; then
  echo "No target architectures specified for host helpers" >&2
  exit 1
fi

mkdir -p "$OUT"
# Prune any orphaned staging directories from an earlier interrupted build.
rm -rf "$OUT"/.tentacle-helpers.* 2>/dev/null || true
TMP_DIR="$(mktemp -d)"
# Stage the final helpers on the same filesystem as $OUT. They are moved into
# place with rename(2) at the end, so a host/pty-host/power process that is still
# executing the previous inode keeps running instead of being killed by the
# code-signing monitor as soon as the on-disk pages change ("Invalid Page").
STAGE_DIR="$(mktemp -d "$OUT/.tentacle-helpers.XXXXXX")"
cleanup() {
  rm -rf "$TMP_DIR" "$STAGE_DIR"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

HOST_SLICES=()
PTY_HOST_SLICES=()
POWER_SLICES=()

for arch in "${TARGET_ARCHS[@]}"; do
  case "$arch" in
    arm64) GO_ARCH="arm64" ;;
    x86_64) GO_ARCH="amd64" ;;
  esac
  (
    cd "$ROOT/Services/Host"
    GOOS=darwin GOARCH="$GO_ARCH" CGO_ENABLED=0 go build -trimpath -o "$TMP_DIR/tentacle-host.$arch" .
  )
  (
    cd "$ROOT/Services/PtyHost"
    GOOS=darwin GOARCH="$GO_ARCH" CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "$TMP_DIR/tentacle-pty-host.$arch" .
  )
  xcrun swiftc -swift-version 5 -O -target "$arch-apple-macosx15.0" "$ROOT/Services/Power/main.swift" -framework Security -framework IOKit -o "$TMP_DIR/tentacle-power.$arch"
  HOST_SLICES+=("$TMP_DIR/tentacle-host.$arch")
  PTY_HOST_SLICES+=("$TMP_DIR/tentacle-pty-host.$arch")
  POWER_SLICES+=("$TMP_DIR/tentacle-power.$arch")
done

if [[ "${#TARGET_ARCHS[@]}" -eq 1 ]]; then
  cp "${HOST_SLICES[0]}" "$STAGE_DIR/tentacle-host"
  cp "${PTY_HOST_SLICES[0]}" "$STAGE_DIR/tentacle-pty-host"
  cp "${POWER_SLICES[0]}" "$STAGE_DIR/tentacle-power"
else
  lipo -create -output "$STAGE_DIR/tentacle-host" "${HOST_SLICES[@]}"
  lipo -create -output "$STAGE_DIR/tentacle-pty-host" "${PTY_HOST_SLICES[@]}"
  lipo -create -output "$STAGE_DIR/tentacle-power" "${POWER_SLICES[@]}"
fi

for helper in tentacle-host tentacle-pty-host tentacle-power; do
  actual_count="$(lipo -archs "$STAGE_DIR/$helper" | wc -w | tr -d ' ')"
  if [[ "$actual_count" -ne "${#TARGET_ARCHS[@]}" ]]; then
    echo "Unexpected architecture count for $helper: $(lipo -archs "$STAGE_DIR/$helper") (expected ${TARGET_ARCHS[*]})" >&2
    exit 1
  fi
  for arch in "${TARGET_ARCHS[@]}"; do
    lipo "$STAGE_DIR/$helper" -verify_arch "$arch"
  done
done

SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
if [[ -z "$SIGN_IDENTITY" ]]; then SIGN_IDENTITY=-; fi
SIGN_OPTIONS=(--force --options runtime)
if [[ "$SIGN_IDENTITY" != "-" ]]; then SIGN_OPTIONS+=(--timestamp); fi
codesign "${SIGN_OPTIONS[@]}" --identifier cn.charsdavy.tentacle.host --sign "$SIGN_IDENTITY" "$STAGE_DIR/tentacle-host"
codesign "${SIGN_OPTIONS[@]}" --identifier cn.charsdavy.tentacle.pty-host --sign "$SIGN_IDENTITY" "$STAGE_DIR/tentacle-pty-host"
codesign "${SIGN_OPTIONS[@]}" --identifier cn.charsdavy.tentacle.power --sign "$SIGN_IDENTITY" "$STAGE_DIR/tentacle-power"

LICENSE_OUT="$OUT/Licenses"
if [[ "$OUT" == */Contents/Helpers ]]; then
  LICENSE_OUT="${OUT%/Helpers}/Resources/Licenses"
  mkdir -p "${OUT%/Helpers}/Library/LaunchAgents"
  cp "$ROOT/Apps/Tentacle.macOS/Service/com.tentacle.host.plist" "${OUT%/Helpers}/Library/LaunchAgents/com.tentacle.host.plist"
  mkdir -p "${OUT%/Helpers}/Library/LaunchDaemons"
  cp "$ROOT/Services/Power/cn.charsdavy.tentacle.power.plist" "${OUT%/Helpers}/Library/LaunchDaemons/cn.charsdavy.tentacle.power.plist"
  rm -f "$OUT/tmux" "$OUT/Licenses/tmux.txt" "$OUT/Licenses/libevent.txt" "$LICENSE_OUT/tmux.txt" "$LICENSE_OUT/libevent.txt"
  if [[ -d "$OUT/Licenses" ]]; then rmdir "$OUT/Licenses" 2>/dev/null || true; fi
fi
mkdir -p "$LICENSE_OUT"
if [[ -f "$ROOT/Packages/TentacleModules/.tailscale-kit/LICENSE" ]]; then
  cp "$ROOT/Packages/TentacleModules/.tailscale-kit/LICENSE" "$LICENSE_OUT/tailscale.txt"
elif [[ -f "$ROOT/.build/tailscale-kit/LICENSE" ]]; then
  cp "$ROOT/.build/tailscale-kit/LICENSE" "$LICENSE_OUT/tailscale.txt"
fi
# Atomic swap: rename(2) replaces the directory entry while any process still
# running the old binary keeps its original inode. Never write into a helper
# that is currently executing.
for helper in tentacle-host tentacle-pty-host tentacle-power; do
  mv -f "$STAGE_DIR/$helper" "$OUT/$helper"
done
rm -f "$OUT/tmux"

printf 'Built host helpers for %s: %s\n' "${TARGET_ARCHS[*]}" "$OUT"
