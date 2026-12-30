import XCTest
@testable import MultiPlatformKit

final class TerminalGridParkingTests: XCTestCase {
    func testMacParksWhenMobileDrivesAndReportsBaselineOnWindowResize() {
        var state = TerminalGridParkingState()

        // Normal desktop window resize sends resize directly.
        XCTAssertEqual(
            state.handleWindowSizeChanged(cols: 120, rows: 36),
            .sendResize(cols: 120, rows: 36)
        )

        // iPhone attaches and drives 48x30 -> Mac parks at 48x30.
        XCTAssertEqual(
            state.updateRemoteState(driver: .mobile(device: "iPhone"), remoteSize: (48, 30)),
            .park(cols: 48, rows: 30)
        )

        // While parked, dragging the Mac window only reports desktop baseline (no resize war).
        XCTAssertEqual(
            state.handleWindowSizeChanged(cols: 140, rows: 40),
            .reportDesktopBaseline(cols: 140, rows: 40)
        )

        // Desktop reclaims -> unparks back to the latest window dimensions (140x40).
        XCTAssertEqual(
            state.updateRemoteState(driver: .desktopRestoreHold, remoteSize: (140, 40)),
            .unpark(cols: 140, rows: 40)
        )

        // Normal resize resumes after unparking.
        XCTAssertEqual(
            state.handleWindowSizeChanged(cols: 150, rows: 42),
            .sendResize(cols: 150, rows: 42)
        )
    }

    func testMacGridParkingClampsRowsWhenPortraitPhoneIsTallerThanMacWindow() {
        var state = TerminalGridParkingState()
        _ = state.handleWindowSizeChanged(cols: 114, rows: 37)

        // Portrait iPhone 17 Pro (52x46) is taller than the Mac window (114x37):
        // park cols at 52 to match wrapping, clamp rows to 37 so bottom prompt stays visible.
        XCTAssertEqual(
            state.updateRemoteState(driver: .mobile(device: "iPhone"), remoteSize: (52, 46)),
            .park(cols: 52, rows: 37)
        )
    }
}
