import Foundation

/// Controls how local terminal sessions behave when Tentacle.macOS quits normally (`⌘Q`).
public enum LocalSessionQuitPolicy: String, CaseIterable, Identifiable, Sendable {
    case keepAlive
    case preserveHistory
    case closeAll

    public static let storageKey = "host.localSessionQuitPolicy"

    public var id: String { rawValue }

    public var titleKey: L10nKey {
        switch self {
        case .keepAlive: .settingsWorkspaceQuitKeepAlive
        case .preserveHistory: .settingsWorkspaceQuitPreserveHistory
        case .closeAll: .settingsWorkspaceQuitCloseAll
        }
    }

    public var detailKey: L10nKey {
        switch self {
        case .keepAlive: .settingsWorkspaceQuitKeepAliveDetail
        case .preserveHistory: .settingsWorkspaceQuitPreserveHistoryDetail
        case .closeAll: .settingsWorkspaceQuitCloseAllDetail
        }
    }

    public static func resolve(_ raw: String?) -> LocalSessionQuitPolicy {
        guard let raw, let value = LocalSessionQuitPolicy(rawValue: raw) else {
            return .keepAlive
        }
        return value
    }

    public static func current(defaults: UserDefaults = .standard) -> LocalSessionQuitPolicy {
        resolve(defaults.string(forKey: storageKey))
    }
}
