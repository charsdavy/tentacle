import ConnectAPI
import TentacleKit

protocol WorkspaceService: Sendable {
    func info() async throws -> HostInfo
    func sessions() async throws -> [RemoteSession]
    func sessionSnapshot() async throws -> [RemoteSession]
    func workspace() async throws -> RemoteWorkspaceDocument
    func saveWorkspace(_ document: RemoteWorkspaceDocument) async throws -> RemoteWorkspaceDocument
    func create(title: String, cwd: String, script: String, requestId: String) async throws -> RemoteSession
    func create(title: String, cwd: String, script: String, preset: String?, permissionProfile: String?, worktreeID: String?, requestId: String) async throws -> RemoteSession
    func close(_ id: String) async throws
    func renameSession(_ id: String, title: String) async throws
    func tokenUsage(days: Int) async throws -> RemoteHostTokenUsage
    func agentSessions(
        query: String,
        offset: Int,
        limit: Int,
        refresh: Bool,
        deep: Bool
    ) async throws -> RemoteAgentSessionPage
}

extension WorkspaceService {
    func sessionSnapshot() async throws -> [RemoteSession] {
        try await sessions()
    }

    func create(title: String, cwd: String, script: String, preset: String?, permissionProfile: String?, worktreeID: String?, requestId: String) async throws -> RemoteSession {
        try await create(title: title, cwd: cwd, script: script, requestId: requestId)
    }
    func tokenUsage(days: Int) async throws -> RemoteHostTokenUsage {
        throw ServiceError(L10n.string(.tokenUsageUnsupportedDescription), httpStatus: 404)
    }
    func agentSessions(
        query: String,
        offset: Int,
        limit: Int,
        refresh: Bool,
        deep: Bool
    ) async throws -> RemoteAgentSessionPage {
        throw ServiceError(L10n.string(.errorHostOperationFailed), httpStatus: 404)
    }
}

extension HostClient: WorkspaceService {
    func tokenUsage(days: Int) async throws -> RemoteHostTokenUsage {
        try await tokenUsage(days: days, timeout: 30)
    }
    func agentSessions(
        query: String,
        offset: Int,
        limit: Int,
        refresh: Bool,
        deep: Bool
    ) async throws -> RemoteAgentSessionPage {
        try await agentSessions(
            query: query,
            offset: offset,
            limit: limit,
            refresh: refresh,
            deep: deep,
            timeout: 30
        )
    }
}
