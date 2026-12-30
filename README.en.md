# Tentacle

[中文](README.md) · [Build guide](docs/development.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

Tentacle runs terminal sessions on your Mac. Open a local shell, start a coding agent, or reconnect from an iPhone, iPad or another Mac. Commands keep running on the host when the client disconnects. The host and PTY service run locally. You can connect on a LAN or over your own Tailscale network without a Tentacle account.

## Build on a Mac

Install Xcode 26 or later, Swift 6.2+, Go 1.27.5+, make, curl and ripgrep. Build the pinned Tailscale framework before opening the project.

```sh
git clone https://github.com/charsdavy/tentacle.git
cd tentacle
scripts/tailscale-kit-build.sh
open Tentacle.xcodeproj
```

Select `Tentacle-macOS` (macOS 15+) or `Tentacle-iOS` (iOS/iPadOS 17+). For local ad-hoc signing, see the [build commands](docs/development.md). On a physical device, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and enter your team and bundle identifier. Use a separate macOS test user if you already run Tentacle. Changing an application identifier alone does not isolate host services or state.

## Connect a device

1. On the Mac, open Settings → Connect → Share This Mac. Choose a reachable address and generate a pairing invitation.
2. On the other device, add a host and scan the QR code or enter the invitation and fingerprint. Check the requesting device before approving it on the host.
3. Open a terminal. Disconnect and reconnect to resume the same session. macOS also supports SSH through the system OpenSSH client.

Approved devices can have shell access as your Mac user. Revoke access on the host when a device is lost. Some agent presets run with broad permissions. Review their prompts before starting a session.

## Development

```sh
swift test --package-path Packages/TentacleModules
go -C Services/Host test ./...
go -C Services/PtyHost test ./...
bundle install
bundle exec ruby fastlane/tests/release_test.rb
```

Original code and documentation are licensed under [Apache-2.0](LICENSE). See [branding](BRANDING.md) and [third-party notices](THIRD_PARTY.md) for artwork, identifiers and bundled dependencies.
