import Foundation
import Observation
import TentacleKit
import ConnectAPI
import OSLog
import CryptoKit

@MainActor @Observable public final class WorkspaceModel {
    public let activityStore = SessionRelayStore()
    public private(set) var connections: [HostConnection] = []
    public private(set) var sessions: [RemoteSession] = []
    public private(set) var document = RemoteWorkspaceDocument()
    private var pendingLayouts: [String: [String: [RemotePaneNode]]] = [:]
    private var writingLayouts: [String: [String: [RemotePaneNode]]] = [:]
    private var savingHosts: Set<String> = []
    public var isSaving: Bool { selectedHostID.map(savingHosts.contains) ?? false }
    public var creationTarget: WorkspaceCreationTarget? {
        selectedHostID.map { WorkspaceCreationTarget(hostID: $0, workspaceID: selectedWorkspaceID, tabID: selectedTabID) }
    }
    public var workspaceSupported: Bool {
        selectedHostID.flatMap { hosts[$0]?.workspaceSupported } == true
    }
    public private(set) var hosts: [String: WorkspaceHostSnapshot] = [:]
    private var refreshGenerations: [String: UUID] = [:]
    @ObservationIgnored private var catalogRefreshTasks: [String: Task<Void, Never>] = [:]
    private var clientCache: [String: (connection: HostConnection, service: any WorkspaceService)] = [:]
    private var restoringSelection = false
    @ObservationIgnored public var onConnectionInvalidated: ((String) -> Void)?
    private var catalogSyncTask: Task<Void, Never>?
    private var makeClient: (HostConnection) -> any WorkspaceService = { HostClient(connection: $0) }
    private func client(for connection: HostConnection) -> any WorkspaceService {
        if let cached = clientCache[connection.id], cached.connection == connection {
            return cached.service
        }
        let service = makeClient(connection)
        clientCache[connection.id] = (connection, service)
        return service
    }

    isolated deinit {
        for task in catalogRefreshTasks.values { task.cancel() }
        activityStore.disconnectAll()
        catalogSyncTask?.cancel()
    }

    public func startCatalogSync() {
        guard catalogSyncTask == nil else { return }
        catalogSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                await self?.syncCatalogCachesIfNeeded()
            }
        }
    }

    public func stopCatalogSync() {
        catalogSyncTask?.cancel()
        catalogSyncTask = nil
    }

    private func syncCatalogCachesIfNeeded() async {
        for connection in connections {
            guard supportsAgentSessionCatalog(for: connection.id) != false else { continue }
            let service = client(for: connection)
            _ = await AgentSessionCatalogSync.shared.refreshIfNeeded(
                connection: connection
            ) { offset, limit in
                try await service.agentSessions(
                    query: "",
                    offset: offset,
                    limit: limit,
                    refresh: false,
                    deep: false
                )
            }
        }
    }
    public func supportsTerminalReplies(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsTerminalReplies
    }
    public func supportsFilePreview(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsFilePreview
    }
    public func supportsLocalhostProxy(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsLocalhostProxy
    }
    public func supportsURLFetch(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsURLFetch
    }
    public func supportsSessionDiff(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsSessionDiff
    }
    public func supportsSessionTranscript(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsSessionTranscript
    }
    public func supportsAgentSessionCatalog(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsAgentSessionCatalog
    }
    public func supportsTokenUsage(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsTokenUsage
    }
    public func supportsSessionRelay(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsSessionRelay
    }
    public func supportsMCPAutoWire(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsMCPAutoWire
    }
    public func supportsGitWorktree(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsGitWorktree
    }
    public func supportsMultiAgentRuns(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsMultiAgentRuns
    }
    public func supportsDiffComments(for hostID: String) -> Bool? {
        guard let snapshot = hosts[hostID], snapshot.updatedAt != nil else { return nil }
        return snapshot.supportsDiffComments
    }
    public func fetchHostTokenUsage(hostID: String, days: Int = 30) async throws -> RemoteHostTokenUsage {
        guard let connection = connections.first(where: { $0.id == hostID }) else {
            throw ServiceError(L10n.string(.tokenUsageNoHostDescription))
        }
        let result = try await client(for: connection).tokenUsage(days: days)
        if let returnedHostID = result.hostId, !returnedHostID.isEmpty, returnedHostID != connection.hostId {
            throw ServiceError(L10n.string(.errorHostIdentityMismatch))
        }
        return result
    }

    /// Returns workspaces belonging strictly to the given host.
    public func workspaces(for hostID: String) -> [RemoteWorkspace] {
        if hostID == selectedHostID {
            return document.workspaces
        }
        return hosts[hostID]?.document.workspaces ?? []
    }

    /// Returns running sessions with live token usage belonging strictly to the given host.
    public func liveTokenUsageSessions(for hostID: String) -> [RemoteSession] {
        let hostSessions = hostID == selectedHostID
            ? sessions
            : (hosts[hostID]?.sessions ?? [])
        return hostSessions.filter {
            $0.state == "running" && ($0.tokenUsage?.totalTokens ?? 0) > 0
        }
    }
    private var authorizeTailscalePeer: (TailscalePeerDevice) async throws -> HostConnection = {
        try await TailscaleDeviceAuthorizer.authorize(peer: $0)
    }
    private let connectionStore: WorkspaceConnectionStore
    private let logger = Logger(subsystem: "com.tentacle", category: "workspace")
    public var selectedHostID: String? { didSet {
        guard oldValue != selectedHostID else { return }
        let cached = selectedHostID.flatMap { hosts[$0] }
        sessions = cached?.sessions ?? []; document = cached?.document ?? .init()
        hasLoadedSessions = cached != nil && cached?.updatedAt != nil
        isLoading = cached?.phase == .connecting
        error = nil
        restoreSelection()
    } }
    public var selectedWorkspaceID: String? { didSet { saveSelection() } }
    public var selectedTabID: String? { didSet { saveSelection() } }
    public var selectedSessionID: String? { didSet { logger.info("[INTERACTION] pane_switch"); saveSelection() } }
    public var error: String?
    public private(set) var hasLoadedSessions = false
    public private(set) var isLoading = false
    public var selectedConnection: HostConnection? { connections.first { $0.id == selectedHostID } }
    public var selectedWorkspace: RemoteWorkspace? { document.workspaces.first { $0.id == selectedWorkspaceID } }
    public var selectedTab: RemoteTab? { selectedWorkspace?.tabs.first { $0.id == selectedTabID } }
    public var visibleSessions: [RemoteSession] {
        if let tab = selectedTab { return tab.sessionIds.compactMap { id in sessions.first { $0.id == id } } }
        if let workspace = selectedWorkspace { return workspace.tabs.flatMap(\.sessionIds).compactMap { id in sessions.first { $0.id == id } } }
        return sessions
    }
    /// Desktop terminal tabs flatten legacy groups without altering remote sessions.
    public var terminalTabs: [RemoteSession] {
        guard let workspace = selectedWorkspace else { return sessions }
        var seen = Set<String>()
        return workspace.tabs.flatMap(\.sessionIds).compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return sessions.first { $0.id == id }
        }
    }
    /// Every terminal in a stable order: workspace/tab document order first,
    /// then ungrouped terminals by creation time. Used by the iOS "All
    /// terminals" scope so returning from a terminal never reshuffles the list.
    public var allTerminalSessions: [RemoteSession] {
        TerminalOrdering.documentOrder(sessions, document: document)
    }
    /// Every terminal for a specific host in stable document order.
    public func orderedSessions(for hostID: String) -> [RemoteSession] {
        if hostID == selectedHostID {
            return allTerminalSessions
        }
        guard let snapshot = hosts[hostID] else { return [] }
        return TerminalOrdering.documentOrder(snapshot.sessions, document: snapshot.document)
    }
    /// Persisted tab groups can outlive their terminals. Only populated groups
    /// are destinations in the desktop terminal menu; keep empty groups in the
    /// document so workspace configuration and future creation remain intact.
    public var terminalMoveDestinations: [RemoteWorkspace] {
        let existingIDs = Set(sessions.map(\.id))
        return document.workspaces.compactMap { workspace in
            var destination = workspace
            destination.tabs = workspace.tabs.filter { tab in
                tab.sessionIds.contains(where: existingIDs.contains)
            }
            return destination.tabs.isEmpty ? nil : destination
        }
    }
    public init() {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_CONNECTION_FILE"] {
            connectionStore = WorkspaceConnectionStore()
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                if let list = try? JSONDecoder().decode([HostConnection].self, from: data) {
                    for connection in list {
                        try connectionStore.update(connection.id, with: connection)
                    }
                } else {
                    let connection = try JSONDecoder().decode(HostConnection.self, from: data)
                    try connectionStore.update(connection.id, with: connection)
                }
            } catch { self.error = error.localizedDescription }
            connectionStore.observe(self)
            return
        }
        #endif
        connectionStore = .shared
        do { try connectionStore.reload() } catch { self.error = error.localizedDescription }
        connectionStore.observe(self)
    }
    init(
        connections: [HostConnection],
        makeClient: @escaping (HostConnection) -> any WorkspaceService,
        authorizeTailscalePeer: ((TailscalePeerDevice) async throws -> HostConnection)? = nil,
        connectionStore: WorkspaceConnectionStore? = nil
    ) {
        self.connectionStore = connectionStore ?? WorkspaceConnectionStore(connections)
        self.makeClient = makeClient
        self.connectionStore.observe(self)
        if let authorizeTailscalePeer {
            self.authorizeTailscalePeer = authorizeTailscalePeer
        }
    }

    public func existingConnection(for peer: TailscalePeerDevice) -> HostConnection? {
        connections.first { peer.matches(connection: $0) }
    }

    @discardableResult
    public func connectTailscalePeer(_ peer: TailscalePeerDevice) async throws -> HostConnection {
        if let existing = existingConnection(for: peer) {
            let expectedURL = peer.preferredURL(port: existing.baseURL.port ?? 8443)
            // A node-bound client resolves the current address on each request.
            // Trying its existing pin and token first avoids rotating a live grant.
            if existing.tailscaleNodeID == peer.id || expectedURL == nil || existing.baseURL == expectedURL {
                do {
                    _ = try await client(for: existing).info()
                    try Task.checkCancellation()
                    if existing.tailscaleNodeID != peer.id {
                        let tagged = HostConnection(
                            hostId: existing.hostId,
                            baseURL: existing.baseURL,
                            token: existing.token,
                            certificateSHA256: existing.certificateSHA256,
                            displayName: existing.displayName,
                            ssh: existing.ssh,
                            tailscaleNodeID: peer.id
                        )
                        try connectionStore.update(existing.id, with: tagged)
                    }
                    selectedHostID = existing.id
                    await refresh()
                    return connections.first { $0.id == existing.id } ?? existing
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Existing token/cert/endpoint failed; fall through to seamless same-account re-authorization.
                }
            }
        }
        let authorized = try await authorizeTailscalePeer(peer)
        try Task.checkCancellation()
        try await pair(connection: authorized)
        return connections.first { $0.id == authorized.id } ?? authorized
    }
    public func pair(json: String) async {
        error = nil
        do {
            let connection = try JSONDecoder().decode(HostConnection.self, from: Data(json.utf8))
            try await pair(connection: connection)
        } catch { self.error = error.localizedDescription }
    }
    public func pair(connection: HostConnection) async throws {
            guard !connection.hostId.isEmpty, !connection.token.isEmpty else { throw ServiceError(L10n.string(.errorWorkspaceMissingPairingFields)) }
            let info = try await client(for: connection).info()
            try Task.checkCancellation()
            let existingNodeID = connections.first { $0.id == connection.id }?.tailscaleNodeID
            let named = HostConnection(
                hostId: connection.hostId,
                baseURL: connection.baseURL,
                token: connection.token,
                certificateSHA256: connection.certificateSHA256,
                displayName: connection.displayName ?? info.name,
                ssh: connection.ssh,
                tailscaleNodeID: connection.tailscaleNodeID ?? existingNodeID
            )
            try connectionStore.update(named.id, with: named)
            selectedHostID = named.id
            await refresh()
    }
    public func refresh() async {
        guard let id = selectedHostID else { return }
        await refreshHost(id, reportError: true)
    }
    public func refreshAllHosts(
        excluding excludedHostID: String? = nil,
        reportErrors: Bool = false,
        background: Bool = true
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections where connection.id != excludedHostID {
                group.addTask {
                    await self.refreshHost(connection.id, reportError: reportErrors, background: background)
                }
            }
        }
    }
    public func refreshHost(_ id: String, reportError: Bool = false, background: Bool = false) async {
        _ = await loadHost(id, reportError: reportError, background: background)
    }

    /// Creating a terminal publishes both catalog and workspace changes. The
    /// create response already installs the session. Reconcile once after the
    /// initial mount, without delaying direct refreshes or notification routes.
    public func scheduleCatalogRefresh(_ id: String) {
        guard catalogRefreshTasks[id] == nil,
              let host = connections.first(where: { $0.id == id }) else { return }
        catalogRefreshTasks[id] = Task { [weak self] in
            if host.isLocal {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.catalogRefreshTasks[id] = nil
            await self.refreshHost(id, background: true)
        }
    }

    @ObservationIgnored private var notificationLoads: Set<String> = []

    /// The initial window and the notification delegate can request the same
    /// catalog. The window observes the published snapshot and routes the latest click.
    public func refreshForNotification(_ id: String, reportError: Bool = false) async {
        guard notificationLoads.insert(id).inserted else { return }
        defer { notificationLoads.remove(id) }
        // Never replace a warm window's previews with a partial list.
        _ = await loadHost(id, reportError: reportError, snapshot: hosts[id]?.updatedAt == nil)
    }

    private func loadHost(_ id: String, reportError: Bool = false, background: Bool = false, snapshot: Bool = false) async -> Bool {
        logger.info("[INTERACTION] workspace_refresh")
        guard let connection = connections.first(where: { $0.id == id }) else { return false }
        var cached = hosts[id] ?? .init()
        // An in-flight foreground load may be initializing the local workspace.
        if background && cached.phase == .connecting { return false }
        let generation = UUID(); refreshGenerations[id] = generation
        let silentBackground = background && cached.updatedAt != nil && cached.phase == .online
        if !silentBackground {
            cached.phase = .connecting; cached.error = nil; hosts[id] = cached
            if selectedHostID == id { isLoading = true; if reportError { error = nil } }
        }
        defer { if !silentBackground, refreshGenerations[id] == generation, selectedHostID == id { isLoading = false } }
        do {
            let service = client(for: connection)
            let info = try await service.info()
            let supportsWorkspace = info.capabilities?.contains("workspace") == true
            let supportsReplies = info.capabilities?.contains("terminalReplies") == true
            let supportsFilePreview = info.supportsFilePreview
            let supportsLocalhostProxy = info.supportsLocalhostProxy
            let supportsURLFetch = info.supportsURLFetch
            let supportsSessionDiff = info.supportsSessionDiff
            let supportsSessionTranscript = info.supportsSessionTranscript
            let supportsAgentSessionCatalog = info.supportsAgentSessionCatalog
            let supportsTokenUsage = info.supportsTokenUsage
            let supportsSessionRelay = info.supportsSessionRelay
            let supportsMCPAutoWire = info.supportsMCPAutoWire
            let supportsGitWorktree = info.supportsGitWorktree
            let supportsMultiAgentRuns = info.supportsMultiAgentRuns
            let supportsDiffComments = info.supportsDiffComments
            async let loadedSessions = snapshot ? service.sessionSnapshot() : service.sessions()
            let newDocument = supportsWorkspace ? try await service.workspace() : RemoteWorkspaceDocument()
            let newSessions = TerminalOrdering.creationOrder(try await loadedSessions)
            try Task.checkCancellation()
            if refreshGenerations[id] == generation, connections.contains(where: { $0.id == id }) {
                var snapshot = WorkspaceHostSnapshot(
                    sessions: newSessions,
                    workspaceSupported: supportsWorkspace,
                    supportsPaneLayouts: info.capabilities?.contains("paneLayouts") == true,
                    supportsTerminalReplies: supportsReplies,
                    supportsFilePreview: supportsFilePreview,
                    supportsLocalhostProxy: supportsLocalhostProxy,
                    supportsURLFetch: supportsURLFetch,
                    supportsSessionDiff: supportsSessionDiff,
                    supportsSessionTranscript: supportsSessionTranscript,
                    supportsAgentSessionCatalog: supportsAgentSessionCatalog,
                    supportsTokenUsage: supportsTokenUsage,
                    supportsSessionRelay: supportsSessionRelay,
                    supportsMCPAutoWire: supportsMCPAutoWire,
                    supportsGitWorktree: supportsGitWorktree,
                    supportsMultiAgentRuns: supportsMultiAgentRuns,
                    supportsDiffComments: supportsDiffComments,
                    phase: .online,
                    updatedAt: Date()
                )
                snapshot.setDocument(newDocument)
                hosts[id] = snapshot
                if let index = connections.firstIndex(where: { $0.id == connection.id }), connections[index].displayName != info.name, !connection.isLocal {
                    connections[index] = HostConnection(
                        hostId: connection.hostId,
                        baseURL: connection.baseURL,
                        token: connection.token,
                        certificateSHA256: connection.certificateSHA256,
                        displayName: info.name,
                        ssh: connection.ssh,
                        tailscaleNodeID: connection.tailscaleNodeID
                    )
                }
                if selectedHostID == id { applySelectedSnapshot(snapshot) }
                return true
            }
        } catch {
            guard refreshGenerations[id] == generation, connections.contains(where: { $0.id == id }) else { return false }
            var cached = hosts[id] ?? .init()
            cached.phase = Task.isCancelled ? .idle : .failed
            cached.error = Task.isCancelled ? nil : error.localizedDescription
            hosts[id] = cached
            if reportError, selectedHostID == id, !Task.isCancelled { self.error = error.localizedDescription }
        }
        return false
    }
    private func applySelectedSnapshot(_ snapshot: WorkspaceHostSnapshot) {
        // Preserve visual order before replacing the snapshot so removal selects a neighbor.
        let previousTerminalIDs = terminalTabs.map(\.id)
        let previousSessionID = selectedSessionID
        sessions = snapshot.sessions; document = snapshot.document; hasLoadedSessions = true
        if UserDefaults.standard.array(forKey: "workspace.selection.\(selectedHostID ?? "")") == nil, let first = document.workspaces.first {
            selectedWorkspaceID = first.id; selectTab(first.tabs.first?.id)
        } else if !document.workspaces.contains(where: { $0.id == selectedWorkspaceID }) { selectedWorkspaceID = nil; selectedTabID = nil }
        if selectedTabID != nil, selectedTab == nil { selectedTabID = nil }
        if selectedTabID == nil, let firstTab = selectedWorkspace?.tabs.first {
            selectedTabID = firstTab.id
        }
        if !sessions.contains(where: { $0.id == selectedSessionID }) {
            if let previousSessionID, let index = previousTerminalIDs.firstIndex(of: previousSessionID) {
                let remaining = Set(terminalTabs.map(\.id))
                let neighbors = Array(previousTerminalIDs[..<index].reversed())
                    + Array(previousTerminalIDs.dropFirst(index + 1))
                let next = neighbors.first(where: remaining.contains) ?? terminalTabs.first?.id
                if let next, let tab = selectedWorkspace?.tabs.first(where: { $0.sessionIds.contains(next) }) {
                    selectedTabID = tab.id
                }
                selectedSessionID = next
            } else {
                selectedSessionID = visibleSessions.first?.id
            }
        }
    }

    /// A successful close is authoritative even if the subsequent refresh fails.
    private func removeClosedSession(_ sessionID: String, hostID: String) {
        // In-flight reads may still contain the deleted session.
        refreshGenerations[hostID] = nil
        guard var snapshot = hosts[hostID] else { return }
        snapshot.sessions.removeAll { $0.id == sessionID }
        var updated = snapshot.sourceDocument
        for wi in updated.workspaces.indices {
            for ti in updated.workspaces[wi].tabs.indices {
                updated.workspaces[wi].tabs[ti].sessionIds.removeAll { $0 == sessionID }
            }
        }
        snapshot.setDocument(updated)
        snapshot.phase = .online
        snapshot.updatedAt = Date()
        hosts[hostID] = snapshot
        if selectedHostID == hostID {
            isLoading = false
            applySelectedSnapshot(snapshot)
        }
    }

    /// Update cached live directory, git branch, and active agent metadata for an active session without triggering a full refresh.
    public func updateSessionMetadata(
        hostID: String,
        sessionID: String,
        cwd: String?,
        gitBranch: String?,
        agent: String? = nil
    ) {
        let normalizedCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCwd = normalizedCwd?.isEmpty == false ? normalizedCwd : nil
        guard effectiveCwd != nil || gitBranch != nil || agent != nil else { return }
        guard var snapshot = hosts[hostID],
              let index = snapshot.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let existing = snapshot.sessions[index]
        let updatedCwd = effectiveCwd ?? existing.cwd
        let updatedBranch: String? = if let gitBranch {
            SidebarTerminalMetadata.normalizedBranch(gitBranch)
        } else {
            existing.gitBranch
        }
        let updatedAgent: String? = if let agent {
            TerminalAgent.normalized(agent)
        } else {
            existing.agent
        }
        guard updatedCwd != existing.cwd || updatedBranch != existing.gitBranch || updatedAgent != existing.agent else { return }
        let updatedUsage: RemoteSessionTokenUsage? = (updatedAgent != existing.agent) ? nil : existing.tokenUsage
        let updated = RemoteSession(
            id: existing.id,
            title: existing.title,
            cwd: updatedCwd,
            gitBranch: updatedBranch,
            agent: updatedAgent,
            tokenUsage: updatedUsage,
            state: existing.state,
            createdAt: existing.createdAt,
            exitCode: existing.exitCode,
            cols: existing.cols,
            rows: existing.rows,
            lastOutputAt: existing.lastOutputAt,
            preview: existing.preview
        )
        snapshot.sessions[index] = updated
        hosts[hostID] = snapshot
        if selectedHostID == hostID, let selectedIndex = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[selectedIndex] = updated
        }
    }

    /// Immediately updates a session's lifecycle state in the local cache (e.g., when a dormant session revives on WS ready).
    public func updateSessionState(hostID: String, sessionID: String, state: String) {
        let normalized = state.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              var snapshot = hosts[hostID],
              let index = snapshot.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let existing = snapshot.sessions[index]
        guard existing.state != normalized else { return }
        let updated = RemoteSession(
            id: existing.id,
            title: existing.title,
            cwd: existing.cwd,
            gitBranch: existing.gitBranch,
            agent: existing.agent,
            tokenUsage: existing.tokenUsage,
            state: normalized,
            createdAt: existing.createdAt,
            exitCode: normalized == "running" ? nil : existing.exitCode,
            cols: existing.cols,
            rows: existing.rows,
            lastOutputAt: existing.lastOutputAt,
            preview: existing.preview
        )
        snapshot.sessions[index] = updated
        hosts[hostID] = snapshot
        if selectedHostID == hostID, let selectedIndex = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[selectedIndex] = updated
        }
    }

    public func updateSessionTokenUsage(
        hostID: String,
        sessionID: String,
        tokenUsage: RemoteSessionTokenUsage?
    ) {
        guard var snapshot = hosts[hostID],
              let index = snapshot.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let existing = snapshot.sessions[index]
        guard existing.tokenUsage != tokenUsage else { return }
        let updated = RemoteSession(
            id: existing.id,
            title: existing.title,
            cwd: existing.cwd,
            gitBranch: existing.gitBranch,
            agent: existing.agent,
            tokenUsage: tokenUsage,
            state: existing.state,
            createdAt: existing.createdAt,
            exitCode: existing.exitCode,
            cols: existing.cols,
            rows: existing.rows,
            lastOutputAt: existing.lastOutputAt,
            preview: existing.preview
        )
        snapshot.sessions[index] = updated
        hosts[hostID] = snapshot
        if selectedHostID == hostID, let selectedIndex = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[selectedIndex] = updated
        }
    }

    public func rememberedSessionID(hostID: String, workspace: RemoteWorkspace) -> String? {
        let memory = UserDefaults.standard.dictionary(forKey: "workspace.focus.\(hostID)") as? [String: String] ?? [:]
        if let savedTabID = memory["workspace:" + workspace.id],
           let savedSessionID = memory["tab:" + savedTabID],
           workspace.tabs.contains(where: { $0.id == savedTabID && $0.sessionIds.contains(savedSessionID) }) {
            return savedSessionID
        }
        for tab in workspace.tabs {
            if let savedSessionID = memory["tab:" + tab.id], tab.sessionIds.contains(savedSessionID) {
                return savedSessionID
            }
        }
        return nil
    }

    public func focus(hostID: String, workspaceID: String?) {
        guard connections.contains(where: { $0.id == hostID }) else { return }
        selectedHostID = hostID
        if selectedWorkspaceID == workspaceID { saveSelection(); return }
        let memory = UserDefaults.standard.dictionary(forKey: "workspace.focus.\(hostID)") as? [String: String] ?? [:]
        selectedWorkspaceID = workspaceID
        let savedTab = workspaceID.flatMap { memory["workspace:" + $0] }
        selectTab(selectedWorkspace?.tabs.first(where: { $0.id == savedTab })?.id ?? selectedWorkspace?.tabs.first?.id)
    }
    public func selectTab(_ id: String?) {
        let memory = UserDefaults.standard.dictionary(forKey: "workspace.focus.\(selectedHostID ?? "")") as? [String: String] ?? [:]
        let session = id.flatMap { memory["tab:" + $0] }
        selectedTabID = id
        selectedSessionID = selectedTab?.sessionIds.first(where: { $0 == session }) ?? selectedTab?.sessionIds.first
    }
    public func focus(hostID: String, sessionID: String) {
        guard connections.contains(where: { $0.id == hostID }) else { return }
        selectedHostID = hostID
        for workspace in document.workspaces {
            if let tab = workspace.tabs.first(where: { $0.sessionIds.contains(sessionID) }) {
                selectedWorkspaceID = workspace.id; selectedTabID = tab.id; selectedSessionID = sessionID; return
            }
        }
        selectedWorkspaceID = nil; selectedTabID = nil; selectedSessionID = sessionID
    }
    public func creationTarget(hostID: String, beside sessionID: String) -> WorkspaceCreationTarget {
        for workspace in hosts[hostID]?.document.workspaces ?? [] {
            if let tab = workspace.tabs.first(where: { $0.sessionIds.contains(sessionID) }) {
                return .init(hostID: hostID, workspaceID: workspace.id, tabID: tab.id)
            }
        }
        return .init(hostID: hostID, workspaceID: nil, tabID: nil)
    }

    public func create(
        title: String,
        cwd: String,
        preset: NewTerminalPreset,
        permissionProfile: AgentPermissionProfile? = nil,
        worktreeID: String? = nil,
        target: WorkspaceCreationTarget? = nil
    ) async -> RemoteSession? {
        let hostID = target?.hostID ?? creationTarget?.hostID
        let usePresetAPI = hostID.flatMap { supportsMCPAutoWire(for: $0) } == true && preset.hostPresetKey != nil
        return await create(
            title: title,
            cwd: cwd,
            script: usePresetAPI ? "" : preset.launchScript,
            presetKey: usePresetAPI ? preset.hostPresetKey : nil,
            permissionProfile: permissionProfile?.rawValue,
            worktreeID: worktreeID,
            target: target
        )
    }

    public func create(
        title: String,
        cwd: String,
        script: String,
        presetKey: String? = nil,
        permissionProfile: String? = nil,
        worktreeID: String? = nil,
        target: WorkspaceCreationTarget? = nil
    ) async -> RemoteSession? {
        guard let target = target ?? creationTarget,
              let connection = connections.first(where: { $0.id == target.hostID }), !savingHosts.contains(connection.id) else { return nil }
        let original = hosts[connection.id]?.sourceDocument ?? .init()
        savingHosts.insert(connection.id); defer { finishSave(connection.id) }
        if selectedHostID == connection.id { error = nil }
        logger.info("[INTERACTION] pane_create")
        do {
            let payload = try JSONEncoder().encode([connection.id, target.workspaceID ?? "", target.tabID ?? "", title, cwd, script, presetKey ?? "", permissionProfile ?? "", worktreeID ?? ""])
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            let requestKey = "workspace.pending-create." + digest
            let requestID = UserDefaults.standard.string(forKey: requestKey) ?? UUID().uuidString
            UserDefaults.standard.set(requestID, forKey: requestKey)
            let service = client(for: connection)
            let result: RemoteSession
            do {
                if presetKey != nil || worktreeID != nil {
                    result = try await service.create(
                        title: title,
                        cwd: cwd,
                        script: script,
                        preset: presetKey,
                        permissionProfile: permissionProfile,
                        worktreeID: worktreeID,
                        requestId: requestID
                    )
                } else {
                    result = try await service.create(title: title, cwd: cwd, script: script, requestId: requestID)
                }
            } catch let failure as ServiceError where failure.httpStatus == 409 && failure.code == "UNKNOWN_RESULT" {
                // Only retire a durable, inconclusive receipt after retrieving a fresh
                // session list. A transport failure always keeps the same request ID.
                guard await loadHost(connection.id),
                      UserDefaults.standard.string(forKey: requestKey) == requestID else { throw failure }
                UserDefaults.standard.removeObject(forKey: requestKey)
                throw ServiceError(L10n.string(.errorWorkspaceReviewCreate))
            }
            TerminalCreationStore().record(hostID: connection.hostId, sessionID: result.id)
            UserDefaults.standard.removeObject(forKey: requestKey)

            var changed = original
            var savedDocument: RemoteWorkspaceDocument?
            var resolvedTabID = target.tabID
            var associationError: String?
            if let wi = changed.workspaces.firstIndex(where: { $0.id == target.workspaceID }) {
                let ti: Int
                if let existingTab = target.tabID.flatMap({ tid in changed.workspaces[wi].tabs.firstIndex(where: { $0.id == tid }) }) {
                    ti = existingTab
                } else if let firstTab = changed.workspaces[wi].tabs.indices.first {
                    ti = firstTab
                    resolvedTabID = changed.workspaces[wi].tabs[ti].id
                } else {
                    let fallbackTab = RemoteTab(name: L10n.string(.workspaceDefaultTabName))
                    changed.workspaces[wi].tabs.append(fallbackTab)
                    ti = changed.workspaces[wi].tabs.count - 1
                    resolvedTabID = fallbackTab.id
                }
                if !changed.workspaces[wi].tabs[ti].sessionIds.contains(result.id) {
                    changed.workspaces[wi].tabs[ti].sessionIds.append(result.id)
                }
                do { savedDocument = try await service.saveWorkspace(changed) }
                catch { associationError = L10n.string(.errorWorkspaceAssociateFailed) }
            }

            if let associationError {
                await refreshHost(connection.id)
                recordOperationError(associationError, hostID: connection.id)
                return nil
            }

            // Apply authoritative result immediately so the terminal mounts and connects without waiting on a full refresh.
            refreshGenerations[connection.id] = nil
            var snapshot = hosts[connection.id] ?? .init()
            if !snapshot.sessions.contains(where: { $0.id == result.id }) {
                snapshot.sessions = TerminalOrdering.creationOrder(snapshot.sessions + [result])
            }
            if let savedDocument {
                snapshot.setDocument(savedDocument)
                snapshot.workspaceSupported = true
            }
            snapshot.phase = .online
            snapshot.updatedAt = Date()
            hosts[connection.id] = snapshot

            if selectedHostID == connection.id {
                let stillOnTarget = selectedWorkspaceID == target.workspaceID
                    && (selectedTabID == target.tabID || (target.tabID == nil && selectedTabID == nil))
                sessions = snapshot.sessions
                document = snapshot.document
                hasLoadedSessions = true
                isLoading = false
                if stillOnTarget {
                    if let resolvedTabID, selectedWorkspaceID == target.workspaceID {
                        selectedTabID = resolvedTabID
                    }
                    selectedSessionID = result.id
                }
            }
            return result
        } catch { recordOperationError(error.localizedDescription, hostID: connection.id); return nil }
    }
    private func recordOperationError(_ message: String, hostID: String) {
        if var snapshot = hosts[hostID] { snapshot.error = message; hosts[hostID] = snapshot }
        if selectedHostID == hostID { error = message }
    }
    public func close(_ session: RemoteSession) async {
        guard let hostID = selectedHostID else { return }
        await close(session, hostID: hostID)
    }
    public func close(_ session: RemoteSession, hostID: String) async {
        guard let connection = connections.first(where: { $0.id == hostID }) else { return }
        logger.info("[INTERACTION] pane_close")
        do {
            try await client(for: connection).close(session.id)
            TerminalCreationStore().remove(hostID: connection.hostId, sessionID: session.id)
            removeClosedSession(session.id, hostID: connection.id)
            await refreshHost(connection.id, background: true)
        }
        catch { recordOperationError(error.localizedDescription, hostID: connection.id) }
    }
    public func closeAll(_ sessions: [RemoteSession], hostID: String) async {
        guard !sessions.isEmpty, !savingHosts.contains(hostID),
              let connection = connections.first(where: { $0.id == hostID }) else { return }
        savingHosts.insert(hostID)
        defer { finishSave(hostID) }
        logger.info("[INTERACTION] pane_close_all")
        let service = client(for: connection)
        var failures: [String] = []
        var seen = Set<String>()
        for session in sessions where seen.insert(session.id).inserted {
            do {
                try await service.close(session.id)
                TerminalCreationStore().remove(hostID: connection.hostId, sessionID: session.id)
                removeClosedSession(session.id, hostID: hostID)
            } catch {
                failures.append("\(session.title): \(error.localizedDescription)")
            }
        }
        await refreshHost(hostID, reportError: true, background: true)
        if !failures.isEmpty { recordOperationError(failures.joined(separator: "\n"), hostID: hostID) }
    }
    public func rename(_ session: RemoteSession, title: String) async {
        guard let hostID = selectedHostID else { return }
        await rename(session, hostID: hostID, title: title)
    }
    public func rename(_ session: RemoteSession, hostID: String, title: String) async {
        guard let connection = connections.first(where: { $0.id == hostID }),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        logger.info("[INTERACTION] pane_rename")
        do { try await client(for: connection).renameSession(session.id, title: title); await refreshHost(connection.id, background: true) }
        catch { recordOperationError(error.localizedDescription, hostID: connection.id) }
    }
    public func editWorkspace(id: String? = nil, name: String, cwd: String = "", remove: Bool = false) async {
        logger.info("[INTERACTION] workspace_edit")
        let hostID = selectedHostID
        guard var changed = selectedHostID.flatMap({ hosts[$0]?.sourceDocument }) else { return }
        var createdID: String?
        if let index = changed.workspaces.firstIndex(where: { $0.id == id }) {
            if remove { changed.workspaces.remove(at: index) } else { changed.workspaces[index].name = name; changed.workspaces[index].cwd = cwd }
        } else if !remove, !name.isEmpty { let new = RemoteWorkspace(name: name, cwd: cwd, tabs: [.init(name: L10n.string(.workspaceDefaultTabName))]); changed.workspaces.append(new); createdID = new.id }
        await save(changed)
        if selectedHostID == hostID, let createdID, let workspace = document.workspaces.first(where: { $0.id == createdID }) { selectedWorkspaceID = createdID; selectedTabID = workspace.tabs.first?.id }
    }
    public func editTab(id: String? = nil, name: String, remove: Bool = false, move: Int = 0) async {
        logger.info("[INTERACTION] tab_edit")
        let hostID = selectedHostID
        guard var changed = selectedHostID.flatMap({ hosts[$0]?.sourceDocument }) else { return }
        guard let wi = changed.workspaces.firstIndex(where: { $0.id == selectedWorkspaceID }) else { return }
        var createdID: String?
        if let ti = changed.workspaces[wi].tabs.firstIndex(where: { $0.id == id }) {
            if remove { changed.workspaces[wi].tabs.remove(at: ti) }
            else if move != 0 { let tab = changed.workspaces[wi].tabs.remove(at: ti); changed.workspaces[wi].tabs.insert(tab, at: max(0, min(changed.workspaces[wi].tabs.count, ti + move))) }
            else { changed.workspaces[wi].tabs[ti].name = name }
        } else if !remove, !name.isEmpty { let tab = RemoteTab(name: name); changed.workspaces[wi].tabs.append(tab); createdID = tab.id }
        await save(changed)
        if selectedHostID == hostID, let createdID, selectedWorkspace?.tabs.contains(where: { $0.id == createdID }) == true { selectedTabID = createdID }
    }
    public func moveSession(_ id: String, tabID: String?, offset: Int? = nil) async {
        guard let hostID = selectedHostID else { return }
        await moveSession(id, hostID: hostID, tabID: tabID, offset: offset)
    }
    public func moveSession(_ id: String, hostID: String, tabID: String?, offset: Int? = nil) async {
        logger.info("[INTERACTION] pane_move")
        guard var changed = hosts[hostID]?.sourceDocument else { return }
        for wi in changed.workspaces.indices { for ti in changed.workspaces[wi].tabs.indices {
            if let offset, let index = changed.workspaces[wi].tabs[ti].sessionIds.firstIndex(of: id) {
                var ids = changed.workspaces[wi].tabs[ti].sessionIds; ids.remove(at: index); ids.insert(id, at: max(0, min(ids.count, index + offset))); changed.workspaces[wi].tabs[ti].sessionIds = ids
                await save(changed, hostID: hostID); return
            }
            changed.workspaces[wi].tabs[ti].sessionIds.removeAll { $0 == id }
        } }
        for wi in changed.workspaces.indices { for ti in changed.workspaces[wi].tabs.indices where changed.workspaces[wi].tabs[ti].id == tabID { changed.workspaces[wi].tabs[ti].sessionIds.append(id) } }
        await save(changed, hostID: hostID)
    }
    public var paneScope: String {
        guard selectedWorkspace != nil, let tab = selectedTab else { return "all" }
        return "tab/" + tab.id
    }

    public var scopedPaneIDs: [String] {
        if let tab = selectedTab { return tab.sessionIds }
        return terminalTabs.map(\.id)
    }

    public var remotePaneNodes: [RemotePaneNode]? {
        guard let host = selectedHostID else { return nil }
        return pendingLayouts[host]?[paneScope] ?? writingLayouts[host]?[paneScope] ?? document.paneLayouts?[paneScope]
    }

    public func savePaneLayout(_ tree: PaneLayout?, hostID: String, scope: String) async {
        guard hosts[hostID]?.supportsPaneLayouts == true else { return }
        pendingLayouts[hostID, default: [:]][scope] = tree?.wireNodes ?? []
        await flushLayouts(hostID)
    }

    // A second drag can finish before the preceding document PUT. Coalesce per
    // tab and build the next PUT against the revision returned by the first.
    private func finishSave(_ hostID: String) {
        savingHosts.remove(hostID)
        if pendingLayouts[hostID] != nil {
            Task { await flushLayouts(hostID) }
        }
    }

    private func flushLayouts(_ hostID: String) async {
        guard !savingHosts.contains(hostID),
              let queued = pendingLayouts.removeValue(forKey: hostID),
              let snapshot = hosts[hostID], snapshot.supportsPaneLayouts else { return }
        var doc = snapshot.sourceDocument
        for (scope, nodes) in queued {
            if scope != "all" {
                guard let tab = doc.workspaces.flatMap(\.tabs).first(where: { "tab/" + $0.id == scope }),
                      Set(nodes.filter { $0.axis == nil }.map(\.id)).isSubset(of: tab.sessionIds) else { continue }
            }
            if doc.paneLayouts == nil { doc.paneLayouts = [:] }
            doc.paneLayouts?[scope] = nodes
        }
        guard doc != snapshot.sourceDocument else { return }
        writingLayouts[hostID] = queued
        await save(doc, hostID: hostID)
        writingLayouts[hostID] = nil
    }

    private func save(_ changed: RemoteWorkspaceDocument) async {
        guard let hostID = selectedHostID else { return }
        await save(changed, hostID: hostID)
    }
    private func save(_ changed: RemoteWorkspaceDocument, hostID: String) async {
        guard let connection = connections.first(where: { $0.id == hostID }), !savingHosts.contains(connection.id),
              let supportsWorkspace = hosts[connection.id]?.workspaceSupported else { return }
        guard supportsWorkspace else {
            recordOperationError(L10n.string(.errorWorkspaceUnsupported), hostID: connection.id)
            return
        }
        savingHosts.insert(connection.id)
        if selectedHostID == connection.id { error = nil }
        defer { finishSave(connection.id) }
        do {
            let saved = try await client(for: connection).saveWorkspace(changed)
            refreshGenerations[connection.id] = nil
            var snapshot = hosts[connection.id] ?? .init()
            snapshot.setDocument(saved)
            snapshot.workspaceSupported = true
            snapshot.phase = .online
            snapshot.updatedAt = Date()
            hosts[connection.id] = snapshot
            if selectedHostID == connection.id {
                applySelectedSnapshot(snapshot)
            }
        } catch {
            await refreshHost(connection.id)
            recordOperationError(L10n.string(.errorWorkspaceSaveFailed, error.localizedDescription), hostID: connection.id)
        }
    }
    public func forget(_ id: String) {
        do { try connectionStore.update(id, with: nil) }
        catch { self.error = error.localizedDescription }
    }

    fileprivate func receiveConnections(_ updated: [HostConnection]) {
        for connection in connections {
            let replacement = updated.first { $0.id == connection.id }
            if replacement == nil || replacement?.token != connection.token ||
                replacement?.baseURL != connection.baseURL || replacement?.ssh != connection.ssh ||
                replacement?.certificateSHA256 != connection.certificateSHA256 {
                hosts[connection.id] = nil
                catalogRefreshTasks.removeValue(forKey: connection.id)?.cancel()
                refreshGenerations[connection.id] = nil
                clientCache[connection.id] = nil
                if selectedHostID == connection.id {
                    sessions = []
                    document = .init()
                    hasLoadedSessions = false
                }
                onConnectionInvalidated?(connection.id)
            }
        }
        connections = updated
        if selectedConnection == nil {
            selectedHostID = updated.first(where: \.isLocal)?.id ?? updated.first?.id
        }
    }

    private func saveSelection() {
        guard let id = selectedHostID, !restoringSelection else { return }
        UserDefaults.standard.set([selectedWorkspaceID ?? "", selectedTabID ?? "", selectedSessionID ?? ""], forKey: "workspace.selection.\(id)")
        if let workspace = selectedWorkspace, let tab = selectedTab {
            var memory = UserDefaults.standard.dictionary(forKey: "workspace.focus.\(id)") as? [String: String] ?? [:]
            memory["workspace:" + workspace.id] = tab.id
            if let session = selectedSessionID, tab.sessionIds.contains(session) { memory["tab:" + tab.id] = session }
            UserDefaults.standard.set(memory, forKey: "workspace.focus.\(id)")
        }
    }
    private func restoreSelection() {
        logger.info("[INTERACTION] layout_restore")
        restoringSelection = true
        defer { restoringSelection = false }
        let saved = UserDefaults.standard.stringArray(forKey: "workspace.selection.\(selectedHostID ?? "")") ?? []
        let values = (0..<3).map { index in saved.indices.contains(index) && !saved[index].isEmpty ? saved[index] : nil }
        selectedWorkspaceID = values[0]; selectedTabID = values[1]; selectedSessionID = values[2]
    }
}

public struct WorkspaceHostSnapshot: Sendable {
    public enum Phase: Sendable { case idle, connecting, online, failed }
    public var sessions: [RemoteSession] = []
    fileprivate var sourceDocument = RemoteWorkspaceDocument()
    public fileprivate(set) var document = RemoteWorkspaceDocument()

    fileprivate mutating func setDocument(_ source: RemoteWorkspaceDocument) {
        sourceDocument = source
        var visible = source
        let ids = Set(sessions.map(\.id))
        for wi in visible.workspaces.indices {
            for ti in visible.workspaces[wi].tabs.indices {
                visible.workspaces[wi].tabs[ti].sessionIds.removeAll { !ids.contains($0) }
            }
        }
        document = visible
    }
    public var workspaceSupported: Bool?
    public var supportsPaneLayouts = false
    public var supportsTerminalReplies = false
    public var supportsFilePreview = false
    public var supportsLocalhostProxy = false
    public var supportsURLFetch = false
    public var supportsSessionDiff = false
    public var supportsSessionTranscript = false
    public var supportsAgentSessionCatalog = false
    public var supportsTokenUsage = false
    public var supportsSessionRelay = false
    public var supportsMCPAutoWire = false
    public var supportsGitWorktree = false
    public var supportsMultiAgentRuns = false
    public var supportsDiffComments = false
    public var phase: Phase = .idle
    public var updatedAt: Date?
    public var error: String?
}

public struct WorkspaceCreationTarget: Sendable, Equatable {
    public let hostID: String
    public let workspaceID: String?
    public let tabID: String?

    public init(hostID: String, workspaceID: String?, tabID: String?) {
        self.hostID = hostID
        self.workspaceID = workspaceID
        self.tabID = tabID
    }
}

// Windows own their navigation and snapshots. Credential mutations are serialized
// on the main actor and published synchronously to every open workspace.
@MainActor final class WorkspaceConnectionStore {
    static let shared = WorkspaceConnectionStore(catalogSync: .shared, load: ConnectionVault.load, save: ConnectionVault.save)
    private let catalogSync: AgentSessionCatalogSync?
    private let observers = NSHashTable<WorkspaceModel>.weakObjects()
    private var connections: [HostConnection]
    private var unsavedLocal: HostConnection?
    private let load: (() throws -> [HostConnection])?
    private let save: ([HostConnection]) throws -> Void

    init(_ connections: [HostConnection] = [], catalogSync: AgentSessionCatalogSync? = nil, load: (() throws -> [HostConnection])? = nil,
         save: @escaping ([HostConnection]) throws -> Void = { _ in }) {
        self.connections = connections
        self.catalogSync = catalogSync
        catalogSync?.reconcile(connections)
        self.load = load
        self.save = save
    }

    func observe(_ model: WorkspaceModel) {
        observers.add(model)
        model.receiveConnections(connections)
    }

    func reload() throws {
        publish(try loadedConnections())
    }

    private func loadedConnections() throws -> [HostConnection] {
        var result = try load?() ?? connections
        if let unsavedLocal {
            result.removeAll { $0.id == unsavedLocal.id }
            result.insert(unsavedLocal, at: 0)
        }
        return result
    }

    func update(_ id: String, with connection: HostConnection?) throws {
        func replacing(in entries: [HostConnection]) -> [HostConnection] {
            var result = entries.filter { $0.id != id }
            if let connection {
                if connection.isLocal { result.insert(connection, at: 0) }
                else { result.append(connection) }
            }
            return result
        }
        do {
            let updated = replacing(in: try loadedConnections())
            try save(updated)
            unsavedLocal = nil
            publish(updated)
        } catch {
            // Local terminals must still work while Keychain is unavailable.
            if connection == nil, unsavedLocal?.id == id {
                unsavedLocal = nil
                publish(replacing(in: connections))
                return
            }
            guard let connection, connection.isLocal else { throw error }
            unsavedLocal = connection
            publish(replacing(in: connections))
        }
    }

    private func publish(_ updated: [HostConnection]) {
        guard updated != connections else { return }
        catalogSync?.reconcile(updated)
        connections = updated
        for observer in observers.allObjects { observer.receiveConnections(updated) }
    }
}
