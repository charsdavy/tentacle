# Third-party sources

**English** · [简体中文](THIRD_PARTY.zh-Hans.md) · [日本語](THIRD_PARTY.ja.md)  |  [Project home](README.md)

## SwiftTerm

- [Upstream repository](https://github.com/migueldeicaza/SwiftTerm) · [1.99.4 archive](https://codeload.github.com/migueldeicaza/SwiftTerm/tar.gz/refs/tags/v1.99.4) · [MIT license](Vendor/SwiftTerm/LICENSE)
- Archive SHA256 — `6c25bcbb3dbe5e0449319c59da8eb0abe39731db4e8a1d53c11bf7163c5f0299`

`Vendor/SwiftTerm` contains the sources so Xcode can build without cloning SwiftTerm. The original manifest is `Package.upstream.swift`. The local `Package.swift` retains the Apple library, build information generator and plugin, omitting non-Apple PNG, CLI and documentation dependencies. See [local SwiftTerm patches](Vendor/SwiftTerm/TENTACLE_PATCHES.md) for terminal replies, scrolling, rendering and memory management. Swift 6.2 is required.

## Tailscale (`tsnet` / `libtailscale`)

- Host uses `tailscale.com/tsnet` under BSD-3-Clause. `Services/Host/go.mod` and `go.sum` record versions and checksums.
- `scripts/tailscale-kit-build.sh` builds `TailscaleKit.xcframework` from `tailscale/libtailscale` commit `6e39932dde8ba75d13a79281cb0792d78e74e79f` for iOS and macOS. It adds `PrivacyInfo.xcprivacy` to each slice and writes to the ignored `Packages/TentacleModules/.tailscale-kit` directory.

## cvt / ultraviolet

The headless terminal model uses `charm.land/cvt` v1.0.0 (Apache-2.0) and `github.com/charmbracelet/ultraviolet` (MIT). See `Services/Host/go.mod` and `go.sum` for versions and checksums.

## Mermaid

TerminalUI loads `dist/mermaid.min.js` from the [Mermaid 11.17.2 npm package](https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz) offline. [MIT license](Packages/TentacleModules/Sources/TerminalUI/Resources/mermaid-LICENSE.txt)

JavaScript SHA256 — `581ed7d74bd9048d0e3a91363927d72ef22942d7722546b27f7cc29e35390eb8`

## Native dependencies and bundled notices

Host, PtyHost and libtailscale use coder/websocket, charmbracelet/x/ansi, klauspost/compress, creack/pty, golang.org/x/sys and other dependencies. libtailscale can select different module versions from Host. [第三方声明原文（英文）](Packages/TentacleModules/Sources/TerminalUI/Resources/ThirdPartyNotices.txt) includes the Go toolchain, module-root licenses and SwiftTerm notices. It ships in the TerminalUI resource bundle alongside the Mermaid license.

To refresh notices, run `scripts/tailscale-kit-build.sh` with default paths in a clean checkout, then `python3 scripts/third-party-notices.py`. Before distribution, check subdirectory notices and frontend dependencies against the code you actually ship. Examples, tools and test material in Vendor retain their upstream licenses.
