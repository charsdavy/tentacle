import Foundation

/// UI-agnostic state for the iOS terminal connection banner.
///
/// Keeping the mapping out of UIKit makes the connection-state rules directly
/// testable and keeps the terminal view controller focused on presentation.
public enum TerminalConnectionBannerState: Equatable, Sendable {
    /// The terminal is connected; no banner is needed.
    case hidden
    /// An initial connection attempt or a retry is currently in flight.
    case connecting(isRetry: Bool)
    /// The connection dropped and the automatic retry loop is running.
    case reconnecting(detail: String)
    /// Retrying stopped and the user must retry explicitly.
    case failed(detail: String)
    /// The terminal is detached and can be reconnected.
    case disconnected
    /// The remote session no longer exists.
    case sessionEnded(detail: String)
    /// The remote process exited normally or with an error code.
    case processExited(code: Int)

    public static let calmTransientGraceSeconds: TimeInterval = 1.5

    public static func resolve(
        _ status: TerminalStatus,
        hasEverConnected: Bool,
        elapsedSinceDisconnect: TimeInterval? = nil,
        calmGraceSeconds: TimeInterval = TerminalConnectionBannerState.calmTransientGraceSeconds
    ) -> TerminalConnectionBannerState {
        if hasEverConnected,
           let elapsedSinceDisconnect,
           elapsedSinceDisconnect < calmGraceSeconds {
            switch status {
            case .connecting, .interrupted:
                return .hidden
            default:
                break
            }
        }
        switch status {
        case .connected:
            return .hidden
        case .connecting:
            return .connecting(isRetry: hasEverConnected)
        case .interrupted(let detail):
            return .reconnecting(detail: detail)
        case .error(let detail):
            return .failed(detail: detail)
        case .detached, .disconnected:
            return .disconnected
        case .lost(let detail):
            return .sessionEnded(detail: detail)
        case .exited(let code):
            return .processExited(code: code)
        }
    }

    public var isVisible: Bool {
        if case .hidden = self { return false }
        return true
    }
}
