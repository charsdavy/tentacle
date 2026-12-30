# Tentacle Host

macOS 15+ 的独立终端宿主。Mac App 的“本机宿主”页面可启动、停止、批准连接申请、单独撤销设备、开启登录启动、手工配对，以及生成短时配对邀请；关闭窗口时本机任务继续运行。完整退出 App 会停止本机宿主并结束其私有 `tentacle-pty-host` 会话，包括登录服务承载的任务。登录启动设置保留。单独停止或重启宿主服务时，独立守护进程 `tentacle-pty-host` 保持所有 PTY 会话继续运行并通过 `prepareHandover` + `s2` 检查点实现零丢字热交接。注销 Mac 账号、关机或重启会终止进程，metadata 会将丢失的会话标为 `lost`，不会自动重放任务。

## 构建与运行

在项目根目录执行 `scripts/host-build.sh`，同时编译纯 Go 的 `tentacle-host`、`tentacle-pty-host`（`CGO_ENABLED=0`，零外部 C 依赖）以及 `tentacle-power`。Go 模块由 `go.sum` 校验。App 的可执行组件位于 `Contents/Helpers`，第三方许可证位于 `Contents/Resources/Licenses`，避免签名工具将文本视为代码。构建产物默认使用当前机器架构，也可通过 `ARCHS`（如 `arm64`、`x86_64`、`arm64 x86_64` / `universal`）交叉编译或合并为 universal 二进制并校验架构切片。

```sh
scripts/host-run.sh --listen 127.0.0.1:8443
.build/host/tentacle-host status
.build/host/tentacle-host pair --base-url https://localhost:8443
.build/host/tentacle-host stop
```

`pair` 是显式本机操作，只向 stdout 输出配对 JSON；宿主状态目录只保存 token 摘要。不要将其输出粘贴到日志、issue 或版本库。每次执行都会撤销旧 token，并通过 SIGHUP 通知已运行实例重新加载摘要、断开所有终端连接。已有 PTY 任务继续执行。配对文件字段为 `baseURL`、`hostId`、`certificateSHA256`、`token`。证书指纹是 leaf DER 的小写 SHA256 十六进制。

默认监听 loopback 并生成持久自签证书。局域网直连需显式 `--listen 0.0.0.0:8443`，配对时将 `--base-url` 设置为客户端可访问的主机名/IP。禁止远程明文 HTTP；`--dev-http` 仅接受明确 loopback 地址。配对二维码与 JSON 传递证书指纹，所有请求在发送凭据之前固定该指纹。

自动登录启动为可选项：Mac App 使用 SMAppService 注册捆绑的 `Contents/Library/LaunchAgents/com.tentacle.host.plist`，可显示系统批准状态并打开后台项目设置。默认 serve 优先寻找同目录 `tentacle-pty-host`，读取私有 `service-settings.json` 中的监听设置；显式 `--listen` 覆盖该设置。构建、测试和打开设置页面均不注册服务。独立 CLI 仍可调用 `scripts/host-install-launch-agent.sh --install /absolute/helpers/path`；它引用固定路径，App 更新/移动后需重新配置，不应与 App 的后台项目同时启用。

## 保持 Mac 唤醒

Host 在非 loopback 监听期间管理防空闲休眠，关闭设置窗口后仍然生效。默认策略 `ac` 仅接电源时生效，`always` 包含电池供电，`off` 关闭；本机-only Host 永不阻止休眠。

```sh
.build/host/tentacle-host power-settings --mode ac
.build/host/tentacle-host power-settings --mode always
.build/host/tentacle-host power-settings --mode off
```

配置保存在私有 `power-settings.json`，Host 每两秒应用配置及电源变化，不重启服务、不打断终端。状态由 `status` 的 `power.mode/state/error` 返回；读取电源失败时释放断言并显示错误。完整退出 App 时，Host 释放唤醒断言。

普通模式使用系统 `/usr/bin/caffeinate -i -w HOST_PID`；仅防空闲睡眠，允许屏幕关闭，不修改全局 `pmset` 设置。正常停止、关闭设置、电源条件不满足时释放；Host 异常退出时由 PID 监控释放，子进程意外退出时自动重试。非 macOS 返回 `unsupported`。

[Apple IOKit SDK](https://github.com/apple-oss-distributions/IOKitUser/blob/main/pwr_mgt.subproj/IOPMLib.h) 的 `kIOPMAssertPreventUserIdleSystemSleep` 明确允许合盖、手动睡眠和低电量等原因触发休眠。普通模式不能作为「无外屏合盖保持在线」保证。独立合盖模式默认关闭，需要管理员在系统设置中批准团队签名、公证版本捆绑的电源辅助服务；详见 [Power helper](../Power/README.md)。它遵循同一供电范围，剩余电量不高于 15% 时暂停。当前已验证策略和恢复逻辑，实际系统批准及物理合盖需要在目标机器上验收。

## 直连配对

跨网络使用用户自己的 Tailscale，Host 无出站中继或 APNs 请求。`pair-invite --base-url https://HOST:8443` 生成十分钟有效的邀请，只把摘要持久化到权限受限的 `pairing-invitation.json`。新邀请替换旧邀请，已授权设备不受影响。App 默认使用此命令，旧版 `pair` 仅作兼容。

控制端使用邀请作为 Bearer，POST `/v1/pairing`，请求体为 `{id,clientId,name,tokenSHA256}`。Host 写入待审批请求；GET `/v1/pairing/{id}` 返回 `{id,status,hostId}`。两条路由要求有效邀请，邀请没有终端权限。请求有效期十分钟，最多保留 100 条；已过期请求在新申请时清理。

在目标 Mac 通过 `access-approve` / `access-reject` 决定申请。批准后控制端使用自己持有的随机凭据直接访问 Host。`access-revoke --client-id ID` 单独撤销设备；活动终端检查授权并断开该设备，PTY 任务继续。

Tailscale 自动授权同时绑定已验证的节点 ID 与账号 ID，普通网络请求不能使用这类凭据。关闭入站会主动断开对应的 HTTP 和 WebSocket 连接。退出内置账号会清理自动授权和待审批记录，并保留撤销记录。撤销后，同一节点即使更换客户端 ID，也要在目标 Mac 上重新批准才能连接。若升级前的授权记录缺少可验证的节点身份，首次绑定未知节点也需要本机批准。

## 会话一致性

每个请求必须使用稳定 requestId。启动前先保存意图，执行成功后保存响应；相同请求返回原回执，修改请求内容返回冲突。在进程启动与最终回执之间崩溃，重试返回 UNKNOWN_RESULT，需检查会话而不能猜测是否执行。关闭保留幂等 tombstone。工作目录必须为实际存在的绝对目录，命令以 argv 启动；主机凭据提供宿主用户的 shell 权限，不是目录沙箱。

每个会话由独立极薄守护进程 `tentacle-pty-host` 托管一个原生 OS PTY，原始字节通过 `pty-bridge-v1` 5 字节二进制帧 Unix Socket（`0700` 目录 + `0600` socket + peer UID 校验 + `0600` 随机令牌）直通 `tentacle-host` 内部的唯一无头 VT 模型（`charm.land/cvt.Emulator`），不再经过任何中间层 multiplexer。所有客户端通过 WebSocket 共享该唯一流，支持二进制帧 + zlib 压缩、ACK 信用流控（溢出自动快照替换 + 查询抢救）、前后台双节奏与 60s 闲置 s2 压缩挂起。writer lease 绑定服务分配的 attachmentID，30 秒到期，接管立即隔离旧写入。输入经 `CMD_WRITE` 二进制帧微秒级直写 OS PTY。

Host 使用独占状态文件锁；停止和轮换信号必须同时匹配记录的 PID 与进程启动时间。独立 `tentacle-pty-host` 通过 `setsid` 脱离存活，重启 `tentacle-host` 时通过 `prepareHandover` → `claimController + startBuffered` → `s2` 检查点 → `resumeStream` 实现零断连、零丢字热交接。

## 验证

```sh
go -C Services/PtyHost test -race ./...
go -C Services/Host test -race ./...
python3 scripts/test-end-to-end.py
python3 scripts/test-keep-awake.py # macOS，验证真实断言与异常退出清理
```

Host 测试使用临时目录与真实 `tentacle-pty-host` / OS PTY 验证终端语义、热交接、邀请权限、批准、拒绝、过期和撤销。端到端脚本启动隔离 Host，验证真实 TLS/WebSocket 会话并自动清理临时进程与 socket。

## 工作区与终端协议

GET `/v1/workspace` returns `{revision,workspaces:[{id,name,cwd,tabs:[{id,name,sessionIds}]}]}`. PUT the complete document with the current revision to save shared organization; the server increments revision, rejects stale writes with `409 REVISION_CONFLICT`, and validates references and unique placement. Client-specific split ratios, focus and presentation are not part of this document. Session deletion removes its references and advances revision. PATCH `/v1/sessions/{id}` with `{requestId,title}` renames a terminal idempotently. GET sessions refreshes live working directories from tmux. Old state files migrate with an empty organization; existing sessions remain available for assignment.

会话文件预览通过 `GET /v1/sessions/{id}/file?path=...` 读取：相对路径按会话当前工作目录解析，`~/` 展开为用户主目录；仅接受普通文件，最大 50 MiB，响应禁止缓存并带 `Content-Type` 与 `X-Tentacle-File-Name`。`POST /v1/sessions/{id}/files/resolve` 批量校验最多 100 个路径，只返回 `{path,exists,kind,size}`，不返回内容；供客户端构建“输出中的链接/文件”列表。两者要求正常配对权限，且 Host 声明 `filePreview` capability。接口不提供目录列表或写入，文件读取范围仍受宿主用户权限限制。

`GET /v1/sessions/{id}/transcript?turns=0&before=<cursor>` 从 Claude Code / Codex / Antigravity 的本地记录还原统一会话历史。`turns=0` 返回安全预算内的完整历史；正数按页返回，`before` 是上一页返回的 `nextBefore`。响应包含 `turns`、`hasMore`、`nextBefore`、`totalTurns`、`alternateScreen`，工具调用会带回命令、diff 与输出；单行、单个工具输出、单会话转录和 `terminalHistory` 分别受内存预算限制，超出时通过 `truncated` / `outputTruncated` / `terminalHistoryTruncated` 标记。`/history` 的行数上限也会通过 `truncated` 如实返回，不再把截断后的 50k 行误报为完整历史。Codex 的每条可见 assistant 消息保持独立，避免把整轮回复合并成一条；Claude 流式片段按 `message.id` 合并。Host 按文件 `size+mtime` 缓存解析结果，缓存同时受条目数和总字节数约束，裁剪后的结果也会入缓存，并对同一文件并发解析去重；会话关闭时清理对应转录缓存与输出预览状态。若同一 Agent 进程切换到新的 rollout / conversation 文件，会优先跟随当前进程打开的文件，而不是继续使用旧绑定。`terminalHistory` 只在最新页返回，历史页通过游标向前加载且不会重复采集终端历史。全屏程序使用 alternate screen 时 tmux 不保留 scrollback，此时完整历史面板的 `terminalHistory` 由转录还原，并通过 `terminalHistorySynthesized` 标记；实时终端的 headless 模型只保存真实终端状态，不把纯文本转录注入 scrollback。转录是可搜索、可恢复的会话历史源，终端模型是显示与复制源，两者不再互相覆盖。

Host 声明 `agentSessionCatalog` 能力时提供跨会话的 Agent 历史目录：`GET /v1/agent-sessions?q=&offset=&limit=&refresh=1&deep=1` 扫描 `~/.claude/projects`、`~/.codex/sessions` 与 `~/.gemini/antigravity-cli/brain/*/.system_generated/logs/transcript.jsonl`，返回 agent、标题、预览、cwd、分支、模型、消息数、更新时间、原始 transcript 路径和 resume 命令；结果缓存 15 秒并落盘到 Host 状态目录（0600），重启后先读盘立即返回，过期时后台刷新，`refresh=1` 强制重扫。`q` 默认匹配标题/预览/cwd/分支/模型/session key；`deep=1` 在 2 秒预算内继续搜索消息正文与工具输出，命中项返回 `match` 片段，预算耗尽时返回 `deepTruncated`；deep 结果按 query + catalog generation 缓存 2 分钟，翻页复用，catalog 刷新后自动失效。若某个 transcript 已绑定到当前 live session，catalog 项会带 `activeSessionId` / `activeSessionState` / `activeSessionTitle`，客户端可选择打开已有会话或先停止再恢复。`GET /v1/agent-sessions/{id}/transcript?turns=&before=` 按 catalog id 读取同一套结构化 turn，供已关闭或不在 tmux 列表中的会话查看历史。resume 命令为 `claude --resume`、`codex resume`、`agy --conversation`，由客户端在会话原 cwd 新开终端执行。

`GET /v1/sessions/{id}/thumbnail?path=...&max=2048` 对栅格图片生成并缓存缩略图（`max` 限制在 128–4096）：缓存键包含源文件 mtime/size，源文件变化会自动失效；缓存位于 Host 状态目录的 `thumbnails/`，超过 7 天自动清理。非图片、SVG 和生成失败分别返回 415/503，客户端可回退到完整文件。Host 声明 `fileThumbnail` capability。

`POST /v1/sessions/{id}/proxy` 用于手机端预览 Host 本机开发服务。请求体为 `{url,method,headers,body(base64)}`，只接受 `http://localhost`、`http://127.0.0.1`、`http://[::1]`，不接受 userinfo、https、外部主机或重定向跟随；响应返回 `{status,headers,body(base64)}`（headers 保留多值，如多个 Set-Cookie）。请求/响应各限制 8 MiB，upstream 超时 20 秒。客户端使用临时回环端口，仅接受带当前预览认证的请求。写操作还需匹配本地 Origin。代理凭据不会转发到上游。Host 声明 `localhostProxy` capability。

`GET /v1/sessions/{id}/fetch?url=...` 让客户端通过 Host 拉取终端输出中的图片地址：手机可能无法解析该地址（私有 DNS、容器名、Mac 本机服务），但打印地址的 Mac 可以。接受 HTTPS 和回环 HTTP，禁止 HTTPS 降级，最多跟随 5 次重定向，响应上限 25 MiB、超时 25 秒；不转发客户端的凭据或 Cookie，上游要求非 2xx 时返回 502 `FETCH_FAILED`。已配对客户端本就拥有宿主 shell 权限，此接口只减少手工 `curl`，不扩大权限。Host 声明 `urlFetch` capability。

When bundled beside `tentacle-pty-host`, `tentacle-host serve` automatically uses that sibling binary. This allows a bundled LaunchAgent to invoke the host without depending on Homebrew or an absolute app installation path.

Hosts advertising `terminalReplies` accept WebSocket `terminal.reply` messages with base64 `data` containing up to 4096 decoded bytes of supported CSI device/status replies or OSC RGB color replies, writing them directly to the session PTY without requiring a writer lease. Invalid replies are rejected. `input` remains a separate writer-fenced path.

When terminal history is restored from an agent transcript, the Host queues `{type:"session.history",source:"transcript"}` before the seed or `scrollback` snapshot. Clients use it to keep local scrollback scrollable instead of handing the wheel to a TUI mouse mode; older clients ignore the unknown event.
