# 构建与验证

[English](development.md) · **简体中文** · [日本語](development.ja.md)  |  [项目首页](../README.zh-Hans.md)

使用 Xcode 26 / Swift 6.2 或更新版本。App 最低运行版本仍为 iOS 17.0 / macOS 15.0。工程配置源为 `project.yml`；生成后的 xcodeproj 和 schemes 随源码管理。新增源文件或修改配置后运行 `xcodegen generate`。

## 首次在新设备准备内置 Tailscale 框架

`TailscaleKit.xcframework` 为本地构建产物（位于 Git 忽略目录 `Packages/TentacleModules/.tailscale-kit/`）。在新 Mac 克隆仓库后，打开 Xcode 之前先运行一次：

```sh
scripts/tailscale-kit-build.sh
```

两个 Go 服务最低使用 Go 1.27.5。构建 TailscaleKit 时也使用 Host 选定的工具链和同版本的 x/net、x/crypto，版本发生变化时旧缓存会失效。

脚本会固定拉取 `tailscale/libtailscale` 版本、按当前 Mac 架构构建 `macos` + `ios-arm64` + `ios-simulator` 三端框架、对齐最低版本（iOS `17.0` / macOS `15.0`）并自动注入 `PrivacyInfo.xcprivacy`。使用 Fastlane 打包（`ios beta` / `ios release` / `mac release`）时，若缺失对应平台的框架会自动触发该脚本。

## 开发签名

模拟器与本地构建可直接使用下列命令。真机开发时复制 `Config/Local.xcconfig.example` 为 `Config/Local.xcconfig`，填写自己的 Team 与 Bundle ID。不要提交该文件。仅改变 Bundle ID 不能隔离系统服务与主机数据，已有正式版时请使用独立的 macOS 测试用户。详见[独立分发说明](releasing.zh-Hans.md)。

## iOS 模拟器

```sh
xcodebuild -project Tentacle.xcodeproj -scheme Tentacle-iOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/ios \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES ARCHS=arm64 build
```

运行验证必须保留模拟器 ad-hoc 签名。完全禁用签名虽然可编译，但 Keychain 可能返回 `-34018`，这种产物不能用于完整客户端验证。不要用明文文件替代 Keychain。Intel Mac 请相应调整 ARCHS。

## macOS

```sh
xcodebuild -project Tentacle.xcodeproj -scheme Tentacle-macOS \
  -destination 'platform=macOS' -derivedDataPath .build/macos \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES \
  CODE_SIGN_STYLE=Manual CODE_SIGN_ENTITLEMENTS='' ARCHS=arm64 build
```

上述命令生成本地 ad-hoc 签名运行包，临时清除受限 Apple entitlement 以便无 provisioning profile 时验证 Keychain 和终端。发布和受限系统服务需要真实团队签名与相应的描述文件。macOS 构建脚本要求 Go、C 编译工具、make、curl、rg。`scripts/host-build.sh` 将 Host 和 PtyHost 复制到 `Contents/Helpers` 并签名。支持按 `ARCHS` 构建 `arm64`、`x86_64` 或 `arm64 x86_64`（universal）版本，并自动交叉编译依赖与通过 `lipo` 合并。

## 本地 Host 与 Tailscale

Mac App 的「连接 → 共享此 Mac」提供启动/停止、网络监听开关、配对邀请、连接申请审批、独立设备撤销与登录启动。也可单独运行：

```sh
scripts/host-build.sh
.build/host/tentacle-host serve --state-dir /absolute/private/host-state \
  --listen 127.0.0.1:8443 --pty-host "$PWD/.build/host/tentacle-pty-host"
```

App 中的「登录时启动远程服务」使用 SMAppService 注册捆绑的 LaunchAgent；根据系统提示在后台项目中允许服务。登录启动保留启用时的监听设置，之后从 App 启动受管服务也会保存新的监听选择。此操作只能由用户显式触发，构建和测试不注册默认服务。独立 CLI 可使用 `scripts/host-install-launch-agent.sh --install /absolute/path/to/helpers`，但不要与 App 的系统后台项目同时管理同一 Host。关闭客户端窗口时终端继续运行。

通过 Tailscale 跨网络连接时，两端需使用内置或独立客户端加入同一网络，使用可达的 Tailscale IP / MagicDNS 地址。无需部署帐户服务或配置 OAuth、Sign in with Apple、APNs。Host 可使用自签 TLS 证书，客户端始终固定 DER SHA256 指纹。HTTP 只允许明确的 loopback 开发路径。

## 签名

macOS Host 以当前用户权限启动 CLI，当前 target 未启用 App Sandbox，按 Developer ID 签名与公证独立分发。真机需正确 Team、App ID 和 provisioning profile；Mac App Store 需要另行设计宿主与沙箱边界。

iOS beta、iOS release 与 macOS GitHub Releases 分发统一使用 Fastlane，见 [打包与发布](releasing.zh-Hans.md)。release 成功生成产物后会更新平台版本文件。macOS App 与三个 Helper 均使用 Developer ID 签名和安全时间戳。

## 测试

```sh
swift test --package-path Packages/TentacleModules
(cd Services/Host && go test -race ./...)
(cd Services/PtyHost && go test ./...)
python3 scripts/test-end-to-end.py
python3 scripts/test-ssh.py
```

Swift 测试覆盖证书 pin / 有效期、重定向拒绝、输入顺序、连接迁移以及配对编解码。Host Go 测试覆盖邀请隔离、批准/拒绝/过期、重放拒绝和独立撤销。

`test-end-to-end.py` 创建临时 Host、证书与真实 PtyHost，验证 Swift 原生配对、TLS、WebSocket 输入输出、输入权接管、尺寸、重连和撤销。不启动帐户服务，不写入默认 Keychain / Host。需要 Python `websocket-client==1.9.0`。`test-ssh.py` 使用临时密钥与私有 sshd 验证 SSH 引导、通道与取消清理。

证书测试 fixture 的有效期为固定日期，测试显式指定验证日期，因此不随运行日期失效。只有公有测试证书随仓库保存，私钥不进入仓库。

DEBUG 构建设置 `TENTACLE_UI_TEST_HOST_STATE` 为绝对路径后，手动启动的测试宿主使用该状态目录并由系统分配端口。测试客户端从目录中的 `runtime.json` 读取本次启动的 `baseURL`。此模式禁止安装登录服务。

编译、fixture 和本机集成测试不代表已验证签名公证、SMAppService 系统批准和重新登录启动、iOS 17 / macOS 15 实机、跨公网网络切换或性能负载。发布前还需 App 图标、完整签名、许可审核与商店资料。

## 输入回显基线

在 Services/Host 执行 `go test -run '^TestTerminalEchoBaseline$' -count=1 -v`。使用临时证书、独立 PTY 和两个顺序接管的本地 WebSocket 客户端，每种设备参数预热一次后采集 40 次往返。计时从发送输入到收到匹配输出，不包含真实设备网络、输入法或屏幕渲染。双端实机验收还需分别记录按键至绘制、预热切换、四窗格持续输出与断网重连的 P95。
