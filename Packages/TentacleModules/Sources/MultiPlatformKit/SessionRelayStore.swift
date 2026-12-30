import Foundation
import Observation
import TentacleKit
import ConnectAPI

/// Cross-platform observable coordinator for Host-level cross-tab communication,
/// multi-agent runs, Git worktrees, and attention inbox items.
@MainActor @Observable public final class SessionRelayStore {
    public enum PaneNotificationSeverity: Equatable, Sendable {
        case none
        case completed
        case waiting
        case error
    }

    public struct HostRelayState: Sendable, Equatable {
        public var settings = RelaySettings()
        public var tabs: [RelayTabSummary] = []
        public var handoffs: [HandoffPacket] = []
        public var hookStatuses: [AgentHookStatus] = []
        public var runs: [AgentRun] = []
        public var attention: [AttentionItem] = []
        public var worktrees: [ManagedWorktree] = []
        public var playbooks: [PlaybookTemplate] = []
        public var boards: [String: RunBlackboard] = [:]
        public var auditEntries: [RelayAuditEntry] = []
        public var isConnected = false
        public var lastError: String?
    }

    public private(set) var states: [String: HostRelayState] = [:]
    @ObservationIgnored public var onFocusRequested: ((String, String) -> Void)?
    @ObservationIgnored public var onWorkspaceRefreshNeeded: ((String) -> Void)?

    private var streamTasks: [String: Task<Void, Never>] = [:]
    private var activeConnections: [String: HostConnection] = [:]

    public init() {}

    isolated deinit {
        for task in streamTasks.values {
            task.cancel()
        }
    }

    public func state(for hostID: String) -> HostRelayState {
        states[hostID] ?? HostRelayState()
    }

    public func connect(to connection: HostConnection) {
        if activeConnections[connection.id] == connection, streamTasks[connection.id] != nil {
            return
        }
        disconnect(hostID: connection.id)
        activeConnections[connection.id] = connection

        streamTasks[connection.id] = eventStream(for: connection)
    }

    public func disconnect(hostID: String) {
        tabRequests[hostID] = nil
        streamTasks.removeValue(forKey: hostID)?.cancel()
        activeConnections.removeValue(forKey: hostID)
        if var st = states[hostID] {
            st.isConnected = false
            states[hostID] = st
        }
    }

    public func reconcile(_ model: WorkspaceModel) {
        let hosts = model.connections.filter { model.supportsSessionRelay(for: $0.id) != false }
        for id in Array(activeConnections.keys) where !hosts.contains(where: { $0.id == id }) {
            disconnect(hostID: id)
            states[id] = nil
        }
        for host in hosts {
            connect(to: host)
            let known = Set(states[host.id]?.tabs.map(\.sessionId) ?? [])
            if let sessions = model.hosts[host.id]?.sessions, known != Set(sessions.map(\.id)) {
                reloadTabs(host.id)
            }
        }
    }

    @ObservationIgnored private var tabRequests: [String: UUID] = [:]
    private func reloadTabs(_ id: String) {
        guard let connection = activeConnections[id] else { return }
        let token = UUID()
        tabRequests[id] = token
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard self?.tabRequests[id] == token,
                  let tabs = try? await HostClient(connection: connection).relayTabs(),
                  let self, self.activeConnections[id] == connection, self.tabRequests[id] == token else { return }
            var st = self.state(for: id)
            st.tabs = tabs
            self.states[id] = st
        }
    }

    public func acknowledge(hostID: String, sessionID: String, activityUpdatedAt: String? = nil) {
        guard let host = activeConnections[hostID] else { return }
        // A cold snapshot may beat bus.ready. The Host matches the version
        // from the clicked notification even before the tabs have arrived.
        let version: String
        if let activityUpdatedAt, !activityUpdatedAt.isEmpty {
            version = activityUpdatedAt
        } else {
            guard let program = states[hostID]?.tabs.first(where: { $0.id == sessionID })?.program,
                  program.acknowledged != true, [.done, .error, .blocked].contains(program.state) else { return }
            version = program.updatedAt
        }
        Task {
            do {
                let data = try JSONEncoder().encode(["sessionId": sessionID, "updatedAt": version])
                _ = try await HostClient(connection: host).fetch([String: Bool].self, path: "v1/relay/activity/ack", method: "POST", body: data)
            } catch {
                guard activeConnections[hostID] == host else { return }
                states[hostID]?.lastError = error.localizedDescription
            }
        }
    }

    public func disconnectAll() {
        for id in Array(streamTasks.keys) {
            disconnect(hostID: id)
        }
    }

    public func refresh(connection: HostConnection, cwd: String? = nil) async {
        let client = HostClient(connection: connection)
        do {
            async let settings = client.relaySettings()
            async let tabs = client.relayTabs(all: true)
            async let handoffs = client.handoffs()
            async let hooks = client.relayHooksStatus()
            async let runsTask = try? client.runs()
            async let attentionTask = try? client.attentionItems()
            async let worktreesTask = try? client.worktrees(includeAll: false)
            async let playbooksTask = try? client.playbooks(cwd: cwd)
            async let auditTask = try? client.relayAudit()
            let baseline = state(for: connection.id)
            var st = baseline
            st.settings = try await settings
            st.tabs = try await tabs
            st.handoffs = try await handoffs
            st.hookStatuses = try await hooks
            if let runs = await runsTask { st.runs = runs }
            if let attention = await attentionTask { st.attention = attention }
            if let worktrees = await worktreesTask { st.worktrees = worktrees }
            if let playbooks = await playbooksTask { st.playbooks = playbooks }
            if let audit = await auditTask { st.auditEntries = audit }
            let latest = state(for: connection.id)
            if latest.tabs != baseline.tabs { st.tabs = latest.tabs }
            if latest.attention != baseline.attention { st.attention = latest.attention }
            if latest.runs != baseline.runs { st.runs = latest.runs }
            if latest.handoffs != baseline.handoffs { st.handoffs = latest.handoffs }
            st.isConnected = latest.isConnected
            st.lastError = nil
            states[connection.id] = st
        } catch {
            var st = states[connection.id] ?? HostRelayState()
            st.lastError = error.localizedDescription
            states[connection.id] = st
        }
    }

    public func createRun(connection: HostConnection, payload: CreateRunPayload) async throws -> AgentRun {
        let client = HostClient(connection: connection)
        let run = try await client.createRun(payload)
        upsertRun(run, hostID: connection.id)
        onWorkspaceRefreshNeeded?(connection.id)
        return run
    }

    public func spawnRunNode(connection: HostConnection, runID: String, payload: SpawnRunNodePayload) async throws -> (run: AgentRun, node: RunNode) {
        let client = HostClient(connection: connection)
        let result = try await client.spawnRunNode(runID: runID, payload: payload)
        upsertRun(result.run, hostID: connection.id)
        onWorkspaceRefreshNeeded?(connection.id)
        return result
    }

    public func broadcastToRun(connection: HostConnection, runID: String, body: String) async throws -> Int {
        let client = HostClient(connection: connection)
        return try await client.broadcastToRun(runID: runID, body: body)
    }

    public func abortRun(connection: HostConnection, runID: String, cleanupWorktrees: Bool = false) async throws -> AgentRun {
        let client = HostClient(connection: connection)
        let run = try await client.abortRun(runID: runID, cleanupWorktrees: cleanupWorktrees)
        upsertRun(run, hostID: connection.id)
        onWorkspaceRefreshNeeded?(connection.id)
        return run
    }

    public func refreshBlackboard(connection: HostConnection, runID: String) async throws -> RunBlackboard {
        let client = HostClient(connection: connection)
        let board = try await client.runBlackboard(runID: runID)
        var st = states[connection.id] ?? HostRelayState()
        st.boards[runID] = board
        states[connection.id] = st
        return board
    }

    public func updateBlackboard(connection: HostConnection, runID: String, payload: UpdateBlackboardPayload) async throws -> RunBlackboard {
        let client = HostClient(connection: connection)
        let board = try await client.updateRunBlackboard(runID: runID, payload: payload)
        var st = states[connection.id] ?? HostRelayState()
        st.boards[runID] = board
        states[connection.id] = st
        return board
    }

    public func respondAttention(connection: HostConnection, id: String, payload: RespondAttentionPayload) async throws -> AttentionItem {
        let client = HostClient(connection: connection)
        let item = try await client.respondAttention(id: id, payload: payload)
        upsertAttention(item, hostID: connection.id)
        return item
    }

    public func createWorktree(connection: HostConnection, payload: CreateWorktreePayload) async throws -> ManagedWorktree {
        let client = HostClient(connection: connection)
        let wt = try await client.createWorktree(payload)
        upsertWorktree(wt, hostID: connection.id)
        return wt
    }

    public func mergeWorktree(connection: HostConnection, id: String, payload: MergeWorktreePayload) async throws -> ManagedWorktree {
        let client = HostClient(connection: connection)
        let wt = try await client.mergeWorktree(id: id, payload: payload)
        upsertWorktree(wt, hostID: connection.id)
        onWorkspaceRefreshNeeded?(connection.id)
        return wt
    }

    public func detachToWorktree(connection: HostConnection, payload: DetachWorktreePayload) async throws -> (worktree: ManagedWorktree, session: RemoteSession?) {
        let client = HostClient(connection: connection)
        let result = try await client.detachToWorktree(payload)
        upsertWorktree(result.worktree, hostID: connection.id)
        onWorkspaceRefreshNeeded?(connection.id)
        return result
    }

    public func handoffWorktreeToMain(connection: HostConnection, id: String, cleanup: Bool = true) async throws -> ManagedWorktree {
        let client = HostClient(connection: connection)
        let wt = try await client.handoffWorktreeToMain(id: id, cleanup: cleanup)
        upsertWorktree(wt, hostID: connection.id)
        onWorkspaceRefreshNeeded?(connection.id)
        return wt
    }

    public func submitDiffComments(connection: HostConnection, sessionID: String, payload: DiffCommentsPayload) async throws -> DiffCommentsResponse {
        let client = HostClient(connection: connection)
        let resp = try await client.submitDiffComments(sessionID: sessionID, payload: payload)
        if let handoff = resp.handoff {
            upsertHandoff(handoff, hostID: connection.id)
            onWorkspaceRefreshNeeded?(connection.id)
        }
        return resp
    }

    public func openAttentionItems(for hostID: String) -> [AttentionItem] {
        (states[hostID]?.attention ?? []).filter(\.isOpen)
    }

    public var totalOpenAttentionCount: Int {
        states.values.reduce(0) { $0 + $1.attention.filter(\.isOpen).count }
    }

    public func allOpenAttentionEntries() -> [(hostID: String, item: AttentionItem)] {
        var out: [(hostID: String, item: AttentionItem)] = []
        for (hostID, st) in states {
            for item in st.attention where item.isOpen {
                out.append((hostID, item))
            }
        }
        return out.sorted { lhs, rhs in
            if lhs.item.priority != rhs.item.priority {
                return lhs.item.priority == "high"
            }
            return lhs.item.createdAt > rhs.item.createdAt
        }
    }

    public func activeRun(hostID: String, sessionID: String) -> AgentRun? {
        (states[hostID]?.runs ?? []).first { run in
            run.nodes.contains { $0.sessionId == sessionID }
        }
    }

    public func worktree(hostID: String, sessionID: String) -> ManagedWorktree? {
        (states[hostID]?.worktrees ?? []).first { $0.sessionId == sessionID && $0.isActive }
    }

    public func notificationSeverity(hostID: String, sessionID: String) -> PaneNotificationSeverity {
        let st = states[hostID]
        if let openAtt = st?.attention.first(where: { $0.isOpen && $0.sessionId == sessionID }) {
            switch openAtt.kind {
            case "error", "budget", "stall": return .error
            case "completed", "review_ready": return .completed
            default: return .waiting
            }
        }
        if let handoff = activeBannerHandoff(hostID: hostID, sessionID: sessionID),
           handoff.isDeferred || handoff.parsedStatus == .published {
            return .waiting
        }
        if let tab = st?.tabs.first(where: { $0.sessionId == sessionID }) {
            switch tab.programState {
            case .blocked: return .waiting
            case .done where tab.program?.acknowledged != true: return .completed
            case .error: return .error
            default: break
            }
        }
        return .none
    }

    /// Returns the next session needing human attention (for `⌘⌃U` rapid keyboard triage).
    public func nextAttentionSession(hostID: String, currentSessionID: String?) -> String? {
        var candidates: [String] = []
        for item in openAttentionItems(for: hostID) {
            if let sid = item.sessionId, !sid.isEmpty, !candidates.contains(sid) {
                candidates.append(sid)
            }
        }
        for tab in (states[hostID]?.tabs ?? []) where tab.programState == .blocked || tab.programState == .error {
            if !candidates.contains(tab.sessionId) {
                candidates.append(tab.sessionId)
            }
        }
        guard !candidates.isEmpty else { return nil }
        if let currentSessionID, let idx = candidates.firstIndex(of: currentSessionID) {
            return candidates[(idx + 1) % candidates.count]
        }
        return candidates.first
    }

    public func createHandoff(connection: HostConnection, payload: CreateHandoffPayload) async throws -> HandoffPacket {
        let client = HostClient(connection: connection)
        let packet = try await client.createHandoff(payload)
        upsertHandoff(packet, hostID: connection.id)
        if packet.target.mode == "new_session", packet.target.sessionId != nil {
            onWorkspaceRefreshNeeded?(connection.id)
        }
        return packet
    }

    public func deliverHandoff(
        connection: HostConnection,
        id: String,
        force: Bool = true
    ) async throws -> HandoffPacket {
        let client = HostClient(connection: connection)
        let packet = try await client.deliverHandoff(id: id, payload: DeliverHandoffPayload(force: force))
        upsertHandoff(packet, hostID: connection.id)
        if packet.target.mode == "new_session", packet.target.sessionId != nil {
            onWorkspaceRefreshNeeded?(connection.id)
        }
        return packet
    }

    public func updateHandoffStatus(
        connection: HostConnection,
        id: String,
        action: String,
        sessionID: String? = nil,
        summary: String? = nil,
        reason: String? = nil
    ) async throws -> HandoffPacket {
        let client = HostClient(connection: connection)
        let packet = try await client.updateHandoffStatus(
            id: id,
            action: action,
            sessionID: sessionID,
            summary: summary,
            reason: reason
        )
        upsertHandoff(packet, hostID: connection.id)
        return packet
    }

    public func handoffDetail(connection: HostConnection, id: String) async throws -> HandoffDetail {
        let client = HostClient(connection: connection)
        return try await client.handoffDetail(id: id)
    }

    public func updateSettings(connection: HostConnection, settings: RelaySettings) async throws -> RelaySettings {
        let client = HostClient(connection: connection)
        let updated = try await client.updateRelaySettings(settings)
        var st = states[connection.id] ?? HostRelayState()
        st.settings = updated
        states[connection.id] = st
        return updated
    }

    public func installHook(connection: HostConnection, agent: String, install: Bool) async throws -> [AgentHookStatus] {
        let client = HostClient(connection: connection)
        let hooks = try await client.installRelayHook(agent: agent, install: install)
        var st = states[connection.id] ?? HostRelayState()
        st.hookStatuses = hooks
        states[connection.id] = st
        return hooks
    }

    /// Returns the most relevant active handoff banner for the given terminal session:
    /// 1. Deferred or incoming handoff targeted at this session (Tab B)
    /// 2. Pending-trigger handoff waiting for this session to finish (Tab A)
    public func activeBannerHandoff(hostID: String, sessionID: String) -> HandoffPacket? {
        let list = states[hostID]?.handoffs ?? []
        if let incoming = list.first(where: {
            $0.target.sessionId == sessionID && !$0.parsedStatus.isTerminal
        }) {
            return incoming
        }
        if let pendingOutgoing = list.first(where: {
            $0.source.sessionId == sessionID && $0.parsedStatus == .pendingTrigger
        }) {
            return pendingOutgoing
        }
        return nil
    }

    public func pendingCount(hostID: String, sessionID: String) -> Int {
        let list = states[hostID]?.handoffs ?? []
        return list.filter {
            ($0.target.sessionId == sessionID && ($0.isDeferred || $0.parsedStatus == .published)) ||
            ($0.source.sessionId == sessionID && $0.parsedStatus == .pendingTrigger)
        }.count
    }

    private func upsertHandoff(_ packet: HandoffPacket, hostID: String) {
        var st = states[hostID] ?? HostRelayState()
        if let idx = st.handoffs.firstIndex(where: { $0.id == packet.id }) {
            st.handoffs[idx] = packet
        } else {
            st.handoffs.insert(packet, at: 0)
        }
        states[hostID] = st
    }

    private func upsertRun(_ run: AgentRun, hostID: String) {
        var st = states[hostID] ?? HostRelayState()
        if let idx = st.runs.firstIndex(where: { $0.id == run.id }) {
            st.runs[idx] = run
        } else {
            st.runs.insert(run, at: 0)
        }
        states[hostID] = st
    }

    private func upsertAttention(_ item: AttentionItem, hostID: String) {
        var st = states[hostID] ?? HostRelayState()
        if let idx = st.attention.firstIndex(where: { $0.id == item.id }) {
            st.attention[idx] = item
        } else {
            st.attention.insert(item, at: 0)
        }
        states[hostID] = st
    }

    private func upsertWorktree(_ wt: ManagedWorktree, hostID: String) {
        var st = states[hostID] ?? HostRelayState()
        if let idx = st.worktrees.firstIndex(where: { $0.id == wt.id }) {
            if wt.isActive {
                st.worktrees[idx] = wt
            } else {
                st.worktrees.remove(at: idx)
            }
        } else if wt.isActive {
            st.worktrees.insert(wt, at: 0)
        }
        states[hostID] = st
    }

    private func updateStreamStatus(hostID: String, error: Error? = nil) {
        var state = state(for: hostID)
        state.isConnected = false
        state.lastError = error?.localizedDescription
        states[hostID] = state
    }

    private func eventStream(for connection: HostConnection) -> Task<Void, Never> {
        Task { [weak self] in
            var backoffSeconds: Double = 1
            while !Task.isCancelled {
                let client = HostClient(connection: connection)
                do {
                    let (_, task) = try await client.openBusEventsWebSocket()
                    defer {
                        task.cancel(with: .goingAway, reason: nil)
                        // The client owns the session and its proxy.
                        withExtendedLifetime(client) {}
                    }
                    try Task.checkCancellation()
                    task.resume()
                    self?.updateStreamStatus(hostID: connection.id)

                    try await withTaskCancellationHandler {
                        var cursor = RelayCursor()
                        while !Task.isCancelled {
                            let message = try await task.receive()
                            try Task.checkCancellation()
                            let data: Data
                            switch message {
                            case .string(let text): data = Data(text.utf8)
                            case .data(let bytes): data = bytes
                            @unknown default: continue
                            }
                            guard cursor.accept(data) else { throw URLError(.cannotDecodeContentData) }
                            backoffSeconds = 1
                            self?.handleBusFrame(data, hostID: connection.id)
                        }
                    } onCancel: {
                        // An idle socket may never produce another frame.
                        task.cancel(with: .goingAway, reason: nil)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.updateStreamStatus(hostID: connection.id, error: error)
                    try? await Task.sleep(for: .seconds(backoffSeconds))
                    backoffSeconds = min(backoffSeconds * 2, 15)
                }
            }
        }
    }

    func handleBusFrame(_ data: Data, hostID: String) {
        struct TypeProbe: Decodable { let type: String }
        guard let probe = try? JSONDecoder().decode(TypeProbe.self, from: data) else { return }

        if probe.type == "session.focus_requested" {
            struct Request: Decodable { let sessionId: String }
            if let request = try? JSONDecoder().decode(Request.self, from: data), !request.sessionId.isEmpty {
                onFocusRequested?(hostID, request.sessionId)
            }
            return
        }
        if probe.type == "workspace.changed" {
            onWorkspaceRefreshNeeded?(hostID)
            return
        }
        if probe.type == "session.catalog_changed" {
            reloadTabs(hostID)
            onWorkspaceRefreshNeeded?(hostID)
            return
        }
        if probe.type == "program.changed" {
            struct Payload: Decodable { let sessionId: String; let program: ProgramActivity? }
            struct Frame: Decodable { let payload: Payload }
            guard let payload = try? JSONDecoder().decode(Frame.self, from: data).payload else { return }
            guard var st = states[hostID], let i = st.tabs.firstIndex(where: { $0.id == payload.sessionId }) else {
                reloadTabs(hostID)
                return
            }
            let previous = st.tabs[i].program
            st.tabs[i].program = payload.program
            states[hostID] = st
            if let program = payload.program, program.acknowledged != true,
               [.blocked, .error, .done].contains(program.state),
               previous?.state != program.state || previous?.acknowledged == true {
                TerminalNotificationRouter.shared.postTerminalAlert(
                    hostID: hostID, sessionID: payload.sessionId, sessionTitle: st.tabs[i].title,
                    kind: "activity", title: nil, body: program.state.label, activity: program.state, activityUpdatedAt: program.updatedAt)
            }
            return
        }

        if probe.type == "bus.ready" {
            struct ReadyFrame: Decodable {
                let settings: RelaySettings?
                let tabs: [RelayTabSummary]?
                let handoffs: [HandoffPacket]?
                let runs: [AgentRun]?
                let attention: [AttentionItem]?
                let worktrees: [ManagedWorktree]?
            }
            if let ready = try? JSONDecoder().decode(ReadyFrame.self, from: data) {
                var st = states[hostID] ?? HostRelayState()
                st.isConnected = true
                if let settings = ready.settings { st.settings = settings }
                if let tabs = ready.tabs { st.tabs = tabs }
                if let handoffs = ready.handoffs { st.handoffs = handoffs }
                if let runs = ready.runs { st.runs = runs }
                if let attention = ready.attention { st.attention = attention }
                if let worktrees = ready.worktrees { st.worktrees = worktrees }
                states[hostID] = st
            }
            return
        }

        if probe.type == "run.updated" || probe.type == "budget.warning" {
            struct RunFrame: Decodable { let payload: AgentRun? }
            if let ev = try? JSONDecoder().decode(RunFrame.self, from: data), let run = ev.payload {
                upsertRun(run, hostID: hostID)
            }
            return
        }

        if probe.type == "board.updated" {
            struct BoardFrame: Decodable { let payload: RunBlackboard? }
            if let ev = try? JSONDecoder().decode(BoardFrame.self, from: data), let board = ev.payload {
                var st = states[hostID] ?? HostRelayState()
                st.boards[board.runId] = board
                states[hostID] = st
            }
            return
        }

        if probe.type == "attention.created" || probe.type == "attention.resolved" {
            struct AttFrame: Decodable { let payload: AttentionItem? }
            if let ev = try? JSONDecoder().decode(AttFrame.self, from: data), let item = ev.payload {
                upsertAttention(item, hostID: hostID)
                if probe.type == "attention.created", item.isOpen, let session = item.sessionId {
                    TerminalNotificationRouter.shared.postTerminalAlert(hostID: hostID, sessionID: session,
                        sessionTitle: item.sessionTitle ?? "", kind: "attention", title: nil,
                        body: L10n.string(.activityBlocked))
                }
            }
            return
        }

        if probe.type == "worktree.created" || probe.type == "worktree.updated" {
            struct WTFrame: Decodable { let payload: ManagedWorktree? }
            if let ev = try? JSONDecoder().decode(WTFrame.self, from: data), let wt = ev.payload {
                upsertWorktree(wt, hostID: hostID)
            }
            return
        }

        if probe.type == "relay.audit" {
            struct AuditFrame: Decodable { let payload: RelayAuditEntry? }
            if let ev = try? JSONDecoder().decode(AuditFrame.self, from: data), let entry = ev.payload {
                var st = states[hostID] ?? HostRelayState()
                st.auditEntries.insert(entry, at: 0)
                if st.auditEntries.count > 100 {
                    st.auditEntries = Array(st.auditEntries.prefix(100))
                }
                states[hostID] = st
            }
            return
        }

        if probe.type.hasPrefix("handoff.") {
            struct HandoffEventFrame: Decodable {
                let payload: HandoffPacket?
            }
            if let ev = try? JSONDecoder().decode(HandoffEventFrame.self, from: data),
               let packet = ev.payload {
                upsertHandoff(packet, hostID: hostID)
                if probe.type == "handoff.running", packet.delivery.deliveredMethod == "new_session" {
                    onWorkspaceRefreshNeeded?(hostID)
                }
            }
            return
        }

        if probe.type == "session.activity_changed" {
            struct ActivityPayload: Decodable {
                let sessionId: String
                let activityState: String
                let hookActive: Bool?
            }
            struct ActivityFrame: Decodable { let payload: ActivityPayload? }
            if let ev = try? JSONDecoder().decode(ActivityFrame.self, from: data),
               let payload = ev.payload,
               var st = states[hostID],
               let idx = st.tabs.firstIndex(where: { $0.sessionId == payload.sessionId }) {
                let old = st.tabs[idx]
                st.tabs[idx] = RelayTabSummary(
                    sessionId: old.sessionId,
                    workspaceId: old.workspaceId,
                    tabId: old.tabId,
                    tabName: old.tabName,
                    alias: old.alias,
                    title: old.title,
                    cwd: old.cwd,
                    gitBranch: old.gitBranch,
                    agent: old.agent,
                    lastAgent: old.lastAgent,
                    state: old.state,
                    activityState: payload.activityState,
                    hookActive: payload.hookActive ?? old.hookActive,
                    lastOutputAt: old.lastOutputAt
                )
                st.tabs[idx].program = old.program
                states[hostID] = st
            }
        }
    }
}

struct RelayCursor {
    private struct Header: Decodable { let type: String; let seq: UInt64? }
    private var previous: UInt64?
    mutating func accept(_ data: Data) -> Bool {
        guard let frame = try? JSONDecoder().decode(Header.self, from: data) else { return false }
        guard let seq = frame.seq else { return true } // Pre-cursor hosts.
        if frame.type != "bus.ready", let previous, seq != previous &+ 1 { return false }
        previous = seq
        return true
    }
}

extension RelayTabSummary {
    public var needsAttention: Bool {
        program?.acknowledged != true && (programState == .blocked || programState == .error)
    }
}

public struct ActivityEntry: Identifiable, Sendable {
    public let hostID, hostName: String
    public let tab: RelayTabSummary
    public var id: String { hostID + "/" + tab.id }
    public var detail: String {
        [hostName, tab.tabName, tab.program?.title, tab.program?.message,
         tab.program?.progress.map { "\($0)%" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

public struct ActivitySection: Identifiable, Sendable {
    public let id, title: String
    public let entries: [ActivityEntry]
}

extension SessionRelayStore {
    public func hasPendingActivity(in connections: [HostConnection]) -> Bool {
        connections.contains { connection in
            guard let state = states[connection.id] else { return false }
            return state.attention.contains(where: \.isOpen) || state.tabs.contains(where: \.needsAttention)
        }
    }

    public func activitySections(_ connections: [HostConnection], byHost: Bool) -> [ActivitySection] {
        var entries: [ActivityEntry] = []
        for host in connections {
            for tab in state(for: host.id).tabs {
                entries.append(ActivityEntry(hostID: host.id, hostName: host.displayLabel, tab: tab))
            }
        }
        entries.sort {
            if $0.tab.program?.updatedAt != $1.tab.program?.updatedAt {
                return ($0.tab.program?.updatedAt ?? "") > ($1.tab.program?.updatedAt ?? "")
            }
            return $0.id < $1.id
        }
        if byHost {
            return connections.compactMap { host in
                let rows = entries.filter { $0.hostID == host.id }
                return rows.isEmpty ? nil : ActivitySection(id: host.id, title: host.displayLabel, entries: rows)
            }
        }
        return ProgramState.allCases.compactMap { state in
            let rows = entries.filter { $0.tab.programState == state }
            return rows.isEmpty ? nil : ActivitySection(id: state.rawValue, title: state.label, entries: rows)
        }
    }
}
