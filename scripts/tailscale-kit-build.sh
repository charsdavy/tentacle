#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIBTAILSCALE_REPO="https://github.com/tailscale/libtailscale.git"
LIBTAILSCALE_COMMIT="6e39932dde8ba75d13a79281cb0792d78e74e79f"
SRC_DIR="${TENTACLE_LIBTAILSCALE_SRC:-$ROOT/.build/libtailscale-src}"
OUT_DIR="$ROOT/Packages/TentacleModules/.tailscale-kit"
PLATFORMS="${TENTACLE_TAILSCALE_KIT_PLATFORMS:-all}"
MAC_ARCH="${TENTACLE_MAC_ARCH:-$(uname -m)}"
IOS_MIN="17.0"
MACOS_MIN="15.0"
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --platforms) PLATFORMS="$2"; shift 2 ;;
    --mac-arch) MAC_ARCH="$2"; shift 2 ;;
    *) OUT_DIR="$1"; shift ;;
  esac
done

case "$MAC_ARCH" in
  arm64)
    MAC_ARCH="arm64"
    MAC_ARCHS=(arm64)
    MAC_SLICE_DIR="macos-arm64"
    ;;
  x86_64)
    MAC_ARCH="x86_64"
    MAC_ARCHS=(x86_64)
    MAC_SLICE_DIR="macos-x86_64"
    ;;
  universal|arm64+x86_64|x86_64+arm64)
    MAC_ARCH="universal"
    MAC_ARCHS=(arm64 x86_64)
    MAC_SLICE_DIR="macos-arm64_x86_64"
    ;;
  *)
    echo "Unsupported macOS architecture: $MAC_ARCH (expected arm64, x86_64, universal, or arm64+x86_64)" >&2
    exit 1
    ;;
esac

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# Build the embedded network stack with the same patched Go and x/net as Host.
export GOTOOLCHAIN="$(go -C "$ROOT/Services/Host" env GOVERSION)"
NET_VERSION="$(awk '$1 == "golang.org/x/net" {print $2}' "$ROOT/Services/Host/go.mod")"
CRYPTO_VERSION="$(awk '$1 == "golang.org/x/crypto" {print $2}' "$ROOT/Services/Host/go.mod")"
STAMP_FILE="$OUT_DIR/.build-stamp"
EXPECTED_STAMP="go=$GOTOOLCHAIN net=$NET_VERSION crypto=$CRYPTO_VERSION commit=$LIBTAILSCALE_COMMIT platforms=$PLATFORMS mac_arch=$MAC_ARCH ios_min=$IOS_MIN macos_min=$MACOS_MIN"
XCFRAMEWORK="$OUT_DIR/TailscaleKit.xcframework"

verify_binary() {
  local binary="$1" min_version="$2" arch actual_count
  shift 2
  actual_count="$(lipo -archs "$binary" | wc -w | tr -d ' ')"
  [[ "$actual_count" -eq "$#" ]] || return 1
  for arch in "$@"; do
    lipo "$binary" -verify_arch "$arch" || return 1
  done
  otool -arch all -l "$binary" | awk -v expected="$min_version" -v arch_count="$#" '
    $1 == "cmd" && $2 == "LC_BUILD_VERSION" { build = 1 }
    build && $1 == "minos" { count++; if ($2 != expected) mismatch = 1; build = 0 }
    END { exit (count != arch_count || mismatch) }
  '
}

verify_xcframework() {
  local xcf="$1"
  [[ -f "$xcf/Info.plist" ]] || return 1
  if [[ "$PLATFORMS" == "all" || "$PLATFORMS" == *"macos"* ]]; then
    local mac_bin="$xcf/$MAC_SLICE_DIR/TailscaleKit.framework/Versions/A/TailscaleKit"
    local mac_priv="$xcf/$MAC_SLICE_DIR/TailscaleKit.framework/Versions/A/Resources/PrivacyInfo.xcprivacy"
    [[ -f "$mac_bin" && -f "$mac_priv" ]] || return 1
    verify_binary "$mac_bin" "$MACOS_MIN" "${MAC_ARCHS[@]}" || return 1
  fi
  if [[ "$PLATFORMS" == "all" || "$PLATFORMS" == *"ios"* ]]; then
    local ios_bin="$xcf/ios-arm64/TailscaleKit.framework/TailscaleKit"
    local ios_priv="$xcf/ios-arm64/TailscaleKit.framework/PrivacyInfo.xcprivacy"
    local sim_bin="$xcf/ios-arm64_x86_64-simulator/TailscaleKit.framework/TailscaleKit"
    local sim_priv="$xcf/ios-arm64_x86_64-simulator/TailscaleKit.framework/PrivacyInfo.xcprivacy"
    [[ -f "$ios_bin" && -f "$ios_priv" && -f "$sim_bin" && -f "$sim_priv" ]] || return 1
    verify_binary "$ios_bin" "$IOS_MIN" arm64 || return 1
    verify_binary "$sim_bin" "$IOS_MIN" arm64 x86_64 || return 1
  fi
  return 0
}

if [[ "$FORCE" -eq 0 && -f "$STAMP_FILE" && "$(cat "$STAMP_FILE")" == "$EXPECTED_STAMP" ]] && verify_xcframework "$XCFRAMEWORK"; then
  printf 'TailscaleKit.xcframework is up to date (%s, mac=%s): %s\n' "$PLATFORMS" "$MAC_ARCH" "$XCFRAMEWORK"
  exit 0
fi

mkdir -p "$ROOT/.build" "$OUT_DIR"

if [[ ! -d "$SRC_DIR/.git" ]]; then
  git clone --depth 1 "$LIBTAILSCALE_REPO" "$SRC_DIR"
fi

CURRENT_COMMIT="$(git -C "$SRC_DIR" rev-parse HEAD 2>/dev/null || true)"
if [[ "$CURRENT_COMMIT" != "$LIBTAILSCALE_COMMIT" ]]; then
  git -C "$SRC_DIR" fetch --depth 1 origin "$LIBTAILSCALE_COMMIT"
  git -C "$SRC_DIR" checkout --force "$LIBTAILSCALE_COMMIT"
fi

write_privacy_manifest() {
  local dest="$1"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>NSPrivacyTracking</key>
	<false/>
	<key>NSPrivacyTrackingDomains</key>
	<array/>
	<key>NSPrivacyCollectedDataTypes</key>
	<array/>
	<key>NSPrivacyAccessedAPITypes</key>
	<array>
		<dict>
			<key>NSPrivacyAccessedAPIType</key>
			<string>NSPrivacyAccessedAPICategoryFileTimestamp</string>
			<key>NSPrivacyAccessedAPITypeReasons</key>
			<array>
				<string>C617.1</string>
			</array>
		</dict>
		<dict>
			<key>NSPrivacyAccessedAPIType</key>
			<string>NSPrivacyAccessedAPICategorySystemBootTime</string>
			<key>NSPrivacyAccessedAPITypeReasons</key>
			<array>
				<string>35F9.1</string>
			</array>
		</dict>
		<dict>
			<key>NSPrivacyAccessedAPIType</key>
			<string>NSPrivacyAccessedAPICategoryDiskSpace</string>
			<key>NSPrivacyAccessedAPITypeReasons</key>
			<array>
				<string>E174.1</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
EOF
}

cd "$SRC_DIR"
# Keep the pinned upstream checkout unchanged. Build with a separate module file
# and the checksums committed for Host, including the x/crypto required by x/net.
cp go.mod tentacle.mod
cp go.sum tentacle.sum
grep -E '^golang.org/x/(net|crypto) ' "$ROOT/Services/Host/go.sum" >> tentacle.sum
go mod edit -modfile=tentacle.mod -require="golang.org/x/net@$NET_VERSION" -require="golang.org/x/crypto@$CRYPTO_VERSION"
export GOFLAGS="${GOFLAGS:-} -modfile=tentacle.mod"
go mod download
go mod verify

XCFRAMEWORK_ARGS=()

if [[ "$PLATFORMS" == "all" || "$PLATFORMS" == *"macos"* ]]; then
  cd "$SRC_DIR"
  rm -f libtailscale.a libtailscale.h libtailscale_macos_*.a
  MAC_LIB_SLICES=()
  for arch in "${MAC_ARCHS[@]}"; do
    case "$arch" in
      arm64) go_mac_arch="arm64" ;;
      x86_64) go_mac_arch="amd64" ;;
    esac
    rm -f libtailscale.a libtailscale.h
    GOOS=darwin GOARCH="$go_mac_arch" CGO_ENABLED=1 \
      CGO_CFLAGS="-arch $arch" CGO_LDFLAGS="-arch $arch" \
      MACOS_TARGET="$MACOS_MIN" make c-archive
    if [[ "${#MAC_ARCHS[@]}" -gt 1 ]]; then
      mv libtailscale.a "libtailscale_macos_${arch}.a"
      MAC_LIB_SLICES+=("libtailscale_macos_${arch}.a")
    fi
  done
  if [[ "${#MAC_ARCHS[@]}" -gt 1 ]]; then
    lipo -create -output libtailscale.a "${MAC_LIB_SLICES[@]}"
    rm -f "${MAC_LIB_SLICES[@]}"
  fi
  cd "$SRC_DIR/swift"
  mkdir -p build
  rm -rf "$SRC_DIR/swift/build/Build/Products/Release/TailscaleKit.framework"
  xcodebuild build -scheme "TailscaleKit (macOS)" \
    -derivedDataPath build \
    -configuration Release \
    -destination "generic/platform=macOS" \
    ARCHS="${MAC_ARCHS[*]}" \
    ONLY_ACTIVE_ARCH=NO \
    MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
    CODE_SIGNING_ALLOWED=NO
  MACOS_FW="$SRC_DIR/swift/build/Build/Products/Release/TailscaleKit.framework"
  write_privacy_manifest "$MACOS_FW/Versions/A/Resources/PrivacyInfo.xcprivacy"
  XCFRAMEWORK_ARGS+=(-framework "$MACOS_FW")
fi

if [[ "$PLATFORMS" == "all" || "$PLATFORMS" == *"ios"* ]]; then
  cd "$SRC_DIR"
  rm -f libtailscale_ios.a libtailscale_ios.h libtailscale_ios_sim*.a libtailscale_ios_sim*.h
  make c-archive-ios
  cd "$SRC_DIR/swift"
  mkdir -p build
  xcodebuild build -scheme "TailscaleKit (iOS)" \
    -derivedDataPath build \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN" \
    CODE_SIGNING_ALLOWED=NO
  IOS_FW="$SRC_DIR/swift/build/Build/Products/Release-iphoneos/TailscaleKit.framework"
  write_privacy_manifest "$IOS_FW/PrivacyInfo.xcprivacy"
  XCFRAMEWORK_ARGS+=(-framework "$IOS_FW")

  cd "$SRC_DIR"
  make c-archive-ios-sim
  cd "$SRC_DIR/swift"
  xcodebuild build -scheme "TailscaleKit (Simulator)" \
    -derivedDataPath build \
    -configuration Release \
    -destination 'generic/platform=iOS Simulator' \
    IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN" \
    CODE_SIGNING_ALLOWED=NO
  IOSSIM_FW="$SRC_DIR/swift/build/Build/Products/Release-iphonesimulator/TailscaleKit.framework"
  write_privacy_manifest "$IOSSIM_FW/PrivacyInfo.xcprivacy"
  XCFRAMEWORK_ARGS+=(-framework "$IOSSIM_FW")
fi

rm -rf "$XCFRAMEWORK" "$STAMP_FILE"
xcodebuild -create-xcframework \
  "${XCFRAMEWORK_ARGS[@]}" \
  -output "$XCFRAMEWORK"

cp "$SRC_DIR/LICENSE" "$OUT_DIR/LICENSE"

if ! verify_xcframework "$XCFRAMEWORK"; then
  echo "TailscaleKit.xcframework verification failed (missing slice, PrivacyInfo.xcprivacy, or mismatched deployment target)" >&2
  exit 1
fi

printf '%s\n' "$EXPECTED_STAMP" > "$STAMP_FILE"
printf 'Built TailscaleKit.xcframework (%s, mac=%s): %s\n' "$PLATFORMS" "$MAC_ARCH" "$XCFRAMEWORK"
