# Tentacle

[English](README.en.md) · [贡献指南](CONTRIBUTING.md) · [安全反馈](SECURITY.md)

macOS 本机与跨设备终端、iOS 远程终端：在 iPhone 或另一台 Mac 上，为已授权的 Mac 创建终端、执行 AI CLI、查看输出和接管输入。任务运行在目标 Mac 的 PtyHost 会话中，远程客户端可以随时断开并重连。

- iOS / iPadOS 17.0 起，主界面与终端使用 UIKit。
- macOS 15.0 起，SwiftUI 窗口结合 AppKit 终端。
- Xcode 26 / Swift 6.2 或更新版本；已生成 `Tentacle.xcodeproj`。
- Go Host 与 PtyHost 在 `Services`；Swift 分层模块在 `Packages/TentacleModules`。

## 从源码开始

在 Mac 上安装 Xcode 26 或更新版本、Go 1.27.5 或更新版本、make、curl 和 ripgrep。首次打开工程前先构建内置 Tailscale 框架。

```sh
git clone https://github.com/charsdavy/tentacle.git
cd tentacle
scripts/tailscale-kit-build.sh
open Tentacle.xcodeproj
```

本地构建无需官方签名和上传凭据。详见[模拟器与 macOS 构建命令](docs/development.md)。已有正式版的 Mac 建议使用独立测试用户，避免共用 Host 状态。

附件粘贴、多行草稿、命令面板、自定义主题和独立 CLI 的用法见[终端工作台](docs/terminal-workbench.md)。

## 运行

打开 `Tentacle.xcodeproj`，选择 `Tentacle-macOS` 或 `Tentacle-iOS` scheme。macOS 构建脚本需要 Go 1.27.5 或更新版本，将 Host 与 PtyHost 一起打包。SwiftTerm 已随源码固定在仓库中，不依赖构建时 GitHub 克隆。

macOS 点击「本机终端」：启动仅监听本机的 Host，自动建立本机身份并打开 Shell。关闭窗口后任务保留，再次进入可继续。

跨设备使用，无需 Tentacle 帐号或自行部署云端服务：

1. 同一局域网可以直接连接。跨网络时，在 Mac 和 iPhone / 另一台 Mac 上安装官方 Tailscale，加入用户自己的同一 tailnet 并保持连接。Tailscale 的身份登录和网络策略由用户管理。
2. 目标 Mac 打开「连接 → 共享此 Mac」，选择可达地址并生成配对二维码。跨网络选择 Mac 的 Tailscale IP 或 MagicDNS 名称；同一局域网可以选择 LAN 地址。生成邀请会显式开启网络监听。
3. iPhone 在「连接 → 添加主机」扫码，或手动输入地址、邀请和指纹；另一台 Mac 使用 HTTPS 表单或导入配对 JSON。邀请十分钟有效，只能申请配对，不能操作终端。
4. 在目标 Mac 的连接申请中核对并批准设备。控制端获得独立凭据，校验主机身份后保存到本机 Keychain。以后从保存的主机列表重连。
5. 选择主机并打开终端。AI CLI 使用目标 Mac 上的安装与登录状态。远程客户端断开或切后台后，任务继续在目标 Mac 上运行。

Tailscale 负责网络可达性，Tentacle Host 负责配对、TLS 证书校验和操作授权。无需部署 Tentacle Cloud，也没有 iCloud 数据同步。每位用户自行使用 Tailscale 套餐；跨公网 Tailscale 真机连通性仍需实际网络验收。

Mac 的「共享此 Mac → 保持 Mac 唤醒」可防止空闲休眠，默认仅在接电源且允许远程连接时生效。默认退出时保留终端任务，可在设置中改为只保留历史或全部关闭。启用共享或登录启动时，普通退出保留 Host。显式「退出并关闭所有终端」会结束任务。已启用的登录启动设置会保留到下次登录。屏幕仍可熄灭。普通模式不覆盖合盖或手动睡眠。独立的「合盖后保持运行」模式默认关闭，需在系统设置中批准管理员辅助服务；使用相同供电范围，并在电量不高于 15% 时暂停。此模式需要团队签名、公证版本，真实合盖兼容性仍需目标机器验收。

macOS 采用机器→工作区→终端标签导航：侧栏上区按机器分组，下区聚合终端；本机始终可用，Connect 和地址连接进入同一机器列表。切换机器或标签保留已打开终端，支持横向与纵向分屏、聚焦窗格和恢复布局。⌘N 打开 Shell、⌘T 新标签；命名策略可在设置调整。连接页提供添加主机与共享本机。

侧栏加号打开「添加主机」，支持两种连接方式：

- **SSH**：输入 `user@mac.local`、SSH 配置别名或 `ssh://user@host:port`。使用系统 OpenSSH 的密钥、agent 与 known_hosts；先在系统终端确认主机身份并配置密钥登录。远端 Mac 需安装 Tentacle 并启动共享，Host 可保持仅监听 loopback。高级选项可指定远端 Host 程序和状态目录。认证成功后自动建立独立 Host 凭据与加密通道，进入同一工作区；退出客户端不结束远端 PtyHost。当前不支持 SSH 密码弹窗或自动安装远端程序。
- **HTTPS Host**：填写地址（默认端口 8443）、访问凭据和证书指纹。目标 Mac 的「Connect → 共享此 Mac → 设备配对与主机身份」可生成这些信息；也保留 JSON 导入。iOS 使用扫码、HTTPS Host 地址表单或配对导入；系统 OpenSSH 路径仅在 macOS 提供。

`python3 scripts/test-ssh.py` 使用临时密钥、私有 sshd 和 Host/PtyHost，验证 SSH 身份拒绝、TLS/WSS 输入输出、断开重连及取消清理，不修改用户的 SSH 配置。

iOS 顶部「连接」展示本地保存的主机与添加入口。下拉刷新，长按重连或移除连接。添加表单保留错误输入；返回或所属窗口进入后台时取消尚未完成的连接。

macOS 侧栏齿轮、侧栏隐藏时底栏左侧的设置入口或 ⌘, 打开设置：通用管理跟随系统/Light/Dark 与多语言（简中/繁中/英/日/韩/德/法/西/巴西葡语），工作台管理命名策略和紧凑侧栏，终端管理字号，连接页管理主机连接和共享此 Mac，关于显示版本和快捷键。应用内容即时切换语言，系统菜单在重启后生效；偏好保存在本机，终端输出与自定义名称保持原样。

多语言实现约定：面向用户的新增或修改文案须同时提供简体中文（`zh-Hans`）、繁体中文（`zh-Hant`）、英文（`en`）、日文（`ja`）、韩语（`ko`）、德语（`de`）、法语（`fr`）、西班牙语（`es`）与巴西葡萄牙语（`pt-BR`）资源，统一通过 `TentacleKit` 中的 `L10n` / `L10nKey` 与各语言 `.lproj/Localizable.strings` 维护。动态内容使用带占位符的完整文案，避免拼接句子或在代码中按语言分支。标点、空格和参数顺序由翻译资源决定，并为参数添加用途说明。版本与构建号在同一行显示，简中/繁中为 `1.0（1）`，其余语言为 `1.0 (1)`；版本值读取 Bundle。验收须覆盖全部支持语言的显示和切换，终端输出、用户输入与自定义名称保持原文。

Mac「Connect → 共享此 Mac → 本机服务与启动设置 → 登录时启动远程服务」使用系统后台项目管理；若系统要求批准，打开系统设置允许服务。登录服务保留启用时的局域网监听设置，默认仅监听本机，远程直连需要显式开启网络监听。此开关不会恢复机器重启前的进程。

新二维码使用短时邀请，每次配对有独立设备凭据。生成新二维码只使旧邀请失效；已授权设备保持连接，可在目标 Mac 单独撤销。CLI 的旧版 `pair` token 轮换仅用于兼容现有直接配对。

Handoff 仅携带主机和会话 ID，不携带凭据。当前不提供 APNs 任务通知、离线任务队列或云端设备目录。Mac 休眠、关机或不可达时不能执行新任务。

## 工作台与活动

- Mac 侧栏切换「工作区 / 活动」，也可按 ⌘. 打开活动。iPhone 和 iPad 点击首页左上方的波形图标。活动可按主机或优先级分组，待办收件箱继续处理明确的审批和问答。Mac 在活动上点右键、移动端左滑，可将该终端静音一小时。仅在线客户端接收本地通知，无 APNs。
- ⇧⌘P 搜索命令、跨主机工作区和终端，方向键选择、回车执行、Esc 取消。⌃⌘U 循环定位跨主机待办、阻塞和失败任务。
- ⌘D 和 ⇧⌘D 在当前目录新建左右或上下分屏。右击当前标签组中的其他终端可将其加入分屏。拖动分隔线改变比例，双击恢复等分。把窗格标题拖到另一个窗格可以交换位置。⌃⌘[ 和 ⌃⌘] 移动焦点，⇧⌘回车切换最大化。关闭分屏窗格会保留终端会话。
- 支持 `paneLayouts` 的 Host 按标签保存分屏树，未选工作区时使用该主机独立的总览布局。旧 Host 继续在本机保存。焦点、临时最大化和主题保持设备独立。移动端仍采用单终端详情。
- Host 从 OSC 7501、Agent Hook 和进程事件获取程序状态。OSC 的提示文本仅用于展示，不会直接授权审批或执行命令。活动已读状态在当前 Host 运行期间跨设备同步，静音设置仅作用于当前设备。

## 共享与隐私

- “共享此 Mac”总开关开启时允许网络直连，关闭时同时停止网络直连与内置 Tailscale 入站。只使用内置 Tailscale 时可以在总开关关闭的状态下单独开启 Tailscale 入站，总开关会同步显示已开启。单独关闭入站会保留出站连接能力。
- 内置 Tailscale 自动签发的凭据只供当前同账号节点通过内置网络使用。升级后，旧设备可能需要在同账号设备列表中重新连接。通过二维码授权的凭据独立管理。配对可获得当前用户的 Shell 权限，设备遗失时请在目标 Mac 上撤销授权。
- 控制端用连接凭据派生的密钥加密离线历史目录，启动缓存组件时清理旧版 JSON，超过七天的目录不会用于离线展示。移除主机将清理该主机的缓存和活动终端连接。目标 Mac 上的原始 AI 会话文件与授权需另行管理。
- 终端输出无法自动写入系统剪贴板。预览外部链接需要 HTTPS，Host 获取图片失败时不会自动改由控制端重试。内置开发服务预览使用临时回环端口和独立认证，无法在外部浏览器直接打开该代理，依赖自定义 Authorization 请求头的页面可能不兼容。
- 开启“断开时自动息屏”后，新的屏幕共享会话通过 Host 隧道连接。锁屏效果取决于系统唤醒密码策略。关闭此选项时允许系统直连，已直连的系统屏幕共享需在 macOS 中单独断开。

## 构建和外部配置

真机与发布构建需设置自己的 Team、App ID 和 provisioning profile。工程不再需要 Sign in with Apple、APNs 或 OAuth 配置。macOS 的 Host 仍是运行在用户自己机器上的本地服务，不是需要运营的云端服务。

[构建与验证](docs/development.md) · [Fastlane 打包与发布](docs/releasing.md) · [分层架构](docs/architecture.md) · [第三方来源](THIRD_PARTY.md)

macOS 15.0 及以上可打开对应架构的 DMG，将左侧 Tentacle 拖至右侧 Applications 安装。

发布脚本默认关闭上传。Mac 安装包仍需签名并提交 Apple 公证，详见[打包与发布](docs/releasing.md)。

最低系统版本兼容性及跨公网移动网络仍需实机验收。Agent 会话历史从目标 Mac 上 Claude Code / Codex / Antigravity 的本地记录还原，控制端自动拉取更早分页，直至会话开头或达到安全页数/字节预算，之后保留手动加载入口；已绑定 transcript 的会话在 agent 退出后仍按绑定文件还原完整历史。Claude 流式消息按响应合并，Codex 的每条可见消息保持独立。Mac 与 iOS 新增「会话历史」入口，跨会话浏览 Claude/Codex/Antigravity 本地 transcript，支持会话元数据搜索、消息正文深度搜索、分页、查看和恢复；Host 声明 `agentSessionCatalog` 能力，客户端缓存最近 catalog，Host 离线时仍可浏览并做元数据搜索。后台按 Host 活跃度自适应刷新 catalog（2–30 分钟），失败指数退避；历史面板打开时只在到期后全量同步，平时只拉当前页。历史详情支持 Markdown、语法高亮代码块（可复制）、Mermaid 图表渲染入口，以及按用户消息的消息跳转 rail；Mermaid 通过随包附带的脚本在离线 WebView 中渲染，渲染失败时保留原始图表代码。终端列表同时显示 agent、工作区、分支、最近输出时间与短预览，旧 Host 缺少新字段时自动省略。实时终端使用 Host 侧 headless 模型作为屏幕、样式、光标和 scrollback 的权威来源，按客户端列宽回填并只重放受影响客户端；断线重连通过输出 journal 和 `streamToken`/`sequence` 续传，终端视图重建时才回退到完整快照。transcript 仍是独立的会话历史源，不再把纯文本转录注入实时 scrollback。终端快照、`/history` 和 transcript 的 `terminalHistory` 统一为 50k 行 / 8 MiB，超出时标记截断。全屏（alternate screen）程序的完整会话在历史面板中由 transcript 还原并显式标注。任务运行状态仍以宿主进程状态为准。

## 许可

原创代码和文档使用 [Apache License 2.0](LICENSE)。图标、名称与营销素材见[品牌说明](BRANDING.md)。外部组件保留各自的[第三方许可](THIRD_PARTY.md)。
