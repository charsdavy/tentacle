# Tentacle

[English](README.md) · **简体中文** · [日本語](README.ja.md)  |  [Telegram](https://t.me/takosoftware)

在 Mac 上启动编程 Agent，出门后用 iPhone 查看进度，再从另一台 Mac 接手同一个终端。**命令始终在主机 Mac 上运行**，客户端断开后任务仍会继续。你也可以只在一台 Mac 上使用本机终端。

**[下载 Mac 版 Tentacle 0.3.0](https://github.com/charsdavy/tentacle/releases/download/mac-v0.3.0-2612281820-arm64/Tentacle-mac-release-0.3.0-2612281820-arm64.dmg)** · Apple 芯片 · macOS 15 或更高版本 · [SHA-256](https://github.com/charsdavy/tentacle/releases/download/mac-v0.3.0-2612281820-arm64/Tentacle-mac-release-0.3.0-2612281820-arm64.dmg.sha256)

安装包已签名并通过 Apple 公证。打开 DMG，将 Tentacle 拖入「应用程序」即可。

![macOS 工作台上的 Codex、Claude Code 和 Gemini CLI 标签页，以及 Swift 测试结果](docs/images/macos.png)

## 在 iPhone 和 iPad 上使用

按项目或分支找到会话，查看代码变更，用键盘上方的终端快捷键继续操作。截图使用 Atlas 示例项目。

<p align="center">
  <img src="docs/images/ios-sessions.png" width="31%" alt="按主机分组的会话列表，显示 Git 分支和编程 Agent">
  <img src="docs/images/ios-terminal.png" width="31%" alt="终端测试结果和键盘上方的 Shell 快捷键">
  <img src="docs/images/ios-diff.png" width="31%" alt="在原生代码差异视图中查看文件变更">
</p>

## 从源码构建

Tentacle 支持 macOS 15 及以上版本、iOS 和 iPadOS 17 及以上版本。在 Mac 上准备 Xcode 26 或更新版本、Swift 6.2+、Go 1.27.5+、make、curl 和 ripgrep。首次打开工程前先构建内置 Tailscale 框架。

```sh
git clone https://github.com/charsdavy/tentacle.git
cd tentacle
scripts/tailscale-kit-build.sh
open Tentacle.xcodeproj
```

选择 `Tentacle-macOS` 或 `Tentacle-iOS` 方案。[构建指南](docs/development.zh-Hans.md)提供 macOS 和模拟器的本地签名命令。真机开发时，将 `Config/Local.xcconfig.example` 复制为 `Config/Local.xcconfig`，填写自己的 Team 和 Bundle ID。已安装正式版的 Mac 建议使用独立测试用户，避免共用主机状态。

## 打开第一个终端

**在本机使用**时，选择「打开本机终端」。Tentacle 会启动仅监听本机的 Host 并打开 Shell。关闭窗口后，稍后仍可回到同一会话。

**从其他设备连接**时，可以使用同一局域网，也可以让两端加入同一个 Tailscale 网络。无需注册 Tentacle 账号或部署云端服务。

1. 在主机 Mac 上打开「设置 → 连接 → 共享此 Mac」。选择可达的局域网地址、Tailscale IP 或 MagicDNS 名称，生成配对二维码。这一步会开启网络监听。
2. 在 iPhone 或 iPad 上打开「连接 → 添加主机」扫码。也可以手动输入地址、邀请和证书指纹，或导入配对 JSON。另一台 Mac 可选择「添加主机 → HTTPS Host」。默认端口为 `8443`。
3. 在主机 Mac 的「连接申请」中核对并批准设备。客户端会校验主机身份，将独立凭据保存到本机钥匙串。
4. 选择主机，打开终端。编程 Agent 使用主机 Mac 上安装的软件和已登录的账号。切换应用或断开后，重新连接即可继续。

**只批准你信任的设备。** 配对后，设备可能获得当前 Mac 用户的 Shell 权限。邀请有效期为十分钟，生成新邀请会让旧邀请失效。要撤销已配对设备，请在主机的「已授权设备」中移除它。启动 Agent 预设前请确认所需权限。

### 从另一台 Mac 使用 SSH

选择「添加主机 → SSH」，输入 `user@mac.local`、SSH 配置别名或 `ssh://user@host:port`。先在系统终端确认主机身份并配置密钥登录。Tentacle 使用系统 OpenSSH、SSH agent 和 `known_hosts`。远端 Mac 需要安装 Tentacle 并运行 Host，Host 可只监听回环地址。

高级选项支持指定远端程序和状态目录。暂不支持密码弹窗或自动安装远端程序。退出客户端后，远端 PtyHost 继续运行。

## 工作区与活动

按机器、工作区和标签页组织终端。拖动窗格标题交换位置，拖动分隔线调整比例，双击分隔线恢复等分。关闭分屏窗格会保留会话。支持布局同步的主机按标签页保存布局，焦点、最大化和主题由各设备独立管理。

| macOS 快捷键 | 操作 |
| --- | --- |
| `⌘N` / `⌘T` | 打开 Shell / 新建标签页 |
| `⌘D` / `⇧⌘D` | 左右分屏 / 上下分屏 |
| `⌃⌘[` / `⌃⌘]` | 聚焦上一个 / 下一个窗格 |
| `⇧⌘Return` | 切换窗格最大化 |
| `⇧⌘P` | 跨主机搜索命令、工作区和终端 |
| `⌘.` / `⌃⌘U` | 打开活动 / 跳到下一项待处理任务 |
| `⇧⌘U` | 查看 Token 用量 |
| `⌘,` | 打开设置 |

从 Mac 侧栏或移动端首页的波形按钮打开「活动」。按主机或优先级分组，回答问题并处理审批请求。在 Mac 上右击活动，或在移动端左滑，可将终端静音一小时。只有在线客户端会收到本地通知。Host 运行期间已读状态跨设备同步，静音仅对当前设备生效。

附件、多行草稿、主题和独立 CLI 的用法见[终端工作台](docs/terminal-workbench.zh-Hans.md)。

## 会话历史

打开「会话历史」，搜索、阅读或恢复主机上的 Claude Code、Codex 和 Antigravity 会话。支持搜索会话信息与消息正文、在用户消息间跳转、复制语法高亮代码和离线渲染 Mermaid 图表。主机离线时仍可在缓存目录中搜索会话信息。

<details>
<summary>历史加载和断线重连机制</summary>

Host 的终端模型记录屏幕、样式、光标和回滚缓冲区。重连时，客户端通过 `streamToken` 和 `sequence` 从输出日志续传，重建视图时才请求完整快照。终端快照、`/history` 和 `terminalHistory` 的上限均为 50,000 行或 8 MiB，截断时会显示标记。

Agent 会话记录与实时终端输出独立保存。客户端自动向前加载历史，达到页数或字节上限后可手动继续加载。Agent 退出后仍可读取已关联的会话记录。Claude 流式片段按响应合并，Codex 的可见消息各自保留。任务运行状态以主机进程为准。

主机支持 `agentSessionCatalog` 时，客户端按活跃度每 2 至 30 分钟刷新目录，失败时按指数退避重试。历史面板通常只请求当前页。活动状态来自 OSC 7501、Agent Hook 和进程事件。OSC 提示文本仅供展示，无法批准请求或执行命令。

</details>

## 共享与隐私

- **主机可用性**　默认情况下，普通退出会保留会话。可在设置中改为只保留历史或关闭全部会话。「退出并关闭所有终端」会结束任务。登录时启动远程服务会保留监听偏好，重启前的进程无法恢复。
- **电源管理**　「保持 Mac 唤醒」默认在接通电源并开启共享时防止空闲休眠，屏幕仍可熄灭。「合盖后保持运行」需单独开启，要求团队签名、公证版本和管理员批准。电量不高于 15% 时会暂停，请在目标机器上验证兼容性。
- **网络连接**　关闭「共享此 Mac」会停止网络直连和内置 Tailscale 入站。可单独开启内置入站，单独关闭它时仍可向外连接。Tailscale 自动授权仅供同账号节点在内置网络上使用，扫码授权独立管理。
- **本地数据**　客户端加密离线历史目录，超过七天的缓存不再用于离线展示。移除主机将清除对应缓存和活动终端连接。原始会话记录和设备授权需在主机上另行管理。Handoff 只传递主机和会话 ID。当前不提供 iCloud 同步、APNs 推送或离线任务队列。
- **预览与屏幕共享**　终端输出无法自动写入剪贴板。外部预览需要 HTTPS，开发服务预览使用经过认证的回环代理。启用「断开时自动息屏」后，新的屏幕共享通过 Host 隧道连接。锁屏效果取决于 macOS 密码设置，已有直连会话需单独关闭。

## 开发

iOS 使用 UIKit，macOS 使用 SwiftUI 和 AppKit。Swift 模块位于 `Packages/TentacleModules`。macOS 构建会打包 `Services` 下的 Go Host 和 PtyHost。仓库已包含 SwiftTerm 源码。Fastlane 使用 Ruby 3.3.10 和 Bundler。

```sh
swift test --package-path Packages/TentacleModules
go -C Services/Host test ./...
go -C Services/PtyHost test ./...
python3 scripts/test-ssh.py
bundle install
bundle exec ruby fastlane/tests/release_test.rb
```

SSH 测试使用临时密钥和隔离的 SSH 服务。发布脚本默认关闭上传，Mac 安装包仍需签名并提交 Apple 公证。最低系统版本、跨网络连接和合盖运行需要在真实设备上验证。

修改界面文案时，请同步更新 TentacleKit 的 `L10n`、`L10nKey` 和全部九种语言的 `Localizable.strings` 资源，包括简中、繁中、英语、日语、韩语、德语、法语、西班牙语和巴西葡萄牙语。请使用带占位符的完整句子。切换语言会保留终端输出与自定义名称，系统菜单在重启后刷新。

[分层架构](docs/architecture.zh-Hans.md) · [打包与发布](docs/releasing.zh-Hans.md) · [贡献指南](CONTRIBUTING.zh-Hans.md) · [安全反馈](SECURITY.zh-Hans.md)

## 许可

原创代码和文档采用 [Apache-2.0](docs/license.zh-Hans.md)。图标、商标和依赖的使用范围见[品牌说明](BRANDING.zh-Hans.md)和[第三方许可](THIRD_PARTY.zh-Hans.md)。
