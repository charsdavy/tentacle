import Foundation
import OSLog
import MultiPlatformKit
import SwiftTerm
#if os(iOS)
import UIKit
public typealias PlatformView = UIView
#else
import AppKit
public typealias PlatformView = NSView
#endif

@MainActor public final class TerminalSurface: PlatformView, TerminalViewDelegate {
    // Match the Host's tmux history depth so terminal surfaces on both
    // platforms can scroll back through the full retained session history.
    private static let terminalOptions = TerminalOptions(scrollback: 50_000)
    // Orca's default terminal scroll sensitivity. Wheel and trackpad travel,
    // including inertia, is converted to rows and multiplied by this value.
    private static let macScrollSensitivity: CGFloat = 1.15
    // Orca's Option-scroll multiplier (`fastScrollSensitivity`).
    private static let macFastScrollSensitivity: CGFloat = 5
    // WCAG AA text contrast. TUIs frequently assume a dark palette and paint
    // white or other pale foregrounds, which become unreadable on our light
    // eye-care themes; SwiftTerm adjusts only the foregrounds that fall short.
    private static let minimumTextContrastRatio: CGFloat = 4.5
    public private(set) var scrollState = TerminalScrollToBottomState()
    public var isScrolledUp: Bool { scrollState.isVisible }
    public var onScrollStateChanged: ((TerminalScrollToBottomState) -> Void)?
    public var onPreviewRequest: ((TerminalPreviewRequest) -> Void)?
    private var idleDimTimer: Timer?
    private static let idleDimDelaySeconds: TimeInterval = {
        let components = TerminalScrollToBottomState.idleDimDelay.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }()
    private var wantsInitialFocus = false
    #if os(iOS)
    private var pendingScrollStateRefresh = false
    #endif

    public func scrollToTop() {
        #if os(iOS)
        if terminal.isDecelerating {
            terminal.setContentOffset(terminal.contentOffset, animated: false)
        }
        #endif
        terminal.scroll(toPosition: 0.0)
        refreshScrollState()
    }

    public func scrollToBottom() {
        #if os(iOS)
        if terminal.isDecelerating {
            terminal.setContentOffset(terminal.contentOffset, animated: false)
        }
        #endif
        terminal.scroll(toPosition: 1.0)
        resetScrollState()
        model.flushDeferredScrollbackSyncIfNeeded()
    }

    public func refreshScrollState() {
        #if os(iOS)
        pendingScrollStateRefresh = false
        #endif
        let metrics = terminal.scrollMetrics
        applyScrollMetrics(canScroll: metrics.canScroll, linesFromBottom: metrics.linesFromBottom)
    }

    #if os(iOS)
    private func scheduleScrollStateRefresh() {
        guard !pendingScrollStateRefresh else { return }
        pendingScrollStateRefresh = true
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self, self.pendingScrollStateRefresh else { return }
            self.pendingScrollStateRefresh = false
            self.refreshScrollState()
        }
    }
    #endif

    private func applyScrollMetrics(canScroll: Bool, linesFromBottom: Int) {
        let previous = scrollState
        let changed = scrollState.updateScroll(canScroll: canScroll, linesFromBottom: linesFromBottom)
        if !scrollState.isVisible {
            cancelIdleDimTimer()
        } else if changed && !scrollState.isDimmed {
            scheduleIdleDimTimer()
        }
        if !TerminalScrollToBottomState.shouldDeferScrollback(canScroll: canScroll, linesFromBottom: linesFromBottom) {
            model.flushDeferredScrollbackSyncIfNeeded()
        }
        notifyScrollStateIfPresentationChanged(from: previous)
    }

    /// Frames prepared after an eaten clear start with CSI 3 J. Feeding one
    /// while the reader is scrolled up would delete the lines on screen.
    private static func outputResetsScrollback(_ data: Data) -> Bool {
        data.starts(with: Data([0x1b, 0x5b, 0x33, 0x4a]))
    }

    private func noteLiveOutputReceived() {
        guard scrollState.isVisible, terminal.canScroll else { return }
        let previous = scrollState
        _ = scrollState.markOutputReceived()
        if scrollState.isVisible && !scrollState.isDimmed {
            scheduleIdleDimTimer()
        }
        notifyScrollStateIfPresentationChanged(from: previous)
    }

    private func resetScrollState() {
        #if os(iOS)
        pendingScrollStateRefresh = false
        #endif
        cancelIdleDimTimer()
        let previous = scrollState
        scrollState.reset()
        notifyScrollStateIfPresentationChanged(from: previous)
    }

    private func notifyScrollStateIfPresentationChanged(from previous: TerminalScrollToBottomState) {
        if previous.isVisible != scrollState.isVisible
            || previous.hasUnreadOutput != scrollState.hasUnreadOutput
            || previous.isDimmed != scrollState.isDimmed {
            onScrollStateChanged?(scrollState)
        }
    }

    private func scheduleIdleDimTimer() {
        // Scrolling changes the offset on every frame. Reusing the running
        // timer avoids allocating and cancelling a Task per frame; a new
        // movement only pushes the fire date out.
        if let timer = idleDimTimer {
            timer.fireDate = Date().addingTimeInterval(Self.idleDimDelaySeconds)
            return
        }
        idleDimTimer = Timer.scheduledTimer(
            withTimeInterval: Self.idleDimDelaySeconds,
            repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.idleDimTimer = nil
                if self.scrollState.markIdleDimmed() {
                    self.onScrollStateChanged?(self.scrollState)
                }
            }
        }
    }

    private func cancelIdleDimTimer() {
        idleDimTimer?.invalidate()
        idleDimTimer = nil
    }

    #if os(macOS)
    public let terminal: TerminalView = FocusAwareTerminalView(frame: .zero, options: TerminalSurface.terminalOptions)
    private var gridParking = TerminalGridParkingState()
    public var onFocus: (() -> Void)? {
        didSet { (terminal as? FocusAwareTerminalView)?.onFocus = onFocus }
    }
    public func updateDesktopGridParking(driver: TerminalLayoutDriver, remoteSize: (cols: Int, rows: Int)?) {
        switch gridParking.updateRemoteState(driver: driver, remoteSize: remoteSize) {
        case .park(let cols, let rows):
            terminal.resizeForReplay(cols: cols, rows: rows)
        case .unpark(let cols, let rows):
            terminal.resizeForReplay(cols: cols, rows: rows)
        case .none, .reportDesktopBaseline, .sendResize:
            break
        }
    }
    #else
    public let terminal: TerminalView = TentacleIOSTerminalView(frame: .zero, options: TerminalSurface.terminalOptions)
    private let horizontalScrollView = UIScrollView()
    private var remoteCols: Int?
    private var desktopAttached = false
    private var preferMobileFit = true
    public private(set) var targetColumns: Int = MobileTerminalLayout.minimumColumns
    public private(set) var viewportColumns: Int = MobileTerminalLayout.minimumColumns
    public var isHorizontallyScrollable: Bool {
        horizontalScrollView.contentSize.width > horizontalScrollView.bounds.width + 1
    }
    public var isInputAllowed: Bool {
        get { (terminal as? TentacleIOSTerminalView)?.isInputAllowed ?? true }
        set { (terminal as? TentacleIOSTerminalView)?.isInputAllowed = newValue }
    }
    public func updateMobileViewport(remoteCols: Int?, desktopAttached: Bool, preferMobileFit: Bool) {
        guard self.remoteCols != remoteCols
            || self.desktopAttached != desktopAttached
            || self.preferMobileFit != preferMobileFit else { return }
        let enabledMobileFit = !self.preferMobileFit && preferMobileFit
        self.remoteCols = remoteCols
        self.desktopAttached = desktopAttached
        self.preferMobileFit = preferMobileFit
        updateTerminalCanvasLayout()
        if enabledMobileFit {
            let rows = max(1, terminal.terminalDimensions.rows)
            model.resize(cols: viewportColumns, rows: rows)
        }
    }
    public func updateFont(_ font: UIFont) {
        terminal.font = font
        updateTerminalCanvasLayout()
    }
    public func fitFontSizeToWidth(currentFontSize: Double) -> Double {
        let viewportWidth = Double(horizontalScrollView.bounds.width > 0 ? horizontalScrollView.bounds.width : bounds.width)
        let cellWidth = Double(measuredCellWidth(for: terminal.font))
        return MobileTerminalLayout.fitFontSize(
            viewportWidth: viewportWidth,
            targetColumns: targetColumns,
            referenceCellWidth: cellWidth,
            referenceFontSize: currentFontSize
        )
    }
    #endif
    let attachments = AttachmentPanel()
    public func pasteClipboard() { attachments.paste() }
    #if os(iOS)
    public func attachmentMenu(_ presenter: UIViewController) -> UIMenu { attachments.menu(presenter) }
    #endif
    public let model: TerminalModel
    public private(set) var appliedTheme: TerminalTheme?
    public init(model: TerminalModel, theme: TerminalTheme? = nil) {
        self.model = model
        super.init(frame: .zero)
        model.attachSurface()
        attachments.surface = self
        attachments.textPaste = { [weak self] text in self?.reviewPaste(text) }
        #if os(macOS)
        (terminal as? FocusAwareTerminalView)?.panel = attachments
        terminal.registerForDraggedTypes([.fileURL])
        #else
        (terminal as? TentacleIOSTerminalView)?.panel = attachments
        terminal.addInteraction(UIDropInteraction(delegate: attachments))
        #endif
        terminal.terminalDelegate = self
        #if os(macOS)
        terminal.scrollSensitivity = Self.macScrollSensitivity
        terminal.fastScrollSensitivity = Self.macFastScrollSensitivity
        #endif
        #if os(iOS)
        horizontalScrollView.translatesAutoresizingMaskIntoConstraints = false
        horizontalScrollView.showsHorizontalScrollIndicator = true
        horizontalScrollView.showsVerticalScrollIndicator = false
        horizontalScrollView.alwaysBounceHorizontal = false
        horizontalScrollView.alwaysBounceVertical = false
        horizontalScrollView.isDirectionalLockEnabled = true
        horizontalScrollView.contentInsetAdjustmentBehavior = .never
        horizontalScrollView.backgroundColor = .clear
        addSubview(horizontalScrollView)
        NSLayoutConstraint.activate([
            horizontalScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            horizontalScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            horizontalScrollView.topAnchor.constraint(equalTo: topAnchor),
            horizontalScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        terminal.translatesAutoresizingMaskIntoConstraints = true
        terminal.allowMouseReporting = false
        terminal.keyboardAppearance = .default
        terminal.alwaysBounceVertical = true
        terminal.showsVerticalScrollIndicator = true
        terminal.showsHorizontalScrollIndicator = false
        terminal.indicatorStyle = .default
        terminal.contentInsetAdjustmentBehavior = .never
        (terminal as? TentacleIOSTerminalView)?.onScrollOffsetChanged = { [weak self] in
            self?.scheduleScrollStateRefresh()
        }
        horizontalScrollView.addSubview(terminal)
        #else
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor), terminal.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminal.topAnchor.constraint(equalTo: topAnchor), terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        #endif
        model.search = { [weak terminal] query, forward in
            Logger(subsystem: "com.tentacle", category: "terminal").info("[INTERACTION] terminal_search")
            guard let terminal else { return false }; if query.isEmpty { terminal.clearSearch(); return true }
            return forward ? terminal.findNext(query) : terminal.findPrevious(query)
        }
        model.output = { [weak self] data in
            guard let self else { return }
            if Self.outputResetsScrollback(data), self.model.isUserScrolling?() == true {
                self.model.deferAuthoritativeDisplay()
                self.noteLiveOutputReceived()
                return
            }
            self.terminal.feed(byteArray: Array(data)[...])
            if !data.isEmpty {
                self.noteLiveOutputReceived()
            }
        }
        model.scrollbackFrame = { [weak self] frame in
            self?.applyScrollbackFrame(frame)
        }
        model.scrollbackSnapshot = { [weak terminal] data in
            terminal?.feed(byteArray: Array(data)[...])
        }
        model.reset = { [weak self] in
            self?.terminal.feed(text: "\u{1b}c")
            self?.resetScrollState()
        }
        #if os(macOS)
        // Restored transcript history is only reachable through local scrollback;
        // do not let a TUI's mouse mode capture the wheel by default.
        model.onHistoryRestored = { [weak terminal] in terminal?.allowMouseReporting = false }
        #endif
        model.onReady = { [weak self] in self?.syncThemeWithHost() }
        model.isUserScrolling = { [weak self] in
            guard let self else { return false }
            let metrics = self.terminal.scrollMetrics
            return TerminalScrollToBottomState.shouldDeferScrollback(
                canScroll: metrics.canScroll,
                linesFromBottom: metrics.linesFromBottom
            )
        }
        if let theme {
            applyTheme(theme, notifyHost: false)
        }
    }

    /// Focus requests from a newly created terminal can arrive before the view
    /// is attached to a window. Retry until the window exists instead of losing
    /// the one-shot focus opportunity.
    public func requestInitialFocus() {
        wantsInitialFocus = true
        tryInitialFocus(attempt: 0)
    }

    #if os(macOS)
    /// A pane can lose selection while it waits for its window.
    public func cancelInitialFocus() {
        wantsInitialFocus = false
    }
    #endif

    private func tryInitialFocus(attempt: Int) {
        guard wantsInitialFocus else { return }
        #if os(macOS)
        if let window, window.makeFirstResponder(terminal) {
            wantsInitialFocus = false
            return
        }
        #else
        if terminal.window != nil, terminal.becomeFirstResponder() {
            wantsInitialFocus = false
            return
        }
        #endif
        guard attempt < 12 else {
            wantsInitialFocus = false
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.tryInitialFocus(attempt: attempt + 1)
        }
    }

    #if os(macOS)
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if wantsInitialFocus {
            tryInitialFocus(attempt: 0)
        }
    }
    #endif

    #if os(iOS)
    public override func layoutSubviews() {
        super.layoutSubviews()
        updateTerminalCanvasLayout()
    }

    private func measuredCellWidth(for font: UIFont) -> CGFloat {
        let rawWidth = ("W" as NSString).size(withAttributes: [.font: font]).width
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let effectiveScale = scale > 0 ? scale : 2.0
        return max(1, (rawWidth * effectiveScale).rounded() / effectiveScale)
    }

    private func updateTerminalCanvasLayout() {
        let viewportSize = horizontalScrollView.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        let cellWidth = measuredCellWidth(for: terminal.font)
        let visibleCols = max(
            MobileTerminalLayout.minimumColumns,
            min(MobileTerminalLayout.maximumColumns, Int(floor(Double(viewportSize.width) / Double(cellWidth))))
        )
        viewportColumns = visibleCols
        let resolvedCols = MobileTerminalLayout.targetColumns(
            viewportWidth: Double(viewportSize.width),
            cellWidth: Double(cellWidth),
            remoteCols: remoteCols,
            desktopAttached: desktopAttached,
            preferMobileFit: preferMobileFit
        )
        targetColumns = resolvedCols
        let canvasWidth = CGFloat(
            MobileTerminalLayout.canvasWidth(
                viewportWidth: Double(viewportSize.width),
                cellWidth: Double(cellWidth),
                targetColumns: resolvedCols
            )
        )
        let targetFrame = CGRect(x: 0, y: 0, width: canvasWidth, height: viewportSize.height)
        if terminal.frame != targetFrame {
            terminal.frame = targetFrame
        }
        let targetContentSize = CGSize(width: canvasWidth, height: viewportSize.height)
        if horizontalScrollView.contentSize != targetContentSize {
            horizontalScrollView.contentSize = targetContentSize
        }
        let allowHorizontalScroll = canvasWidth > viewportSize.width + 1
        if horizontalScrollView.isScrollEnabled != allowHorizontalScroll {
            horizontalScrollView.isScrollEnabled = allowHorizontalScroll
        }
        let maxOffsetX = max(0, canvasWidth - viewportSize.width)
        if horizontalScrollView.contentOffset.x > maxOffsetX {
            horizontalScrollView.contentOffset.x = maxOffsetX
        }
    }
    #endif

    public func close() {
        attachments.cancel()
        #if os(iOS)
        pendingScrollStateRefresh = false
        #endif
        onScrollStateChanged = nil
        onPreviewRequest = nil
        #if os(macOS)
        onFocus = nil
        #endif
        cancelIdleDimTimer()
        Self.closeWhenMetalIsIdle(terminal, remainingAttempts: 20)
    }

    private static func closeWhenMetalIsIdle(_ terminal: TerminalView, remainingAttempts: Int) {
        guard !terminal.updateUiClosed(), remainingAttempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { @MainActor in
            closeWhenMetalIsIdle(terminal, remainingAttempts: remainingAttempts - 1)
        }
    }

    public func applyTheme(_ theme: TerminalTheme, notifyHost: Bool = true) {
        let hadPrevious = appliedTheme != nil
        guard appliedTheme != theme else { return }
        appliedTheme = theme
        terminal.nativeBackgroundColor = theme.background.platformColor
        terminal.nativeForegroundColor = theme.foreground.platformColor
        terminal.caretColor = theme.caret.platformColor
        terminal.minimumContrastRatio = Self.minimumTextContrastRatio
        terminal.installColors(theme.swiftTermPalette)
        #if os(iOS)
        let indicatorStyle: UIScrollView.IndicatorStyle = theme.isDark ? .white : .black
        terminal.indicatorStyle = indicatorStyle
        horizontalScrollView.indicatorStyle = indicatorStyle
        #endif
        // Without an intermediate tmux server, never push unsolicited OSC 10/11
        // reports into the shell's stdin. Solicited OSC 10/11 queries are answered
        // directly via SwiftTerm's sendResponse delegate, and apps opting into DEC
        // Mode 2031 receive live theme updates through updateColorScheme below.
        terminal.updateColorScheme(theme.colorScheme, notify: notifyHost && hadPrevious)
    }

    public func syncThemeWithHost() {
        guard let theme = appliedTheme else { return }
        terminal.updateColorScheme(theme.colorScheme, notify: true)
    }

    private func applyScrollbackFrame(_ frame: TerminalScrollbackFrame) {
        let metrics = terminal.scrollMetrics
        let linesAboveBottom = metrics.canScroll ? metrics.linesFromBottom : 0
        let target = terminal.terminalDimensions
        let source = (cols: frame.cols ?? 0, rows: frame.rows ?? 0)
        let replayAtSource = source.cols > 0 && source.rows > 0
            && (source.cols != target.cols || source.rows != target.rows)
        if replayAtSource {
            terminal.resizeForReplay(cols: source.cols, rows: source.rows)
        }
        terminal.feed(byteArray: Array(frame.data)[...])
        if replayAtSource {
            terminal.resizeForReplay(cols: target.cols, rows: target.rows)
        }
        // A snapshot that arrives while the reader is off the bottom must not
        // yank the viewport. CSI 3 J already replaced the buffer; put the same
        // distance from the new bottom back on screen.
        terminal.scroll(toPosition: 1.0)
        if linesAboveBottom > 0 {
            terminal.scrollUp(lines: linesAboveBottom)
        }
        refreshScrollState()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        #if os(iOS)
        let reportedCols = preferMobileFit ? viewportColumns : newCols
        model.resize(cols: reportedCols, rows: newRows)
        #else
        switch gridParking.handleWindowSizeChanged(cols: newCols, rows: newRows) {
        case .reportDesktopBaseline(let cols, let rows):
            model.reportDesktopBaseline(cols: cols, rows: rows)
            if let parked = gridParking.parkedGrid {
                terminal.resizeForReplay(cols: parked.cols, rows: parked.rows)
            }
        case .sendResize(let cols, let rows):
            model.resize(cols: cols, rows: rows)
        case .none, .park, .unpark:
            break
        }
        #endif
        refreshScrollState()
    }
    public func send(source: TerminalView, data: ArraySlice<UInt8>) { model.input(Data(data)) }
    public func sendResponse(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Data(data)
        if TerminalProtocolReply.isSupported(bytes) { model.protocolReply(bytes) }
    }
    public func setTerminalTitle(source: TerminalView, title: String) { Logger(subsystem: "com.tentacle", category: "terminal").info("[INTERACTION] terminal_metadata"); model.title = String(title.prefix(256)) }
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory else { return }
        let path = directory.hasPrefix("file:") ? URL(string: directory)?.path : directory
        if let path, path.hasPrefix("/") { model.updateCurrentDirectory(path) }
    }
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        refreshScrollState()
    }
    public func scrolled(source: TerminalView, position: Double) {
        refreshScrollState()
    }
    public func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        let preview = TerminalLinkResolver.resolve(request, cwd: model.currentDirectory)
        if let onPreviewRequest {
            onPreviewRequest(preview)
            return
        }
        guard case .web(let url) = preview.target else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }
    public func clipboardRead(source: TerminalView) -> Data? { nil }
    public func clipboardCopy(source: TerminalView, content: Data) {
        // OSC 52 is remote output, including background sessions and replay.
        // Only explicit user copy actions may change the general pasteboard.
    }
}

#if os(macOS)
/// Observe pane selection and activate Metal GPU rendering once attached to a window.
private final class FocusAwareTerminalView: TerminalView {
    weak var panel: AttachmentPanel?
    override func paste(_ sender: Any) { panel?.paste() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        wantsLayer = true
        layer?.borderColor = (panel?.surface?.appliedTheme?.accent.platformColor ?? .controlAccentColor).cgColor
        layer?.borderWidth = 2
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { layer?.borderWidth = 0 }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        onFocus?()
        window?.makeFirstResponder(self)
        panel?.start(urls.map { TerminalAttachment(url: $0) })
        return true
    }
    var onFocus: (() -> Void)?
    private var windowTask: Task<Void, Never>?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        #if canImport(MetalKit)
        windowTask?.cancel()
        windowTask = nil
        if window != nil {
            if !isUsingMetalRenderer, ProcessInfo.processInfo.environment["SWIFTTERM_METAL"] != "0" {
                try? setUseMetal(true)
            }
            // Reattaching a window can reflow the entire scrollback.
            windowTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                await self?.compactScrollback()
            }
        } else {
            // A detached tab still parses live bytes and answers terminal queries.
            // Only the renderer can be replaced without losing local state.
            windowTask = Task { [weak self] in
                for _ in 0..<10 {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    guard let self, self.window == nil else { return }
                    if self.releaseDetachedRendererIfIdle() { break }
                }
                await self?.compactScrollback()
            }
        }
        #endif
    }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        onFocus?()
        super.rightMouseDown(with: event)
    }
}
#else
/// Gate software keyboard focus, activate Metal GPU rendering, and report scrollback offset changes reliably.
private final class TentacleIOSTerminalView: TerminalView {
    weak var panel: AttachmentPanel?
    override func paste(_ sender: Any?) { panel?.paste() }
    var isInputAllowed: Bool = true
    var onScrollOffsetChanged: (() -> Void)?
    private var hasAttemptedMetal = false

    override var canBecomeFirstResponder: Bool {
        isInputAllowed
    }

    override var contentOffset: CGPoint {
        didSet {
            if abs(oldValue.y - contentOffset.y) > 0.5 {
                onScrollOffsetChanged?()
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        enableMetalIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        enableMetalIfReady()
    }

    private func enableMetalIfReady() {
        #if canImport(MetalKit)
        guard !hasAttemptedMetal, !isUsingMetalRenderer,
              window != nil, bounds.width > 0, bounds.height > 0,
              ProcessInfo.processInfo.environment["SWIFTTERM_METAL"] != "0" else { return }
        hasAttemptedMetal = true
        try? setUseMetal(true)
        #endif
    }
}
#endif
