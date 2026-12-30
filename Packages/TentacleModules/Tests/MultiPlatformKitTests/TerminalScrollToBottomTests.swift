import Foundation
import Testing
import ConnectAPI
import TerminalAPI
@testable import MultiPlatformKit
@testable import SwiftTerm
@testable import TerminalUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Suite struct TerminalScrollToBottomStateTests {
    @Test func hysteresisPreventsFlickerNearBottom() {
        var state = TerminalScrollToBottomState()
        #expect(!state.isVisible)
        #expect(!state.hasUnreadOutput)
        #expect(!state.isDimmed)

        // Small upward scrolls below show threshold (4 lines) keep the button hidden.
        state.updateScroll(canScroll: true, linesFromBottom: 1)
        #expect(!state.isVisible)
        state.updateScroll(canScroll: true, linesFromBottom: 3)
        #expect(!state.isVisible)

        // Reaching show threshold reveals the button.
        state.updateScroll(canScroll: true, linesFromBottom: 4)
        #expect(state.isVisible)
        #expect(!state.isDimmed)

        // Scrolling partway back to 2 lines keeps the button visible (above hide threshold 1).
        state.updateScroll(canScroll: true, linesFromBottom: 2)
        #expect(state.isVisible)

        // Reaching hide threshold (<= 1 line) hides immediately.
        state.updateScroll(canScroll: true, linesFromBottom: 1)
        #expect(!state.isVisible)
        #expect(!state.hasUnreadOutput)
        #expect(!state.isDimmed)
    }

    @Test func unreadOutputIndicatorOnlyActivatesWhileScrolledUpAndClearsAtBottom() {
        var state = TerminalScrollToBottomState()

        // Output while at bottom never reveals the button or lights the dot.
        let outputAtBottom = state.markOutputReceived()
        #expect(!outputAtBottom)
        #expect(!state.isVisible)
        #expect(!state.hasUnreadOutput)

        // Scroll up past threshold -> visible, no unread output yet.
        state.updateScroll(canScroll: true, linesFromBottom: 10)
        #expect(state.isVisible)
        #expect(!state.hasUnreadOutput)

        // Idle dim activates after inactivity, then live output wakes and lights the dot.
        let dimmed1 = state.markIdleDimmed()
        #expect(dimmed1)
        #expect(state.isDimmed)
        let outputWhileUp = state.markOutputReceived()
        #expect(outputWhileUp)
        #expect(state.hasUnreadOutput)
        #expect(!state.isDimmed)

        // Re-dimming after idle keeps the unread dot active.
        let dimmed2 = state.markIdleDimmed()
        #expect(dimmed2)
        #expect(state.isDimmed)
        #expect(state.hasUnreadOutput)

        // Returning to bottom clears both visibility and unread dot.
        state.updateScroll(canScroll: true, linesFromBottom: 0)
        #expect(!state.isVisible)
        #expect(!state.hasUnreadOutput)
        #expect(!state.isDimmed)
    }

    @Test func nonScrollableOrAlternateScreenForcesImmediateHide() {
        var state = TerminalScrollToBottomState()
        state.updateScroll(canScroll: true, linesFromBottom: 20)
        state.markOutputReceived()
        #expect(state.isVisible)
        #expect(state.hasUnreadOutput)

        // Entering alternate buffer (canScroll == false) hides immediately even if linesFromBottom was stale.
        state.updateScroll(canScroll: false, linesFromBottom: 20)
        #expect(!state.isVisible)
        #expect(!state.hasUnreadOutput)
        #expect(!state.isDimmed)
        #expect(state.linesFromBottom == 0)
    }

    @Test func idleDimWakesOnScrollMovementAndIgnoresUnchangedMetrics() {
        var state = TerminalScrollToBottomState()
        state.updateScroll(canScroll: true, linesFromBottom: 12)
        let dimmed = state.markIdleDimmed()
        #expect(dimmed)
        #expect(state.isDimmed)

        // Repeated update with identical scroll distance should not wake from idle dim.
        let changedSame = state.updateScroll(canScroll: true, linesFromBottom: 12)
        #expect(!changedSame)
        #expect(state.isDimmed)

        // Actual scroll movement wakes from idle dim.
        let changedMoved = state.updateScroll(canScroll: true, linesFromBottom: 15)
        #expect(changedMoved)
        #expect(!state.isDimmed)

        // Explicit reset clears everything.
        state.markOutputReceived()
        let didReset = state.reset()
        #expect(didReset)
        #expect(!state.isVisible)
        #expect(!state.hasUnreadOutput)
        #expect(!state.isDimmed)
        #expect(state.linesFromBottom == 0)
    }

    @Test func snapshotDeferralStartsAtTheFirstLineOffTheBottom() {
        #expect(!TerminalScrollToBottomState.shouldDeferScrollback(canScroll: true, linesFromBottom: 0))
        #expect(TerminalScrollToBottomState.shouldDeferScrollback(canScroll: true, linesFromBottom: 1))
        #expect(TerminalScrollToBottomState.shouldDeferScrollback(canScroll: true, linesFromBottom: 8))
        #expect(!TerminalScrollToBottomState.shouldDeferScrollback(canScroll: false, linesFromBottom: 4))
    }
}

#if os(macOS)
@MainActor
@Suite(.serialized) struct TerminalSurfaceScrollToBottomTests {
    private func makeHostedSurface() -> (window: NSWindow, model: TerminalModel, surface: TerminalSurface) {
        let connection = HostConnection(hostId: "scroll-test", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "scroll-test")
        let surface = TerminalSurface(model: model, theme: .dark)
        surface.frame = NSRect(x: 0, y: 0, width: 640, height: 300)

        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 640, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        return (window, model, surface)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    @Test func compactedHistoryPreservesPackedCellsAndReflow() async throws {
        let (window, model, surface) = makeHostedSurface()
        defer { surface.close(); window.close() }
        let view = surface.terminal
        let styled = "\u{1b}[1;38;2;13;55;201m历史👩🏽‍💻e\u{301}\u{1b}[0m"
        let link = "\u{1b}]8;;https://example.com\u{7}link\u{1b}]8;;\u{7}"
        let seed = (0..<220).map { "\($0) \(styled) \(link) \(String(repeating: "字", count: 50))\r\n" }.joined()
        model.output?(Data(seed.utf8))
        try #require(await waitUntil { view.canScroll })
        view.scrollUp(lines: 20)
        let before = view.getBufferAsData()
        let first = try #require(view.withTerminal { $0.getScrollInvariantLine(row: 0) })
        func cells() -> [PackedCell] {
            view.withTerminal { terminal in
                let buffer = terminal.normalBuffer
                return (0..<buffer.lines.count).flatMap { row in
                    let line = buffer.lines[row]
                    return (0..<line.count).map { line.packedCell(at: $0) }
                }
            }
        }
        let original = cells()
        await view.compactScrollback()
        #expect(view.linesFromBottom == 20)
        #expect(view.getBufferAsData() == before)
        #expect(view.withTerminal { $0.getScrollInvariantLine(row: 0) === first && first.isHistoryCompressed })
        #expect(cells() == original)

        // Reflow mutates and reuses lines. Compare to an uncompacted view.
        let (otherWindow, otherModel, control) = makeHostedSurface()
        defer { control.close(); otherWindow.close() }
        otherModel.output?(Data(seed.utf8))
        try #require(await waitUntil { control.terminal.getBufferAsData() == before })
        control.terminal.scrollUp(lines: 20)
        await view.compactScrollback()
        for terminal in [view, control.terminal] {
            terminal.resizeForReplay(cols: 42, rows: 12)
            terminal.resizeForReplay(cols: 91, rows: 22)
            terminal.feed(text: "after resize\r\n")
        }
        #expect(view.getBufferAsData() == control.terminal.getBufferAsData())
        #expect(view.linesFromBottom == control.terminal.linesFromBottom)
    }

    @Test func searchSelectionAndScrollPositionSurviveDetaching() async throws {
        let (window, model, surface) = makeHostedSurface()
        defer { surface.close(); window.close() }
        let view = surface.terminal
        let seed = (0..<300).map { "row-\($0)-end\r\n" }.joined()
        model.output?(Data(seed.utf8))
        try #require(await waitUntil { view.canScroll })
        try #require(view.findNext("row-80-end"))
        try #require(view.getSelection() == "row-80-end")
        let offset = view.linesFromBottom
        try #require(offset > 0)
        window.contentView = nil
        try #require(await waitUntil {
            view.withTerminal { $0.getScrollInvariantLine(row: 80)?.isHistoryCompressed == true }
        })
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        #expect(view.linesFromBottom == offset)
        #expect(view.getSelection() == "row-80-end")
        #expect(view.findNext("row-170-end"))
        #expect(view.getSelection() == "row-170-end")
    }

    @Test func optionalRendererCleanupSkipsBusyStateAndAttachedViews() {
        let lock = Locked(7)
        lock.withLock { _ in
            #expect(lock.tryWithLock { $0 } == nil)
        }
        #expect(lock.tryWithLock { $0 } == 7)
        let (window, _, surface) = makeHostedSurface()
        defer { surface.close(); window.close() }
        let before = surface.terminal.isUsingMetalRenderer
        #expect(!surface.terminal.releaseDetachedRendererIfIdle())
        #expect(before == surface.terminal.isUsingMetalRenderer)
    }

    @Test func detachedTerminalFinishesSplitControlSequenceAndKeepsHistory() async throws {
        let (window, model, surface) = makeHostedSurface()
        defer { surface.close(); window.close() }
        let view = surface.terminal
        let parser = try #require(view.terminal)
        let metal = view.isUsingMetalRenderer
        model.output?(Data((String(repeating: "retained\r\n", count: 300) + "\u{1b}]2;part").utf8))
        try #require(await waitUntil { view.canScroll })
        window.contentView = nil
        try #require(await waitUntil {
            !view.isUsingMetalRenderer && view.withTerminal { $0.getScrollInvariantLine(row: 0)?.isHistoryCompressed == true }
        })
        model.output?(Data("ial-title\u{7}background-output".utf8))
        try #require(await waitUntil { model.title == "partial-title" })
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        #expect(view.terminal === parser)
        #expect(view.isUsingMetalRenderer == metal)
        #expect(bufferContains(surface, "retained"))
        #expect(bufferContains(surface, "background-output"))
    }

    @Test func scrollUpUnreadOutputScrollToBottomAndAlternateScreen() async {
        let (window, model, surface) = makeHostedSurface()
        defer {
            surface.close()
            window.close()
        }

        // Seed enough output to guarantee scrollback rows.
        let seed = (1...120).map { "line-\($0)\r\n" }.joined()
        model.scrollbackSnapshot?(Data(seed.utf8))

        let hasScrollback = await waitUntil { surface.terminal.canScroll }
        #expect(hasScrollback)
        surface.refreshScrollState()
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!surface.scrollState.isVisible)

        // Scroll up 2 lines (below show threshold) -> stays hidden.
        surface.terminal.scrollUp(lines: 2)
        #expect(surface.terminal.linesFromBottom == 2)
        #expect(!surface.scrollState.isVisible)

        // Scroll up 6 more lines (8 from bottom) -> appears.
        surface.terminal.scrollUp(lines: 6)
        #expect(surface.terminal.linesFromBottom == 8)
        #expect(surface.scrollState.isVisible)
        #expect(!surface.scrollState.hasUnreadOutput)

        // Live output while scrolled up turns on unread dot.
        model.output?(Data("live-update\r\n".utf8))
        #expect(surface.scrollState.isVisible)
        #expect(surface.scrollState.hasUnreadOutput)

        // Scrolling down to 2 lines from bottom keeps the button visible (hysteresis).
        let downToTwo = max(0, surface.terminal.linesFromBottom - 2)
        surface.terminal.scrollDown(lines: downToTwo)
        #expect(surface.terminal.linesFromBottom == 2)
        #expect(surface.scrollState.isVisible)

        // Tapping scroll-to-bottom pins back to bottom and clears unread dot.
        surface.scrollToBottom()
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!surface.scrollState.isVisible)
        #expect(!surface.scrollState.hasUnreadOutput)

        // Scroll up again, then enter alternate screen -> hides immediately.
        surface.terminal.scrollUp(lines: 10)
        #expect(surface.scrollState.isVisible)
        model.output?(Data("\u{1b}[?1049h".utf8))
        let enteredAlt = await waitUntil { !surface.terminal.canScroll }
        #expect(enteredAlt)
        surface.refreshScrollState()
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!surface.scrollState.isVisible)
        #expect(!surface.scrollState.hasUnreadOutput)
    }

    @Test func authoritativeScrollbackKeepsHistoryAboveVisibleRowZero() async {
        final class NoopTerminalDelegate: TerminalDelegate {
            func send(source: Terminal, data: ArraySlice<UInt8>) {}
        }
        let terminal = Terminal(delegate: NoopTerminalDelegate(), options: TerminalOptions(cols: 80, rows: 10, scrollback: 1000))
        let snapshot = "\u{1b}[3J\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J"
            + "hist-line-1\r\nhist-line-2\r\n\u{1b}[2S\u{1b}[0m\u{1b}[H\u{1b}[2J"
            + "\u{1b}[1;1Halice@Mac ~ % \u{1b}[0m\u{1b}[1;15H"
        terminal.feed(text: snapshot)

        let row0 = terminal.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        let row1 = terminal.getLine(row: 1)?.translateToString(trimRight: true) ?? ""
        #expect(row0 == "alice@Mac ~ % ")
        #expect(row1.isEmpty)
        let cursor = terminal.getCursorLocation()
        #expect(cursor.x == 14)
        #expect(cursor.y == 0)

        let hist0 = terminal.getScrollInvariantLine(row: 0)?.translateToString(trimRight: true) ?? ""
        let hist1 = terminal.getScrollInvariantLine(row: 1)?.translateToString(trimRight: true) ?? ""
        let visible0 = terminal.getScrollInvariantLine(row: 2)?.translateToString(trimRight: true) ?? ""
        #expect(hist0 == "hist-line-1")
        #expect(hist1 == "hist-line-2")
        #expect(visible0 == "alice@Mac ~ % ")
    }

    @Test func transcriptSeedSurvivesVisibleScreenRepaint() async {
        let (window, model, surface) = makeHostedSurface()
        defer {
            surface.close()
            window.close()
        }

        var seed = ""
        for index in 1...100 {
            seed += String(format: "history-%03d\r\n", index)
        }
        seed += "\u{1b}[23S"
        model.output?(Data(seed.utf8))

        let hasScrollback = await waitUntil { surface.terminal.canScroll }
        #expect(hasScrollback)

        // tmux attach repaints the visible screen with ED2 only; restored history
        // above row zero must survive.
        model.output?(Data("\u{1b}[H\u{1b}[2Jvisible-screen".utf8))
        let terminal = surface.terminal.terminal!
        let history = terminal.getScrollInvariantLine(row: 0)?.translateToString(trimRight: true) ?? ""
        #expect(history == "history-001")
    }

    @Test func tallHistoryReplayKeepsTheOldestLine() {
        final class NoopTerminalDelegate: TerminalDelegate {
            func send(source: Terminal, data: ArraySlice<UInt8>) {}
        }
        let rows = 10
        let terminal = Terminal(delegate: NoopTerminalDelegate(), options: TerminalOptions(cols: 40, rows: rows, scrollback: 1000))
        var payload = "\u{1b}[3J\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J"
        for index in 1...40 {
            payload += String(format: "hist-%03d\r\n", index)
        }
        payload += "\u{1b}[\(rows - 1)S\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[1;1Hprompt\u{1b}[0m"
        terminal.feed(text: payload)

        let oldest = terminal.getScrollInvariantLine(row: 0)?.translateToString(trimRight: true) ?? ""
        let visible = terminal.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        #expect(oldest == "hist-001")
        #expect(visible == "prompt")
    }

    @Test func oneLineScrollKeepsHistoryWhenAuthoritativeSnapshotArrives() async throws {
        let (window, model, surface) = makeHostedSurface()
        defer {
            surface.close()
            window.close()
        }

        var seed = ""
        for index in 1...80 {
            seed += String(format: "history-%03d\r\n", index)
        }
        model.output?(Data(seed.utf8))
        let hasScrollback = await waitUntil { surface.terminal.canScroll }
        #expect(hasScrollback)

        surface.terminal.scrollUp(lines: 1)
        #expect(surface.terminal.linesFromBottom == 1)

        try receiveScrollback(model, text: "\u{1b}[3J\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[1;1Hwiped\u{1b}[0m")
        #expect(bufferContains(surface, "history-001"))
        #expect(!bufferContains(surface, "wiped"))
        #expect(surface.terminal.linesFromBottom == 1)
        #expect(model.hasDeferredScrollbackSync)

        surface.scrollToBottom()
        #expect(surface.terminal.linesFromBottom == 0)
        try receiveScrollback(model, text: "\u{1b}[3J\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[1;1Honly-prompt\u{1b}[0m")
        #expect(bufferContains(surface, "only-prompt"))
        #expect(!bufferContains(surface, "history-001"))
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!model.hasDeferredScrollbackSync)
    }

    @Test func preciseTrackpadMovesAtHalfACellAndCommitsTheRemainder() async {
        let (window, _, surface) = makeHostedSurface()
        defer {
            surface.close()
            window.close()
        }
        let seed = (1...80).map { "line-\($0)\r\n" }.joined()
        surface.terminal.feed(text: seed)
        let ready = await waitUntil { surface.terminal.canScroll }
        #expect(ready)
        let view = surface.terminal
        view.scrollSensitivity = 1
        let lineDistance = view.cellDimension.height > 1 ? view.cellDimension.height : 1
        let lead = lineDistance * LineScrollQuantizer.leadFraction
        // `floor(lead - 0.001) + 1` can still sit under `lead` when the cell
        // height's half is a fraction of a point above an integer.
        let below = Int32(floor(lead - 0.001))
        let rest = max(Int32(1), Int32((lead - CGFloat(below)).rounded(.up)))
        let commitPixels = Int32(floor(lineDistance * 0.4))
        #expect(below >= 1)
        #expect(CGFloat(below) < lead)
        #expect(CGFloat(below) + CGFloat(rest) >= lead)
        #expect(CGFloat(commitPixels) >= lineDistance * LineScrollQuantizer.commitFraction)
        #expect(CGFloat(commitPixels) < lead)

        guard let partial = Self.preciseWheel(pixels: below),
              let completing = Self.preciseWheel(pixels: rest),
              let begin = Self.preciseWheel(pixels: 0, scrollPhase: Int64(NSEvent.Phase.began.rawValue)),
              let ending = Self.preciseWheel(pixels: commitPixels, scrollPhase: Int64(NSEvent.Phase.ended.rawValue)) else {
            Issue.record("could not synthesize precise scroll wheel events")
            return
        }
        view.scrollWheel(with: partial)
        #expect(view.linesFromBottom == 0)
        view.scrollWheel(with: completing)
        #expect(view.linesFromBottom == 1)

        // The half-cell lead leaves a debt in that gesture. A new gesture
        // starts at `.began`, which drops the debt instead of reversing it.
        view.scrollWheel(with: begin)
        view.scroll(toPosition: 1)
        #expect(view.linesFromBottom == 0)
        view.scrollWheel(with: ending)
        #expect(view.linesFromBottom == 1)
    }

    private static func preciseWheel(pixels: Int32, scrollPhase: Int64 = 0) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0) else {
            return nil
        }
        cg.location = CGPoint(x: 10, y: 10)
        if scrollPhase != 0 {
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: cgScrollPhase(from: scrollPhase))
        }
        return NSEvent(cgEvent: cg)
    }

    /// `NSEvent.Phase` and the CG scroll-phase field do not share values.
    /// began stays 1; changed, ended, and cancelled are CG 2, 4, and 8.
    private static func cgScrollPhase(from nsPhase: Int64) -> Int64 {
        switch nsPhase {
        case 1: return 1
        case 4: return 2
        case 8: return 4
        case 16: return 8
        default: return nsPhase
        }
    }

    private func receiveScrollback(_ model: TerminalModel, text: String) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "type": "scrollback",
            "data": Data(text.utf8).base64EncodedString(),
            "more": false,
        ])
        try model.handle(JSONDecoder().decode(TerminalAPI.TerminalEvent.self, from: data))
    }

    private func bufferContains(_ surface: TerminalSurface, _ needle: String) -> Bool {
        guard let terminal = surface.terminal.terminal else { return false }
        var row = 0
        while let line = terminal.getScrollInvariantLine(row: row) {
            if line.translateToString(trimRight: true).contains(needle) {
                return true
            }
            row += 1
            if row > 5000 { break }
        }
        return false
    }
}
#else
private final class ObservingIOSTerminalView: TerminalView {
    var observedOffsetChanges = 0
    var lastObservedCanScroll = false
    var lastObservedLinesFromBottom = 0

    override var contentOffset: CGPoint {
        didSet {
            if abs(oldValue.y - contentOffset.y) > 0.5 {
                observedOffsetChanges += 1
                // Querying lock-backed APIs synchronously inside contentOffset.didSet
                // must not re-enter TerminalLock during updateScroller().
                lastObservedCanScroll = canScroll
                lastObservedLinesFromBottom = linesFromBottom
            }
        }
    }
}

@MainActor
@Suite(.serialized) struct IOSTerminalSurfaceScrollToBottomTests {
    private func makeHostedSurface() -> (window: UIWindow, model: TerminalModel, surface: TerminalSurface) {
        let connection = HostConnection(hostId: "scroll-test-ios", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "scroll-test-ios")
        let surface = TerminalSurface(model: model, theme: .dark)
        surface.frame = CGRect(x: 0, y: 0, width: 390, height: 480)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 480))
        window.addSubview(surface)
        window.isHidden = false
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        surface.terminal.layoutIfNeeded()
        return (window, model, surface)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    @Test func updateScrollerDoesNotReenterTerminalLockWhenObservingContentOffset() async {
        let terminal = ObservingIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 480))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 480))
        window.addSubview(terminal)
        window.isHidden = false
        terminal.layoutIfNeeded()
        defer {
            _ = terminal.updateUiClosed()
            terminal.removeFromSuperview()
            window.isHidden = true
        }

        let seed = (1...120).map { "line-\($0)\r\n" }.joined()
        terminal.feed(byteArray: Array(seed.utf8)[...])
        let hasScrollback = await waitUntil { terminal.canScroll }
        #expect(hasScrollback)

        // Force updateScroller() to move contentOffset while exercising the exact
        // path that previously crashed on non-recursive TerminalLock re-entry.
        terminal.contentOffset = .zero
        terminal.updateScroller()
        #expect(terminal.observedOffsetChanges > 0)
        #expect(terminal.lastObservedCanScroll)
        #expect(terminal.lastObservedLinesFromBottom == 0)
    }

    @Test func iOSSurfaceScrollFlowUnreadOutputAndAlternateScreen() async {
        let (window, model, surface) = makeHostedSurface()
        defer {
            surface.close()
            surface.removeFromSuperview()
            window.isHidden = true
        }

        let seed = (1...120).map { "line-\($0)\r\n" }.joined()
        model.scrollbackSnapshot?(Data(seed.utf8))

        let hasScrollback = await waitUntil { surface.terminal.canScroll }
        #expect(hasScrollback)
        surface.terminal.updateScroller()
        surface.refreshScrollState()
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!surface.scrollState.isVisible)

        // Scroll up 2 lines (below show threshold) -> stays hidden.
        surface.terminal.scrollUp(lines: 2)
        surface.terminal.updateScroller()
        #expect(surface.terminal.linesFromBottom == 2)
        #expect(!surface.scrollState.isVisible)

        // Scroll up 6 more lines (8 from bottom) -> appears.
        surface.terminal.scrollUp(lines: 6)
        surface.terminal.updateScroller()
        #expect(surface.terminal.linesFromBottom == 8)
        #expect(surface.scrollState.isVisible)
        #expect(!surface.scrollState.hasUnreadOutput)

        // Live output while scrolled up turns on unread dot without crashing on updateScroller().
        model.output?(Data("live-update\r\n".utf8))
        surface.terminal.updateScroller()
        #expect(surface.scrollState.isVisible)
        #expect(surface.scrollState.hasUnreadOutput)

        // Tapping scroll-to-bottom pins back to bottom and clears unread dot (and stays hidden after async turn).
        surface.scrollToBottom()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!surface.scrollState.isVisible)
        #expect(!surface.scrollState.hasUnreadOutput)

        // Direct contentOffset return to bottom (without scrollToBottom / delegate callback)
        // must still refresh scrollState via the coalesced contentOffset observer.
        surface.terminal.scrollUp(lines: 10)
        surface.terminal.updateScroller()
        #expect(surface.scrollState.isVisible)
        let bottomOffsetY = max(0, surface.terminal.contentSize.height - surface.terminal.bounds.height + surface.terminal.adjustedContentInset.bottom)
        surface.terminal.contentOffset = CGPoint(x: 0, y: bottomOffsetY)
        let hidAfterDragToBottom = await waitUntil { !surface.scrollState.isVisible }
        #expect(hidAfterDragToBottom)
        #expect(surface.terminal.linesFromBottom == 0)

        // Scroll up again, then enter alternate screen -> shrinking contentSize/offset must not crash and must hide.
        surface.terminal.scrollUp(lines: 10)
        #expect(surface.scrollState.isVisible)
        model.output?(Data("\u{1b}[?1049h".utf8))
        let enteredAlt = await waitUntil { !surface.terminal.canScroll }
        #expect(enteredAlt)
        surface.terminal.updateScroller()
        try? await Task.sleep(for: .milliseconds(50))
        surface.refreshScrollState()
        #expect(surface.terminal.linesFromBottom == 0)
        #expect(!surface.scrollState.isVisible)
        #expect(!surface.scrollState.hasUnreadOutput)
    }

    @Test func transcriptSeedSurvivesVisibleScreenRepaint() async {
        let (window, model, surface) = makeHostedSurface()
        defer {
            surface.close()
            surface.removeFromSuperview()
            window.isHidden = true
        }

        var seed = ""
        for index in 1...100 {
            seed += String(format: "history-%03d\r\n", index)
        }
        seed += "\u{1b}[23S"
        model.output?(Data(seed.utf8))

        let hasScrollback = await waitUntil { surface.terminal.canScroll }
        #expect(hasScrollback)

        model.output?(Data("\u{1b}[H\u{1b}[2Jvisible-screen".utf8))
        let terminal = surface.terminal.terminal!
        let history = terminal.getScrollInvariantLine(row: 0)?.translateToString(trimRight: true) ?? ""
        #expect(history == "history-001")
    }

    @Test func alternateSnapshotReplaysNormalHistoryThenAltFrameAtSourceGrid() async {
        let (window, model, surface) = makeHostedSurface()
        defer {
            surface.close()
            surface.removeFromSuperview()
            window.isHidden = true
        }

        let normal = (1...12).map { "normal-history-\($0)\r\n" }.joined()
        let replay = "\u{1b}[3J\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[?1049l"
            + normal
            + "\u{1b}[0m\u{1b}[?1049h\u{1b}[H\u{1b}[2J"
            + "\u{1b}[1;1HALT_FRAME"
        model.scrollbackFrame?(TerminalScrollbackFrame(
            data: Data(replay.utf8),
            alternate: true,
            cols: 30,
            rows: 8
        ))
        try? await Task.sleep(for: .milliseconds(80))

        let normalBuffer = String(
            decoding: surface.terminal.getBufferAsData(kind: .normal),
            as: UTF8.self
        )
        let activeBuffer = String(
            decoding: surface.terminal.getBufferAsData(kind: .active),
            as: UTF8.self
        )
        #expect(normalBuffer.contains("normal-history-1"))
        #expect(normalBuffer.contains("normal-history-12"))
        #expect(activeBuffer.contains("ALT_FRAME"))
        #expect(!activeBuffer.contains("normal-history-12"))
    }
}
#endif
