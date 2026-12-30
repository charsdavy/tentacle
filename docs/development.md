# Building and testing

**English** · [简体中文](development.zh-Hans.md) · [日本語](development.ja.md)  |  [Project home](../README.md)

Use Xcode 26 and Swift 6.2 or later. The minimum deployment targets are iOS 17.0 and macOS 15.0. Edit `project.yml` for project settings. Run `xcodegen generate` after adding source files or changing settings, then commit the generated project and schemes.

## Build the embedded Tailscale framework

On a fresh checkout, run this before opening Xcode. The generated `TailscaleKit.xcframework` lives in the ignored directory `Packages/TentacleModules/.tailscale-kit/`.

```sh
scripts/tailscale-kit-build.sh
```

Both Go services require Go 1.27.5 or later. TailscaleKit uses the host’s toolchain and versions of x/net and x/crypto. Changing them invalidates the cache.

The script checks out a pinned revision of `tailscale/libtailscale`, builds `macos` for the current architecture plus `ios-arm64` and `ios-simulator`, sets the deployment targets and adds `PrivacyInfo.xcprivacy` to each slice. Fastlane runs it when a required framework is missing for `ios beta`, `ios release` or `mac release`.

## Development signing

Use the commands below for local builds. For a physical device, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and fill in your team and bundle ID. Keep this file out of Git. Changing the bundle ID alone leaves system services and host data shared. Use a separate macOS test account if you have the official app installed. See [independent distribution](releasing.md).

## iOS Simulator

```sh
xcodebuild -project Tentacle.xcodeproj -scheme Tentacle-iOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/ios \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES ARCHS=arm64 build
```

Keep ad-hoc signing enabled for simulator runs. An unsigned build may compile but fail with Keychain error `-34018`. Keep credentials in Keychain. On an Intel Mac, adjust ARCHS.

## macOS

```sh
xcodebuild -project Tentacle.xcodeproj -scheme Tentacle-macOS \
  -destination 'platform=macOS' -derivedDataPath .build/macos \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES \
  CODE_SIGN_STYLE=Manual CODE_SIGN_ENTITLEMENTS='' ARCHS=arm64 build
```

This produces an ad-hoc build with restricted entitlements temporarily cleared so you can test Keychain and terminal behavior without a provisioning profile. Distribution and restricted system services need team signing and the appropriate profiles.

Install Go, a C toolchain, make, curl and rg. `scripts/host-build.sh` copies Host and PtyHost to `Contents/Helpers` and signs them. Set `ARCHS` to `arm64`, `x86_64` or `arm64 x86_64` for a universal build. The script cross-compiles dependencies and combines slices with `lipo`.

## Local Host and Tailscale

Open **Connect → Share This Mac** to start or stop the service, change network listening, invite or approve devices, revoke access or configure startup at login. To start an isolated host directly, replace the state path below with a private absolute path.

```sh
scripts/host-build.sh
.build/host/tentacle-host serve --state-dir /absolute/private/host-state \
  --listen 127.0.0.1:8443 --pty-host "$PWD/.build/host/tentacle-pty-host"
```

**Start Remote Service at Login** registers the bundled LaunchAgent using SMAppService. Approve the background item in System Settings if prompted. The service remembers its listening configuration and subsequent changes made when starting it from the app. Registration requires user action. Builds and tests leave the default service unregistered. The standalone alternative is `scripts/host-install-launch-agent.sh --install /absolute/path/to/helpers`. Use one manager per host. Closing a client window leaves the terminal running.

For Tailscale, join the same network from both ends using the embedded or standalone client. Connect using a reachable Tailscale IP or MagicDNS name. No account server, OAuth, Sign in with Apple or APNs configuration is required. The client pins the SHA256 fingerprint of the DER certificate, including self-signed host certificates. HTTP is limited to explicit loopback development paths.

## Distribution signing

Host runs commands as the current macOS user. The Mac target ships outside the App Store with Developer ID signing and notarization. App Sandbox is off. Mac App Store distribution would require a separate sandbox design. Physical devices require the correct team, App ID and provisioning profile.

See [packaging and releases](releasing.md) for the iOS beta, iOS release and GitHub release lanes. Release lanes update the platform version file after producing the artifact. The Mac app and all three helpers use Developer ID signatures with secure timestamps.

## Tests

```sh
swift test --package-path Packages/TentacleModules
(cd Services/Host && go test -race ./...)
(cd Services/PtyHost && go test ./...)
python3 scripts/test-end-to-end.py
python3 scripts/test-ssh.py
```

Swift tests cover certificate pinning and expiry, redirect rejection, input ordering, connection migration and pairing serialization. Host tests cover invitation isolation, approval, rejection, expiry, replay prevention and per-device revocation.

`test-end-to-end.py` requires `websocket-client==1.9.0`. It creates a temporary Host and certificate and runs a real PtyHost to exercise Swift pairing, TLS, WebSocket I/O, writer takeover, resizing, reconnection and revocation. It leaves the default Keychain and Host untouched. `test-ssh.py` tests SSH setup, forwarding and cancellation with temporary keys and an isolated sshd.

The certificate fixture uses a fixed verification date. Only its public certificate is checked in. In DEBUG builds, set `TENTACLE_UI_TEST_HOST_STATE` to an absolute directory for a manually started test host. The system assigns a port. The client reads `baseURL` from `runtime.json` in that directory. Login service registration is disabled in this mode.

Separately verify signing, notarization, SMAppService approval, startup after login, physical devices on iOS 17 and macOS 15, remote network changes and performance under load. Review app icons, licenses and store materials before distribution.

## Input echo baseline

In Services/Host, run `go test -run '^TestTerminalEchoBaseline$' -count=1 -v`. The test uses a temporary certificate, a dedicated PTY and two local WebSocket clients taking turns as writer. Each device profile gets one warm-up and 40 measured round trips from sending input to receiving matching output. It excludes device networking, input methods and rendering. On real devices, also measure P95 for key-to-paint latency, warm switching, sustained four-pane output and reconnecting after a network interruption.
