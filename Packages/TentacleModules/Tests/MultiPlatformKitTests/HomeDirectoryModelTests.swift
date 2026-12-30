import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

private actor MockCrossHostWorkspaceService: WorkspaceService {
    let hostID: String
    var currentSessions: [RemoteSession]
    var currentDocument: RemoteWorkspaceDocument
    private(set) var closedIDs: [String] = []
    private(set) var renamed: [(id: String, title: String)] = []
    private(set) var savedDocuments: [RemoteWorkspaceDocument] = []

    init(
        hostID: String,
        sessions: [RemoteSession],
        document: RemoteWorkspaceDocument = .init()
    ) {
        self.hostID = hostID
        self.currentSessions = sessions
        self.currentDocument = document
    }

    func info() throws -> HostInfo {
        let json = """
        {"protocolVersion":1,"capabilities":["workspace"],"hostId":"\(hostID)","name":"Host \(hostID)"}
        """
        return try JSONDecoder().decode(HostInfo.self, from: Data(json.utf8))
    }

    func sessions() -> [RemoteSession] {
        currentSessions
    }

    func workspace() -> RemoteWorkspaceDocument {
        currentDocument
    }

    func saveWorkspace(_ document: RemoteWorkspaceDocument) -> RemoteWorkspaceDocument {
        currentDocument = document
        savedDocuments.append(document)
        return document
    }

    func create(title: String, cwd: String, script: String, requestId: String) -> RemoteSession {
        let created = RemoteSession(
            id: "created-\(hostID)",
            title: title,
            cwd: cwd,
            gitBranch: nil,
            state: "running",
            createdAt: "2026-12-08T10:00:00Z",
            cols: 80,
            rows: 24
        )
        currentSessions.append(created)
        return created
    }

    func close(_ id: String) {
        closedIDs.append(id)
        currentSessions.removeAll { $0.id == id }
    }

    func renameSession(_ id: String, title: String) {
        renamed.append((id, title))
        if let index = currentSessions.firstIndex(where: { $0.id == id }) {
            let old = currentSessions[index]
            currentSessions[index] = RemoteSession(
                id: old.id,
                title: title,
                cwd: old.cwd,
                gitBranch: old.gitBranch,
                agent: old.agent,
                state: old.state,
                createdAt: old.createdAt,
                exitCode: old.exitCode,
                cols: old.cols,
                rows: old.rows
            )
        }
    }
}

struct HomeDirectoryModelTests {
    @Test func switchingUsesCurrentTabThenWorkspaceThenHost() {
        let sessions = ["a", "b", "c", "d"].map { Self.makeSession(id: $0, title: $0) }
        let document = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(id: "w", name: "W", tabs: [
                RemoteTab(id: "t", name: "T", sessionIds: ["c", "gone", "b"]),
                RemoteTab(id: "u", name: "U", sessionIds: ["a"])
            ])
        ])
        func targets(_ id: String) -> [String] {
            HomeDirectorySectionBuilder.switchTargets(current: id, sessions: sessions, document: document).map(\.id)
        }
        #expect(targets("b") == ["c", "b"])
        #expect(targets("a") == ["c", "b", "a"])
        #expect(targets("d") == ["c", "b", "a", "d"])
    }

    private static func makeConnection(
        id: String,
        name: String,
        url: String = "https://192.168.1.10:8443"
    ) -> HostConnection {
        HostConnection(
            hostId: id,
            baseURL: URL(string: url)!,
            token: "tok-\(id)",
            displayName: name
        )
    }

    private static func makeSession(
        id: String,
        title: String,
        cwd: String = "/Users/dev/project",
        gitBranch: String? = nil,
        agent: String? = nil,
        state: String = "running",
        createdAt: String = "2026-12-08T09:00:00Z"
    ) -> RemoteSession {
        RemoteSession(
            id: id,
            title: title,
            cwd: cwd,
            gitBranch: gitBranch,
            agent: agent,
            state: state,
            createdAt: createdAt,
            cols: 80,
            rows: 24
        )
    }

    private static func makeSnapshot(
        sessions: [RemoteSession] = [],
        phase: WorkspaceHostSnapshot.Phase = .online,
        updatedAt: Date? = Date(),
        error: String? = nil
    ) -> WorkspaceHostSnapshot {
        WorkspaceHostSnapshot(
            sessions: sessions,
            phase: phase,
            updatedAt: updatedAt,
            error: error
        )
    }

    @Test func scopeStorageRoundTripsAllVariants() {
        #expect(HomeHostScopeStorage.decode(nil) == .automatic)
        #expect(HomeHostScopeStorage.decode("") == .automatic)
        #expect(HomeHostScopeStorage.decode("unknown") == .automatic)
        #expect(HomeHostScopeStorage.decode("host:") == .automatic)

        #expect(HomeHostScopeStorage.encode(.automatic) == nil)
        #expect(HomeHostScopeStorage.encode(.allDevices) == "all")
        #expect(HomeHostScopeStorage.decode("all") == .allDevices)
        #expect(HomeHostScopeStorage.encode(.host("mac-studio")) == "host:mac-studio")
        #expect(HomeHostScopeStorage.decode("host:mac-studio") == .host("mac-studio"))
    }

    @Test func scopeResolutionDefaultsToAllDevicesWhenMultipleHostsExist() {
        let hostA = Self.makeConnection(id: "host-a", name: "Mac Studio")
        let hostB = Self.makeConnection(id: "host-b", name: "Mac mini")

        #expect(HomeHostScope.resolve(preference: .automatic, connections: []) == .none)
        #expect(HomeHostScope.resolve(preference: .allDevices, connections: []) == .none)

        // Single host avoids a redundant group header even if preference is automatic or allDevices.
        #expect(HomeHostScope.resolve(preference: .automatic, connections: [hostA]) == .host("host-a"))
        #expect(HomeHostScope.resolve(preference: .allDevices, connections: [hostA]) == .host("host-a"))
        #expect(HomeHostScope.resolve(preference: .host("missing"), connections: [hostA]) == .host("host-a"))

        // Multiple hosts default to allDevices, honor explicit host choice, and fall back if removed.
        #expect(HomeHostScope.resolve(preference: .automatic, connections: [hostA, hostB]) == .allDevices)
        #expect(HomeHostScope.resolve(preference: .allDevices, connections: [hostA, hostB]) == .allDevices)
        #expect(HomeHostScope.resolve(preference: .host("host-b"), connections: [hostA, hostB]) == .host("host-b"))
        #expect(HomeHostScope.resolve(preference: .host("removed"), connections: [hostA, hostB]) == .allDevices)
    }

    @Test func connectingHostFromSettingsPreservesAllDevicesScope() {
        // Already in All Devices -> stay in All Devices.
        #expect(
            HomeHostScopePreference.allDevices.afterConnectingHost("host-b", currentEffectiveScope: .allDevices)
                == .allDevices
        )
        #expect(
            HomeHostScopePreference.automatic.afterConnectingHost("host-b", currentEffectiveScope: .allDevices)
                == .automatic
        )

        // In single-host mode with explicit host choice -> switch to newly connected host.
        #expect(
            HomeHostScopePreference.host("host-a").afterConnectingHost("host-b", currentEffectiveScope: .host("host-a"))
                == .host("host-b")
        )

        // Automatic from 1 device -> adding a 2nd device stays automatic (resolves to allDevices).
        #expect(
            HomeHostScopePreference.automatic.afterConnectingHost("host-b", currentEffectiveScope: .host("host-a"))
                == .automatic
        )
    }

    @Test func allDevicesBuilderGroupsByDeviceWithStatusPlaceholdersAndCollapse() {
        let studio = Self.makeConnection(id: "studio", name: "Mac Studio")
        let mini = Self.makeConnection(id: "mini", name: "Mac mini")
        let air = Self.makeConnection(id: "air", name: "MacBook Air", url: "https://100.64.0.9:8443")
        let pro = Self.makeConnection(id: "pro", name: "MacBook Pro")

        let s1 = Self.makeSession(id: "s1", title: "Claude", cwd: "/Users/dev/app", gitBranch: "main", agent: "claude")
        let s2 = Self.makeSession(id: "s2", title: "Server", cwd: "/Users/dev/api", state: "exited")

        let hosts: [String: WorkspaceHostSnapshot] = [
            "studio": Self.makeSnapshot(sessions: [s1, s2], phase: .online),
            "mini": Self.makeSnapshot(sessions: [], phase: .online),
            "air": Self.makeSnapshot(sessions: [], phase: .connecting, updatedAt: nil),
            "pro": Self.makeSnapshot(sessions: [], phase: .failed, updatedAt: nil, error: "Timed out"),
        ]

        let sections = HomeDirectorySectionBuilder.build(
            scope: .allDevices,
            connections: [studio, mini, air, pro],
            hosts: hosts,
            collapsedHostIDs: ["mini"],
            isRefreshing: false
        )

        #expect(sections.map(\.id) == ["studio", "mini", "air", "pro"])
        #expect(sections[0].totalSessionCount == 2)
        #expect(sections[0].runningSessionCount == 1)
        #expect(sections[0].rows.count == 2)
        if case .session(let item) = sections[0].rows[0] {
            #expect(item.key == HomeSessionKey(hostID: "studio", sessionID: "s1"))
        } else {
            Issue.record("Expected session row for studio")
        }

        // Collapsed host emits zero rows while preserving metadata.
        #expect(sections[1].isCollapsed)
        #expect(sections[1].rows.isEmpty)

        // Connecting host with no cache emits a connecting row.
        #expect(sections[2].rows == [.connecting(hostID: "air")])

        // Failed host emits a failed row with error message.
        #expect(sections[3].rows == [.failed(hostID: "pro", message: "Timed out")])

        // Uncollapsed empty online host emits an empty action row.
        let uncollapsed = HomeDirectorySectionBuilder.build(
            scope: .allDevices,
            connections: [mini],
            hosts: hosts
        )
        #expect(uncollapsed[0].rows == [.empty(hostID: "mini")])
    }

    @Test func allDevicesSearchMatchesHostNameAndIgnoresCollapse() {
        let studio = Self.makeConnection(id: "studio", name: "Mac Studio")
        let mini = Self.makeConnection(id: "mini", name: "Office Mini")
        let s1 = Self.makeSession(id: "shared-id", title: "API", cwd: "/srv/api", gitBranch: "feat/auth")
        let s2 = Self.makeSession(id: "shared-id", title: "Frontend", cwd: "/srv/web", gitBranch: "main")

        let hosts: [String: WorkspaceHostSnapshot] = [
            "studio": Self.makeSnapshot(sessions: [s1]),
            "mini": Self.makeSnapshot(sessions: [s2]),
        ]

        // Matching by device name reveals collapsed host sessions and omits non-matching hosts.
        let byHost = HomeDirectorySectionBuilder.build(
            scope: .allDevices,
            connections: [studio, mini],
            hosts: hosts,
            searchQuery: "office",
            collapsedHostIDs: ["mini"]
        )
        #expect(byHost.map(\.id) == ["mini"])
        #expect(!byHost[0].isCollapsed)
        #expect(byHost[0].rows.count == 1)

        // Composite session keys disambiguate identical session IDs across hosts.
        let all = HomeDirectorySectionBuilder.build(
            scope: .allDevices,
            connections: [studio, mini],
            hosts: hosts
        )
        let studioPath = HomeDirectorySectionBuilder.indexPath(
            for: HomeSessionKey(hostID: "studio", sessionID: "shared-id"),
            in: all
        )
        let miniPath = HomeDirectorySectionBuilder.indexPath(
            for: HomeSessionKey(hostID: "mini", sessionID: "shared-id"),
            in: all
        )
        #expect(studioPath?.section == 0 && studioPath?.row == 0)
        #expect(miniPath?.section == 1 && miniPath?.row == 0)
    }

    @Test func aggregateStatusAndPreferredCreationHost() {
        let hostA = Self.makeConnection(id: "a", name: "Host A")
        let hostB = Self.makeConnection(id: "b", name: "Host B")

        #expect(
            HomeDirectorySectionBuilder.aggregateStatus(
                connections: [hostA, hostB],
                hosts: [
                    "a": Self.makeSnapshot(sessions: [], phase: .failed, updatedAt: nil),
                    "b": Self.makeSnapshot(sessions: [], phase: .failed, updatedAt: nil),
                ]
            ) == .failed
        )

        #expect(
            HomeDirectorySectionBuilder.aggregateStatus(
                connections: [hostA, hostB],
                hosts: [
                    "a": Self.makeSnapshot(sessions: [], phase: .online),
                    "b": Self.makeSnapshot(sessions: [], phase: .failed, updatedAt: nil),
                ]
            ) == .normal
        )

        let preferred = HomeDirectorySectionBuilder.preferredCreationConnection(
            scope: .allDevices,
            connections: [hostA, hostB],
            hosts: [
                "a": Self.makeSnapshot(sessions: [], phase: .failed),
                "b": Self.makeSnapshot(sessions: [], phase: .online),
            ],
            selectedHostID: "a"
        )
        #expect(preferred?.id == "b")
    }

    @Test func channelLabelsAndCountsSupportSingleAndMultiHostHeaders() {
        let lanHost = Self.makeConnection(id: "lan", name: "Office Mac", url: "https://192.168.1.20:8443")
        let tsHost = Self.makeConnection(id: "ts", name: "Studio Mac", url: "https://100.84.12.5:8443")
        let localHost = Self.makeConnection(id: "local", name: "Local", url: "http://127.0.0.1:8443")

        #expect(HomeDirectorySectionBuilder.connectionChannelLabel(for: tsHost) == "Tailscale")
        #expect(HomeDirectorySectionBuilder.connectionChannelLabel(for: lanHost) != nil)
        #expect(HomeDirectorySectionBuilder.connectionChannelLabel(for: localHost) == nil)

        let s1 = Self.makeSession(id: "s1", title: "One")
        let s2 = Self.makeSession(id: "s2", title: "Two")
        let s3 = Self.makeSession(id: "s3", title: "Three")
        let hosts: [String: WorkspaceHostSnapshot] = [
            "lan": Self.makeSnapshot(sessions: [s1, s2]),
            "ts": Self.makeSnapshot(sessions: [s3]),
        ]
        #expect(HomeDirectorySectionBuilder.totalSessionCount(connections: [lanHost, tsHost], hosts: hosts) == 3)

        let workspace = RemoteWorkspace(
            id: "ws-1",
            name: "Tentacle",
            tabs: [
                RemoteTab(id: "t1", name: "Tab 1", sessionIds: ["s1", "s2", "stale"]),
                RemoteTab(id: "t2", name: "Tab 2", sessionIds: ["s2"]),
            ]
        )
        #expect(HomeDirectorySectionBuilder.sessionCount(in: workspace, sessions: [s1, s2, s3]) == 2)
    }

    @MainActor
    @Test func workspaceModelCrossHostMutationsTargetExplicitHostWithoutSwitchingSelection() async {
        let idA = "cross-a-" + UUID().uuidString
        let idB = "cross-b-" + UUID().uuidString
        defer {
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + idA)
            UserDefaults.standard.removeObject(forKey: "workspace.selection." + idB)
        }

        let sessionA = Self.makeSession(id: "sess-a", title: "Alpha")
        let sessionB1 = Self.makeSession(id: "sess-b1", title: "Beta 1", createdAt: "2026-12-08T09:00:00Z")
        let sessionB2 = Self.makeSession(id: "sess-b2", title: "Beta 2", createdAt: "2026-12-08T09:01:00Z")

        let tabB = RemoteTab(id: "tab-b", name: "Main", sessionIds: ["sess-b1", "sess-b2"])
        let docB = RemoteWorkspaceDocument(
            workspaces: [RemoteWorkspace(id: "ws-b", name: "Backend", tabs: [tabB])]
        )

        let serviceA = MockCrossHostWorkspaceService(hostID: idA, sessions: [sessionA])
        let serviceB = MockCrossHostWorkspaceService(hostID: idB, sessions: [sessionB1, sessionB2], document: docB)

        let connA = Self.makeConnection(id: idA, name: "Mac A", url: "https://192.168.1.2:8443")
        let connB = Self.makeConnection(id: idB, name: "Mac B", url: "https://192.168.1.3:8443")

        let model = WorkspaceModel(connections: [connA, connB]) { conn in
            conn.id == idA ? serviceA : serviceB
        }

        await model.refreshAllHosts(background: false)
        #expect(model.selectedHostID == idA)
        #expect(model.orderedSessions(for: idA).map(\.id) == ["sess-a"])
        #expect(model.orderedSessions(for: idB).map(\.id) == ["sess-b1", "sess-b2"])

        // Rename on non-selected host B.
        await model.rename(sessionB1, hostID: idB, title: "Beta Renamed")
        #expect(model.selectedHostID == idA)
        #expect(await serviceB.renamed.first?.title == "Beta Renamed")
        #expect(model.hosts[idB]?.sessions.first(where: { $0.id == "sess-b1" })?.title == "Beta Renamed")

        // Reorder session on non-selected host B.
        await model.moveSession("sess-b2", hostID: idB, tabID: nil, offset: -1)
        #expect(model.selectedHostID == idA)
        #expect(model.orderedSessions(for: idB).map(\.id) == ["sess-b2", "sess-b1"])

        // Close session on non-selected host B.
        await model.close(sessionB2, hostID: idB)
        #expect(model.selectedHostID == idA)
        #expect(await serviceB.closedIDs == ["sess-b2"])
        #expect(model.hosts[idB]?.sessions.map(\.id) == ["sess-b1"])
        #expect(model.sessions.map(\.id) == ["sess-a"])
    }
}
