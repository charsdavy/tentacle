import Foundation
import TentacleKit
import ConnectAPI

/// User's persisted scope preference for the iOS home session directory.
public enum HomeHostScopePreference: Equatable, Sendable {
    case automatic
    case allDevices
    case host(String)

    /// Returns the updated preference after explicitly connecting a host from Settings
    /// or a pairing flow, keeping All Devices active if the user was already in it.
    public func afterConnectingHost(_ hostID: String, currentEffectiveScope: HomeHostScope) -> HomeHostScopePreference {
        if currentEffectiveScope == .allDevices {
            return self
        }
        switch self {
        case .automatic:
            return .automatic
        case .allDevices:
            return .allDevices
        case .host:
            return .host(hostID)
        }
    }
}

/// Deterministic serialization for `HomeHostScopePreference` in `UserDefaults`.
public enum HomeHostScopeStorage {
    public static let defaultKey = "ios.home.hostScope"
    private static let allToken = "all"
    private static let hostPrefix = "host:"

    public static func decode(_ raw: String?) -> HomeHostScopePreference {
        guard let raw, !raw.isEmpty else { return .automatic }
        if raw == allToken { return .allDevices }
        if raw.hasPrefix(hostPrefix) {
            let id = String(raw.dropFirst(hostPrefix.count))
            return id.isEmpty ? .automatic : .host(id)
        }
        return .automatic
    }

    public static func encode(_ preference: HomeHostScopePreference) -> String? {
        switch preference {
        case .automatic:
            return nil
        case .allDevices:
            return allToken
        case .host(let id):
            return id.isEmpty ? nil : hostPrefix + id
        }
    }
}

/// Resolved scope currently displayed on the iOS home directory.
public enum HomeHostScope: Equatable, Sendable {
    case none
    case allDevices
    case host(String)

    public var hostID: String? {
        if case .host(let id) = self { return id }
        return nil
    }

    public var isAllDevices: Bool {
        self == .allDevices
    }

    /// Resolves the effective scope against the current saved connections:
    /// - 0 connections -> `.none`
    /// - 1 connection -> `.host(first.id)` (avoids a redundant group header)
    /// - 2+ connections -> `.allDevices` for `.automatic`/`.allDevices`, or `.host(id)` if still present
    public static func resolve(
        preference: HomeHostScopePreference,
        connections: [HostConnection]
    ) -> HomeHostScope {
        guard !connections.isEmpty else { return .none }
        if connections.count == 1 {
            return .host(connections[0].id)
        }
        switch preference {
        case .automatic, .allDevices:
            return .allDevices
        case .host(let id):
            if connections.contains(where: { $0.id == id }) {
                return .host(id)
            }
            return .allDevices
        }
    }
}

/// Composite identifier for a terminal session on a specific host.
public struct HomeSessionKey: Hashable, Sendable {
    public let hostID: String
    public let sessionID: String

    public init(hostID: String, sessionID: String) {
        self.hostID = hostID
        self.sessionID = sessionID
    }
}

/// A resolved session row ready for display in either single-host or all-devices mode.
public struct HomeDirectorySessionItem: Equatable, Sendable {
    public let connection: HostConnection
    public let session: RemoteSession
    public let workspace: RemoteWorkspace?
    public let resolvedTitle: String

    public var key: HomeSessionKey {
        HomeSessionKey(hostID: connection.id, sessionID: session.id)
    }

    public init(
        connection: HostConnection,
        session: RemoteSession,
        workspace: RemoteWorkspace?,
        resolvedTitle: String
    ) {
        self.connection = connection
        self.session = session
        self.workspace = workspace
        self.resolvedTitle = resolvedTitle
    }
}

/// A table row inside a device section on the iOS home directory.
public enum HomeDirectoryRow: Equatable, Sendable {
    case session(HomeDirectorySessionItem)
    case connecting(hostID: String)
    case failed(hostID: String, message: String?)
    case empty(hostID: String)
}

/// A single device section on the iOS home directory.
public struct HomeDirectorySection: Equatable, Sendable {
    public let connection: HostConnection
    public let phase: WorkspaceHostSnapshot.Phase
    public let error: String?
    public let totalSessionCount: Int
    public let runningSessionCount: Int
    public let isCollapsed: Bool
    public let rows: [HomeDirectoryRow]

    public var id: String { connection.id }

    public init(
        connection: HostConnection,
        phase: WorkspaceHostSnapshot.Phase,
        error: String?,
        totalSessionCount: Int,
        runningSessionCount: Int,
        isCollapsed: Bool,
        rows: [HomeDirectoryRow]
    ) {
        self.connection = connection
        self.phase = phase
        self.error = error
        self.totalSessionCount = totalSessionCount
        self.runningSessionCount = runningSessionCount
        self.isCollapsed = isCollapsed
        self.rows = rows
    }
}

/// Aggregate connection status for the navigation bar title in All Devices mode.
public enum HomeAggregateStatus: Equatable, Sendable {
    case normal
    case connecting
    case failed
}

/// Pure builder for iOS home directory sections, search filtering, and aggregate status.
public enum HomeDirectorySectionBuilder {
    /// Prefer panes in the current tab. A single-pane tab falls back to its
    /// workspace, then to the host's stable document order.
    public static func switchTargets(current: String, sessions: [RemoteSession], document: RemoteWorkspaceDocument) -> [RemoteSession] {
        let ordered = TerminalOrdering.documentOrder(sessions, document: document)
        guard let workspace = document.workspaces.first(where: { $0.tabs.contains { $0.sessionIds.contains(current) } }),
              let tab = workspace.tabs.first(where: { $0.sessionIds.contains(current) }) else { return ordered }
        let inTab = ordered.filter { tab.sessionIds.contains($0.id) }
        if inTab.count > 1 { return inTab }
        let ids = Set(workspace.tabs.flatMap(\.sessionIds))
        let inWorkspace = ordered.filter { ids.contains($0.id) }
        return inWorkspace.count > 1 ? inWorkspace : ordered
    }

    public static func pendingActivity(_ sections: [ActivitySection], eligible: Set<HomeSessionKey>) -> [ActivityEntry] {
        sections.flatMap(\.entries).filter {
            $0.tab.needsAttention &&
            eligible.contains(.init(hostID: $0.hostID, sessionID: $0.tab.id))
        }
    }

    public static func build(
        scope: HomeHostScope,
        connections: [HostConnection],
        hosts: [String: WorkspaceHostSnapshot],
        singleHostScopedSessions: [RemoteSession]? = nil,
        singleHostDocument: RemoteWorkspaceDocument? = nil,
        preferredWorkspace: RemoteWorkspace? = nil,
        searchQuery: String = "",
        collapsedHostIDs: Set<String> = [],
        isRefreshing: Bool = false,
        tailscaleStarting: Bool = false
    ) -> [HomeDirectorySection] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty

        switch scope {
        case .none:
            return []

        case .host(let hostID):
            guard let connection = connections.first(where: { $0.id == hostID }) else { return [] }
            let snapshot = hosts[hostID]
            let document = singleHostDocument ?? snapshot?.document ?? RemoteWorkspaceDocument()
            let baseSessions = singleHostScopedSessions
                ?? TerminalOrdering.documentOrder(snapshot?.sessions ?? [], document: document)
            let items = makeItems(
                connection: connection,
                sessions: baseSessions,
                workspaces: document.workspaces,
                preferredWorkspace: preferredWorkspace
            )
            let filtered = isSearching
                ? items.filter { matchesSearch($0, query: query, includeHostName: false) }
                : items
            return [
                HomeDirectorySection(
                    connection: connection,
                    phase: snapshot?.phase ?? .idle,
                    error: snapshot?.error,
                    totalSessionCount: items.count,
                    runningSessionCount: items.reduce(0) { $0 + ($1.session.state == "running" ? 1 : 0) },
                    isCollapsed: false,
                    rows: filtered.map { .session($0) }
                ),
            ]

        case .allDevices:
            var sections: [HomeDirectorySection] = []
            sections.reserveCapacity(connections.count)

            for connection in connections {
                let snapshot = hosts[connection.id]
                let phase = snapshot?.phase ?? .idle
                let document = snapshot?.document ?? RemoteWorkspaceDocument()
                let orderedSessions = TerminalOrdering.documentOrder(snapshot?.sessions ?? [], document: document)
                let items = makeItems(
                    connection: connection,
                    sessions: orderedSessions,
                    workspaces: document.workspaces,
                    preferredWorkspace: nil
                )
                let runningCount = items.reduce(0) { $0 + ($1.session.state == "running" ? 1 : 0) }

                if isSearching {
                    let filtered = items.filter { matchesSearch($0, query: query, includeHostName: true) }
                    guard !filtered.isEmpty else { continue }
                    sections.append(
                        HomeDirectorySection(
                            connection: connection,
                            phase: phase,
                            error: snapshot?.error,
                            totalSessionCount: items.count,
                            runningSessionCount: runningCount,
                            isCollapsed: false,
                            rows: filtered.map { .session($0) }
                        )
                    )
                    continue
                }

                let isCollapsed = collapsedHostIDs.contains(connection.id)
                let rows: [HomeDirectoryRow]
                if isCollapsed {
                    rows = []
                } else {
                    var builtRows: [HomeDirectoryRow] = []
                    let waitingTailscale = tailscaleStarting && HostEndpoints.isTailscaleAddress(connection.baseURL)
                    let awaitingInitialLoad = snapshot?.updatedAt == nil && (isRefreshing || waitingTailscale || phase == .connecting)

                    if phase == .failed {
                        builtRows.append(.failed(hostID: connection.id, message: snapshot?.error))
                        builtRows.append(contentsOf: items.map { .session($0) })
                    } else if !items.isEmpty {
                        builtRows = items.map { .session($0) }
                    } else if awaitingInitialLoad {
                        builtRows = [.connecting(hostID: connection.id)]
                    } else {
                        builtRows = [.empty(hostID: connection.id)]
                    }
                    rows = builtRows
                }

                sections.append(
                    HomeDirectorySection(
                        connection: connection,
                        phase: phase,
                        error: snapshot?.error,
                        totalSessionCount: items.count,
                        runningSessionCount: runningCount,
                        isCollapsed: isCollapsed,
                        rows: rows
                    )
                )
            }
            return sections
        }
    }

    public static func aggregateStatus(
        connections: [HostConnection],
        hosts: [String: WorkspaceHostSnapshot]
    ) -> HomeAggregateStatus {
        guard !connections.isEmpty else { return .normal }
        let snapshots = connections.map { hosts[$0.id] }
        let hasAnySession = snapshots.contains { !($0?.sessions.isEmpty ?? true) }
        if hasAnySession { return .normal }
        if snapshots.allSatisfy({ $0?.phase == .failed }) {
            return .failed
        }
        if snapshots.allSatisfy({ $0?.phase == .connecting }) {
            return .connecting
        }
        return .normal
    }

    public static func indexPath(
        for key: HomeSessionKey,
        in sections: [HomeDirectorySection]
    ) -> (section: Int, row: Int)? {
        for (sectionIndex, section) in sections.enumerated() {
            for (rowIndex, row) in section.rows.enumerated() {
                if case .session(let item) = row, item.key == key {
                    return (sectionIndex, rowIndex)
                }
            }
        }
        return nil
    }

    public static func preferredCreationConnection(
        scope: HomeHostScope,
        connections: [HostConnection],
        hosts: [String: WorkspaceHostSnapshot],
        selectedHostID: String?
    ) -> HostConnection? {
        if let scopedID = scope.hostID,
           let matched = connections.first(where: { $0.id == scopedID }) {
            return matched
        }
        if let selectedHostID,
           let selected = connections.first(where: { $0.id == selectedHostID }),
           hosts[selected.id]?.phase == .online {
            return selected
        }
        if let online = connections.first(where: { hosts[$0.id]?.phase == .online }) {
            return online
        }
        if let selectedHostID,
           let selected = connections.first(where: { $0.id == selectedHostID }) {
            return selected
        }
        return connections.first
    }

    /// Concise transport/channel label for a remote host status line (e.g. Tailscale / LAN / SSH).
    public static func connectionChannelLabel(for connection: HostConnection) -> String? {
        if HostEndpoints.isTailscaleAddress(connection.baseURL) {
            return L10n.string(.hostPairingEndpointKindTailscale)
        }
        if connection.ssh != nil {
            return "SSH"
        }
        if !connection.isLocal {
            return L10n.string(.hostPairingEndpointKindLAN)
        }
        return nil
    }

    /// Total number of sessions across all saved connections (using live cached snapshots).
    public static func totalSessionCount(
        connections: [HostConnection],
        hosts: [String: WorkspaceHostSnapshot]
    ) -> Int {
        connections.reduce(0) { total, connection in
            total + (hosts[connection.id]?.sessions.count ?? 0)
        }
    }

    /// Number of currently known sessions belonging to a specific workspace.
    public static func sessionCount(
        in workspace: RemoteWorkspace,
        sessions: [RemoteSession]
    ) -> Int {
        let validIDs = Set(sessions.map(\.id))
        var seen = Set<String>()
        for tab in workspace.tabs {
            for id in tab.sessionIds where validIDs.contains(id) {
                seen.insert(id)
            }
        }
        return seen.count
    }

    private static func makeItems(
        connection: HostConnection,
        sessions: [RemoteSession],
        workspaces: [RemoteWorkspace],
        preferredWorkspace: RemoteWorkspace?
    ) -> [HomeDirectorySessionItem] {
        sessions.map { session in
            let matchedWorkspace = TerminalTabTitle.workspace(
                for: session.id,
                in: workspaces,
                preferredWorkspace: preferredWorkspace
            )
            let resolvedTitle = TerminalTabTitle.resolve(session: session, workspace: matchedWorkspace)
            return HomeDirectorySessionItem(
                connection: connection,
                session: session,
                workspace: matchedWorkspace,
                resolvedTitle: resolvedTitle
            )
        }
    }

    private static func matchesSearch(
        _ item: HomeDirectorySessionItem,
        query: String,
        includeHostName: Bool
    ) -> Bool {
        let session = item.session
        let abbreviatedPath = SidebarTerminalMetadata.abbreviatingUserHome(session.cwd)
        let agent = TerminalAgentIdentity(rawIdentifier: session.agent)
        let workspaceName = item.workspace?.name ?? ""
        if includeHostName && item.connection.localizedDisplayLabel.localizedCaseInsensitiveContains(query) {
            return true
        }
        return item.resolvedTitle.localizedCaseInsensitiveContains(query)
            || session.title.localizedCaseInsensitiveContains(query)
            || session.cwd.localizedCaseInsensitiveContains(query)
            || abbreviatedPath.localizedCaseInsensitiveContains(query)
            || (session.gitBranch?.localizedCaseInsensitiveContains(query) ?? false)
            || (session.agent?.localizedCaseInsensitiveContains(query) ?? false)
            || (agent?.displayName.localizedCaseInsensitiveContains(query) ?? false)
            || workspaceName.localizedCaseInsensitiveContains(query)
            || (session.preview?.localizedCaseInsensitiveContains(query) ?? false)
            || session.state.localizedCaseInsensitiveContains(query)
            || L10n.sessionStateLabel(session.state).localizedCaseInsensitiveContains(query)
    }
}
