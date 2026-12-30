# 第三方来源

[English](THIRD_PARTY.md) · **简体中文** · [日本語](THIRD_PARTY.ja.md)  |  [项目首页](README.zh-Hans.md)

## SwiftTerm

- [官方仓库](https://github.com/migueldeicaza/SwiftTerm) · [1.99.4 源码包](https://codeload.github.com/migueldeicaza/SwiftTerm/tar.gz/refs/tags/v1.99.4) · [MIT 许可原文（英文）](Vendor/SwiftTerm/LICENSE)
- tar.gz SHA256：`6c25bcbb3dbe5e0449319c59da8eb0abe39731db4e8a1d53c11bf7163c5f0299`

源码放在 `Vendor/SwiftTerm`，避免 Xcode 构建阶段 Git clone 的网络依赖。保留原始 `Package.upstream.swift`；本地 `Package.swift` 仅保留 Apple 平台 SwiftTerm library、构建信息生成器与插件，移除非 Apple PNG、CLI 和文档插件依赖。本地补丁涵盖终端回复、滚动、渲染和内存管理，见 [SwiftTerm 本地补丁](Vendor/SwiftTerm/TENTACLE_PATCHES.zh-Hans.md)。工具链要求 Swift 6.2。

## Tailscale (`tsnet` / `libtailscale`)

- 宿主端通过 `Services/Host/go.mod` 引入官方 `tailscale.com/tsnet`（BSD 3-Clause 许可证）。
- iOS 与 macOS 客户端通过 `scripts/tailscale-kit-build.sh` 固定 `tailscale/libtailscale` commit（`6e39932dde8ba75d13a79281cb0792d78e74e79f`）构建 `TailscaleKit.xcframework`（位于忽略目录 `Packages/TentacleModules/.tailscale-kit`，并自动为各平台 slice 注入 `PrivacyInfo.xcprivacy` 隐私清单）。

Go 依赖版本和校验记录在 `Services/Host/go.mod` / `go.sum`。

## cvt / ultraviolet

- 宿主端 headless 终端模型使用 `charm.land/cvt` v1.0.0 及其 `github.com/charmbracelet/ultraviolet` 依赖。
- cvt 采用 Apache-2.0，ultraviolet 采用 MIT。
- 版本与校验记录在 `Services/Host/go.mod` / `go.sum`。

## Mermaid

- Mermaid 11.17.2，来自 [npm 官方包](https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz) 的 `dist/mermaid.min.js`，随 TerminalUI 离线加载。
- JS 文件 SHA256 为 `581ed7d74bd9048d0e3a91363927d72ef22942d7722546b27f7cc29e35390eb8`。
- [MIT 许可原文（英文）](Packages/TentacleModules/Sources/TerminalUI/Resources/mermaid-LICENSE.txt)。

## 原生依赖与随包声明

Host、PtyHost 与 libtailscale 的原生依赖包括 coder/websocket、charmbracelet/x/ansi、klauspost/compress、creack/pty 和 golang.org/x/sys 等。libtailscale 使用自己的模块版本，可能与 Host 不同。Go 工具链、依赖模块根目录的许可和 SwiftTerm 声明收录在 [第三方声明原文（英文）](Packages/TentacleModules/Sources/TerminalUI/Resources/ThirdPartyNotices.txt)，与 Mermaid 的许可一起打入 TerminalUI 资源包。

在干净的检出目录使用默认路径运行 `scripts/tailscale-kit-build.sh`，再运行 `python3 scripts/third-party-notices.py` 更新声明。发布时请按实际引入的代码核对额外的子目录声明与前端依赖。Vendor 下的示例、工具和测试材料保留其上游许可。
