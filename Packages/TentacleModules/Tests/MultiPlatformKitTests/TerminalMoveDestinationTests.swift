import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor MoveDestinationService: WorkspaceService {
    let hostID: String
    var remaining: [RemoteSession]
    var document = RemoteWorkspaceDocument(workspaces: [
        .init(id: "work", name: "Work", tabs: [
            .init(id: "one", name: "One", sessionIds: ["first"]),
            .init(id: "two", name: "Two", sessionIds: ["second", "missing"]),
            .init(id: "empty", name: "Closed", sessionIds: []),
            .init(id: "stale", name: "Stale", sessionIds: ["missing"])
        ]),
        .init(id: "empty-work", name: "Empty", tabs: [.init(id: "empty-tab", name: "Empty")])
    ])

    init(hostID: String) throws {
        self.hostID = hostID
        remaining = try ["first", "second"].map { id in
            try JSONDecoder().decode(RemoteSession.self, from: JSONSerialization.data(withJSONObject: [
                "id": id, "title": id, "cwd": "/tmp", "state": "running",
                "createdAt": "now", "cols": 80, "rows": 24
            ]))
        }
    }
    func info() throws -> HostInfo {
        try JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "capabilities": ["workspace"], "hostId": hostID, "name": "Mac"
        ]))
    }
    func sessions() -> [RemoteSession] { remaining }
    func workspace() -> RemoteWorkspaceDocument { document }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument {
        self.document = document
        return document
    }
    func close(_ id: String) {
        remaining.removeAll { $0.id == id }
        // Match the host: remove membership, but retain the empty tab group.
        for wi in document.workspaces.indices {
            for ti in document.workspaces[wi].tabs.indices {
                document.workspaces[wi].tabs[ti].sessionIds.removeAll { $0 == id }
            }
        }
    }
    func create(title: String, cwd: String, script: String, requestId: String) throws -> RemoteSession { throw ServiceError("unused") }
    func renameSession(_ id: String, title: String) {}
}

@MainActor struct TerminalMoveDestinationTests {
    @Test func closedAndMissingTerminalsAreNotDestinations() async throws {
        let id = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) }
        let service = try MoveDestinationService(hostID: id)
        let model = WorkspaceModel(connections: [.init(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture")], makeClient: { _ in service })
        await model.refresh()
        #expect(model.terminalMoveDestinations.map(\.id) == ["work"])
        #expect(model.terminalMoveDestinations.flatMap(\.tabs).map(\.id) == ["one", "two"])
        #expect(model.document.workspaces[0].tabs.count == 4)
        #expect(model.document.workspaces.flatMap(\.tabs).flatMap(\.sessionIds) == ["first", "second"])
        #expect(model.hosts[id]?.document.workspaces.flatMap(\.tabs).flatMap(\.sessionIds) == ["first", "second"])

        let first = try #require(model.sessions.first { $0.id == "first" })
        await model.close(first)
        #expect(model.terminalMoveDestinations.flatMap(\.tabs).map(\.id) == ["two"])
        #expect(model.document.workspaces[0].tabs.contains { $0.id == "one" && $0.sessionIds.isEmpty })

        await model.closeAll(model.sessions, hostID: id)
        #expect(model.terminalMoveDestinations.isEmpty)
        #expect(model.document.workspaces.count == 2)
    }

    @Test func renamedAndDeletedDestinationsFollowTheLatestDocument() async throws {
        let id = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) }
        let service = try MoveDestinationService(hostID: id)
        let model = WorkspaceModel(connections: [.init(hostId: id, baseURL: URL(string: "http://localhost:1")!, token: "fixture")], makeClient: { _ in service })
        await model.refresh()
        model.selectedWorkspaceID = "work"
        await model.editTab(id: "two", name: "Renamed")
        #expect(model.terminalMoveDestinations.flatMap(\.tabs).map(\.name) == ["One", "Renamed"])
        let saved = await service.workspace()
        #expect(saved.workspaces[0].tabs[1].sessionIds == ["second", "missing"])
        await model.editTab(id: "two", name: "", remove: true)
        #expect(model.terminalMoveDestinations.flatMap(\.tabs).map(\.id) == ["one"])
        #expect(model.sessions.contains { $0.id == "second" })
    }
}
