# Tentacle

**English** · [简体中文](README.zh-Hans.md) · [日本語](README.ja.md)  |  [Telegram](https://t.me/takosoftware)

Start a coding agent on your Mac, check its progress on your iPhone, and pick up the same terminal on another Mac. **Commands run on the host Mac** and keep running when a client disconnects. You can also work entirely on one Mac.

**[Download Tentacle 0.3.0 for Mac](https://github.com/charsdavy/tentacle/releases/download/mac-v0.3.0-2612281820-arm64/Tentacle-mac-release-0.3.0-2612281820-arm64.dmg)** · Apple silicon · macOS 15 or later · [SHA-256](https://github.com/charsdavy/tentacle/releases/download/mac-v0.3.0-2612281820-arm64/Tentacle-mac-release-0.3.0-2612281820-arm64.dmg.sha256)

Open the signed and notarized DMG and drag Tentacle into Applications.

![Tentacle on macOS with Codex, Claude Code and Gemini CLI tabs and a Swift test run](docs/images/macos.png)

## On iPhone and iPad

Find a session by project or branch, review changes, and send input with terminal shortcuts above the keyboard. The screenshots show a sample project called Atlas.

<p align="center">
  <img src="docs/images/ios-sessions.png" width="31%" alt="Sessions grouped by host with Git branches and coding agents">
  <img src="docs/images/ios-terminal.png" width="31%" alt="A terminal showing test results and shell shortcuts above the keyboard">
  <img src="docs/images/ios-diff.png" width="31%" alt="Reviewing file changes in the native code diff view">
</p>

## Build from source

Tentacle requires macOS 15+ or iOS/iPadOS 17+. To build from source, install Xcode 26+ with Swift 6.2+, Go 1.27.5+, make, curl and ripgrep on a Mac. Build the embedded Tailscale framework before opening Xcode.

```sh
git clone https://github.com/charsdavy/tentacle.git
cd tentacle
scripts/tailscale-kit-build.sh
open Tentacle.xcodeproj
```

Select `Tentacle-macOS` or `Tentacle-iOS`. The [build guide](docs/development.md) includes ad-hoc signing commands for macOS and the simulator. For a physical device, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set your team and bundle ID. If you already run Tentacle, use a separate macOS test account to avoid sharing host state.

## Open your first terminal

**On this Mac**, choose **Open Local Terminal**. Tentacle starts a local-only host and opens a shell. You can close the window and return to the session later.

**From another device**, connect over your LAN or join the same Tailscale network. You don’t need a Tentacle account or a cloud server.

1. On the host Mac, open **Settings → Connect → Share This Mac**. Select a reachable LAN address, Tailscale IP or MagicDNS name. Generate a pairing QR code. This enables network listening.
2. On iPhone or iPad, open **Connect → Add Host** and scan the code. You can also enter the address, invitation and certificate fingerprint manually or import pairing JSON. Another Mac can use **Add Host → HTTPS Host**. The default port is `8443`.
3. Check the device under **Connection Requests** on the host Mac and approve it. The client verifies the host and saves its own credential in Keychain.
4. Select the host and open a terminal. Coding agents use the software and accounts configured on the Mac. Switch apps or disconnect, then return to the same session.

**Pair only trusted devices.** Approval can grant shell access as your Mac user. An invitation lasts ten minutes. A new invitation invalidates the previous invitation. To revoke an existing device, remove it under **Authorized Devices** on the host. Review the permissions of agent presets before launching them.

### SSH from another Mac

Choose **Add Host → SSH**. Enter `user@mac.local`, an SSH config alias or `ssh://user@host:port`. First verify the host and set up key-based login in Terminal. Tentacle uses system OpenSSH, your agent and `known_hosts`. The remote Mac needs Tentacle with its host running. The host can listen on loopback only.

You can override the remote executable and state directory. Password prompts and automatic installation are unsupported. Closing the client leaves the remote PtyHost running.

## Workspaces and activity

Organize terminals by machine, workspace and tab. Drag pane headers to swap positions, drag dividers to resize, or double-click a divider to restore equal sizes. Closing a split pane keeps its session alive. Compatible hosts save layouts per tab. Focus, zoom and theme stay local to each device.

| macOS shortcut | Action |
| --- | --- |
| `⌘N` / `⌘T` | Open a shell / new tab |
| `⌘D` / `⇧⌘D` | Split side by side / top and bottom |
| `⌃⌘[` / `⌃⌘]` | Focus the previous / next pane |
| `⇧⌘Return` | Toggle pane zoom |
| `⇧⌘P` | Search commands, workspaces and terminals across hosts |
| `⌘.` / `⌃⌘U` | Open Activity / jump to the next item needing attention |
| `⇧⌘U` | View token usage |
| `⌘,` | Open Settings |

Open **Activity** from the Mac sidebar or the waveform button on mobile. Group items by host or priority, answer questions and review approval requests. Right-click on Mac or swipe left on mobile to mute a terminal for an hour. Notifications are local to connected clients. Read status syncs while the host runs, and mute settings stay on the current device.

See the [terminal workbench guide](docs/terminal-workbench.md) for attachments, multiline drafts, themes and the standalone CLI.

## Session history

Open **Session History** to search, read or resume Claude Code, Codex and Antigravity sessions stored on the host. Search metadata or message text, jump between user messages, copy syntax-highlighted code and render Mermaid diagrams offline. The cached catalog supports metadata search when the host is offline.

<details>
<summary>How history and reconnection work</summary>

The host’s terminal model tracks the screen, styles, cursor and scrollback. Reconnecting clients resume from the output journal using `streamToken` and `sequence`. The client requests a full snapshot when rebuilding the view. Terminal snapshots, `/history` and `terminalHistory` are capped at 50,000 lines or 8 MiB. Truncation is marked.

Agent transcripts are separate from live terminal output. The client loads older pages automatically up to its page or byte budget, then offers manual loading. A linked transcript remains available after the agent exits. Claude streaming fragments are grouped by response, while visible Codex messages remain separate. The host process determines whether a task is running.

Hosts with `agentSessionCatalog` refresh the catalog every 2–30 minutes based on activity, with exponential backoff on errors. The history panel normally fetches the current page. Activity comes from OSC 7501, agent hooks and process events. OSC prompt text cannot approve a request or execute a command.

</details>

## Sharing and privacy

- **Host availability.** Sessions survive a normal quit by default. Settings also lets you keep only history or end all sessions. **Quit and End All Terminals** stops tasks. Starting the remote service at login preserves listening preferences but cannot restore processes after a reboot.
- **Power.** Keep Mac Awake normally prevents idle sleep while sharing on AC power. The display may sleep. Closed-lid operation is a separate, opt-in mode that needs a team-signed, notarized build and administrator approval. It pauses at 15% battery or below. Check compatibility on your hardware.
- **Network.** Turning off Share This Mac stops direct and embedded Tailscale inbound connections. You can enable embedded inbound access separately. Disabling it alone keeps outbound connections available. Automatic Tailscale grants apply to same-account nodes over the embedded network. QR authorizations are independent.
- **Local data.** The client encrypts the offline history index and stops using entries older than seven days. Removing a host clears its cache and active terminal connections. Manage original transcripts and device grants on the host separately. Handoff carries host and session IDs only. There is no iCloud sync, APNs delivery or offline task queue.
- **Previews and screen sharing.** Terminal output cannot write to your clipboard automatically. External previews require HTTPS. Development previews use an authenticated loopback proxy. With display sleep on disconnect enabled, new screen-sharing sessions use the host tunnel. Locking depends on macOS password settings. Close existing direct sessions separately.

## Development

The iOS app uses UIKit and the Mac app uses SwiftUI and AppKit. Swift modules live in `Packages/TentacleModules`. The macOS build bundles the Go Host and PtyHost from `Services`. SwiftTerm is vendored. Use Ruby 3.3.10 and Bundler for Fastlane.

```sh
swift test --package-path Packages/TentacleModules
go -C Services/Host test ./...
go -C Services/PtyHost test ./...
python3 scripts/test-ssh.py
bundle install
bundle exec ruby fastlane/tests/release_test.rb
```

The SSH test uses temporary keys and an isolated SSH server. Release uploads are opt-in. Mac installers still require Apple signing and notarization. Test minimum OS versions, remote connectivity and closed-lid behavior on real hardware.

For UI changes, update `L10n`, `L10nKey` and all nine `Localizable.strings` resources in TentacleKit (Simplified and Traditional Chinese, English, Japanese, Korean, German, French, Spanish and Brazilian Portuguese). Use whole sentences with placeholders. Changing languages preserves terminal output and custom names. Restart to refresh system menus.

[Architecture](docs/architecture.md) · [Releases](docs/releasing.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

## License

Original code and documentation are licensed under [Apache-2.0](docs/license.md). See [branding](BRANDING.md) and [third-party notices](THIRD_PARTY.md) for artwork, trademarks and dependencies.
