import XCTest
@testable import MultiPlatformKit

final class TerminalViewportRefitPolicyTests: XCTestCase {
    func testHeightOnlyResizeDeferredWhileSoftKeyboardVisibleInNormalScreen() {
        var policy = TerminalViewportRefitPolicy()
        policy.recordReported(cols: 48, rows: 32)
        XCTAssertFalse(policy.setSoftKeyboardVisible(true))

        // Keyboard slides up: rows shrink while cols stay identical.
        XCTAssertEqual(
            policy.evaluateResize(cols: 48, rows: 18, isAlternateScreen: false),
            .deferUntilKeyboardHide
        )
        XCTAssertTrue(policy.hasPendingRefit)

        // Keyboard dismisses -> flush deferred refit once.
        XCTAssertTrue(policy.setSoftKeyboardVisible(false))
        XCTAssertFalse(policy.hasPendingRefit)
    }

    func testColsChangeSendsImmediatelyEvenWhileSoftKeyboardVisible() {
        var policy = TerminalViewportRefitPolicy()
        policy.recordReported(cols: 48, rows: 32)
        _ = policy.setSoftKeyboardVisible(true)

        // Device rotated to landscape while keyboard visible -> cols changed -> send immediately.
        XCTAssertEqual(
            policy.evaluateResize(cols: 96, rows: 14, isAlternateScreen: false),
            .sendNow
        )
        XCTAssertFalse(policy.hasPendingRefit)
    }

    func testAlternateScreenAllowsHeightResizeWhileSoftKeyboardVisible() {
        var policy = TerminalViewportRefitPolicy()
        policy.recordReported(cols: 48, rows: 32)
        _ = policy.setSoftKeyboardVisible(true)

        XCTAssertEqual(
            policy.evaluateResize(cols: 48, rows: 18, isAlternateScreen: true),
            .sendNow
        )
    }
}
