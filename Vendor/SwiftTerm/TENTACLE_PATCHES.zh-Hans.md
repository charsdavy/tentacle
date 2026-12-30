# Tentacle 对 SwiftTerm 的本地补丁

[English](TENTACLE_PATCHES.md) · **简体中文** · [日本語](TENTACLE_PATCHES.ja.md)  |  [项目首页](../../README.zh-Hans.md)

基于 SwiftTerm 1.99.4。源码包和校验值见[第三方来源](../../THIRD_PARTY.zh-Hans.md)。

## 区分终端协议回复与用户输入

SwiftTerm 过去通过同一个委托回调传递解析器生成的回复和键盘、粘贴数据。将 OSC 颜色回复当成普通输入转发时，Shell 里会出现 `rgb:` 片段。Tentacle 为协议回复提供独立通道，只读查看者也能回应终端查询。

- `Sources/SwiftTerm/Terminal.swift` 新增 `TerminalDelegate.sendResponse(source:data:)`。默认实现调用 `send`，兼容原有使用方。所有 `Terminal.sendResponse` 重载都走新回调。鼠标数据与语义点击仍走 `send`，`sendUserInput` 保持原样。
- `Sources/SwiftTerm/Apple/TerminalViewDelegate.swift` 增加带默认实现的回复回调。
- `Sources/SwiftTerm/Mac/MacTerminalView.swift` 与 `iOS/iOSTerminalView.swift` 在主执行器上通过独立视图回调转发协议回复，包括异步剪贴板读取结果。

Tentacle 根据回调来源选择通道。仅支持的、长度受限的 CSI 和 OSC 颜色回复会作为 `terminal.reply` 发给当前连接所属的 PTY。键盘、粘贴、鼠标和焦点输入仍需写入租约。无法识别的回复不会被注入 Shell。其他 SwiftTerm 使用方可沿用默认行为。

`Packages/TentacleModules/Tests/MultiPlatformKitTests/TerminalReplyRoutingTests.swift` 使用真实 OSC 11 查询，再将相同回复字节作为用户输入提交，验证两条回调独立且鼠标事件仍是普通输入。Host 测试覆盖只读回复和写入权限。上游提供等价通道且迁移后回归测试通过时，才可移除此补丁。

## 精确获取距底部的行数

macOS 和 iOS 的「滚动到底部」按钮按行数控制显示和隐藏，使用不同阈值避免闪烁。

- `Sources/SwiftTerm/Apple/AppleTerminalView.swift` 增加只读属性 `public var linesFromBottom: Int`，由 `linesFromBottomLocked()` 实现。`!canScroll` 时（含备用屏幕）返回 0，否则返回 `max(0, maxScrollback - displayBuffer.yDisp)`。
- `Sources/SwiftTerm/iOS/iOSTerminalView.swift` 的 `updateScroller()` 在 `withTerminal` 中读取滚动指标，释放 `TerminalLock` 后再修改 `contentSize` 和 `contentOffset`，防止子类观察偏移变化时重复进入非递归锁。

`TerminalScrollToBottomTests.swift` 覆盖普通回滚、双向滚动、iOS 偏移观察和备用缓冲区切换，以及 `TerminalScrollToBottomState` 和 `TerminalView.linesFromBottom` 的行为。

## 按行滚动

普通缓冲区里，滚轮、触控板和单指拖动以行为单位滚动本地历史。精确输入以点计量。首行移动半个字符格就响应，之后每行扣除一个完整格。手势结束时，剩余距离达到 35% 仍计一行，提前响应的行不会回滚。传统滚轮按刻度计行。`scrollSensitivity` 设为 1.15，按住 Option 时 `fastScrollSensitivity` 的倍率为 5。惯性属于同一次手势。移动不足四分之一屏时，只要够一行也要滚动。

备用屏幕没有本地历史。应用启用鼠标跟踪且视图允许时，在指针位置发送滚轮按下事件。触控板和手指每累计一格高度发送一次，含惯性。应用决定每次滚动的行数。加速的传统滚轮事件最多发送六次按下，每个事件依照当前鼠标协议合并为一次输入写入。反向或切换鼠标报告、翻页键和本地滚动时清除余量。未启用鼠标报告的全屏应用继续使用 Page Up 和 Page Down。滚动不会生成可能调出命令历史的方向键。

`AppleTerminalView.swift` 共享备用屏幕路由和鼠标编码。`MacTerminalView.swift` 按行调用 `scrollUp` 或 `scrollDown`。`iOSTerminalView.swift` 支持单指拖动和连续指针滚动，同时保留双指原生滚动。`TerminalSurface.swift` 设置 macOS 灵敏度。`SwiftTermScrollTests` 覆盖这些输入方式、分数距离、惯性、Option 加速、鼠标报告和翻页回退。

## 滚动时复用快照行

渲染快照按屏幕位置保存行。过去移动一行就会重建整个可见区域的文字，使 Metal 的逐行缓存失效，在手机上开销尤其明显。

- `Sources/SwiftTerm/Apple/TerminalSnapshot.swift` 在缓冲区形状不变且 `firstRow` 变化时，随视口轮转缓存行。只复制边缘新出现的行，绘制前仍逐行核对标识和代次。
- `Sources/SwiftTerm/Apple/FrameDriver.swift` 与 `Apps/Tentacle.iOS/Info.plist` 请求屏幕最高刷新率，在 iPhone 上启用 ProMotion。
- `Packages/TentacleModules/Sources/TerminalUI/TerminalSurface.swift` 在同一把锁下读取 `canScroll` 和 `linesFromBottom`，延长空闲变暗计时器，避免逐帧创建 Task。

`TerminalSnapshotTests.scrollingReusesRowsInsteadOfCopyingTheViewport` 验证移动一行时最多复制新露出的一行，结果仍与缓冲区一致。`largeViewportJumpRefreshesCorrectly` 覆盖超出一屏的跳转。

## 让 iOS Metal 视图跟随可见区域

iOS 的 `TerminalView` 是 `UIScrollView`，滚动时 Metal 子视图的 frame 需要与 `bounds` 对齐。过去滚动事务会给每次位置更新附加约四分之一秒的动画，连续拖动会反复重启动画。移动中的网格与滚动视图的后备存储拷贝重叠，可能显示旧帧或未初始化的黑色区域，造成重行、缺字、黑条和空行。

`Sources/SwiftTerm/iOS/iOSTerminalView.swift` 禁止隐式位置和边界动画，在禁用动画的情况下固定 frame。Metal 启用时，`draw(_:)` 用不透明背景填满后备存储。半透明背景则保持清空，避免与 `layer.backgroundColor` 重叠混色。修改背景色会使缓存失效，局部刷新扩展为整个可见区域。网格不宽于视图时清除水平偏移。

`SwiftTermIOSScrollTests.repeatedScrollKeepsTheMetalSurfaceAndBackingStoreIntact` 在动画事务内调用 `scrollTo(row:)`，验证视图定位、无残留动画、`yDisp`、背景色变更、局部刷新、反色和半透明场景。

## 压缩 macOS 历史并保留活动终端

`TerminalView.compactScrollback()` 在终端锁内分组处理主屏历史，每批后让出执行权。可编辑网格和备用屏幕常驻内存。每组保存公共行和各行有差异的单元格范围，压缩后反而变大的组保持原样。`PackedCell` 仍在原存储区。行对象、代次、语义标记和图像都会保留。修改压缩行时仅恢复所属页，纯文本导出可使用临时副本。

`TerminalView.releaseDetachedRendererIfIdle()` 仅在视图脱离窗口且渲染循环停止后尝试获取渲染锁，并以零超时检查 GPU 信号量。资源繁忙时保留现有渲染表面。正常退出继续使用原同步流程。

`TerminalScrollToBottomTests.swift` 验证压缩单元格的一致性、与未压缩终端相同的重排结果、搜索、选择、滚动位置、跨视图分离的分段 OSC，以及繁忙或仍在窗口中的渲染器不会被释放。
