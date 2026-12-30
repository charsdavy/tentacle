import Foundation
import ConnectAPI

/// Deterministic ordering for terminal lists.
///
/// Sessions are persisted by the Host in a map, so the raw `/v1/sessions`
/// response order is not stable across refreshes (and older Hosts return map
/// order they never sorted). These helpers give every client one repeatable
/// order without depending on the transport.
public enum TerminalOrdering {
    /// Oldest first, matching the insertion order used by terminal tabs.
    /// Equal or unparseable timestamps fall back to the stable session ID.
    public static func creationOrder(_ sessions: [RemoteSession]) -> [RemoteSession] {
        // RFC3339Nano drops the fractional part when nanoseconds are zero, so
        // both forms must be accepted.
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        var dates: [String: Date] = [:]
        dates.reserveCapacity(sessions.count)
        for session in sessions {
            dates[session.id] = fractional.date(from: session.createdAt)
                ?? plain.date(from: session.createdAt)
        }
        return sessions.sorted { lhs, rhs in
            let left = dates[lhs.id] ?? .distantPast
            let right = dates[rhs.id] ?? .distantPast
            if left != right { return left < right }
            return lhs.id < rhs.id
        }
    }

    /// Workspace/tab order first — the only order a user can arrange by hand —
    /// then terminals that are not grouped in any tab, by creation time.
    ///
    /// A session listed in more than one tab is emitted only at its first
    /// occurrence, mirroring `WorkspaceModel.terminalTabs`.
    public static func documentOrder(
        _ sessions: [RemoteSession],
        document: RemoteWorkspaceDocument
    ) -> [RemoteSession] {
        var sessionsByID: [String: RemoteSession] = [:]
        sessionsByID.reserveCapacity(sessions.count)
        for session in sessions where sessionsByID[session.id] == nil {
            sessionsByID[session.id] = session
        }
        var seen = Set<String>()
        var ordered: [RemoteSession] = []
        ordered.reserveCapacity(sessions.count)
        for workspace in document.workspaces {
            for tab in workspace.tabs {
                for id in tab.sessionIds where seen.insert(id).inserted {
                    if let session = sessionsByID.removeValue(forKey: id) {
                        ordered.append(session)
                    }
                }
            }
        }
        ordered.append(contentsOf: creationOrder(Array(sessionsByID.values)))
        return ordered
    }
}
