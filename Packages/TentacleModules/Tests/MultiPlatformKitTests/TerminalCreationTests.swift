import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor CreationService: WorkspaceService {
    let hostID: String
    let failsCreation: Bool
    let failsAssociation: Bool
    var created: [RemoteSession] = []
    var failures: [ServiceError] = []
    var requestIDs: [String] = []
    func setFailures(_ errors: [ServiceError]) { failures = errors }
    init(hostID: String, failsCreation: Bool = false, failsAssociation: Bool = false) {
        self.hostID = hostID; self.failsCreation = failsCreation; self.failsAssociation = failsAssociation
    }
    func info() throws -> HostInfo {
        try JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject:
            ["hostId": hostID, "name": "Fixture", "protocolVersion": 1, "capabilities": ["workspace"]]))
    }
    func sessions() -> [RemoteSession] { created }
    func workspace() -> RemoteWorkspaceDocument {
        .init(workspaces: [.init(id: "space", name: "Space", tabs: [.init(id: "tab", name: "Shell")])])
    }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) throws -> RemoteWorkspaceDocument {
        if failsAssociation { throw ServiceError("fixture conflict") }
        return document
    }
    func create(title: String, cwd: String, script: String, requestId: String) throws -> RemoteSession {
        requestIDs.append(requestId)
        if !failures.isEmpty { throw failures.removeFirst() }
        if failsCreation { throw ServiceError("fixture creation failed") }
        let session = try JSONDecoder().decode(RemoteSession.self, from: JSONSerialization.data(withJSONObject:
            ["id": "session", "title": title, "cwd": "/tmp", "state": "running", "createdAt": "now", "cols": 80, "rows": 24]))
        created = [session]; return session
    }
    func close(_ id: String) { created.removeAll { $0.id == id } }
    func renameSession(_ id: String, title: String) {}
}

@MainActor struct TerminalCreationTests {
    private func connection(_ id: String, token: String = "fixture") -> HostConnection {
        .init(hostId: id, baseURL: URL(string: "https://remote.example")!, token: token)
    }
    private func clean(_ id: String) {
        TerminalCreationStore().remove(hostID: id, sessionID: "session")
        for prefix in ["workspace.selection.", "workspace.focus."] { UserDefaults.standard.removeObject(forKey: prefix + id) }
    }

    @Test(arguments: [false, true])
    func createdTerminalDefaultsToInputEvenIfAssociationFails(failsAssociation: Bool) async throws {
        let id = UUID().uuidString
        defer { clean(id) }
        let service = CreationService(hostID: id, failsAssociation: failsAssociation)
        let workspace = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await workspace.refresh()
        _ = await workspace.create(title: "Shell", cwd: "/tmp", script: "")
        #expect(TerminalCreationStore().contains(hostID: id, sessionID: "session"))
        // A fresh model with refreshed credentials must recover the device-local creation record.
        let reopened = TerminalModel(connection: connection(id, token: "new-credential"), sessionID: "session")
        #expect(reopened.automaticallyAcquireInput)
        #expect(!reopened.isWriter) // Wait for server authorization before accepting input.
        #expect(!TerminalModel(connection: connection(id), sessionID: "other").automaticallyAcquireInput)
        #expect(!TerminalModel(connection: connection(UUID().uuidString), sessionID: "session").automaticallyAcquireInput)
        await workspace.close(try #require(workspace.sessions.first))
        #expect(!TerminalModel(connection: connection(id), sessionID: "session").automaticallyAcquireInput)
    }

    @Test func ambiguousReceiptAllowsANewRequestOnlyAfterReconciliation() async {
        let id = UUID().uuidString
        defer { clean(id) }
        let service = CreationService(hostID: id)
        await service.setFailures([ServiceError("timeout", retryable: true),
                                   ServiceError("uncertain", httpStatus: 409, code: "UNKNOWN_RESULT")])
        let model = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await model.refresh()
        #expect(await model.create(title: "Shell", cwd: "/tmp", script: "") == nil)
        #expect(await model.create(title: "Shell", cwd: "/tmp", script: "") == nil)
        #expect(await model.create(title: "Shell", cwd: "/tmp", script: "") != nil)
        let ids = await service.requestIDs
        #expect(ids.count == 3)
        #expect(ids[0] == ids[1])
        #expect(ids[1] != ids[2])
    }

    @Test func detailCreationStaysBesideOriginalSessionAfterSidebarSwitch() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        defer { clean(a); clean(b) }
        let first = CreationService(hostID: a), second = CreationService(hostID: b)
        let model = WorkspaceModel(connections: [connection(a), connection(b)], makeClient: { $0.id == a ? first : second })
        await model.refresh()
        let original = try #require(await model.create(title: "Shell", cwd: "/tmp", script: ""))
        model.selectedHostID = b
        await model.refresh()
        let target = model.creationTarget(hostID: a, beside: original.id)
        #expect(target.tabID == "tab")
        _ = await model.create(title: "Another", cwd: "/tmp", script: "", target: target)
        #expect(await first.requestIDs.count == 2)
        #expect(await second.requestIDs.isEmpty)
        #expect(model.selectedHostID == b)
    }

    @Test func failedCreationDoesNotRecordOwnership() async {
        let id = UUID().uuidString
        defer { clean(id) }
        let service = CreationService(hostID: id, failsCreation: true)
        let workspace = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await workspace.refresh()
        #expect(await workspace.create(title: "Shell", cwd: "/tmp", script: "") == nil)
        #expect(!TerminalCreationStore().contains(hostID: id, sessionID: "session"))
        #expect(!TerminalModel(connection: connection(id), sessionID: "session").automaticallyAcquireInput)
    }

    @Test func creatingTerminalWithWorkspaceSelectedAndNilTabAttachesAndAppearsInTerminalTabs() async throws {
        let id = UUID().uuidString
        defer { clean(id) }
        let service = CreationService(hostID: id)
        let workspace = WorkspaceModel(connections: [connection(id)], makeClient: { _ in service })
        await workspace.refresh()
        workspace.selectedWorkspaceID = "space"
        workspace.selectedTabID = nil
        let created = try #require(await workspace.create(title: "Shell", cwd: "/tmp", script: ""))
        #expect(created.id == "session")
        #expect(workspace.selectedTabID == "tab")
        #expect(workspace.selectedSessionID == "session")
        #expect(workspace.terminalTabs.map(\.id) == ["session"])
    }

    @Test func creationHistoryPersistsAndIsDeviceLocal() throws {
        let deviceA = "terminal-test-" + UUID().uuidString, deviceB = "terminal-test-" + UUID().uuidString
        let a = try #require(UserDefaults(suiteName: deviceA)), b = try #require(UserDefaults(suiteName: deviceB))
        defer { a.removePersistentDomain(forName: deviceA); b.removePersistentDomain(forName: deviceB) }
        TerminalCreationStore(defaults: a).record(hostID: "host", sessionID: "session")
        TerminalCreationStore(defaults: a).record(hostID: "host", sessionID: "session")
        let reopened = TerminalCreationStore(defaults: try #require(UserDefaults(suiteName: deviceA)))
        #expect(reopened.contains(hostID: "host", sessionID: "session"))
        #expect(!TerminalCreationStore(defaults: b).contains(hostID: "host", sessionID: "session"))
        #expect(!reopened.contains(hostID: "other-host", sessionID: "session"))
        #expect(!reopened.contains(hostID: "host", sessionID: "other-session"))
    }
}
