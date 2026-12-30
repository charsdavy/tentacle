import Foundation

/// Pure policy governing when mobile viewport height changes should be suppressed
/// to avoid triggering remote PTY SIGWINCH storms when the iOS soft keyboard slides
/// in and out (modeled after Orca's `terminal-viewport-refit-state`).
public struct TerminalViewportRefitPolicy: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case sendNow
        case deferUntilKeyboardHide
    }

    public private(set) var isSoftKeyboardVisible = false
    public private(set) var hasPendingRefit = false
    public private(set) var lastReportedSize: (cols: Int, rows: Int)?

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isSoftKeyboardVisible == rhs.isSoftKeyboardVisible
            && lhs.hasPendingRefit == rhs.hasPendingRefit
            && lhs.lastReportedSize?.cols == rhs.lastReportedSize?.cols
            && lhs.lastReportedSize?.rows == rhs.lastReportedSize?.rows
    }

    public mutating func recordReported(cols: Int, rows: Int) {
        lastReportedSize = (cols, rows)
        hasPendingRefit = false
    }

    public mutating func setSoftKeyboardVisible(_ visible: Bool) -> Bool {
        if visible {
            isSoftKeyboardVisible = true
            return false
        }
        let wasVisible = isSoftKeyboardVisible
        isSoftKeyboardVisible = false
        guard wasVisible, hasPendingRefit else { return false }
        hasPendingRefit = false
        return true
    }

    public mutating func evaluateResize(
        cols: Int,
        rows: Int,
        isAlternateScreen: Bool
    ) -> Decision {
        guard isSoftKeyboardVisible,
              !isAlternateScreen,
              let reported = lastReportedSize,
              reported.cols == cols,
              reported.rows != rows else {
            hasPendingRefit = false
            return .sendNow
        }
        hasPendingRefit = true
        return .deferUntilKeyboardHide
    }
}
