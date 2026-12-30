import XCTest
@testable import MultiPlatformKit

final class TerminalStickyModifierTests: XCTestCase {
    func testSingleTapOnceDoubleTapLockedAndThirdTapOff() {
        var state = TerminalStickyModifierState()
        let t0 = Date(timeIntervalSince1970: 1000)

        // Single tap -> once
        state.tap(.control, now: t0)
        XCTAssertEqual(state.control, .once)

        // Double tap within 350ms -> locked
        state.tap(.control, now: t0.addingTimeInterval(0.2))
        XCTAssertEqual(state.control, .locked)

        // Key press does NOT clear locked modifier
        state.consumeAfterKeyPress()
        XCTAssertEqual(state.control, .locked)

        // Third tap -> off
        state.tap(.control, now: t0.addingTimeInterval(1.0))
        XCTAssertEqual(state.control, .off)
    }

    func testOnceModifierConsumesAfterKeyPressAndSlowSecondTapTurnsOff() {
        var state = TerminalStickyModifierState()
        let t0 = Date(timeIntervalSince1970: 2000)

        state.tap(.alt, now: t0)
        XCTAssertEqual(state.alt, .once)
        state.consumeAfterKeyPress()
        XCTAssertEqual(state.alt, .off)

        state.tap(.shift, now: t0)
        XCTAssertEqual(state.shift, .once)
        // Second tap after > 350ms -> toggles off instead of locking.
        state.tap(.shift, now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(state.shift, .off)
    }

    func testCalmConnectionBannerSuppressesBriefTransientReconnect() {
        // Brief drop (< 1.5s) after having connected stays hidden (calm).
        XCTAssertEqual(
            TerminalConnectionBannerState.resolve(.interrupted("timeout"), hasEverConnected: true, elapsedSinceDisconnect: 0.4),
            .hidden
        )
        XCTAssertEqual(
            TerminalConnectionBannerState.resolve(.connecting, hasEverConnected: true, elapsedSinceDisconnect: 1.0),
            .hidden
        )
        // Sustained drop (>= 1.5s) reveals banner.
        XCTAssertEqual(
            TerminalConnectionBannerState.resolve(.interrupted("timeout"), hasEverConnected: true, elapsedSinceDisconnect: 2.0),
            .reconnecting(detail: "timeout")
        )
        // Hard error or initial connect never suppressed.
        XCTAssertEqual(
            TerminalConnectionBannerState.resolve(.error("auth failed"), hasEverConnected: true, elapsedSinceDisconnect: 0.1),
            .failed(detail: "auth failed")
        )
        XCTAssertEqual(
            TerminalConnectionBannerState.resolve(.connecting, hasEverConnected: false, elapsedSinceDisconnect: 0.1),
            .connecting(isRetry: false)
        )
    }
}
