#if os(macOS)
import AppKit
import ConnectAPI
import MultiPlatformKit
import Testing
@testable import SwiftTerm
@testable import TerminalUI

@MainActor
@Suite(.serialized) struct MacTerminalInputTests {
    @Test func blinkResetOnlyRedrawsWhenCursorWasHidden() {
        let redraws = Locked(0)
        let state = MetalRedrawState()
        state.configure { redraws.withLock { $0 += 1 } }
        let blink = MetalCursorBlinkController(redrawState: state)
        defer { blink.shutdown() }

        blink.resetAfterInput()
        #expect(!blink.isRunning)
        _ = state.setCursorBlinkWanted(true)
        blink.apply(shouldBlink: true)
        for _ in 0..<24 { blink.resetAfterInput() }
        #expect(blink.isRunning)
        #expect(redraws.withLock { $0 } == 0)

        state.toggleCursorBlink()
        blink.resetAfterInput()
        #expect(state.cursorBlinkOn)
        #expect(redraws.withLock { $0 } == 1)
    }

    @Test func deselectedPaneDoesNotStealFocusWhenItReattaches() throws {
        let connection = HostConnection(hostId: "local", baseURL: try #require(URL(string: "https://localhost")), token: "test")
        let surface = TerminalSurface(model: TerminalModel(connection: connection, sessionID: "A"), theme: .dark)
        surface.requestInitialFocus()
        surface.cancelInitialFocus()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = NSTextField()
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let original = window.firstResponder
        window.contentView?.addSubview(surface)
        #expect(window.firstResponder === original)
        surface.requestInitialFocus()
        #expect(window.firstResponder === surface.terminal)
    }
}
#endif
