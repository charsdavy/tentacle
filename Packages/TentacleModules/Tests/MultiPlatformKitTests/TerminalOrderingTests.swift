import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private func session(_ id: String, _ createdAt: String) -> RemoteSession {
    RemoteSession(
        id: id,
        title: id,
        cwd: "/tmp",
        state: "running",
        createdAt: createdAt,
        cols: 80,
        rows: 24
    )
}

private actor ShuffledOrderService: WorkspaceService {
    let hostID: String
    private let storedSessions: [RemoteSession]
    private let document: RemoteWorkspaceDocument
    private var reads = 0

    init(hostID: String, sessions: [RemoteSession], document: RemoteWorkspaceDocument) {
        self.hostID = hostID
        self.storedSessions = sessions
        self.document = document
    }

    var readCount: Int { reads }

    func info() throws -> HostInfo {
        try JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject: [
            "hostId": hostID,
            "name": hostID,
            "protocolVersion": 1,
            "capabilities": ["workspace"],
        ]))
    }

    func sessions() -> [RemoteSession] {
        reads += 1
        return reads.isMultiple(of: 2) ? storedSessions.reversed() : storedSessions
    }

    func workspace() -> RemoteWorkspaceDocument { document }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument { document }
    func create(title: String, cwd: String, script: String, requestId: String) throws -> RemoteSession {
        throw ServiceError("unused")
    }
    func close(_ id: String) {}
    func renameSession(_ id: String, title: String) {}
}

struct TerminalOrderingTests {
    @Test func creationOrderParsesTimestampsInsteadOfStrings() {
        // Lexicographic order would be a, c, b because RFC3339Nano trims
        // trailing zeros (".12Z" sorts before ".1Z" as text).
        let sessions = [
            session("b", "2026-12-05T08:00:00.2Z"),
            session("a", "2026-12-05T08:00:00.12Z"),
            session("c", "2026-12-05T08:00:00.1Z"),
            session("d", "2026-12-05T08:00:01Z"),
        ]
        #expect(TerminalOrdering.creationOrder(sessions).map(\.id) == ["c", "a", "b", "d"])
    }

    @Test func creationOrderIsDeterministicForEqualOrUnparseableTimestamps() {
        let sessions = [
            session("z", "not-a-date"),
            session("b", "2026-12-05T08:00:00Z"),
            session("a", "2026-12-05T08:00:00Z"),
            session("y", ""),
        ]
        // Unparseable timestamps are treated as oldest and tie-break by ID.
        #expect(TerminalOrdering.creationOrder(sessions).map(\.id) == ["y", "z", "a", "b"])
    }

    @Test func documentOrderWinsAndUngroupedTerminalsFollowByCreation() {
        let sessions = [
            session("d", "2026-12-05T08:00:04Z"),
            session("c", "2026-12-05T08:00:03Z"),
            session("b", "2026-12-05T08:00:02Z"),
            session("a", "2026-12-05T08:00:01Z"),
        ]
        let document = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(id: "w1", name: "W1", tabs: [
                RemoteTab(id: "t1", name: "T1", sessionIds: ["c", "a"]),
                RemoteTab(id: "t2", name: "T2", sessionIds: ["b", "a"]),
            ]),
        ])
        for input in [sessions, Array(sessions.reversed())] {
            #expect(TerminalOrdering.documentOrder(input, document: document).map(\.id) == ["c", "a", "b", "d"])
        }
    }
}

@MainActor
struct TerminalOrderingModelTests {
    @Test func workspaceModelStaysStableAcrossShuffledRefreshes() async {
        let hostID = UUID().uuidString
        defer {
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID)
            UserDefaults.standard.removeObject(forKey: "workspace.focus." + hostID)
        }
        let sessions = [
            session("a", "2026-12-05T08:00:01Z"),
            session("b", "2026-12-05T08:00:02Z"),
            session("c", "2026-12-05T08:00:03Z"),
            session("d", "2026-12-05T08:00:04Z"),
        ]
        let document = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(id: "w1", name: "W1", tabs: [
                RemoteTab(id: "t1", name: "T1", sessionIds: ["c", "a"]),
                RemoteTab(id: "t2", name: "T2", sessionIds: ["b"]),
            ]),
        ])
        let service = ShuffledOrderService(hostID: hostID, sessions: sessions, document: document)
        let connection = HostConnection(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [connection], makeClient: { _ in service })

        await model.refresh()
        #expect(model.sessions.map(\.id) == ["a", "b", "c", "d"])
        #expect(model.allTerminalSessions.map(\.id) == ["c", "a", "b", "d"])

        // The second read deliberately returns the reverse order.
        await model.refresh()
        #expect(model.sessions.map(\.id) == ["a", "b", "c", "d"])
        #expect(model.allTerminalSessions.map(\.id) == ["c", "a", "b", "d"])
        #expect(await service.readCount == 2)
    }
}
