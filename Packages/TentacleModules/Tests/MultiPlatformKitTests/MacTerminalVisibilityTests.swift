#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized) struct MacTerminalVisibilityTests {
    private final class Window: NSWindow {
        var key = false
        var ordered = false
        var onSpace = false
        var minimized = false
        var reported: NSWindow.OcclusionState = []

        override var isKeyWindow: Bool { key }
        override var isVisible: Bool { ordered }
        override var isOnActiveSpace: Bool { onSpace }
        override var isMiniaturized: Bool { minimized }
        override var occlusionState: NSWindow.OcclusionState { reported }
    }

    @Test func activeWindowCanRecoverBeforeOcclusionBitUpdates() {
        let window = Window(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.key = true
        window.ordered = true
        window.onSpace = true

        func renders(active: Bool = true, hidden: Bool = false, awake: Bool = true) -> Bool {
            FrameDriver.shouldRender(window: window, appActive: active, appHidden: hidden, displayAwake: awake)
        }
        #expect(renders())
        #expect(!renders(awake: false))
        #expect(!renders(hidden: true))
        #expect(!renders(active: false))
        window.minimized = true
        #expect(!renders())
        window.minimized = false
        window.onSpace = false
        #expect(!renders())
        window.onSpace = true
        window.ordered = false
        #expect(!renders())
        window.ordered = true
        window.key = false
        #expect(!renders())
        window.reported = .visible
        #expect(renders(active: false))
    }

    @Test func keyAndWakeEventsRefreshEveryAttachedPane() async throws {
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = try #require(window.contentView)
        let panes = (0..<4).map { index in
            let frame = CGRect(x: index % 2 * 400, y: index / 2 * 300, width: 400, height: 300)
            let pane = TerminalView(frame: frame)
            root.addSubview(pane)
            return pane
        }
        defer {
            for pane in panes { pane.updateUiClosed() }
            window.close()
        }
        let drivers = try panes.map { try #require($0.frameDriver) }
        func checkSuspension(_ expected: [Bool], sourceLocation: SourceLocation = #_sourceLocation) async {
            for _ in 0..<100 {
                if drivers.map({ $0.isVisibilitySuspended }) == expected { return }
                await Task.yield()
            }
            let actual = drivers.map { $0.isVisibilitySuspended }
            #expect(actual == expected, sourceLocation: sourceLocation)
        }
        await checkSuspension([true, true, true, true])
        for (index, pane) in panes.enumerated() {
            pane.feed(text: "sleep-marker-\(index)\r\n")
        }
        func paintedMarkers() -> [Bool] {
            panes.enumerated().map { index, pane in
                pane.renderOwner.inspection().rowTexts.contains { $0.contains("sleep-marker-\(index)") }
            }
        }
        #expect(paintedMarkers() == [false, false, false, false])
        // Change the reported state without sending an occlusion notification.
        window.reported = .visible
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await checkSuspension([false, false, false, false])
        for _ in 0..<100 {
            if !paintedMarkers().contains(false) { break }
            await Task.yield()
        }
        #expect(paintedMarkers() == [true, true, true, true])

        window.reported = []
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        await checkSuspension([true, true, true, true])
        panes[0].removeFromSuperview()
        window.reported = .visible
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await checkSuspension([true, false, false, false])
    }
}
#endif
