import Foundation
import Testing
import ConnectAPI
import TerminalAPI
@testable import MultiPlatformKit

@MainActor struct TokenUsageTests {
    @Test func compactCountFormatsReadableUnits() {
        #expect(TokenUsageFormatter.compactCount(0) == "0")
        #expect(TokenUsageFormatter.compactCount(842) == "842")
        #expect(TokenUsageFormatter.compactCount(1_250) == "1.25K")
        #expect(TokenUsageFormatter.compactCount(12_400) == "12.4K")
        #expect(TokenUsageFormatter.compactCount(250_000) == "250K")
        #expect(TokenUsageFormatter.compactCount(1_250_000) == "1.25M")
        #expect(TokenUsageFormatter.compactCount(45_600_000) == "45.6M")
        #expect(TokenUsageFormatter.compactCount(1_500_000_000) == "1.5B")
    }

    @Test func sessionBadgesAndTooltipsIncludeUsageAndContext() {
        let usage = RemoteSessionTokenUsage(
            inputTokens: 12_000,
            outputTokens: 3_500,
            cacheReadTokens: 27_000,
            cacheWriteTokens: 0,
            totalTokens: 42_500,
            contextTokens: 39_000,
            contextWindow: 200_000,
            model: "claude-sonnet-4-5"
        )
        #expect(TokenUsageFormatter.compactSessionBadge(usage) == "42.5K")
        #expect(TokenUsageFormatter.contextPercent(usage) == 20)
        #expect(TokenUsageFormatter.compactSessionWithContext(usage) == "42.5K · 20%")

        let tooltip = SidebarTerminalMetadata.tooltip(
            path: "/Users/alice/codes/tentacle",
            gitBranch: "main",
            agentName: "Claude Code",
            tokenUsage: usage
        )
        #expect(tooltip.contains("Claude Code"))
        #expect(tooltip.contains("42.5K tokens"))
        #expect(tooltip.contains("ctx 39K/200K 20%"))
        #expect(tooltip.contains("git:main"))
    }

    @Test func terminalModelAppliesTokenUsageFromReadyAndMetadataEvents() throws {
        let connection = HostConnection(
            hostId: "local",
            baseURL: URL(string: "http://127.0.0.1:8443")!,
            token: "tok"
        )
        let model = TerminalModel(connection: connection, sessionID: "s-1")
        var observed: [RemoteSessionTokenUsage?] = []
        model.onTokenUsageChanged = { observed.append($0) }

        let readyJSON = """
        {
          "type": "ready",
          "attachmentId": "att-1",
          "epoch": "ep-1",
          "cols": 120,
          "rows": 36,
          "cwd": "/tmp",
          "agent": "codex",
          "tokenUsage": {
            "inputTokens": 3000,
            "outputTokens": 500,
            "cacheReadTokens": 5000,
            "totalTokens": 8500,
            "contextTokens": 8000,
            "contextWindow": 258400
          }
        }
        """
        let ready = try JSONDecoder().decode(TerminalEvent.self, from: Data(readyJSON.utf8))
        try model.handle(ready)
        #expect(model.tokenUsage?.totalTokens == 8_500)
        #expect(observed.count == 1)

        // Agent exit clears live token usage
        let metaExitJSON = """
        {
          "type": "session.metadata",
          "cwd": "/tmp",
          "gitBranch": "main",
          "agent": ""
        }
        """
        let metaExit = try JSONDecoder().decode(TerminalEvent.self, from: Data(metaExitJSON.utf8))
        try model.handle(metaExit)
        #expect(model.tokenUsage == nil)
        #expect(observed.count == 2)
        #expect(observed.last == .some(nil))
    }

    @Test func decodesHostTokenUsageResponse() throws {
        let payload = """
        {
          "hostId": "host-remote-1",
          "generatedAt": "2026-12-07T10:00:00Z",
          "days": 7,
          "today": {
            "inputTokens": 1000,
            "outputTokens": 200,
            "cacheReadTokens": 3000,
            "cacheWriteTokens": 100,
            "totalTokens": 4300,
            "sessionCount": 2
          },
          "totals": {
            "inputTokens": 5000,
            "outputTokens": 1000,
            "cacheReadTokens": 12000,
            "cacheWriteTokens": 500,
            "totalTokens": 18500,
            "sessionCount": 5
          },
          "byAgent": [
            {
              "agent": "claude",
              "inputTokens": 3000,
              "outputTokens": 600,
              "cacheReadTokens": 8000,
              "cacheWriteTokens": 500,
              "totalTokens": 12100,
              "sessionCount": 3
            }
          ],
          "daily": [
            {
              "date": "2026-12-07",
              "inputTokens": 1000,
              "outputTokens": 200,
              "cacheReadTokens": 3000,
              "cacheWriteTokens": 100,
              "totalTokens": 4300,
              "byAgent": [
                {
                  "agent": "claude",
                  "inputTokens": 1000,
                  "outputTokens": 200,
                  "cacheReadTokens": 3000,
                  "cacheWriteTokens": 100,
                  "totalTokens": 4300
                }
              ]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(RemoteHostTokenUsage.self, from: Data(payload.utf8))
        #expect(decoded.hostId == "host-remote-1")
        #expect(decoded.days == 7)
        #expect(decoded.today.totalTokens == 4_300)
        #expect(decoded.totals.sessionCount == 5)
        #expect(decoded.byAgent.first?.agent == "claude")
        #expect(decoded.daily.first?.byAgent.first?.totalTokens == 4_300)
    }

    @Test func hostScopeStateNeverLeaksControlledUsageIntoControllerHost() {
        let remoteUsage = Self.makeHostUsage(hostId: "remote-mac", totalTokens: 900_000)
        let localUsage = Self.makeHostUsage(hostId: "local-mac", totalTokens: 12_000)

        var state = TokenUsageHostScopeState()
        state.prepareForLoad(hostID: "remote-mac")
        let appliedRemote = state.applySuccess(remoteUsage, for: "remote-mac")
        #expect(appliedRemote)
        #expect(state.displayedUsage(for: "remote-mac")?.totals.totalTokens == 900_000)

        // Switching to the controller/local host must immediately hide controlled/remote usage.
        #expect(state.displayedUsage(for: "local-mac") == nil)

        state.prepareForLoad(hostID: "local-mac")
        #expect(state.displayedUsage(for: "local-mac") == nil)

        // Even if the controller/local fetch fails, controlled/remote usage must never reappear.
        state.applyFailure("Connection refused", isUnsupported: false, for: "local-mac")
        #expect(state.displayedUsage(for: "local-mac") == nil)
        #expect(state.errorMessage == "Connection refused")

        // A response carrying the controlled host's ID is rejected for the controller host.
        let acceptedPoisoned = state.applySuccess(remoteUsage, for: "local-mac")
        #expect(!acceptedPoisoned)
        #expect(state.displayedUsage(for: "local-mac") == nil)

        // Loading the controller host's own usage succeeds cleanly.
        let appliedLocal = state.applySuccess(localUsage, for: "local-mac")
        #expect(appliedLocal)
        #expect(state.displayedUsage(for: "local-mac")?.totals.totalTokens == 12_000)

        // Transient refresh failure on the SAME host retains only its own previous data.
        state.prepareForLoad(hostID: "local-mac")
        #expect(state.displayedUsage(for: "local-mac")?.totals.totalTokens == 12_000)
        state.applyFailure("Timed out", isUnsupported: false, for: "local-mac")
        #expect(state.displayedUsage(for: "local-mac")?.totals.totalTokens == 12_000)
        #expect(state.errorMessage == "Timed out")
    }

    @Test func workspaceModelIsolatesTokenUsageLiveSessionsAndWorkspacesPerHost() async throws {
        let localConn = HostConnection(
            hostId: "local-mac",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok-local",
            displayName: "Local · Controller"
        )
        let remoteConn = HostConnection(
            hostId: "remote-mac",
            baseURL: URL(string: "https://100.64.0.9:8443")!,
            token: "tok-remote",
            displayName: "Controlled Mac"
        )

        let localSession = RemoteSession(
            id: "sess-local",
            title: "Local Agent",
            cwd: "/Users/controller/app",
            agent: "claude",
            tokenUsage: RemoteSessionTokenUsage(inputTokens: 1_000, outputTokens: 200, totalTokens: 1_200),
            state: "running",
            createdAt: "2026-12-08T09:00:00Z",
            cols: 120,
            rows: 36
        )
        let remoteSession = RemoteSession(
            id: "sess-remote",
            title: "Remote Agent",
            cwd: "/Users/controlled/server",
            agent: "codex",
            tokenUsage: RemoteSessionTokenUsage(inputTokens: 80_000, outputTokens: 20_000, totalTokens: 100_000),
            state: "running",
            createdAt: "2026-12-08T09:05:00Z",
            cols: 120,
            rows: 36
        )

        let localDoc = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(id: "ws-local", name: "ControllerWS", cwd: "/Users/controller/app", tabs: [
                RemoteTab(id: "tab-local", name: "Main", sessionIds: ["sess-local"]),
            ]),
        ])
        let remoteDoc = RemoteWorkspaceDocument(workspaces: [
            RemoteWorkspace(id: "ws-remote", name: "ControlledWS", cwd: "/Users/controlled/server", tabs: [
                RemoteTab(id: "tab-remote", name: "Main", sessionIds: ["sess-remote"]),
            ]),
        ])

        let localUsage = Self.makeHostUsage(hostId: "local-mac", totalTokens: 1_200)
        let remoteUsage = Self.makeHostUsage(hostId: "remote-mac", totalTokens: 500_000)

        let services: [String: MockTokenUsageService] = [
            "local-mac": MockTokenUsageService(hostID: "local-mac", sessions: [localSession], document: localDoc, usage: localUsage),
            "remote-mac": MockTokenUsageService(hostID: "remote-mac", sessions: [remoteSession], document: remoteDoc, usage: remoteUsage),
        ]

        let model = WorkspaceModel(
            connections: [localConn, remoteConn],
            makeClient: { services[$0.id]! }
        )

        await model.refreshAllHosts(background: false)
        // Focus the remote/controlled host in the sidebar.
        model.selectedHostID = "remote-mac"

        // Querying local/controller host usage returns ONLY local consumption, never controlled consumption.
        let fetchedLocal = try await model.fetchHostTokenUsage(hostID: "local-mac", days: 30)
        #expect(fetchedLocal.hostId == "local-mac")
        #expect(fetchedLocal.totals.totalTokens == 1_200)

        let fetchedRemote = try await model.fetchHostTokenUsage(hostID: "remote-mac", days: 30)
        #expect(fetchedRemote.hostId == "remote-mac")
        #expect(fetchedRemote.totals.totalTokens == 500_000)

        // Live sessions and workspaces for local host never include remote host's sessions or workspaces.
        let localLive = model.liveTokenUsageSessions(for: "local-mac")
        #expect(localLive.map(\.id) == ["sess-local"])
        #expect(localLive.first?.tokenUsage?.totalTokens == 1_200)
        #expect(model.workspaces(for: "local-mac").map(\.name) == ["ControllerWS"])

        let remoteLive = model.liveTokenUsageSessions(for: "remote-mac")
        #expect(remoteLive.map(\.id) == ["sess-remote"])
        #expect(remoteLive.first?.tokenUsage?.totalTokens == 100_000)
        #expect(model.workspaces(for: "remote-mac").map(\.name) == ["ControlledWS"])
    }

    @Test func workspaceModelRejectsMismatchedHostIDInTokenUsageResponse() async {
        let localConn = HostConnection(
            hostId: "local-mac",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok-local"
        )
        let poisonedResponse = Self.makeHostUsage(hostId: "remote-mac", totalTokens: 999_999)
        let service = MockTokenUsageService(
            hostID: "local-mac",
            sessions: [],
            document: .init(),
            usage: poisonedResponse
        )
        let model = WorkspaceModel(connections: [localConn], makeClient: { _ in service })

        do {
            _ = try await model.fetchHostTokenUsage(hostID: "local-mac", days: 7)
            Issue.record("Expected fetchHostTokenUsage to reject mismatched hostId")
        } catch {
            // Expected identity mismatch rejection.
        }
    }

    @Test func costUSDFormatsReadableCurrency() {
        #expect(TokenUsageFormatter.costUSD(0) == "$0.00")
        #expect(TokenUsageFormatter.costUSD(0.0004) == "<$0.001")
        #expect(TokenUsageFormatter.costUSD(0.0042) == "$0.004")
        #expect(TokenUsageFormatter.costUSD(0.18) == "$0.18")
        #expect(TokenUsageFormatter.costUSD(12.5) == "$12.50")
        #expect(TokenUsageFormatter.costUSD(1_234.56) == "$1,234.56")

        #expect(TokenUsageFormatter.compactCostUSD(0) == "$0")
        #expect(TokenUsageFormatter.compactCostUSD(0.005) == "<$0.01")
        #expect(TokenUsageFormatter.compactCostUSD(0.5) == "$0.5")
        #expect(TokenUsageFormatter.compactCostUSD(12.0) == "$12")
        #expect(TokenUsageFormatter.compactCostUSD(12.5) == "$12.5")
        #expect(TokenUsageFormatter.compactCostUSD(1_250) == "$1.25K")
    }

    @Test func costEstimatorPrefersHostCostAndFallsBackForLegacyHosts() throws {
        // Host-provided cost is always respected verbatim.
        let hostPriced = RemoteSessionTokenUsage(
            inputTokens: 100_000,
            outputTokens: 10_000,
            totalTokens: 110_000,
            model: "claude-sonnet-4-5",
            estimatedCostUsd: 0.99
        )
        #expect(TokenUsageCostEstimator.estimatedCost(for: hostPriced, agent: "claude") == 0.99)

        // Legacy host payload without estimatedCostUsd falls back cleanly.
        let legacySession = RemoteSessionTokenUsage(
            inputTokens: 1_000_000,
            outputTokens: 100_000,
            cacheReadTokens: 1_000_000,
            cacheWriteTokens: 0,
            totalTokens: 2_100_000,
            model: "gemini-4-neon-high"
        )
        let est = try #require(TokenUsageCostEstimator.estimatedCost(for: legacySession, agent: "agy"))
        // 3.0 + 1.5 + 0.3 = 4.8
        #expect(abs(est - 4.8) < 1e-6)

        // Grok fallback pricing (both explicit model and agent default)
        let grokSession = RemoteSessionTokenUsage(
            inputTokens: 500_000,
            outputTokens: 100_000,
            cacheReadTokens: 1_000_000,
            cacheWriteTokens: 0,
            totalTokens: 1_600_000,
            model: "xai/grok-4.7-build"
        )
        let grokEst = try #require(TokenUsageCostEstimator.estimatedCost(for: grokSession, agent: "grok"))
        // 1.0 + 0.6 + 0.5 = 2.1
        #expect(abs(grokEst - 2.1) < 1e-6)

        let grokDefaultSession = RemoteSessionTokenUsage(
            inputTokens: 1_000_000,
            outputTokens: 100_000,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            totalTokens: 1_100_000
        )
        let grokDefaultEst = try #require(TokenUsageCostEstimator.estimatedCost(for: grokDefaultSession, agent: "grok"))
        // 2.0 + 0.6 = 2.6
        #expect(abs(grokDefaultEst - 2.6) < 1e-6)

        // Host response with byModel & estimatedCostUsd decodes cleanly.
        let payload = """
        {
          "hostId": "host-cost-1",
          "generatedAt": "2026-12-08T10:00:00Z",
          "days": 7,
          "today": {
            "inputTokens": 100000,
            "outputTokens": 20000,
            "cacheReadTokens": 0,
            "cacheWriteTokens": 0,
            "totalTokens": 120000,
            "sessionCount": 1,
            "estimatedCostUsd": 0.6,
            "unpricedTokens": 500
          },
          "totals": {
            "inputTokens": 100000,
            "outputTokens": 20000,
            "cacheReadTokens": 0,
            "cacheWriteTokens": 0,
            "totalTokens": 120000,
            "sessionCount": 1,
            "estimatedCostUsd": 0.6,
            "unpricedTokens": 500
          },
          "byAgent": [
            {
              "agent": "claude",
              "inputTokens": 100000,
              "outputTokens": 20000,
              "cacheReadTokens": 0,
              "cacheWriteTokens": 0,
              "totalTokens": 120000,
              "sessionCount": 1,
              "estimatedCostUsd": 0.6
            }
          ],
          "byModel": [
            {
              "model": "claude-sonnet-4-5",
              "inputTokens": 100000,
              "outputTokens": 20000,
              "cacheReadTokens": 0,
              "cacheWriteTokens": 0,
              "totalTokens": 120000,
              "estimatedCostUsd": 0.6,
              "priced": true
            }
          ],
          "daily": [
            {
              "date": "2026-12-08",
              "inputTokens": 100000,
              "outputTokens": 20000,
              "cacheReadTokens": 0,
              "cacheWriteTokens": 0,
              "totalTokens": 120000,
              "estimatedCostUsd": 0.6,
              "byAgent": [
                {
                  "agent": "claude",
                  "inputTokens": 100000,
                  "outputTokens": 20000,
                  "cacheReadTokens": 0,
                  "cacheWriteTokens": 0,
                  "totalTokens": 120000,
                  "estimatedCostUsd": 0.6
                }
              ]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(RemoteHostTokenUsage.self, from: Data(payload.utf8))
        #expect(TokenUsageCostEstimator.resolvedTotalCost(for: decoded) == 0.6)
        #expect(TokenUsageCostEstimator.resolvedTodayCost(for: decoded) == 0.6)
        #expect(decoded.totals.unpricedTokens == 500)
        #expect(decoded.byModel?.count == 1)
        #expect(decoded.byModel?.first?.model == "claude-sonnet-4-5")
    }

    private static func makeHostUsage(hostId: String?, totalTokens: Int64) -> RemoteHostTokenUsage {
        let totals = RemoteTokenUsageTotals(
            inputTokens: totalTokens,
            outputTokens: 0,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            totalTokens: totalTokens,
            sessionCount: totalTokens > 0 ? 1 : 0
        )
        return RemoteHostTokenUsage(
            hostId: hostId,
            generatedAt: "2026-12-08T10:00:00Z",
            days: 30,
            today: totals,
            totals: totals,
            byAgent: [],
            daily: []
        )
    }
}

private actor MockTokenUsageService: WorkspaceService {
    let hostID: String
    let sessionList: [RemoteSession]
    let doc: RemoteWorkspaceDocument
    let usage: RemoteHostTokenUsage

    init(hostID: String, sessions: [RemoteSession], document: RemoteWorkspaceDocument, usage: RemoteHostTokenUsage) {
        self.hostID = hostID
        self.sessionList = sessions
        self.doc = document
        self.usage = usage
    }

    func info() async throws -> HostInfo {
        let json = """
        {"protocolVersion":1,"capabilities":["workspace","tokenUsage"],"hostId":"\(hostID)","name":"\(hostID)"}
        """
        return try JSONDecoder().decode(HostInfo.self, from: Data(json.utf8))
    }
    func sessions() async throws -> [RemoteSession] { sessionList }
    func workspace() async throws -> RemoteWorkspaceDocument { doc }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) async throws -> RemoteWorkspaceDocument { document }
    func create(title: String, cwd: String, script: String, requestId: String) async throws -> RemoteSession {
        RemoteSession(id: "new", title: title, cwd: cwd, state: "running", createdAt: "2026-12-08T10:00:00Z", cols: 120, rows: 36)
    }
    func close(_ id: String) async throws {}
    func renameSession(_ id: String, title: String) async throws {}
    func tokenUsage(days: Int) async throws -> RemoteHostTokenUsage { usage }
}
