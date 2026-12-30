import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor SuspendedWorkspaceService: WorkspaceService {
    var saveStarted: CheckedContinuation<Void, Never>?
    var saveResponse: CheckedContinuation<RemoteWorkspaceDocument, Never>?
    var started = false
    let hostID: String
    let supportsWorkspace: Bool
    var requests: [RemoteWorkspaceDocument] = []
    var workspaceReads = 0
    var snapshotReads = 0
    var fullReads = 0
    var pendingSnapshot: CheckedContinuation<[RemoteSession], Never>?
    let doc: RemoteWorkspaceDocument
    init(hostID: String, supportsWorkspace: Bool = true) {
        self.hostID = hostID; self.supportsWorkspace = supportsWorkspace
        doc = .init(workspaces: [.init(id: "workspace-" + hostID, name: hostID, tabs: [.init(id: "tab-" + hostID, name: "Shell")])])
    }
    func info() throws -> HostInfo { try JSONDecoder().decode(HostInfo.self, from: Data("{\"protocolVersion\":1,\"capabilities\":\(supportsWorkspace ? "[\"workspace\",\"paneLayouts\"]" : "[]"),\"hostId\":\"\(hostID)\",\"name\":\"Mac\"}".utf8)) }
    func sessions() -> [RemoteSession] { fullReads += 1; return [] }
    func sessionSnapshot() async -> [RemoteSession] {
        snapshotReads += 1
        guard snapshotReads == 1 else { return [] }
        return await withCheckedContinuation { pendingSnapshot = $0 }
    }
    func finishSnapshot() throws {
        let session = try create(title: "Codex", cwd: "/tmp", script: "", requestId: "snapshot")
        pendingSnapshot?.resume(returning: [session])
        pendingSnapshot = nil
    }
    func workspace() -> RemoteWorkspaceDocument { workspaceReads += 1; return doc }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) async -> RemoteWorkspaceDocument {
        requests.append(document)
        started = true; saveStarted?.resume(); saveStarted = nil
        return await withCheckedContinuation { saveResponse = $0 }
    }
    func waitForSave() async { if started { return }; await withCheckedContinuation { saveStarted = $0 } }
    func resumeSave() {
        var response = requests.last ?? doc
        response.revision += 1
        saveResponse?.resume(returning: response)
        saveResponse = nil
        started = false
    }
    func create(title: String, cwd: String, script: String, requestId: String) throws -> RemoteSession {
        try JSONDecoder().decode(RemoteSession.self, from: Data("{\"id\":\"created-\(hostID)\",\"title\":\"Shell\",\"cwd\":\"/tmp\",\"state\":\"running\",\"createdAt\":\"now\",\"cols\":80,\"rows\":24}".utf8))
    }
    func close(_ id: String) {}
    func renameSession(_ id: String, title: String) {}
}

@MainActor struct WorkspaceRaceTests {
    @Test func localCatalogBurstRefreshesOnceWithoutBlockingCreation() async throws {
        let id = UUID().uuidString
        let host = HostConnection(hostId: id, baseURL: URL(string: "https://localhost:1")!, token: "fixture")
        let fixture = SuspendedWorkspaceService(hostID: id, supportsWorkspace: false)
        let model = WorkspaceModel(connections: [host], makeClient: { _ in fixture })
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) }
        await model.refresh()
        for _ in 0..<10 { model.scheduleCatalogRefresh(id) }
        let created = try #require(await model.create(title: "Shell", cwd: "/tmp", script: ""))
        #expect(model.selectedSessionID == created.id)
        #expect(await fixture.fullReads == 1)
        for _ in 0..<100 where await fixture.fullReads < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await fixture.fullReads == 2)
    }

    @Test func coldNotificationSharesSnapshotAndSubsequentRefreshUsesFullList() async throws {
        let id = UUID().uuidString
        let fixture = SuspendedWorkspaceService(hostID: id)
        let host = HostConnection(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [host], makeClient: { _ in fixture })
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) }
        let launch = Task { await model.refreshForNotification(id) }
        for _ in 0..<500 where await fixture.snapshotReads == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await fixture.snapshotReads == 1)
        await model.refreshForNotification(id)
        await model.refreshHost(id, background: true)
        try await fixture.finishSnapshot()
        await launch.value
        #expect(await fixture.snapshotReads == 1)
        #expect(await fixture.workspaceReads == 1)
        #expect(await fixture.fullReads == 0)
        #expect(model.sessions.map(\.id) == ["created-" + id])
        #expect(!model.isLoading)
        await model.refreshForNotification(id)
        await model.refreshHost(id, background: true)
        #expect(await fixture.snapshotReads == 1)
        #expect(await fixture.fullReads == 2)
        #expect(model.sessions.isEmpty)
    }

    @Test func rapidDividerSavesUseLatestRevision() async throws {
        let id = UUID().uuidString
        let fixture = SuspendedWorkspaceService(hostID: id)
        let host = HostConnection(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [host], makeClient: { _ in fixture })
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) }
        await model.refresh()
        try #require(model.hosts[id]?.supportsPaneLayouts == true)
        let first = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal)
        let last = first.rotatingParent(of: "a")
        let write = Task { await model.savePaneLayout(first, hostID: id, scope: "all") }
        await fixture.waitForSave()
        await model.savePaneLayout(first.swapping("a", "b"), hostID: id, scope: "all")
        await model.savePaneLayout(last, hostID: id, scope: "all")
        await fixture.resumeSave()
        await write.value
        for _ in 0..<100 where await fixture.requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let requests = await fixture.requests
        await fixture.resumeSave()
        #expect(requests.map(\.revision) == [0, 1])
        #expect(requests.last?.paneLayouts?["all"] == last.wireNodes)
    }

    @Test func windowsShareHostCredentialsAndKeepIndependentSelection() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let one = HostConnection(hostId: a, baseURL: URL(string: "https://a.example")!, token: "a")
        let two = HostConnection(hostId: b, baseURL: URL(string: "https://b.example")!, token: "b")
        var persisted = [HostConnection]()
        let store = WorkspaceConnectionStore(load: { persisted }, save: { persisted = $0 })
        let first = WorkspaceModel(connections: [], makeClient: { SuspendedWorkspaceService(hostID: $0.id) }, connectionStore: store)
        let second = WorkspaceModel(connections: [], makeClient: { SuspendedWorkspaceService(hostID: $0.id) }, connectionStore: store)
        defer { for id in [a,b] { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) } }
        try await first.pair(connection: one)
        try await second.pair(connection: two)
        #expect(first.selectedHostID == a)
        #expect(second.selectedHostID == b)
        #expect(first.connections.map(\.id) == [a,b])
        #expect(persisted.map(\.id) == [a,b])
        second.forget(a)
        #expect(first.selectedHostID == b)
        try await first.pair(connection: two)
        #expect(persisted.map(\.id) == [b])
    }

    @Test func switchingHostWhileAssociatingCreatedTerminalDoesNotReplaceNewHostState() async throws {
        let firstID = "test-" + UUID().uuidString, secondID = "test-" + UUID().uuidString
        let first = SuspendedWorkspaceService(hostID: firstID), second = SuspendedWorkspaceService(hostID: secondID)
        let one = HostConnection(hostId: firstID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let two = HostConnection(hostId: secondID, baseURL: URL(string: "http://localhost:2")!, token: "fixture")
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + firstID); UserDefaults.standard.removeObject(forKey: "workspace.selection." + secondID) }
        let model = WorkspaceModel(connections: [one, two], makeClient: { $0.id == firstID ? first : second })
        await model.refresh(); model.selectedWorkspaceID = "workspace-" + firstID; model.selectedTabID = "tab-" + firstID
        let creation = Task { await model.create(title: "Shell", cwd: "/tmp", script: "") }
        await first.waitForSave()
        model.selectedHostID = secondID; await model.refresh()
        await first.resumeSave(); _ = await creation.value
        #expect(TerminalCreationStore().contains(hostID: firstID, sessionID: "created-" + firstID))
        #expect(!TerminalCreationStore().contains(hostID: secondID, sessionID: "created-" + firstID))
        TerminalCreationStore().remove(hostID: firstID, sessionID: "created-" + firstID)
        #expect(model.selectedHostID == secondID)
        #expect(model.document.workspaces.first?.id == "workspace-" + secondID)
        #expect(model.selectedSessionID == nil)
    }
    @Test func initialAndSwitchedHostSnapshotsAreNotAuthoritative() async {
        let firstID = "snapshot-" + UUID().uuidString, secondID = "snapshot-" + UUID().uuidString
        let first = SuspendedWorkspaceService(hostID: firstID), second = SuspendedWorkspaceService(hostID: secondID)
        let one = HostConnection(hostId: firstID, baseURL: URL(string: "http://localhost:1")!, token: "fixture", displayName: "本机 · Fixture")
        let two = HostConnection(hostId: secondID, baseURL: URL(string: "http://localhost:2")!, token: "fixture")
        let model = WorkspaceModel(connections: [one, two], makeClient: { $0.id == firstID ? first : second })
        #expect(!model.hasLoadedSessions)
        await model.refresh()
        #expect(model.hasLoadedSessions)
        #expect(model.selectedConnection?.displayName == "本机 · Fixture")
        model.selectedHostID = secondID
        #expect(!model.hasLoadedSessions)
        await model.refresh()
        #expect(model.hasLoadedSessions)
        for id in [firstID, secondID] { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) }
    }
    @Test func legacyHostLoadsSessionsWithoutCallingUnsupportedWorkspaceEndpoint() async {
        let id = "legacy-" + UUID().uuidString
        let legacy = SuspendedWorkspaceService(hostID: id, supportsWorkspace: false)
        let connection = HostConnection(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [connection], makeClient: { _ in legacy })
        await model.refresh()
        #expect(model.error == nil)
        #expect(model.workspaceSupported == false)
        await model.editWorkspace(name: "New workspace")
        #expect(model.error != nil)
        #expect(await legacy.workspaceReads == 0)
        UserDefaults.standard.removeObject(forKey: "workspace.selection." + id)
    }

    @Test func forgettingLocalConnectionRemovesStaleEntryAndFallbackUnsavedLocal() async throws {
        let activeID = "local-active-" + UUID().uuidString
        let staleID = "local-stale-" + UUID().uuidString
        let active = HostConnection(hostId: activeID, baseURL: URL(string: "https://127.0.0.1:8443")!, token: "tok-active", displayName: "本机 · Active")
        let stale = HostConnection(hostId: staleID, baseURL: URL(string: "https://127.0.0.1:9443")!, token: "tok-stale", displayName: "本机 · Stale")
        var persisted = [active, stale]
        let store = WorkspaceConnectionStore(load: { persisted }, save: { persisted = $0 })
        let model = WorkspaceModel(connections: [], makeClient: { SuspendedWorkspaceService(hostID: $0.id) }, connectionStore: store)
        defer {
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + activeID)
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + staleID)
        }
        try store.reload()
        model.selectedHostID = staleID

        model.forget(staleID)
        #expect(model.connections.map(\.id) == [activeID])
        #expect(persisted.map(\.id) == [activeID])
        #expect(model.selectedHostID == activeID)

        // Also verify forgetting an unsaved local fallback connection when Keychain is unavailable.
        let fallbackID = "local-fallback-" + UUID().uuidString
        let fallback = HostConnection(hostId: fallbackID, baseURL: URL(string: "https://127.0.0.1:8443")!, token: "tok-fallback")
        let failingStore = WorkspaceConnectionStore(
            load: { throw ServiceError("keychain unavailable") },
            save: { _ in throw ServiceError("keychain unavailable") }
        )
        let fallbackModel = WorkspaceModel(connections: [], makeClient: { SuspendedWorkspaceService(hostID: $0.id) }, connectionStore: failingStore)
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + fallbackID) }
        try await fallbackModel.pair(connection: fallback)
        #expect(fallbackModel.connections.map(\.id) == [fallbackID])

        fallbackModel.forget(fallbackID)
        #expect(fallbackModel.connections.isEmpty)
        #expect(fallbackModel.selectedHostID == nil)
        #expect(fallbackModel.error == nil)
    }

}
