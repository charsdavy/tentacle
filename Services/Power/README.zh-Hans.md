# Tentacle 合盖运行辅助服务

[English](README.md) · **简体中文** · [日本語](README.ja.md)  |  [项目首页](../../README.zh-Hans.md)

合盖运行是**默认关闭的独立选项**，不需要第三方防休眠 App，也不需要服务器。普通防空闲休眠仍由 Host 使用系统 `caffeinate` 完成。

## 使用条件与行为

1. 使用包含 `tentacle-power` 的团队签名、公证版本，建议安装到 `/Applications`。临时签名的开发构建不会注册辅助服务。
2. 在「共享此 Mac → 保持 Mac 唤醒」选择供电范围：仅接电源（默认），或接电源及电池；防空闲休眠另有总开关。
3. 显式开启「合盖后保持运行」。App 使用 `SMAppService.daemon` 注册捆绑 LaunchDaemon，由管理员在 macOS 系统设置中批准；批准前显示待授权，不显示为已生效。
4. 只有 Host 正在允许远程连接且符合供电范围时才申请合盖租约。完整退出 Tentacle、关闭此模式或停止共享时，Host 释放自己的租约。电池供电且剩余电量不高于 15% 时暂停。

合盖模式临时设置系统级 `pmset -a disablesleep 1`，会影响包括手动 Sleep 在内的系统睡眠。它与普通防空闲睡眠不是同一权限或效果。保持设备通风，不把运行中的 Mac 放入包内。该设置属于全机共享状态；不要同时让其他工具修改它，macOS 未提供跨工具所有权协议。

此命令未列入当前 `pmset` man page 的正式设置清单，不属于有跨版本保证的公开 API。每次应用均读取 `SleepDisabled` 验证写入结果；这仍不能替代目标型号/macOS 的物理合盖与网络连续性验收。

## 信任与生命周期

- LaunchDaemon：`cn.charsdavy.tentacle.power`，只在管理员批准后运行；构建、打开设置和普通防休眠不会注册它。
- IPC 仅 Unix socket `/var/run/cn.charsdavy.tentacle.power/control.sock`。目录由 root 拥有。服务从内核获取对端 PID，并校验动态代码签名：Apple 签名链、与服务自身相同的 Team ID、`cn.charsdavy.tentacle.host` 标识。临时签名或任意本地进程被拒绝。
- 请求仅允许 `off/ac/always`，不接受命令、路径、PID 或环境变量。目标 PID 来自 socket 对端，不能替其他进程申请租约。
- Host 每两秒续约；租约十秒失效，同时核对 PID 启动时间，进程退出或 PID 重用不延续租约。多 Host/多用户有独立租约，最后一个有效租约结束后恢复。
- 修改前将原设置记录到 root 私有目录 `/var/db/cn.charsdavy.tentacle.power/restore.json`，再修改并读回验证。如果原来已经禁止睡眠，不取得其所有权，也不在结束时强制开启睡眠。
- 正常退出和 SIGTERM 恢复原值。launchd KeepAlive 重启崩溃的服务时，先恢复日志中的原值，再接受新租约。恢复失败时保留日志，不把失败报告为成功。原 App/辅助服务必须仍可被 launchd 启动；同时强行移除程序或阻止恢复服务启动不在自动恢复保证内。
- 辅助服务通过内核 `proc_pidinfo` 和 `IOKit` 读取进程启动时间、电源状态与 `SleepDisabled`，仅在切换睡眠开关或降级兜底时执行固定绝对路径的 `pmset`，IPC 输入不进入 shell。事件循环使用 `kqueue`：无活跃租约（包括 Tentacle 退出后）时无限期阻塞等待事件，不设置定时唤醒；同时通过 `EVFILT_VNODE` 监听二进制与 `.app` 目录变更，在升级替换或卸载 App 后自动恢复睡眠并由 `launchd` 拉起新版守护进程。App 启动时仅在 LaunchDaemon plist 变更时等待 BTM 收敛后安全重注册，并在 `closedDisplay` 已开启但服务处于 `notRegistered` 时自动恢复注册。构建使用与 App 相同的签名身份；不安装 sudoers 规则或全局密码豁免。

## 验证

```sh
# 纯策略/恢复测试，不需要 root，不修改系统电源设置
.build/host/tentacle-power --self-test

# 实际普通防休眠断言、释放、异常退出测试（隔离 Host）
python3 scripts/test-keep-awake.py
```

2026-11-30：macOS 构建、Go race 测试、真实普通防休眠断言生命周期、辅助服务恢复/租约/电源策略模拟测试，以及 Mac 中英文 UI 已检查。自动测试使用隔离 Host，禁止注册系统服务。尚未验收管理员实际批准、真实系统 `disablesleep` 写入/恢复、辅助服务真实崩溃重启和物理合盖后 Tailscale 连续在线；不得将模拟恢复测试描述为这些实测通过。

依据：本地 Apple SDK `ServiceManagement/SMAppService.h` 的注册/管理员批准/公证要求；[Apple IOKit 头文件（英文）](https://github.com/apple-oss-distributions/IOKitUser/blob/main/pwr_mgt.subproj/IOPMLib.h) 对普通防空闲休眠与合盖休眠的区分。源码里的 `--self-test` 只使用内存替身，不执行系统命令。
