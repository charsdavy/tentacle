import Foundation
import TentacleKit

public extension HostClient {
    func runs(workspaceID: String? = nil, status: String? = nil, timeout: TimeInterval = 10) async throws -> [AgentRun] {
        struct Response: Decodable, Sendable { let runs: [AgentRun] }
        var query: [URLQueryItem] = []
        if let workspaceID, !workspaceID.isEmpty { query.append(URLQueryItem(name: "workspaceId", value: workspaceID)) }
        if let status, !status.isEmpty { query.append(URLQueryItem(name: "status", value: status)) }
        let (data, _) = try await fetchData(path: "v1/runs", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).runs
    }

    func runDetail(id: String, timeout: TimeInterval = 10) async throws -> (run: AgentRun, board: RunBlackboard?) {
        struct Response: Decodable, Sendable { let run: AgentRun; let board: RunBlackboard? }
        let resp = try await fetch(Response.self, path: "v1/runs/\(id)", timeout: timeout)
        return (resp.run, resp.board)
    }

    func createRun(_ payload: CreateRunPayload, timeout: TimeInterval = 30) async throws -> AgentRun {
        struct Response: Decodable, Sendable { let run: AgentRun }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/runs", method: "POST", body: body, timeout: timeout).run
    }

    func spawnRunNode(runID: String, payload: SpawnRunNodePayload, timeout: TimeInterval = 30) async throws -> (run: AgentRun, node: RunNode) {
        struct Response: Decodable, Sendable { let run: AgentRun; let node: RunNode }
        let body = try JSONEncoder().encode(payload)
        let resp = try await fetch(Response.self, path: "v1/runs/\(runID)/nodes", method: "POST", body: body, timeout: timeout)
        return (resp.run, resp.node)
    }

    func broadcastToRun(runID: String, body text: String, timeout: TimeInterval = 15) async throws -> Int {
        struct Request: Encodable { let body: String }
        struct Response: Decodable, Sendable { let delivered: Int }
        let body = try JSONEncoder().encode(Request(body: text))
        return try await fetch(Response.self, path: "v1/runs/\(runID)/broadcast", method: "POST", body: body, timeout: timeout).delivered
    }

    func abortRun(runID: String, cleanupWorktrees: Bool = false, timeout: TimeInterval = 20) async throws -> AgentRun {
        struct Response: Decodable, Sendable { let run: AgentRun }
        let query = cleanupWorktrees ? [URLQueryItem(name: "cleanupWorktrees", value: "1")] : []
        let (data, _) = try await fetchData(path: "v1/runs/\(runID)/abort", method: "POST", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).run
    }

    func submitRunVerdict(
        runID: String,
        verdict: String,
        summary: String? = nil,
        findings: [String]? = nil,
        timeout: TimeInterval = 15
    ) async throws -> AgentRun {
        struct Request: Encodable { let verdict: String; let summary: String?; let findings: [String]? }
        struct Response: Decodable, Sendable { let run: AgentRun }
        let body = try JSONEncoder().encode(Request(verdict: verdict, summary: summary, findings: findings))
        return try await fetch(Response.self, path: "v1/runs/\(runID)/verdict", method: "POST", body: body, timeout: timeout).run
    }

    func runBlackboard(runID: String, timeout: TimeInterval = 10) async throws -> RunBlackboard {
        struct Response: Decodable, Sendable { let board: RunBlackboard }
        return try await fetch(Response.self, path: "v1/runs/\(runID)/board", timeout: timeout).board
    }

    func updateRunBlackboard(runID: String, payload: UpdateBlackboardPayload, timeout: TimeInterval = 10) async throws -> RunBlackboard {
        struct Response: Decodable, Sendable { let board: RunBlackboard }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/runs/\(runID)/board", method: "PUT", body: body, timeout: timeout).board
    }

    func attentionItems(status: String? = nil, workspaceID: String? = nil, runID: String? = nil, timeout: TimeInterval = 10) async throws -> [AttentionItem] {
        struct Response: Decodable, Sendable { let items: [AttentionItem] }
        var query: [URLQueryItem] = []
        if let status, !status.isEmpty { query.append(URLQueryItem(name: "status", value: status)) }
        if let workspaceID, !workspaceID.isEmpty { query.append(URLQueryItem(name: "workspaceId", value: workspaceID)) }
        if let runID, !runID.isEmpty { query.append(URLQueryItem(name: "runId", value: runID)) }
        let (data, _) = try await fetchData(path: "v1/attention", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).items
    }

    func respondAttention(id: String, payload: RespondAttentionPayload, timeout: TimeInterval = 15) async throws -> AttentionItem {
        struct Response: Decodable, Sendable { let item: AttentionItem }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/attention/\(id)/respond", method: "POST", body: body, timeout: timeout).item
    }

    func worktrees(repoRoot: String? = nil, runID: String? = nil, includeAll: Bool = false, timeout: TimeInterval = 15) async throws -> [ManagedWorktree] {
        struct Response: Decodable, Sendable { let worktrees: [ManagedWorktree] }
        var query: [URLQueryItem] = []
        if let repoRoot, !repoRoot.isEmpty { query.append(URLQueryItem(name: "repoRoot", value: repoRoot)) }
        if let runID, !runID.isEmpty { query.append(URLQueryItem(name: "runId", value: runID)) }
        if includeAll { query.append(URLQueryItem(name: "all", value: "1")) }
        let (data, _) = try await fetchData(path: "v1/worktrees", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).worktrees
    }

    func createWorktree(_ payload: CreateWorktreePayload, timeout: TimeInterval = 30) async throws -> ManagedWorktree {
        struct Response: Decodable, Sendable { let worktree: ManagedWorktree }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/worktrees", method: "POST", body: body, timeout: timeout).worktree
    }

    func worktreeDiff(id: String, timeout: TimeInterval = 20) async throws -> RemoteSessionDiff {
        try await fetch(RemoteSessionDiff.self, path: "v1/worktrees/\(id)/diff", timeout: timeout)
    }

    func mergeWorktree(id: String, payload: MergeWorktreePayload = MergeWorktreePayload(), timeout: TimeInterval = 30) async throws -> ManagedWorktree {
        struct Response: Decodable, Sendable { let worktree: ManagedWorktree }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/worktrees/\(id)/merge", method: "POST", body: body, timeout: timeout).worktree
    }

    func detachToWorktree(_ payload: DetachWorktreePayload, timeout: TimeInterval = 30) async throws -> (worktree: ManagedWorktree, session: RemoteSession?) {
        struct Response: Decodable, Sendable { let worktree: ManagedWorktree; let session: RemoteSession? }
        let body = try JSONEncoder().encode(payload)
        let resp = try await fetch(Response.self, path: "v1/worktrees/detach", method: "POST", body: body, timeout: timeout)
        return (resp.worktree, resp.session)
    }

    func handoffWorktreeToMain(id: String, cleanup: Bool = true, timeout: TimeInterval = 30) async throws -> ManagedWorktree {
        struct Request: Encodable { let cleanup: Bool }
        struct Response: Decodable, Sendable { let worktree: ManagedWorktree }
        let body = try JSONEncoder().encode(Request(cleanup: cleanup))
        return try await fetch(Response.self, path: "v1/worktrees/\(id)/handoff-main", method: "POST", body: body, timeout: timeout).worktree
    }

    func deleteWorktree(id: String, timeout: TimeInterval = 20) async throws -> ManagedWorktree {
        struct Response: Decodable, Sendable { let worktree: ManagedWorktree }
        return try await fetch(Response.self, path: "v1/worktrees/\(id)", method: "DELETE", timeout: timeout).worktree
    }

    func playbooks(cwd: String? = nil, timeout: TimeInterval = 10) async throws -> [PlaybookTemplate] {
        struct Response: Decodable, Sendable { let playbooks: [PlaybookTemplate] }
        var query: [URLQueryItem] = []
        if let cwd, !cwd.isEmpty { query.append(URLQueryItem(name: "cwd", value: cwd)) }
        let (data, _) = try await fetchData(path: "v1/playbooks", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).playbooks
    }

    func submitDiffComments(sessionID: String, payload: DiffCommentsPayload, timeout: TimeInterval = 20) async throws -> DiffCommentsResponse {
        let body = try JSONEncoder().encode(payload)
        return try await fetch(DiffCommentsResponse.self, path: "v1/sessions/\(sessionID)/diff-comments", method: "POST", body: body, timeout: timeout)
    }
}
