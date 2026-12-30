import Foundation

/// Authoritative multi-device layout driver state broadcast by the Host.
public enum TerminalLayoutDriver: Equatable, Sendable {
    case desktop
    case mobile(device: String?)
    case desktopRestoreHold

    public static func parse(driver: String?, device: String?) -> TerminalLayoutDriver {
        switch driver?.lowercased() {
        case "mobile":
            let label = device?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .mobile(device: (label?.isEmpty == false) ? label : nil)
        case "desktop-restore-hold":
            return .desktopRestoreHold
        default:
            return .desktop
        }
    }

    public var mobileDeviceName: String? {
        if case .mobile(let device) = self {
            return device
        }
        return nil
    }

    public var isMobile: Bool {
        if case .mobile = self { return true }
        return false
    }
}

/// Output coalescing cadence hint sent to the Host (`focused` = 5ms, `background` = 50ms).
public enum TerminalCadence: String, Sendable {
    case focused
    case background
}

/// Pure testable state helper governing macOS Grid Parking when a mobile viewer drives the shared PTY.
public struct TerminalGridParkingState: Equatable, Sendable {
    public private(set) var windowGrid: (cols: Int, rows: Int)?
    public private(set) var parkedGrid: (cols: Int, rows: Int)?

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.windowGrid?.cols == rhs.windowGrid?.cols
            && lhs.windowGrid?.rows == rhs.windowGrid?.rows
            && lhs.parkedGrid?.cols == rhs.parkedGrid?.cols
            && lhs.parkedGrid?.rows == rhs.parkedGrid?.rows
    }

    public enum LayoutAction: Equatable, Sendable {
        case none
        case park(cols: Int, rows: Int)
        case unpark(cols: Int, rows: Int)
        case reportDesktopBaseline(cols: Int, rows: Int)
        case sendResize(cols: Int, rows: Int)
    }

    public mutating func updateRemoteState(
        driver: TerminalLayoutDriver,
        remoteSize: (cols: Int, rows: Int)?
    ) -> LayoutAction {
        if driver.isMobile, let remoteSize, remoteSize.cols > 0, remoteSize.rows > 0 {
            // Clamp parked rows to the desktop window height when a portrait phone
            // has more rows than the Mac window (e.g. 46 > 37), preventing SwiftTerm
            // from clipping the bottom prompt rows below the visible macOS viewport.
            let effectiveCols = windowGrid.map { min(remoteSize.cols, $0.cols) } ?? remoteSize.cols
            let effectiveRows = windowGrid.map { min(remoteSize.rows, $0.rows) } ?? remoteSize.rows
            if parkedGrid?.cols == effectiveCols && parkedGrid?.rows == effectiveRows {
                return .none
            }
            parkedGrid = (effectiveCols, effectiveRows)
            return .park(cols: effectiveCols, rows: effectiveRows)
        }
        guard parkedGrid != nil else { return .none }
        parkedGrid = nil
        if let windowGrid {
            return .unpark(cols: windowGrid.cols, rows: windowGrid.rows)
        }
        return .none
    }

    public mutating func handleWindowSizeChanged(cols: Int, rows: Int) -> LayoutAction {
        windowGrid = (cols, rows)
        if parkedGrid != nil {
            return .reportDesktopBaseline(cols: cols, rows: rows)
        }
        return .sendResize(cols: cols, rows: rows)
    }
}
