import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor MachineService: WorkspaceService {
    let id: String
    var removedSessions = Set<String>()
    var legacyGroups = false
    func useLegacyGroups() { legacyGroups = true }
    var fail = false
    var reads = 0
    var blocked = false
    var waiter: CheckedContinuation<Void, Never>?
    var response: CheckedContinuation<Void, Never>?
    init(_ id: String) { self.id = id }
    func setFailure(_ value: Bool) { fail = value }
    func block() { blocked = true }
    func waitForRead(atLeast count: Int = 1) async {
        if reads >= count { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func resume() { response?.resume(); response = nil }
    func info() throws -> HostInfo {
        if fail { throw ServiceError("fixture offline") }
        return try JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject: ["hostId": id, "name": id, "protocolVersion": 1, "capabilities": ["workspace"]]))
    }
    func sessions() async throws -> [RemoteSession] {
        reads += 1
        let title = "\(id)-\(reads)"
        waiter?.resume(); waiter = nil
        if blocked { blocked = false; await withCheckedContinuation { response = $0 } }
        return try (legacyGroups ? ["same-session", "second", "third", "ungrouped"] : ["same-session"]).filter { !removedSessions.contains($0) }.map { sessionID in try JSONDecoder().decode(RemoteSession.self, from: JSONSerialization.data(withJSONObject: ["id": sessionID, "title": title, "cwd": "/tmp", "state": "running", "createdAt": "now", "cols": 80, "rows": 24])) }
    }
    func workspace() -> RemoteWorkspaceDocument {
        if legacyGroups {
            return .init(workspaces: [.init(id: "same-workspace", name: id, tabs: [
                .init(id: "same-tab", name: "Old split", sessionIds: ["same-session", "second"]),
                .init(id: "other-tab", name: "Other", sessionIds: ["third", "second", "deleted"])
            ])])
        }
        return .init(workspaces: [.init(id: "same-workspace", name: id, tabs: [.init(id: "same-tab", name: "Shell", sessionIds: ["same-session"])])]) }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument { document }
    func create(title: String, cwd: String, script: String, requestId: String) async throws -> RemoteSession { try await sessions()[0] }
    func close(_ id: String) { removedSessions.insert(id) }
    func renameSession(_ id: String, title: String) {}
}

@MainActor struct MachineDirectoryTests {
    private func connection(_ id: String) -> HostConnection { .init(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture") }
    private func clean(_ ids: [String]) { for id in ids { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id); UserDefaults.standard.removeObject(forKey: "workspace.focus." + id) } }

    @Test func terminalTabsFlattenLegacySplitsAndRemainAvailableAcrossSelection() async {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        await service.useLegacyGroups()
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        #expect(model.terminalTabs.map(\.id) == ["same-session", "second", "third"])
        model.focus(hostID: id, sessionID: "third")
        #expect(model.selectedTabID == "other-tab")
        #expect(model.selectedSessionID == "third")
        #expect(model.terminalTabs.map(\.id) == ["same-session", "second", "third"])
        // UI projection must not rewrite legacy groups or lose their sessions.
        #expect(model.document.workspaces[0].tabs[0].sessionIds == ["same-session", "second"])
        model.focus(hostID: id, workspaceID: nil)
        #expect(model.terminalTabs.map(\.id) == ["same-session", "second", "third", "ungrouped"])
    }

    @Test(arguments: [
        ("third", "third", "second", "same-tab"),
        ("second", "second", "same-session", "same-tab"),
        ("same-session", "same-session", "second", "same-tab"),
        ("third", "second", "third", "other-tab")
    ])
    func closingTerminalSelectsLeftNeighborOrPreservesSelection(
        selected: String, closing: String, expected: String, expectedGroup: String
    ) async throws {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        await service.useLegacyGroups()
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        model.focus(hostID: id, sessionID: selected)
        let session = try #require(model.sessions.first { $0.id == closing })
        await model.close(session)
        #expect(!model.terminalTabs.contains { $0.id == closing })
        #expect(model.selectedSessionID == expected)
        #expect(model.selectedTabID == expectedGroup)
        // Subsequent periodic refresh must not send selection back to the first tab.
        await model.refresh()
        #expect(model.selectedSessionID == expected)
    }

    @Test func closingLastTerminalClearsSelection() async throws {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        await model.close(try #require(model.sessions.first))
        #expect(model.selectedSessionID == nil)
        #expect(model.terminalTabs.isEmpty)
    }

    @Test func removingMultipleTerminalsUsesNearestSurvivingLeftNeighbor() async {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        await service.useLegacyGroups()
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        model.focus(hostID: id, sessionID: "third")
        await service.close("second")
        await service.close("third")
        await model.refresh()
        #expect(model.selectedSessionID == "same-session")
        #expect(model.selectedTabID == "same-tab")
    }

    @Test func machineQualifiedFocusUsesCachedSnapshotWithoutAnotherRequest() async {
        let a = UUID().uuidString, b = UUID().uuidString
        defer { clean([a, b]) }
        let first = MachineService(a), second = MachineService(b)
        let model = WorkspaceModel(connections: [connection(a), connection(b)], makeClient: { $0.id == a ? first : second })
        await model.refreshAllHosts()
        #expect(model.hosts.count == 2)
        model.focus(hostID: b, sessionID: "same-session")
        #expect(model.selectedHostID == b)
        #expect(model.selectedWorkspace?.name == b)
        #expect(model.sessions.first?.title == b + "-1")
        #expect(model.selectedSessionID == "same-session")
        #expect(await second.reads == 1)
        model.focus(hostID: a, sessionID: "same-session")
        #expect(model.sessions.first?.title == a + "-1")
    }

    @Test func failedMachineRetainsSnapshotWithoutClearingActiveMachine() async {
        let a = UUID().uuidString, b = UUID().uuidString
        defer { clean([a, b]) }
        let first = MachineService(a), second = MachineService(b)
        let model = WorkspaceModel(connections: [connection(a), connection(b)], makeClient: { $0.id == a ? first : second })
        await model.refreshAllHosts()
        await second.setFailure(true)
        await model.refreshHost(b)
        #expect(model.hosts[b]?.phase == .failed)
        #expect(model.hosts[b]?.sessions.count == 1)
        #expect(model.hosts[a]?.phase == .online)
        #expect(model.selectedHostID == a)
        #expect(model.sessions.first?.title == a + "-1")
        #expect(model.error == nil)
    }

    @Test func pollingDuringPairingPreservesTheInitialWorkspaceLoad() async throws {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        let model = WorkspaceModel(connections: [], makeClient: { _ in service })
        await service.block()
        let pairing = Task { try await model.pair(connection: connection(id)) }
        await service.waitForRead()
        await model.editWorkspace(name: "Before host is ready")
        #expect(model.error == nil)
        await model.refreshAllHosts()
        #expect(await service.reads == 1)
        await service.resume()
        try await pairing.value
        #expect(model.workspaceSupported)
        #expect(model.selectedWorkspace?.id == "same-workspace")
    }

    @Test func staleRefreshCannotOverwriteNewerMachineSnapshot() async {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await service.block()
        let old = Task { await model.refreshHost(id) }
        await service.waitForRead()
        await model.refreshHost(id)
        await service.resume(); await old.value
        #expect(model.sessions.first?.title == id + "-2")
        #expect(model.hosts[id]?.sessions.first?.title == id + "-2")
        #expect(!model.isLoading)
    }

    @Test func firstConnectionSelectsWorkspaceButExplicitAllTerminalsSurvivesRefresh() async {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        #expect(model.selectedWorkspaceID == "same-workspace")
        #expect(model.selectedSessionID == "same-session")
        model.focus(hostID: id, workspaceID: nil)
        await model.refresh()
        #expect(model.selectedWorkspaceID == nil)
        #expect(model.selectedTabID == nil)
    }

    @Test func inactiveRefreshPopulatesOnlyItsOwnCache() async {
        let a = UUID().uuidString, b = UUID().uuidString
        defer { clean([a, b]) }
        let first = MachineService(a), second = MachineService(b)
        let model = WorkspaceModel(connections: [connection(a), connection(b)], makeClient: { $0.id == a ? first : second })
        await first.block()
        let old = Task { await model.refreshHost(a) }
        await first.waitForRead()
        model.selectedHostID = b; await model.refresh()
        await first.resume(); await old.value
        #expect(model.selectedHostID == b)
        #expect(model.sessions.first?.title == b + "-1")
        #expect(model.hosts[a]?.sessions.first?.title == a + "-1")
    }

    @Test func backgroundRefreshDoesNotBlockOrFlashOnlineHost() async {
        let id = UUID().uuidString
        defer { clean([id]) }
        let service = MachineService(id)
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        #expect(model.hosts[id]?.phase == .online)
        #expect(!model.isLoading)

        await service.block()
        let poll = Task { await model.refreshAllHosts() }
        await service.waitForRead(atLeast: 2)
        // While background polling is in flight, an online host must stay online and non-blocking.
        #expect(model.hosts[id]?.phase == .online)
        #expect(!model.isLoading)
        await service.resume()
        await poll.value
        #expect(model.hosts[id]?.phase == .online)
        #expect(!model.isLoading)
    }
}

private actor DelayedCreationService: WorkspaceService {
    let host: String
    var doc = RemoteWorkspaceDocument(workspaces: [.init(id: "space", name: "Space", tabs: [.init(id: "one", name: "One"), .init(id: "two", name: "Two")])])
    var created: [RemoteSession] = []
    var started = false
    var waiter: CheckedContinuation<Void, Never>?
    var response: CheckedContinuation<Void, Never>?
    init(_ host: String) { self.host = host }
    func info() throws -> HostInfo { try JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject: ["hostId": host, "name": host, "protocolVersion": 1, "capabilities": ["workspace"]])) }
    func sessions() -> [RemoteSession] { created }
    func workspace() -> RemoteWorkspaceDocument { doc }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument { doc = document; return doc }
    func create(title: String, cwd: String, script: String, requestId: String) async throws -> RemoteSession {
        started = true; waiter?.resume(); waiter = nil
        await withCheckedContinuation { response = $0 }
        let session = try JSONDecoder().decode(RemoteSession.self, from: JSONSerialization.data(withJSONObject: ["id": "new-pane", "title": title, "cwd": "/tmp", "state": "running", "createdAt": "now", "cols": 80, "rows": 24]))
        created = [session]; return session
    }
    func waitForCreate() async { if started { return }; await withCheckedContinuation { waiter = $0 } }
    func resume() { response?.resume(); response = nil }
    func close(_ id: String) {}
    func renameSession(_ id: String, title: String) {}
}

@MainActor struct MachineCreationTests {
    @Test func switchingMachinesDuringCreationStillAttachesToOriginalTab() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        defer { for id in [a,b] { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id); UserDefaults.standard.removeObject(forKey: "workspace.focus." + id) } }
        let first = DelayedCreationService(a), second = DelayedCreationService(b)
        let model = WorkspaceModel(connections: [a,b].map { .init(hostId: $0, baseURL: URL(string: "http://localhost:1")!, token: "fixture") }, makeClient: { $0.id == a ? first : second })
        await model.refreshAllHosts()
        model.focus(hostID: a, workspaceID: "space")
        let task = Task { await model.create(title: "Shell", cwd: "/tmp", script: "") }
        await first.waitForCreate()
        model.focus(hostID: b, workspaceID: "space")
        #expect(!model.isSaving)
        await first.resume(); _ = await task.value
        #expect(await first.doc.workspaces[0].tabs[0].sessionIds == ["new-pane"])
        #expect(model.hosts[a]?.document.workspaces[0].tabs[0].sessionIds == ["new-pane"])
        #expect(model.selectedHostID == b)
        #expect(model.selectedSessionID == nil)
        #expect(model.sessions.isEmpty)
    }

    @Test func switchingTabsDuringCreationDoesNotStealFocus() async {
        let id = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id); UserDefaults.standard.removeObject(forKey: "workspace.focus." + id) }
        let service = DelayedCreationService(id)
        let model = WorkspaceModel(connections: [.init(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture")], makeClient: { _ in service })
        await model.refresh()
        model.focus(hostID: id, workspaceID: "space")
        let task = Task { await model.create(title: "Shell", cwd: "/tmp", script: "") }
        await service.waitForCreate()
        model.selectTab("two")
        await service.resume(); _ = await task.value
        #expect(model.selectedTabID == "two")
        #expect(model.selectedSessionID == nil)
        #expect(model.document.workspaces[0].tabs[0].sessionIds == ["new-pane"])
        model.selectTab("one")
        #expect(model.selectedSessionID == "new-pane")
    }
}
