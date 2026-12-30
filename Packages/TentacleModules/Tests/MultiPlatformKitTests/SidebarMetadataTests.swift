import Foundation
import Testing
import ConnectAPI
import TerminalAPI
@testable import MultiPlatformKit

private actor MetadataFixtureService: WorkspaceService {
    let hostID: String
    var initialSessions: [RemoteSession]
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

@MainActor struct SidebarMetadataTests {
    @Test func displayPathAbbreviatesHomeWithoutFalsePrefixMatches() {
        #expect(SidebarTerminalMetadata.displayPath("/Users/alice", homeDirectory: "/Users/alice") == "~")
        #expect(SidebarTerminalMetadata.displayPath("/Users/alice/", homeDirectory: "/Users/alice/") == "~")
        #expect(SidebarTerminalMetadata.displayPath("/Users/alice/codes/tentacle", homeDirectory: "/Users/alice") == "~/codes/tentacle")
        #expect(SidebarTerminalMetadata.displayPath("/Users/alice/codes/tentacle", homeDirectory: "/Users/alice/") == "~/codes/tentacle")
        #expect(SidebarTerminalMetadata.displayPath("/Users/alice2/codes", homeDirectory: "/Users/alice") == "/Users/alice2/codes")
        #expect(SidebarTerminalMetadata.displayPath("/tmp/work", homeDirectory: "/Users/alice") == "/tmp/work")
        #expect(SidebarTerminalMetadata.displayPath("/Users/alice/codes", homeDirectory: nil) == "/Users/alice/codes")
        #expect(SidebarTerminalMetadata.displayPath("   ", homeDirectory: "/Users/alice") == "")
    }

    @Test func abbreviatingUserHomeShortensRemoteMacAndLinuxHomes() {
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users/alice") == "~")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users/alice/") == "~")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users/alice/projects/tentacle") == "~/projects/tentacle")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users/alice/projects/tentacle/") == "~/projects/tentacle")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users/Shared/data") == "/Users/Shared/data")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users/shared") == "/Users/shared")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/Users") == "/Users")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/home/ubuntu") == "~")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/home/ubuntu/work") == "~/work")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/tmp/work") == "/tmp/work")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/") == "/")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("   ") == "")
        #expect(SidebarTerminalMetadata.abbreviatingUserHome("/opt/alice/app", homeDirectory: "/opt/alice") == "~/app")
    }

    @Test func localConnectionFallsBackToMachineNameInsteadOfHostID() {
        let connection = HostConnection(
            hostId: "821c4b4a-0fc0-4f25-9d18-3b0a2f8a91a2",
            baseURL: URL(string: "https://localhost:8443")!,
            token: "fixture"
        )
        #expect(connection.localizedDisplayLabel.contains("821c4b4a") == false)
        #expect(connection.localizedDisplayLabel.isEmpty == false)
    }

    @Test func sessionActivityFormatterCollapsesPreviewAndFormatsTime() {
        #expect(SessionActivityFormatter.preview("  build\n\n  passed \t clean ") == "build passed clean")
        #expect(SessionActivityFormatter.preview("Commit：937d2ab fix(memory): bound history") != nil)
        #expect(SessionActivityFormatter.preview("alice@Mac tentacle % ") == nil)
        #expect(SessionActivityFormatter.preview("~/repo % git status") == nil)
        #expect(SessionActivityFormatter.preview("← for agents · ? for shortcuts · f2 to view") == nil)
        #expect(
            SessionActivityFormatter.preview("DeepSeek-V4.1-Flash high · Context 43% used · 996K window") == nil
        )
        #expect(SessionActivityFormatter.preview("   ") == nil)
        #expect(SessionActivityFormatter.preview(String(repeating: "x", count: 20), maxLength: 10) == "xxxxxxxxxx…")
        #expect(SessionActivityFormatter.relativeTime("not-a-date") == nil)
        #expect(SessionActivityFormatter.relativeTime("2026-12-08T10:00:00Z", now: Date(timeIntervalSince1970: 1_800_000_000)) != nil)
        #expect(
            SessionActivityFormatter.activityLine(
                preview: "tests passed",
                lastOutputAt: "2026-12-08T10:00:00Z",
                now: Date(timeIntervalSince1970: 1_800_000_000)
            )?.contains("tests passed") == true
        )
    }

    @Test func resolveWorkspacePrefersSelectedThenRememberedThenRunningThenFallback() {
        let workspace = RemoteWorkspace(
            id: "ws-1",
            name: "alice",
            cwd: "/Users/alice",
            tabs: [
                RemoteTab(id: "tab-1", name: "Shell", sessionIds: ["s-exited", "s-run", "s-selected"])
            ]
        )
        let exited = RemoteSession(id: "s-exited", title: "Old", cwd: "/tmp/old", gitBranch: "old", state: "exited", createdAt: "now", cols: 80, rows: 24)
        let running = RemoteSession(id: "s-run", title: "Run", cwd: "/Users/alice/repo-a", gitBranch: "main", state: "running", createdAt: "now", cols: 80, rows: 24)
        let selected = RemoteSession(id: "s-selected", title: "Sel", cwd: "/Users/alice/repo-b", gitBranch: "feat/sidebar", state: "running", createdAt: "now", cols: 80, rows: 24)

        let pickedSelected = SidebarTerminalMetadata.resolveWorkspace(
            workspace: workspace,
            sessions: [exited, running, selected],
            selectedSessionID: "s-selected",
            rememberedSessionID: "s-run"
        )
        #expect(pickedSelected.path == "/Users/alice/repo-b")
        #expect(pickedSelected.gitBranch == "feat/sidebar")

        let pickedRemembered = SidebarTerminalMetadata.resolveWorkspace(
            workspace: workspace,
            sessions: [exited, running, selected],
            selectedSessionID: nil,
            rememberedSessionID: "s-run"
        )
        #expect(pickedRemembered.path == "/Users/alice/repo-a")
        #expect(pickedRemembered.gitBranch == "main")

        let pickedRunning = SidebarTerminalMetadata.resolveWorkspace(
            workspace: workspace,
            sessions: [exited, running, selected]
        )
        #expect(pickedRunning.path == "/Users/alice/repo-a")
        #expect(pickedRunning.gitBranch == "main")

        let fallback = SidebarTerminalMetadata.resolveWorkspace(
            workspace: workspace,
            sessions: []
        )
        #expect(fallback.path == "/Users/alice")
        #expect(fallback.gitBranch == nil)
    }

    @Test func workspaceModelUpdatesLiveSessionMetadataAndClearsBranch() async {
        let hostID = "meta-" + UUID().uuidString
        defer {
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + hostID)
            UserDefaults.standard.removeObject(forKey: "workspace.focus." + hostID)
        }
        let session = RemoteSession(id: "s-1", title: "Terminal", cwd: "/Users/alice", gitBranch: nil, state: "running", createdAt: "now", cols: 80, rows: 24)
        let doc = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(id: "ws-1", name: "alice", cwd: "/Users/alice", tabs: [RemoteTab(id: "t-1", name: "Shell", sessionIds: ["s-1"])])
        ])
        let service = MetadataFixtureService(hostID: hostID, sessions: [session], document: doc)
        let connection = HostConnection(hostId: hostID, baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = WorkspaceModel(connections: [connection], makeClient: { _ in service })
        await model.refresh()

        // Host pushes new directory, branch, and running AI agent.
        model.updateSessionMetadata(hostID: hostID, sessionID: "s-1", cwd: "/Users/alice/codes/tentacle", gitBranch: "main", agent: "agy")
        #expect(model.sessions.first?.cwd == "/Users/alice/codes/tentacle")
        #expect(model.sessions.first?.gitBranch == "main")
        #expect(model.sessions.first?.agent == "agy")
        #expect(model.hosts[hostID]?.sessions.first?.cwd == "/Users/alice/codes/tentacle")
        #expect(model.hosts[hostID]?.sessions.first?.gitBranch == "main")
        #expect(model.hosts[hostID]?.sessions.first?.agent == "agy")

        // OSC 7 directory-only update preserves existing gitBranch and agent until Host confirms.
        model.updateSessionMetadata(hostID: hostID, sessionID: "s-1", cwd: "/Users/alice/codes/tentacle/Apps", gitBranch: nil)
        #expect(model.sessions.first?.cwd == "/Users/alice/codes/tentacle/Apps")
        #expect(model.sessions.first?.gitBranch == "main")
        #expect(model.sessions.first?.agent == "agy")

        // Leaving git repository and exiting agent clears both to nil.
        model.updateSessionMetadata(hostID: hostID, sessionID: "s-1", cwd: "/tmp", gitBranch: "", agent: "")
        #expect(model.sessions.first?.cwd == "/tmp")
        #expect(model.sessions.first?.gitBranch == nil)
        #expect(model.sessions.first?.agent == nil)
    }

    @Test func terminalModelAppliesReadyAndMetadataEvents() throws {
        let connection = HostConnection(hostId: "host-1", baseURL: URL(string: "http://localhost:1")!, token: "fixture")
        let model = TerminalModel(connection: connection, sessionID: "sess-1")
        var received: [(String, String?, String?)] = []
        model.onMetadataChanged = { cwd, branch, agent in
            received.append((cwd, branch, agent))
        }

        let readyEvent = try JSONDecoder().decode(
            TerminalEvent.self,
            from: Data("""
            {"type":"ready","attachmentId":"att-1","epoch":"ep-1","cols":120,"rows":36,"cwd":"/Users/alice/repo","gitBranch":"main","agent":"codex"}
            """.utf8)
        )
        try model.handle(readyEvent)
        #expect(model.currentDirectory == "/Users/alice/repo")
        #expect(model.gitBranch == "main")
        #expect(model.activeAgent == "codex")
        #expect(received.count == 1)
        #expect(received[0].0 == "/Users/alice/repo")
        #expect(received[0].1 == "main")
        #expect(received[0].2 == "codex")

        let metaEvent = try JSONDecoder().decode(
            TerminalEvent.self,
            from: Data("""
            {"type":"session.metadata","cwd":"/Users/alice/other","gitBranch":"feat/new","agent":"agy"}
            """.utf8)
        )
        try model.handle(metaEvent)
        #expect(model.currentDirectory == "/Users/alice/other")
        #expect(model.gitBranch == "feat/new")
        #expect(model.activeAgent == "agy")
        #expect(received.count == 2)
        #expect(received[1].0 == "/Users/alice/other")
        #expect(received[1].1 == "feat/new")
        #expect(received[1].2 == "agy")

        let leaveGitAndExitAgent = try JSONDecoder().decode(
            TerminalEvent.self,
            from: Data("""
            {"type":"session.metadata","cwd":"/tmp","gitBranch":"","agent":""}
            """.utf8)
        )
        try model.handle(leaveGitAndExitAgent)
        #expect(model.currentDirectory == "/tmp")
        #expect(model.gitBranch == "")
        #expect(model.activeAgent == "")
        #expect(received.count == 3)
        #expect(received[2].0 == "/tmp")
        #expect(received[2].1 == "")
        #expect(received[2].2 == "")
    }

    @Test func terminalAgentParsesKnownIdentifiersAndRejectsUnknown() {
        #expect(TerminalAgent(rawIdentifier: "agy") == .agy)
        #expect(TerminalAgent(rawIdentifier: "  CODEX ") == .codex)
        #expect(TerminalAgent(rawIdentifier: "claude") == .claude)
        #expect(TerminalAgent(rawIdentifier: "gemini") == .gemini)
        #expect(TerminalAgent(rawIdentifier: "opencode") == .opencode)
        #expect(TerminalAgent(rawIdentifier: "cursor") == .cursor)
        #expect(TerminalAgent(rawIdentifier: "copilot") == .copilot)
        #expect(TerminalAgent(rawIdentifier: "grok") == .grok)
        #expect(TerminalAgent(rawIdentifier: "  GROK ") == .grok)
        #expect(TerminalAgent(rawIdentifier: "") == nil)
        #expect(TerminalAgent(rawIdentifier: "   ") == nil)
        #expect(TerminalAgent(rawIdentifier: nil) == nil)
        #expect(TerminalAgent(rawIdentifier: "zsh") == nil)
    }

    @Test func terminalAgentIdentityKeepsUnsupportedIdentifiersForFallbackBadge() {
        #expect(TerminalAgentIdentity(rawIdentifier: "  CLAUDE ") == .known(.claude))
        #expect(TerminalAgentIdentity(rawIdentifier: "claude")?.displayName == "Claude Code")
        #expect(TerminalAgentIdentity(rawIdentifier: "claude")?.rawIdentifier == "claude")
        #expect(TerminalAgentIdentity(rawIdentifier: "claude")?.agent == .claude)
        #expect(TerminalAgentIdentity(rawIdentifier: "grok") == .known(.grok))
        #expect(TerminalAgentIdentity(rawIdentifier: "grok")?.displayName == "Grok")

        let unsupported = TerminalAgentIdentity(rawIdentifier: "  Crush-CLI ")
        #expect(unsupported == .unsupported(rawIdentifier: "crush-cli"))
        #expect(unsupported?.displayName == "crush-cli")
        #expect(unsupported?.rawIdentifier == "crush-cli")
        #expect(unsupported?.agent == nil)

        #expect(TerminalAgentIdentity(rawIdentifier: "") == nil)
        #expect(TerminalAgentIdentity(rawIdentifier: "   ") == nil)
        #expect(TerminalAgentIdentity(rawIdentifier: nil) == nil)
    }

    @Test func tooltipIncludesAgentNameWhenPresent() {
        let withAgent = SidebarTerminalMetadata.tooltip(
            path: "/Users/alice/codes/tentacle",
            gitBranch: "main",
            hostLabel: "MacBook Pro",
            workspaceName: "工作区",
            agentName: TerminalAgent.claude.displayName
        )
        #expect(withAgent == "MacBook Pro · 工作区 · Claude Code · /Users/alice/codes/tentacle · git:main")

        let withoutAgent = SidebarTerminalMetadata.tooltip(
            path: "/Users/alice/codes/tentacle",
            gitBranch: "main",
            hostLabel: "MacBook Pro",
            workspaceName: "工作区",
            agentName: nil
        )
        #expect(withoutAgent == "MacBook Pro · 工作区 · /Users/alice/codes/tentacle · git:main")
    }

    @Test func remoteSessionDecodesWithoutGitBranchForOlderHosts() throws {
        let legacyJSON = Data("""
        {"id":"s-1","title":"Shell","cwd":"/tmp","state":"running","createdAt":"now","cols":80,"rows":24}
        """.utf8)
        let session = try JSONDecoder().decode(RemoteSession.self, from: legacyJSON)
        #expect(session.cwd == "/tmp")
        #expect(session.gitBranch == nil)
        #expect(session.agent == nil)
    }
}
