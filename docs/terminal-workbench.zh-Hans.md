# 终端工作台

[English](terminal-workbench.md) · **简体中文** · [日本語](terminal-workbench.ja.md)  |  [项目首页](../README.zh-Hans.md)

## 附件和输入

在 Mac 上把文件拖到目标窗格或按 ⌘V 粘贴图片。手机和平板从键盘上的 + 选择照片、相机或文件。相机只在系统提供时显示。Mac 本机已有文件直接引用原路径。远程主机上的路径属于该主机，在嵌套 SSH、容器或沙箱中可能不可见。插入路径不会自动回车。仅将文件发送到受信任的主机。

Host 在 info 中声明 fileUpload。客户端向 /v1/sessions/{session}/attachments POST 名称、大小和 requestId，再向 /{uploadID} PUT 原始字节流。GET 查询，PATCH 为已完成的附件续期，DELETE 移除。授权、会话和 PTY 必须匹配。请求 ID 重试复用一次预留。每批最多 10 个普通文件，每个 100 MiB。每台主机允许两路并发写入，预留和成品合计 1 GiB，最多 1024 个条目。未完成预留一小时过期，成品完成或续期后保留 24 小时。Host 运行时定期清理。短路径是同一文件在私有临时目录下的硬链接，无法创建时回退到私有原路径。

⌘⇧E 或移动端 + 菜单打开多行编辑。回车换行，⌘回车发送，关闭保留当前会话内存中的草稿。关闭会话、销毁终端或退出应用后草稿不保证可恢复。超过 900000 字节时可转为文本附件。普通粘贴遇到控制符、换行或大段内容会进入编辑器。可为每台主机单独启用粘贴前预览。未启用 bracketed paste 时，插入会把换行替换为空格，明确发送才会逐行执行。队列失败时检查原会话再决定是否重试，避免重复执行已到达主机的部分。不会将剪贴板内容自动同步到其他设备。

## 命令

按 ⌘⇧P 或使用移动端终端菜单打开命令面板。输入 > 筛选命令、@ 筛选主机、# 筛选工作区、! 筛选待处理会话。中文输入法的 》 也可筛选命令。面板的键盘按钮用于录入组合键、清除绑定和重置该平台的默认设置。绑定要求包含 ⌘，以免拦截终端的普通字符、Ctrl 和 Option 组合键。

## 独立 CLI

默认 Host 启动后会在自己的 bin 目录提供 tentacle 和原有的 tt。也可以运行 tentacle-host workbench。CLI 不读取 App 钥匙串。首次在 Mac 外部 shell 执行下列命令，为本机创建单独的授权和用户私有配置。不要把凭据提交到仓库。

```sh
export PATH="$HOME/Library/Application Support/Tentacle/Host/bin:$PATH"
tentacle connect
tentacle hosts --json
tentacle ls --json
tentacle activity --pending
tentacle run --label tests --cwd "$PWD" --wait -- make test
tentacle capture --target "$ID" --lines 100 --json
tentacle run --target "$ID" --split below --label logs -- tail -f /path/to/log
tentacle events --type program.changed --json
tentacle skill status --agent codex
```

连接其他 Host 时用 --connection 指定已有的私有 JSON 文件，或用 --host NAME 选择 ~/.config/tentacle/hosts/NAME.json。文件必须为当前用户私有的普通文件，包含 hostId、baseURL、certificateSHA256 和 token。使用直连 HTTPS，校验证书和主机身份。无需改动 Relay 配置。可从 Host 访问管理中撤销授权。

- run 直接传递 argv。用 --wait 或 wait 等待进程真实退出码。与 Agent 节点的完成状态分开。创建成功但分屏写入冲突时保留新会话并返回其 ID。
- send --target ID --text TEXT 默认不回车。显式 --enter 才提交。resume 使用 Host 给出的恢复选项，二者遇到其他输入持有者都会停止。upload --target ID FILE 只打印路径。
- focus --target ID 请求当前连接的本机 Mac 主窗口定位。202 表示请求已发布。窗口未打开时不会启动应用。events --after SEQ 在游标缺口时退出，重新读取快照再订阅。
- skill install、update、status、uninstall 支持 --agent codex 和 --agent claude。只管理用户目录中专属的 tentacle 技能，不覆盖手工编辑。原有 tt 和 MCP 继续在会话内按 Relay 授权工作。

## 终端配色

Mac 在设置的「终端」中切换浅色和深色方案，iPhone 和 iPad 从终端选项进入。保留原有 10 套，新增 15 套，包括 OLED 黑与高对比度。浅色和深色各有一个自定义位置，保存会替换对应位置的颜色。编辑器可预览 ANSI 16 色和文字对比度，重置会恢复打开时的方案。

可导入不超过 64 KiB 的 UTF-8 Ghostty 配色文本。支持 background、foreground、cursor-color，以及 palette 的 0 至 15 号色。使用六位十六进制 RGB，可带 # 前缀。未指定的值沿用当前方案。忽略其他配置项，不执行命令或读取被引用的文件。明暗方向需与选中的方案一致，正文与背景对比度至少 4.5∶1。导出为规范化的颜色文本，其他 Ghostty 配置不会写入。

## 性能和验证

Host 的常规会话列表沿用后台监测的进程、目录和用量，预览仍读取当前输出。后台每秒检查终端存活状态和 Git 分支。所有终端空闲时，进程和工作目录的系统采样间隔延长至约 5 秒。新终端、新输出或前台进程组变化会在下一次轮询触发采样，元数据变更通知另有 200 毫秒防抖。系统负载可能影响刷新时间。需要同步采样的调用方可请求 GET /v1/sessions?refresh=1。通知路由继续使用仅含目录信息的 GET /v1/sessions?view=snapshot。

在 Services/Host 下运行下面的命令。第一条创建 20 个临时 PTY 并测量 5 万行历史的末尾读取、进程采样、用量与摘要。第二条测量本机 TLS WebSocket 到 PTY 的往返，设备名称是协议参数。实际绘制、局域网链路与通知点击需要单独计时。第三条覆盖输入权、技能更新、附件生命周期、历史截断与活动目录的并发回归。

```sh
TENTACLE_PROFILE=1 go test -run '^TestWorkbenchProfile$' -count=1 -v
go test -run '^TestTerminalEchoBaseline$' -count=5 -v
go test -race -count=1 -run 'Test(Workbench|Attachment|SessionMetadataLive|SessionPreview|TerminalEchoBaseline)'
```

每个终端的增量回放日志最多保存 24 MiB 或 8192 帧，先达到的限制生效。客户端的序号早于可回放范围时，Host 会发送完整快照。预览缓冲区和 PTY 恢复缓冲区按需增长，上限分别为 16 KiB 和 256 KiB。

在仓库根目录运行以下测试。空闲采样使用 5 个临时终端，预热后每秒轮询一次，共 10 次，分别记录 Host 和子进程的 CPU 时间。Go 基准中的 B/op 表示每次操作平均分配的字节数。检查常驻内存和实际耗电时，需另外采集进程内存和设备能耗。

```sh
(cd Services/Host && TENTACLE_PROFILE=1 go test -run '^TestIdlePollProfile$' -count=1 -v)
(cd Services/Host && go test -run '^$' -bench 'BenchmarkStreamIngest/single-byte' -benchtime=50000x -benchmem)
(cd Services/Host && go test -run '^$' -bench 'BenchmarkStreamIngest/48KiB|BenchmarkResumeLatest' -benchtime=200x -benchmem)
(cd Services/PtyHost && go test -run '^$' -bench BenchmarkCrashRingPrompt -benchtime=3000x -benchmem)
swift test --package-path Packages/TentacleModules --filter ConnectionLifetimeTests --maximum-repetitions 100
```

### macOS 终端内存回归

在仓库根目录运行 `python3 scripts/test-macos-memory.py`。脚本构建独立标识的优化版 Debug 应用，在临时目录启动本机 Host 和 PtyHost，创建 14 个 Shell。保持测试窗口可见。脚本逐一展示各标签，切回有 5 万行输出的首个标签，核对切换前后的终端内容，并在结束时关闭测试实例。

使用 macOS `footprint` 的物理内存口径，合计应用、Host 和 PtyHost，排除 Shell 及其子进程。窗口为 1400 × 900 点。切换期间每秒采样并报告最大值，切回后等待 2 秒，再每 3 秒采样一次，连续 6 次均应不超过 300 MB（十进制）。屏幕缩放、分屏数量、后台持续输出和正在浏览的历史会影响结果。

切换标签后，macOS 保留原终端视图、解析器和连接。终端视图脱离窗口且渲染器空闲时才释放 Metal 资源，渲染器忙时稍后重试。主屏滚动历史按组共享相同的单元格，每行单独保留差异部分。切回时无需额外请求快照。测试会检查首个标签的终端实例和全量文本是否保持一致。

Host 保留最近 5 万行带样式的历史。最近一段保留为可直接读取的 ANSI 文本，较旧的行分块压缩。较大的增量回放帧在压缩收益足够时以 S2 存储，仍按原始字节数计算 24 MiB 的容量，发送前恢复原始数据和帧序号。前台或后台仍有查看者时，Host 不挂起会话。没有查看者时，运行中会话空闲 60 秒、已退出会话空闲 5 秒后可挂起。进程内挂起保留完整历史块和预览，客户端快照仍遵守 8 MiB 的历史预算。磁盘检查点沿用原来的快照格式和限制。
