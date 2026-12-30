# 工程分层

[English](architecture.md) · **简体中文** · [日本語](architecture.ja.md)  |  [项目首页](../README.zh-Hans.md)

Swift Package 的各个 target 将基础库、API、跨平台业务和平台应用分开。依赖箭头从调用者指向被调用者。

```text
UIKit iOS App / SwiftUI macOS App
        ↓                 ↓
   TerminalUI       MultiPlatformKit
        ↓                 ↓
    SwiftTerm       ConnectAPI ← TerminalAPI
                          ↓
                     TentacleKit
```

| 模块 | 职责 |
| --- | --- |
| TentacleKit | 基础值类型，无 UI 依赖 |
| ConnectAPI | REST DTO、主机证书校验、Keychain 配对、直连配对 API |
| TerminalAPI | WSS 二进制帧与兼容 JSON 协议、终端传输 |
| MultiPlatformKit | 主机与会话状态、连接恢复、输出序列、输入 FIFO、写入租约 |
| TerminalUI | SwiftTerm UIKit/AppKit 原生视图适配，不执行 shell |
| iOS App | UIKit 导航、列表、终端键盘、安全区、scene 生命周期 |
| macOS App | SwiftUI 窗口、AppKit 终端、本机 Host 管理 |
| Services/Host | 独立 Go 进程：TLS、认证、终端模型、租约、幂等请求 |
| Services/PtyHost | 持有 PTY 与子进程，Host 交接时缓冲输出 |

共享业务不依赖 UIKit、AppKit 或 SwiftUI。URLSession 执行网络工作，业务状态在 MainActor 上发布；单一 FIFO 保证输入与控制命令发送顺序。iOS 以 UIKit 为默认，不使用 SwiftUI 主容器；SwiftUI 仅适合有明确收益的局部可选组件。

## 连接和执行的边界

客户端只通过 Host REST/WSS 操作目标 Mac。App UI 不直接启动终端任务，Mac 本机服务管理器只负责启动、停止、配置与配对独立 Host。PtyHost 保持会话存活，客户端切后台、断线或关闭窗口均不销毁会话。

Host 生成持久 TLS 证书。Mac 本机生成十分钟配对邀请；二维码或 JSON 包含 hostId、可达地址、证书指纹和邀请。邀请只能访问 `/v1/pairing`，不能访问终端。控制端生成随机设备凭据，只把 SHA256 经固定证书的 TLS 提交给 Host；目标 Mac 本机批准后，控制端校验主机身份并把独立凭据保存在 Keychain。

LAN / Tailscale 地址直接连接 Host 的 HTTPS/WSS。用户可通过内置 Tailscale 或独立客户端登录自己的网络；本项目不接管 tailnet，不运营发现、帐号或中继服务。已知地址和首次配对由用户提供，加入 tailnet 本身不授予 Shell 权限，内置网络对同账号节点有独立授权流程。URLSession 固定证书指纹和有效期、拒绝重定向。

macOS 手动 SSH 连接采用同一 Host REST/WSS 协议：系统 OpenSSH 验证 known_hosts 和密钥/agent，远端 `local-authorize` 仅接收随机凭据的摘要，返回 Host 身份与证书指纹；凭据仅保存在客户端 Keychain。传输使用私有 0700 目录内的 Unix socket，经原生 Network.framework loopback 桥送入 URLSession，继续固定 Host 证书。配置只保存 SSH 目标及远端 Host 地址，不保存临时监听端口。每个客户端只关闭自己创建的 SSH 子进程，认证/转发启动可取消，退出不停止远端 PtyHost。SSH 路由不属于本机自动输入授权。

## 生命周期和状态一致性

终端通过 streamToken、sequence、coverage epoch 和网格尺寸判断能否增量续传，否则重建快照。控制事件按连接检查序列，丢包或订阅溢出后重连获取完整快照。历史仅在独立文本页展示，不能追加到活跃终端流。

所有连接在协议握手时初始只读；macOS 本机 loopback 终端随后自动请求普通输入权，不强制接管，远程与 iOS 仍等待用户操作。获取或接管 writer 后，客户端每十秒续租，服务端按 attachment 与 leaseEpoch 校验每次 input/resize。断线释放输入权；输入绝不自动重放。输入按 64 KiB 分块，发送队列有 1 MiB 预算；超预算断开并显示错误。

连接代与发送队列代隔离旧任务；旧发送失败不能清理新连接。瞬态失败指数退避并加入随机抖动，稳定连接一段时间后重置退避。认证、证书或协议错误停止重试并要求用户修正。会话刷新有 generation 检查，防止旧列表覆盖新结果。

iOS 只响应所属 windowScene 的前后台变化；回到前台重新 attach。macOS 的 Handoff 在主机刷新后选择目标会话。未知主机只进入配对流程，不能用活动载荷授予权限。

## 撤销语义

忘记主机会移除当前客户端的钥匙串条目、缓存和活动连接。主机上的授权仍需单独撤销。Host 本机可单独撤销设备凭据，活动终端每秒检查授权并断开已撤销设备；PtyHost 任务与其他控制端不受影响。新邀请替换旧邀请而不撤销已批准设备。旧版 CLI `pair` 仍可轮换共享 token。旧云中继连接在读取保存列表时被排除，导入旧中继 JSON 会要求重新配对，防止误把旧 loopback 占位地址作为真实目标。

## 兼容性

App target 与 Package platforms 同时固定 iOS 17.0、macOS 15.0。SwiftTerm 1.99.4 使用 Swift 6.2，因此构建要求 Xcode 26 起，运行最低版本不随之提高。没有共享全局可变终端会话；每个窗口拥有自己的 viewer 与租约状态。

## 后台服务

终端连接定期发送 WebSocket ping，超过响应期限主动关闭连接，让单一重连循环重新建链。所有业务流量直接发往目标 Host 或经用户配置的 SSH 通道。

Mac 使用捆绑的 LaunchAgent plist 与 SMAppService 提供用户可见的登录启动设置。仅用户切换开关时注册服务；开发隔离验证环境禁止注册。系统可能要求在后台项目中批准，服务状态如实显示。


## 本机入口与布局

macOS 的本机入口复用独立 Host/PtyHost，通过本地 CLI `local-authorize` 写入独立凭据摘要，原始凭据进入 Keychain。无需帐号登录，不轮换已有远程配对 token，默认服务仅监听 loopback。

客户端分屏树位于 `PaneLayout`，按主机/工作区/标签保存在本地；与进程生命周期分离。`WorkspaceModel.hasLoadedSessions` 区分未加载与已成功读取的空快照，防止启动/切换主机时误删除已保存布局。

### Host 电源生命周期

防空闲休眠由 Go Host 的 serve 循环拥有，而非 SwiftUI 设置页。共享监听 + `power-settings.json` 策略 + 电源来源共同决定断言生命周期。默认仅 AC；设置实时更新并在 `runtime.json` 暴露状态。独立 caffeinate 子进程绑定 Host PID，Host 被 SIGKILL 也不遗留断言。普通模式不修改系统全局休眠策略。可选合盖模式由管理员批准的独立 LaunchDaemon 执行，通过仅本机 Unix socket 接受同 Team 签名 Host 的受限请求。Host 每两秒续约，十秒无心跳或进程身份变化后恢复；持久恢复记录在辅助服务异常重启时恢复原配置。低电量或供电条件不满足时释放。参见[合盖运行辅助服务](../Services/Power/README.zh-Hans.md)。

## 活动和窗格

Host 在独立的程序状态记录中合并 OSC 7501、Hook、显式信号和退出事件，保留原来的 Relay 状态与任务交接接口。每个终端最多保存 64 条程序记录。全主机订阅从 `bus.ready` 的序号开始处理后续事件，遇到缺口重新连接并获取快照。状态确认以会话 ID 与更新时间匹配，不会确认新一轮活动。

工作区文档的可选 `paneLayouts` 字段按 `tab/<tabID>` 或 `all` 保存前序节点数组。叶节点指向会话，分隔节点包含稳定 ID、方向、比例和两个子树。Host 限制深度、节点数和比例，裁剪已移走或关闭的会话。未发送该字段的旧客户端保留原布局，显式空数组清除对应布局。写入复用工作区的 revision，冲突时重新读取并提示用户。连续拖动在客户端合并待写入的布局，焦点和最大化不写入 Host。
