# Architecture

**English** · [简体中文](architecture.zh-Hans.md) · [日本語](architecture.ja.md)  |  [Project home](../README.md)

Swift Package targets separate core types, APIs and shared behavior from the platform apps. Arrows point from callers to dependencies.

```text
UIKit iOS App / SwiftUI macOS App
        ↓                 ↓
   TerminalUI       MultiPlatformKit
        ↓                 ↓
    SwiftTerm       ConnectAPI ← TerminalAPI
                          ↓
                     TentacleKit
```

| Component | Responsibility |
| --- | --- |
| TentacleKit | Core value types without UI dependencies |
| ConnectAPI | REST models, host certificate checks, pairing APIs and Keychain storage |
| TerminalAPI | Binary WSS frames, legacy JSON and terminal transport |
| MultiPlatformKit | Host and session state, recovery, output sequencing, input FIFO and writer leases |
| TerminalUI | Native UIKit and AppKit adapters for SwiftTerm |
| iOS app | UIKit navigation, lists, terminal keyboard, safe areas and scene lifecycle |
| macOS app | SwiftUI windows, AppKit terminals and local host management |
| Services/Host | Separate Go process for TLS, authentication, the terminal model, leases and idempotent requests |
| Services/PtyHost | Owns PTYs and child processes and buffers output during Host handover |

Shared logic is independent of UIKit, AppKit and SwiftUI. URLSession handles networking. State updates run on MainActor. A single FIFO orders input and control commands. UIKit owns the iOS app’s main navigation, with SwiftUI available for individual components.

## Connections and execution

Clients operate the target Mac through Host REST and WSS. The local service manager starts, stops, configures and pairs the independent Host. PtyHost keeps terminal jobs alive when a client goes into the background, loses connectivity or closes its window.

Host creates a persistent TLS certificate. The QR code or JSON carries the hostId, reachable address, certificate fingerprint and a ten-minute invitation. The invitation authorizes only `/v1/pairing`. The client generates a random device credential and submits only its SHA256 digest over pinned TLS. After local approval on the Mac, the client verifies host identity and stores its credential in Keychain.

LAN and Tailscale connections use HTTPS/WSS directly. Users control their own tailnet through an embedded or standalone client. Tentacle runs no central discovery, account or relay service. Membership alone gives no shell access. Same-account grants over embedded Tailscale use a separate authorization flow. URLSession checks the certificate fingerprint and validity period and rejects redirects.

On macOS, system OpenSSH checks known_hosts and uses keys or an agent. Remote `local-authorize` receives a credential digest and returns the host identity and fingerprint. The raw credential stays in client Keychain. A Unix socket in a private 0700 directory connects through a Network.framework loopback bridge to URLSession. Certificate pinning still applies. Settings store the SSH target and remote Host address, omitting temporary ports. Clients can cancel authentication or forwarding and terminate only their own SSH process. The remote PtyHost survives. SSH connections require explicit input control.

## Lifecycle and consistency

The client checks streamToken, sequence, coverage epoch and grid dimensions before resuming incrementally. Otherwise it rebuilds from a snapshot. Control events have per-connection sequence checks. Gaps and subscription overflows trigger a reconnect and a fresh snapshot. Text history stays separate from the live terminal stream.

All connections begin read-only. A local macOS loopback terminal then requests input without forcing a takeover. Remote and iOS clients wait for user action. Writers renew every ten seconds. Host checks the attachment and leaseEpoch on each input and resize. Disconnecting releases the lease. Input is never replayed automatically. Chunks are 64 KiB. Exceeding the 1 MiB send queue disconnects the client and surfaces an error.

Connection and queue generations keep stale failures from clearing a new connection. Transient errors use exponential backoff with jitter, reset after a stable interval. Authentication, certificate and protocol errors require user intervention. Session refreshes check generations to prevent stale lists from replacing current results.

iOS follows the owning windowScene and reattaches on return to the foreground. macOS Handoff selects a session after refreshing its host. An unknown host must go through pairing. Activity payloads cannot grant access.

## Revocation

Forgetting a host removes the client’s Keychain entry, cache and active connections. Revoke the device separately on the host. Active terminals check grants every second and disconnect revoked devices without disturbing other clients or PtyHost tasks. Replacing an invitation preserves approved devices. The legacy CLI `pair` command still rotates a shared token. Saved legacy cloud relay entries are filtered out. Importing legacy relay JSON requires pairing again to avoid treating placeholder loopback addresses as real destinations.

## Compatibility

The apps and packages target iOS 17.0 and macOS 15.0. SwiftTerm 1.99.4 requires Swift 6.2 and Xcode 26 or later to build. Each window owns its viewer and lease state. There is no global mutable terminal session.

## Background services

Periodic WebSocket pings detect stalled connections. A missed deadline closes the connection and activates one reconnect loop. Traffic goes directly to Host or through the configured SSH tunnel.

The macOS app registers its bundled LaunchAgent through SMAppService when the user enables login startup. Isolated test environments disable registration. The UI reflects any pending background item approval in System Settings.

## Local sessions and layouts

The local CLI `local-authorize` stores a separate credential digest on Host and the raw credential in Keychain. The default service listens on loopback, needs no account and preserves existing remote pairing tokens.

`PaneLayout` keeps a local split tree per host, workspace and tab independently of process lifetime. `WorkspaceModel.hasLoadedSessions` distinguishes an unloaded list from a successfully loaded empty snapshot to protect saved layouts during startup and host changes.

### Power management

The Host serve loop owns the idle sleep assertion. Sharing, `power-settings.json` and the power source determine when it runs. The default is AC only. Changes apply immediately and appear in `runtime.json`. A caffeinate process tied to the Host PID releases the assertion even after SIGKILL. Normal mode leaves global sleep settings alone.

The optional administrator-approved LaunchDaemon accepts restricted requests from a Host signed by the same team over a local Unix socket. Host renews every two seconds. A ten-second timeout, process identity change or unsuitable power state releases the lease. A persistent recovery record restores settings after a helper restart. See the [closed-lid helper](../Services/Power/README.md).

## Activity and panes

Host combines OSC 7501, hooks, explicit signals and exit events in up to 64 program records per terminal. Relay state and handoff interfaces remain available. Host-wide subscriptions start at the sequence from `bus.ready` and reconnect for a snapshot after gaps. Acknowledgments match the session ID and update time to avoid acknowledging newer activity.

The optional `paneLayouts` field stores preorder node arrays under `tab/<tabID>` or `all`. Leaves identify sessions. Split nodes contain a stable ID, direction, ratio and two subtrees. Host bounds depth, count and ratios and prunes moved or closed sessions. Omitted fields preserve existing layouts for older clients. An explicit empty array clears the layout. Writes use the workspace revision. On conflicts the client reloads and notifies the user. It coalesces drag updates and keeps focus and zoom local.
