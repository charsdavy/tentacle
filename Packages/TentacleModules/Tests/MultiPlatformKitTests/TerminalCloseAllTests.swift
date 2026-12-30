import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor ClosingWorkspaceService: WorkspaceService {
    let hostID: String
    var remaining: [RemoteSession]
    var closed: [String] = []
    var failedID: String?
    var failRefreshAfterClose = false
    var suspendRead = false
    var readStarted = false
    var readStartWaiter: CheckedContinuation<Void, Never>?
    var readResumeWaiter: CheckedContinuation<Void, Never>?
    var pause = false
    var started = false
    var startWaiter: CheckedContinuation<Void, Never>?
    var resumeWaiter: CheckedContinuation<Void, Never>?

    init(hostID: String, sessions: [RemoteSession], failedID: String? = nil, pause: Bool = false) {
        self.hostID = hostID; remaining = sessions; self.failedID = failedID; self.pause = pause
    }
    func failSubsequentRefresh() { failRefreshAfterClose = true }
    func info() throws -> HostInfo {
        if failRefreshAfterClose && !closed.isEmpty { throw ServiceError("refresh failed") }
        return try JSONDecoder().decode(HostInfo.self, from: Data("{\"protocolVersion\":1,\"capabilities\":[\"workspace\"],\"hostId\":\"\(hostID)\",\"name\":\"Mac\"}".utf8))
    }
    func blockNextRead() { suspendRead = true }
    func waitForRead() async { if readStarted { return }; await withCheckedContinuation { readStartWaiter = $0 } }
    func resumeRead() { readResumeWaiter?.resume(); readResumeWaiter = nil }
    func sessions() async -> [RemoteSession] {
        let result = remaining
        if suspendRead {
            suspendRead = false; readStarted = true
            readStartWaiter?.resume(); readStartWaiter = nil
            await withCheckedContinuation { readResumeWaiter = $0 }
        }
        return result
    }
    func workspace() -> RemoteWorkspaceDocument {
        .init(workspaces: [.init(id: "work", name: "Work", tabs: [.init(id: "tab", name: "Tab", sessionIds: remaining.filter { $0.id != "other" }.map(\.id))])])
    }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument { document }
    func create(title: String, cwd: String, script: String, requestId: String) throws -> RemoteSession { throw ServiceError("unused") }
    func renameSession(_ id: String, title: String) {}
    func close(_ id: String) async throws {
        closed.append(id)
        if pause {
            pause = false; started = true; startWaiter?.resume(); startWaiter = nil
            await withCheckedContinuation { resumeWaiter = $0 }
        }
        if id == failedID { throw ServiceError("close failed") }
        remaining.removeAll { $0.id == id }
    }
    func waitForClose() async { if started { return }; await withCheckedContinuation { startWaiter = $0 } }
    func resume() { resumeWaiter?.resume(); resumeWaiter = nil }
}

@MainActor struct TerminalCloseAllTests {
    private func session(_ id: String) throws -> RemoteSession {
        // Real hosts emit RFC3339Nano creation times; keep this fixture in the
        // same order the tests arrange it in so neighbor selection is explicit.
        let createdAt: String = switch id {
        case "one": "2026-12-05T08:00:01Z"
        case "two": "2026-12-05T08:00:02Z"
        case "other": "2026-12-05T08:00:03Z"
        default: "2026-12-05T08:00:04Z"
        }
        return try JSONDecoder().decode(RemoteSession.self, from: Data("{\"id\":\"\(id)\",\"title\":\"\(id)\",\"cwd\":\"/tmp\",\"state\":\"running\",\"createdAt\":\"\(createdAt)\",\"cols\":80,\"rows\":24}".utf8))
    }
    @Test(arguments: [false, true]) func closesOnlyCapturedTabsAndContinuesAfterFailure(fail: Bool) async throws {
        let hostID = UUID().uuidString
        let sessions = try [session("one"), session("two"), session("other")]
        let service = ClosingWorkspaceService(hostID: hostID, sessions: sessions, failedID: fail ? "one" : nil)
        let connection = HostConnection(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [connection], makeClient: { _ in service })
        let store = TerminalCreationStore()
        for session in sessions { store.record(hostID: hostID, sessionID: session.id) }
        defer {
            for session in sessions { store.remove(hostID: hostID, sessionID: session.id) }
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID)
        }
        await model.refresh()
        let target = model.terminalTabs
        await model.closeAll(target + target, hostID: hostID)
        #expect(await service.closed == ["one", "two"])
        #expect(model.sessions.map(\.id) == (fail ? ["one", "other"] : ["other"]))
        #expect(model.selectedSessionID == (fail ? "one" : nil))
        #expect((model.error != nil) == fail)
        #expect(store.contains(hostID: hostID, sessionID: "one") == fail)
        #expect(!store.contains(hostID: hostID, sessionID: "two"))
        #expect(store.contains(hostID: hostID, sessionID: "other"))
        #expect(!model.isSaving)
    }
    @Test(arguments: [false, true]) func confirmedCloseClearsAllTerminalDataEvenWhenRefreshFails(batch: Bool) async throws {
        let hostID = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID) }
        let sessions = try [session("one"), session("two"), session("other")]
        let service = ClosingWorkspaceService(hostID: hostID, sessions: sessions)
        let model = WorkspaceModel(connections: [.init(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")], makeClient: { _ in service })
        await model.refresh()
        model.focus(hostID: hostID, workspaceID: nil)
        model.selectedSessionID = "other"
        await service.failSubsequentRefresh()
        if batch { await model.closeAll(sessions, hostID: hostID) }
        else { await model.close(sessions[2]) }
        let expected = batch ? [] : ["one", "two"]
        #expect(model.sessions.map(\.id) == expected)
        #expect(model.terminalTabs.map(\.id) == expected)
        #expect(model.hosts[hostID]?.sessions.map(\.id) == expected)
        #expect(model.document.workspaces.flatMap(\.tabs).flatMap(\.sessionIds) == expected)
        #expect(model.hosts[hostID]?.document.workspaces.flatMap(\.tabs).flatMap(\.sessionIds) == expected)
        #expect(model.selectedSessionID == (batch ? nil : "two"))
        #expect(!model.isLoading)
    }

    @Test func failedCloseRetainsTerminalWhileSuccessfulBatchItemsDisappearDespiteRefreshFailure() async throws {
        let hostID = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID) }
        let sessions = try [session("one"), session("two")]
        let service = ClosingWorkspaceService(hostID: hostID, sessions: sessions, failedID: "one")
        let model = WorkspaceModel(connections: [.init(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")], makeClient: { _ in service })
        await model.refresh()
        await service.failSubsequentRefresh()
        await model.closeAll(sessions, hostID: hostID)
        #expect(model.sessions.map(\.id) == ["one"])
        #expect(model.hosts[hostID]?.sessions.map(\.id) == ["one"])
        #expect(model.document.workspaces.flatMap(\.tabs).flatMap(\.sessionIds) == ["one"])
        #expect(model.selectedSessionID == "one")
        #expect(model.error?.contains("close failed") == true)
    }

    @Test func lateRefreshCannotRestoreConfirmedClosedTerminal() async throws {
        let hostID = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID) }
        let sessions = try [session("one"), session("other")]
        let service = ClosingWorkspaceService(hostID: hostID, sessions: sessions)
        let model = WorkspaceModel(connections: [.init(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")], makeClient: { _ in service })
        await model.refresh()
        model.focus(hostID: hostID, workspaceID: nil)
        await service.blockNextRead()
        let oldRefresh = Task { await model.refresh() }
        await service.waitForRead()
        await service.failSubsequentRefresh()
        await model.close(sessions[1])
        await service.resumeRead()
        await oldRefresh.value
        #expect(model.sessions.map(\.id) == ["one"])
        #expect(model.terminalTabs.map(\.id) == ["one"])
        #expect(model.hosts[hostID]?.sessions.map(\.id) == ["one"])
    }

    @Test func hostSwitchAndDuplicateSubmissionDoNotChangeTarget() async throws {
        let firstID = UUID().uuidString, secondID = UUID().uuidString
        let sessions = try [session("one"), session("two")]
        let first = ClosingWorkspaceService(hostID: firstID, sessions: sessions, pause: true)
        let second = ClosingWorkspaceService(hostID: secondID, sessions: sessions)
        let connections = [firstID, secondID].map { HostConnection(hostId: $0, baseURL: URL(string: "http://localhost:1")!, token: "fixture") }
        let model = WorkspaceModel(connections: connections, makeClient: { $0.id == firstID ? first : second })
        defer { for id in [firstID, secondID] { UserDefaults.standard.removeObject(forKey: "workspace.selection." + id) } }
        await model.refresh()
        let task = Task { await model.closeAll(sessions, hostID: firstID) }
        await first.waitForClose()
        #expect(model.isSaving)
        await model.closeAll(sessions, hostID: firstID)
        model.selectedHostID = secondID
        await model.refresh()
        await first.resume()
        await task.value
        #expect(await first.closed == ["one", "two"])
        #expect(await second.closed.isEmpty)
        #expect(model.selectedHostID == secondID)
        #expect(model.sessions.map(\.id) == ["one", "two"])
        #expect(model.hosts[firstID]?.sessions.isEmpty == true)
    }
}
