import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor TabTitleFixtureService: WorkspaceService {
    let hostID: String
    let initialSessions: [RemoteSession]
    let doc: RemoteWorkspaceDocument

    init(hostID: String, sessions: [RemoteSession], document: RemoteWorkspaceDocument) {
        self.hostID = hostID
        self.initialSessions = sessions
        self.doc = document
    }

    func info() throws -> HostInfo {
        try JSONDecoder().decode(
            HostInfo.self,
            from: JSONSerialization.data(withJSONObject: [
                "hostId": hostID,
                "name": "Fixture",
                "protocolVersion": 1,
                "capabilities": ["workspace"],
            ])
        )
    }

    func sessions() -> [RemoteSession] { initialSessions }
    func workspace() -> RemoteWorkspaceDocument { doc }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument { document }
    func create(title: String, cwd: String, script: String, requestId: String) -> RemoteSession { initialSessions[0] }
    func close(_ id: String) {}
    func renameSession(_ id: String, title: String) {}
}

@MainActor struct TerminalTabTitleTests {
    private func makeSession(id: String = "s-1", title: String = "终端", cwd: String = "") -> RemoteSession {
        RemoteSession(id: id, title: title, cwd: cwd, gitBranch: nil, state: "running", createdAt: "now", cols: 80, rows: 24)
    }

    @Test func folderNameExtractsLastPathComponentFromExplicitPaths() {
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/projects/tentacle") == "tentacle")
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/projects/tentacle/") == "tentacle")
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/projects/tentacle///") == "tentacle")
        #expect(TerminalTabTitle.folderName(from: "  /Users/alice/My Folder/  ") == "My Folder")
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/项目目录") == "项目目录")
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/.config") == ".config")
        #expect(TerminalTabTitle.folderName(from: "/Users/alice") == "alice")
        #expect(TerminalTabTitle.folderName(from: "/") == "/")
        #expect(TerminalTabTitle.folderName(from: "///") == "/")

        #expect(TerminalTabTitle.folderName(from: "") == nil)
        #expect(TerminalTabTitle.folderName(from: "   ") == nil)
        #expect(TerminalTabTitle.folderName(from: "~") == nil)
        #expect(TerminalTabTitle.folderName(from: ".") == nil)
        #expect(TerminalTabTitle.folderName(from: "..") == nil)
        #expect(TerminalTabTitle.folderName(from: "relative/folder") == nil)
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/.") == nil)
        #expect(TerminalTabTitle.folderName(from: "/Users/alice/..") == nil)
    }

    @Test func resolveUsesDefaultTitleUntilExplicitPathIsAvailable() {
        for defaultTitle in ["终端", "終端機", "終端", "ターミナル", "터미널", "Terminal", "Shell"] {
            let withoutPath = makeSession(title: defaultTitle, cwd: "")
            #expect(TerminalTabTitle.resolve(session: withoutPath) == defaultTitle)

            let withPath = makeSession(title: defaultTitle, cwd: "/Users/alice/projects/tentacle")
            #expect(TerminalTabTitle.resolve(session: withPath) == "tentacle")
        }

        let blankSession = makeSession(title: "   ", cwd: "")
        #expect(TerminalTabTitle.resolve(session: blankSession, fallback: "终端") == "终端")
    }

    @Test func resolvePreservesCustomSessionAndSingleSessionTabNames() {
        let renamedSession = makeSession(id: "s-custom", title: "API Server", cwd: "/Users/alice/projects/tentacle")
        let defaultWorkspace = RemoteWorkspace(
            id: "ws-1",
            name: "alice",
            cwd: "/Users/alice",
            tabs: [RemoteTab(id: "t-1", name: "终端", sessionIds: ["s-custom"])]
        )
        #expect(TerminalTabTitle.resolve(session: renamedSession, workspace: defaultWorkspace) == "API Server")

        let defaultSessionInCustomTab = makeSession(id: "s-1", title: "终端", cwd: "/Users/alice/projects/tentacle")
        let customTabWorkspace = RemoteWorkspace(
            id: "ws-2",
            name: "alice",
            cwd: "/Users/alice",
            tabs: [RemoteTab(id: "t-2", name: "Backend", sessionIds: ["s-1"])]
        )
        #expect(TerminalTabTitle.resolve(session: defaultSessionInCustomTab, workspace: customTabWorkspace) == "Backend")

        let defaultSessionInDefaultTab = makeSession(id: "s-1", title: "终端", cwd: "/Users/alice/projects/tentacle")
        let defaultTabWorkspace = RemoteWorkspace(
            id: "ws-3",
            name: "alice",
            cwd: "/Users/alice",
            tabs: [RemoteTab(id: "t-3", name: "终端", sessionIds: ["s-1"])]
        )
        #expect(TerminalTabTitle.resolve(session: defaultSessionInDefaultTab, workspace: defaultTabWorkspace) == "tentacle")
    }

    @Test func resolveUsesFolderNameForEachSessionInMultiSessionTab() {
        let first = makeSession(id: "s-1", title: "终端", cwd: "/Users/alice/codes/api")
        let second = makeSession(id: "s-2", title: "Terminal", cwd: "/Users/alice/codes/web")
        let workspace = RemoteWorkspace(
            id: "ws-1",
            name: "codes",
            cwd: "/Users/alice/codes",
            tabs: [RemoteTab(id: "t-1", name: "Backend", sessionIds: ["s-1", "s-2"])]
        )

        #expect(TerminalTabTitle.resolve(session: first, workspace: workspace) == "api")
        #expect(TerminalTabTitle.resolve(session: second, workspace: workspace) == "web")
    }

    @Test func resolveUpdatesLiveAsWorkspaceModelSessionCwdChanges() async throws {
        let hostID = "tab-title-" + UUID().uuidString
        defer {
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID)
            UserDefaults.standard.removeObject(forKey: "workspace.focus." + hostID)
        }
        let initial = makeSession(id: "s-1", title: "终端", cwd: "")
        let doc = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(
                id: "ws-1",
                name: "alice",
                cwd: "/Users/alice",
                tabs: [RemoteTab(id: "t-1", name: "终端", sessionIds: ["s-1"])]
            )
        ])
        let service = TabTitleFixtureService(hostID: hostID, sessions: [initial], document: doc)
        let connection = HostConnection(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [connection], makeClient: { _ in service })
        await model.refresh()

        let created = try #require(model.terminalTabs.first)
        #expect(TerminalTabTitle.resolve(session: created, workspace: model.selectedWorkspace) == "终端")

        model.updateSessionMetadata(hostID: hostID, sessionID: "s-1", cwd: "/Users/alice/projects/tentacle", gitBranch: "main")
        let inRepo = try #require(model.terminalTabs.first)
        #expect(TerminalTabTitle.resolve(session: inRepo, workspace: model.selectedWorkspace) == "tentacle")

        model.updateSessionMetadata(hostID: hostID, sessionID: "s-1", cwd: "/Users/alice/projects/tentacle/Packages", gitBranch: "main")
        let inSubdir = try #require(model.terminalTabs.first)
        #expect(TerminalTabTitle.resolve(session: inSubdir, workspace: model.selectedWorkspace) == "Packages")

        model.updateSessionMetadata(hostID: hostID, sessionID: "s-1", cwd: "/", gitBranch: "")
        let atRoot = try #require(model.terminalTabs.first)
        #expect(TerminalTabTitle.resolve(session: atRoot, workspace: model.selectedWorkspace) == "/")
    }

    @Test func resolveAcrossWorkspacesMatchesTopTabTitleForSidebarRows() {
        let defaultFolderSession = makeSession(id: "s-folder", title: "终端", cwd: "/Users/alice/projects/tentacle")
        let customTabSession = makeSession(id: "s-custom-tab", title: "终端", cwd: "/Users/alice/codes/api")
        let ungroupedSession = makeSession(id: "s-ungrouped", title: "Terminal", cwd: "/Users/alice/notes")
        let workspaceA = RemoteWorkspace(
            id: "ws-a",
            name: "工作区",
            cwd: "/Users/alice",
            tabs: [RemoteTab(id: "t-a", name: "终端", sessionIds: ["s-folder"])]
        )
        let workspaceB = RemoteWorkspace(
            id: "ws-b",
            name: "Backend",
            cwd: "/Users/alice/codes",
            tabs: [RemoteTab(id: "t-b", name: "API", sessionIds: ["s-custom-tab"])]
        )
        let workspaces = [workspaceA, workspaceB]

        #expect(
            TerminalTabTitle.resolve(session: defaultFolderSession, workspaces: workspaces, preferredWorkspace: workspaceA)
            == TerminalTabTitle.resolve(session: defaultFolderSession, workspace: workspaceA)
        )
        #expect(
            TerminalTabTitle.resolve(session: defaultFolderSession, workspaces: workspaces, preferredWorkspace: workspaceA)
            == "tentacle"
        )
        #expect(
            TerminalTabTitle.resolve(session: customTabSession, workspaces: workspaces, preferredWorkspace: workspaceA)
            == TerminalTabTitle.resolve(session: customTabSession, workspace: workspaceB)
        )
        #expect(
            TerminalTabTitle.resolve(session: customTabSession, workspaces: workspaces, preferredWorkspace: workspaceA)
            == "API"
        )
        #expect(
            TerminalTabTitle.resolve(session: ungroupedSession, workspaces: workspaces, preferredWorkspace: workspaceA)
            == "notes"
        )
    }
}
