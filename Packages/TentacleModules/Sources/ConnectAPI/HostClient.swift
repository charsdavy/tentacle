import Foundation
import Network
import Security
import CryptoKit
import TentacleKit

public struct HostConnection: Codable, Identifiable, Sendable, Equatable {
    public var id: String { hostId }
    public var isLocal: Bool { ssh == nil && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(baseURL.host?.lowercased() ?? "") }
    public let hostId: String
    public let baseURL: URL
    public let token: String
    public let certificateSHA256: String?
    public let displayName: String?
    public let ssh: SSHHostConfiguration?
    public let tailscaleNodeID: String?
    public let alternateEndpoints: [URL]?
    public var displayLabel: String { if let displayName, !displayName.isEmpty { return displayName }; return hostId }
    public var localizedDisplayLabel: String {
        let raw = displayLabel
        if isLocal {
            let name = L10n.stripLocalHostPrefix(raw)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let hostName = trimmed.isEmpty || trimmed == hostId
                ? DevicePlatform.localComputerName
                : trimmed
            return L10n.localHostLabel(hostName: hostName)
        }
        return raw
    }
    /// Remote IP address or hostname for a non-local controlled device.
    public var remoteHostAddress: String? {
        guard !isLocal else { return nil }
        if let sshHost = ssh?.host.trimmingCharacters(in: .whitespacesAndNewlines), !sshHost.isEmpty {
            let cleaned = sshHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return cleaned.isEmpty ? nil : cleaned
        }
        guard let host = baseURL.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        let cleaned = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !cleaned.isEmpty, !HostEndpoints.isLoopbackListenAddress(cleaned) else {
            return nil
        }
        return cleaned
    }
    public init(hostId: String, baseURL: URL, token: String, certificateSHA256: String? = nil, displayName: String? = nil, ssh: SSHHostConfiguration? = nil, tailscaleNodeID: String? = nil, alternateEndpoints: [URL]? = nil) {
        self.hostId = hostId; self.baseURL = baseURL; self.token = token; self.certificateSHA256 = certificateSHA256; self.displayName = displayName; self.ssh = ssh; self.tailscaleNodeID = tailscaleNodeID; self.alternateEndpoints = alternateEndpoints
    }
    private enum CodingKeys: String, CodingKey {
        case hostId, baseURL, token, certificateSHA256, displayName, ssh, tailscaleNodeID, alternateEndpoints
    }
    private enum LegacyKeys: String, CodingKey { case relayCloudURL }
    public init(from decoder: Decoder) throws {
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        guard try legacy.decodeIfPresent(String.self, forKey: .relayCloudURL) == nil else {
            throw ServiceError(L10n.string(.errorRetiredRelayConnection))
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hostId = try values.decode(String.self, forKey: .hostId)
        baseURL = try values.decode(URL.self, forKey: .baseURL)
        token = try values.decode(String.self, forKey: .token)
        certificateSHA256 = try values.decodeIfPresent(String.self, forKey: .certificateSHA256)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        ssh = try values.decodeIfPresent(SSHHostConfiguration.self, forKey: .ssh)
        tailscaleNodeID = try values.decodeIfPresent(String.self, forKey: .tailscaleNodeID)
        alternateEndpoints = try values.decodeIfPresent([URL].self, forKey: .alternateEndpoints)
    }

    public func withPreferredBaseURL(_ url: URL) -> HostConnection {
        guard url != baseURL else { return self }
        var alts = [baseURL] + (alternateEndpoints ?? [])
        alts.removeAll { $0 == url }
        return HostConnection(
            hostId: hostId,
            baseURL: url,
            token: token,
            certificateSHA256: certificateSHA256,
            displayName: displayName,
            ssh: ssh,
            tailscaleNodeID: tailscaleNodeID,
            alternateEndpoints: alts.isEmpty ? nil : alts
        )
    }

}

public struct RemoteSessionTokenUsage: Codable, Sendable, Equatable, Hashable {
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64?
    public let cacheWriteTokens: Int64?
    public let totalTokens: Int64
    public let contextTokens: Int64?
    public let contextWindow: Int64?
    public let model: String?
    public let updatedAt: String?
    public let estimatedCostUsd: Double?

    public init(
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64? = nil,
        cacheWriteTokens: Int64? = nil,
        totalTokens: Int64,
        contextTokens: Int64? = nil,
        contextWindow: Int64? = nil,
        model: String? = nil,
        updatedAt: String? = nil,
        estimatedCostUsd: Double? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
        self.model = model
        self.updatedAt = updatedAt
        self.estimatedCostUsd = estimatedCostUsd
    }
}

public struct RemoteTokenUsageTotals: Codable, Sendable, Equatable {
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let sessionCount: Int
    public let estimatedCostUsd: Double?
    public let unpricedTokens: Int64?

    public init(
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        sessionCount: Int,
        estimatedCostUsd: Double? = nil,
        unpricedTokens: Int64? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.sessionCount = sessionCount
        self.estimatedCostUsd = estimatedCostUsd
        self.unpricedTokens = unpricedTokens
    }
}

public struct RemoteAgentTokenUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { agent }
    public let agent: String
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let sessionCount: Int
    public let estimatedCostUsd: Double?
    public let unpricedTokens: Int64?

    public init(
        agent: String,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        sessionCount: Int,
        estimatedCostUsd: Double? = nil,
        unpricedTokens: Int64? = nil
    ) {
        self.agent = agent
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.sessionCount = sessionCount
        self.estimatedCostUsd = estimatedCostUsd
        self.unpricedTokens = unpricedTokens
    }
}

public struct RemoteModelTokenUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { model }
    public let model: String
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let estimatedCostUsd: Double
    public let priced: Bool

    public init(
        model: String,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        estimatedCostUsd: Double,
        priced: Bool
    ) {
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.estimatedCostUsd = estimatedCostUsd
        self.priced = priced
    }
}

public struct RemoteDailyAgentTokenUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { agent }
    public let agent: String
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let estimatedCostUsd: Double?

    public init(
        agent: String,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        estimatedCostUsd: Double? = nil
    ) {
        self.agent = agent
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.estimatedCostUsd = estimatedCostUsd
    }
}

public struct RemoteDailyTokenUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { date }
    public let date: String
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let totalTokens: Int64
    public let estimatedCostUsd: Double?
    public let byAgent: [RemoteDailyAgentTokenUsage]

    public init(
        date: String,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        totalTokens: Int64,
        estimatedCostUsd: Double? = nil,
        byAgent: [RemoteDailyAgentTokenUsage]
    ) {
        self.date = date
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.estimatedCostUsd = estimatedCostUsd
        self.byAgent = byAgent
    }
}

public struct RemoteScreenSharingStatus: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let lockOnDisconnect: Bool
    public let systemListening: Bool
    public let remoteManagementEnabled: Bool
    public let systemUsername: String?
    public let activeConnections: Int

    public init(
        enabled: Bool,
        lockOnDisconnect: Bool,
        systemListening: Bool,
        remoteManagementEnabled: Bool,
        systemUsername: String? = nil,
        activeConnections: Int = 0
    ) {
        self.enabled = enabled
        self.lockOnDisconnect = lockOnDisconnect
        self.systemListening = systemListening
        self.remoteManagementEnabled = remoteManagementEnabled
        self.systemUsername = systemUsername
        self.activeConnections = activeConnections
    }
}

public struct RemoteHostTokenUsage: Codable, Sendable, Equatable {
    public let hostId: String?
    public let generatedAt: String
    public let days: Int
    public let today: RemoteTokenUsageTotals
    public let totals: RemoteTokenUsageTotals
    public let byAgent: [RemoteAgentTokenUsage]
    public let byModel: [RemoteModelTokenUsage]?
    public let daily: [RemoteDailyTokenUsage]

    public init(
        hostId: String? = nil,
        generatedAt: String,
        days: Int,
        today: RemoteTokenUsageTotals,
        totals: RemoteTokenUsageTotals,
        byAgent: [RemoteAgentTokenUsage],
        byModel: [RemoteModelTokenUsage]? = nil,
        daily: [RemoteDailyTokenUsage]
    ) {
        self.hostId = hostId
        self.generatedAt = generatedAt
        self.days = days
        self.today = today
        self.totals = totals
        self.byAgent = byAgent
        self.byModel = byModel
        self.daily = daily
    }
}

public struct RemoteSession: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let cwd: String
    public let gitBranch: String?
    public let agent: String?
    public let tokenUsage: RemoteSessionTokenUsage?
    public let state: String
    public let createdAt: String
    public let exitCode: Int?
    public let cols: Int
    public let rows: Int
    /// Last live output from the host. Older hosts omit it.
    public let lastOutputAt: String?
    /// A short ANSI-free tail of the visible pane. Older hosts omit it.
    public let preview: String?
    public let runId: String?
    public let nodeId: String?
    public let role: String?
    public let worktreeId: String?
    public let worktreePort: Int?
    public let permissionProfile: String?

    public init(
        id: String,
        title: String,
        cwd: String,
        gitBranch: String? = nil,
        agent: String? = nil,
        tokenUsage: RemoteSessionTokenUsage? = nil,
        state: String,
        createdAt: String,
        exitCode: Int? = nil,
        cols: Int,
        rows: Int,
        lastOutputAt: String? = nil,
        preview: String? = nil,
        runId: String? = nil,
        nodeId: String? = nil,
        role: String? = nil,
        worktreeId: String? = nil,
        worktreePort: Int? = nil,
        permissionProfile: String? = nil
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.gitBranch = gitBranch
        self.agent = agent
        self.tokenUsage = tokenUsage
        self.state = state
        self.createdAt = createdAt
        self.exitCode = exitCode
        self.cols = cols
        self.rows = rows
        self.lastOutputAt = lastOutputAt
        self.preview = preview
        self.runId = runId
        self.nodeId = nodeId
        self.role = role
        self.worktreeId = worktreeId
        self.worktreePort = worktreePort
        self.permissionProfile = permissionProfile
    }
}

public struct HostInfo: Codable, Sendable {
    public let capabilities: [String]?
    public let protocolVersion: Int
    public let hostId: String
    public let name: String

    public var supportsFilePreview: Bool {
        capabilities?.contains("filePreview") == true
    }

    public var supportsFileThumbnail: Bool {
        capabilities?.contains("fileThumbnail") == true
    }

    public var supportsLocalhostProxy: Bool {
        capabilities?.contains("localhostProxy") == true
    }

    /// The Host can fetch http(s) addresses through the Mac for previews.
    public var supportsURLFetch: Bool {
        capabilities?.contains("urlFetch") == true
    }

    public var supportsSessionDiff: Bool {
        capabilities?.contains("sessionDiff") == true
    }

    public var supportsSessionTranscript: Bool {
        capabilities?.contains("sessionTranscript") == true
    }

    public var supportsAgentSessionCatalog: Bool {
        capabilities?.contains("agentSessionCatalog") == true
    }

    public var supportsScreenSharing: Bool {
        capabilities?.contains("screenSharing") == true
    }

    public var supportsTokenUsage: Bool {
        capabilities?.contains("tokenUsage") == true
    }

    public var supportsSessionRelay: Bool {
        capabilities?.contains("sessionRelay") == true
    }

    public var supportsMCPAutoWire: Bool {
        capabilities?.contains("mcpAutoWire") == true
    }

    public var supportsGitWorktree: Bool {
        capabilities?.contains("gitWorktree") == true
    }

    public var supportsMultiAgentRuns: Bool {
        capabilities?.contains("multiAgentRuns") == true
    }

    public var supportsAttentionInbox: Bool {
        capabilities?.contains("attentionInbox") == true
    }

    public var supportsDiffComments: Bool {
        capabilities?.contains("diffComments") == true
    }
}

public struct RemoteDiffSummary: Decodable, Sendable, Equatable {
    public let files: Int
    public let additions: Int
    public let deletions: Int

    public init(files: Int, additions: Int, deletions: Int) {
        self.files = files
        self.additions = additions
        self.deletions = deletions
    }
}

public struct RemoteDiffFile: Decodable, Sendable, Equatable, Identifiable {
    public var id: String { "\(source):\(path)" }
    public let path: String
    public let status: String
    public let additions: Int
    public let deletions: Int
    public let source: String
    public let unifiedDiff: String

    public init(path: String, status: String, additions: Int, deletions: Int, source: String, unifiedDiff: String) {
        self.path = path
        self.status = status
        self.additions = additions
        self.deletions = deletions
        self.source = source
        self.unifiedDiff = unifiedDiff
    }
}

public struct RemoteSessionDiff: Decodable, Sendable, Equatable {
    public let source: String
    public let summary: RemoteDiffSummary
    public let files: [RemoteDiffFile]
    public let truncated: Bool
    public let hasPendingApproval: Bool

    private enum CodingKeys: String, CodingKey {
        case source, summary, files, truncated, hasPendingApproval
    }

    public init(
        source: String,
        summary: RemoteDiffSummary,
        files: [RemoteDiffFile],
        truncated: Bool,
        hasPendingApproval: Bool = false
    ) {
        self.source = source
        self.summary = summary
        self.files = files
        self.truncated = truncated
        self.hasPendingApproval = hasPendingApproval
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decode(String.self, forKey: .source)
        summary = try container.decode(RemoteDiffSummary.self, forKey: .summary)
        files = try container.decode([RemoteDiffFile].self, forKey: .files)
        truncated = try container.decode(Bool.self, forKey: .truncated)
        hasPendingApproval = try container.decodeIfPresent(Bool.self, forKey: .hasPendingApproval) ?? false
    }
}

public struct RemoteTranscriptToolCall: Decodable, Sendable, Equatable {
    public let callId: String?
    public let name: String
    public let summary: String
    public let detail: String?
    public let detailTruncated: Bool?
    public let diff: String?
    public let output: String?
    public let outputTruncated: Bool?

    public init(
        callId: String? = nil,
        name: String,
        summary: String,
        detail: String? = nil,
        detailTruncated: Bool? = nil,
        diff: String? = nil,
        output: String? = nil,
        outputTruncated: Bool? = nil
    ) {
        self.callId = callId
        self.name = name
        self.summary = summary
        self.detail = detail
        self.detailTruncated = detailTruncated
        self.diff = diff
        self.output = output
        self.outputTruncated = outputTruncated
    }
}

public struct RemoteTranscriptTurn: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let role: String
    public let timestamp: String?
    public let text: String
    public let tools: [RemoteTranscriptToolCall]?

    public init(id: String, role: String, timestamp: String? = nil, text: String, tools: [RemoteTranscriptToolCall]? = nil) {
        self.id = id
        self.role = role
        self.timestamp = timestamp
        self.text = text
        self.tools = tools
    }
}

public struct RemoteSessionTranscript: Decodable, Sendable, Equatable {
    public let source: String
    public let agent: String?
    public let turns: [RemoteTranscriptTurn]
    public let terminalHistory: String
    public let terminalHistorySynthesized: Bool?
    public let truncated: Bool
    public let terminalHistoryTruncated: Bool?
    public let hasMore: Bool?
    public let nextBefore: Int?
    public let totalTurns: Int?
    public let alternateScreen: Bool?

    public init(
        source: String,
        agent: String? = nil,
        turns: [RemoteTranscriptTurn],
        terminalHistory: String,
        terminalHistorySynthesized: Bool? = nil,
        truncated: Bool,
        terminalHistoryTruncated: Bool? = nil,
        hasMore: Bool? = nil,
        nextBefore: Int? = nil,
        totalTurns: Int? = nil,
        alternateScreen: Bool? = nil
    ) {
        self.source = source
        self.agent = agent
        self.turns = turns
        self.terminalHistory = terminalHistory
        self.terminalHistorySynthesized = terminalHistorySynthesized
        self.truncated = truncated
        self.terminalHistoryTruncated = terminalHistoryTruncated
        self.hasMore = hasMore
        self.nextBefore = nextBefore
        self.totalTurns = totalTurns
        self.alternateScreen = alternateScreen
    }
}

public struct RemoteAgentSession: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let agent: String
    public let title: String
    public let preview: String?
    public let cwd: String
    public let branch: String?
    public let model: String?
    public let createdAt: String?
    public let updatedAt: String
    public let messageCount: Int
    public let transcriptPath: String
    public let sessionKey: String?
    public let resumeCommand: String?
    public let match: String?
    public let activeSessionId: String?
    public let activeSessionState: String?
    public let activeSessionTitle: String?

    public init(
        id: String,
        agent: String,
        title: String,
        preview: String? = nil,
        cwd: String,
        branch: String? = nil,
        model: String? = nil,
        createdAt: String? = nil,
        updatedAt: String,
        messageCount: Int,
        transcriptPath: String,
        sessionKey: String? = nil,
        resumeCommand: String? = nil,
        match: String? = nil,
        activeSessionId: String? = nil,
        activeSessionState: String? = nil,
        activeSessionTitle: String? = nil
    ) {
        self.id = id
        self.agent = agent
        self.title = title
        self.preview = preview
        self.cwd = cwd
        self.branch = branch
        self.model = model
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messageCount = messageCount
        self.transcriptPath = transcriptPath
        self.sessionKey = sessionKey
        self.resumeCommand = resumeCommand
        self.match = match
        self.activeSessionId = activeSessionId
        self.activeSessionState = activeSessionState
        self.activeSessionTitle = activeSessionTitle
    }
}

public struct RemoteAgentSessionPage: Decodable, Sendable, Equatable {
    public let sessions: [RemoteAgentSession]
    public let total: Int
    public let hasMore: Bool
    public let nextOffset: Int?
    public let deepTruncated: Bool?

    public init(
        sessions: [RemoteAgentSession],
        total: Int,
        hasMore: Bool,
        nextOffset: Int? = nil,
        deepTruncated: Bool? = nil
    ) {
        self.sessions = sessions
        self.total = total
        self.hasMore = hasMore
        self.nextOffset = nextOffset
        self.deepTruncated = deepTruncated
    }
}

public struct RemoteAgentSessionTranscript: Decodable, Sendable, Equatable {
    public let id: String
    public let agent: String
    public let title: String
    public let cwd: String
    public let turns: [RemoteTranscriptTurn]
    public let hasMore: Bool
    public let nextBefore: Int?
    public let totalTurns: Int
    public let truncated: Bool
}

public struct RemoteFilePreview: Sendable, Equatable {
    public let data: Data
    public let contentType: String
    public let fileName: String
    public let byteCount: Int

    public init(data: Data, contentType: String, fileName: String, byteCount: Int) {
        self.data = data
        self.contentType = contentType
        self.fileName = fileName
        self.byteCount = byteCount
    }
}

public struct RemoteFileDownload: Sendable, Equatable {
    public let fileURL: URL
    public let fileName: String
    public let contentType: String
    public let byteCount: Int

    public init(fileURL: URL, fileName: String, contentType: String, byteCount: Int) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.contentType = contentType
        self.byteCount = byteCount
    }
}

public struct RemoteFileMetadata: Decodable, Sendable, Equatable {
    public let path: String
    public let exists: Bool
    public let kind: String
    public let size: Int64

    public init(path: String, exists: Bool, kind: String, size: Int64) {
        self.path = path
        self.exists = exists
        self.kind = kind
        self.size = size
    }

    public var isImage: Bool { kind == "image" }
    public var isPreviewableFile: Bool { kind == "image" || kind == "file" }
}

public struct RemoteProxyRequest: Sendable, Equatable {
    public let url: String
    public let method: String
    public let headers: [String: [String]]
    public let body: Data

    public init(url: String, method: String, headers: [String: [String]], body: Data) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
    }
}

public struct RemoteProxyResponse: Sendable, Equatable {
    public let status: Int
    public let headers: [String: [String]]
    public let body: Data

    public init(status: Int, headers: [String: [String]], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public struct ServiceError: Error, LocalizedError, Sendable {
    public let message: String
    public let retryable: Bool
    public let code: String?
    public let httpStatus: Int?
    public var errorDescription: String? { message }
    public init(_ message: String, retryable: Bool = false, httpStatus: Int? = nil, code: String? = nil) {
        self.message = message
        self.retryable = retryable
        self.httpStatus = httpStatus
        self.code = code
    }
}

public final class PinnedSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionWebSocketDelegate, @unchecked Sendable {
    public final class WebSocketOpenWaiter: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Void, Error>?
        private var continuation: CheckedContinuation<Void, Error>?

        public func resolve(_ value: Result<Void, Error>) {
            lock.lock()
            guard result == nil else {
                lock.unlock()
                return
            }
            result = value
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: value)
        }

        public func wait() async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if let result {
                    lock.unlock()
                    cont.resume(with: result)
                    return
                }
                continuation = cont
                lock.unlock()
            }
        }
    }

    private let pin: String?
    private let lock = NSLock()
    private var _didRejectPin = false
    private var webSocketOpenWaiters: [ObjectIdentifier: WebSocketOpenWaiter] = [:]

    public var didRejectPin: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _didRejectPin
    }

    public func resetPinRejection() {
        lock.lock()
        _didRejectPin = false
        lock.unlock()
    }

    /// Registers a waiter for the WebSocket 101 upgrade BEFORE calling `task.resume()`.
    public func prepareWebSocketOpen(for task: URLSessionWebSocketTask) -> WebSocketOpenWaiter {
        let waiter = WebSocketOpenWaiter()
        lock.lock()
        webSocketOpenWaiters[ObjectIdentifier(task)] = waiter
        lock.unlock()
        return waiter
    }

    public func clearWebSocketOpenWaiter(for task: URLSessionWebSocketTask) {
        lock.lock()
        let waiter = webSocketOpenWaiters.removeValue(forKey: ObjectIdentifier(task))
        lock.unlock()
        waiter?.resolve(.failure(CancellationError()))
    }

    private func takeWebSocketOpenWaiter(for task: URLSessionTask) -> WebSocketOpenWaiter? {
        lock.lock()
        defer { lock.unlock() }
        return webSocketOpenWaiters.removeValue(forKey: ObjectIdentifier(task))
    }

    public init(pin: String?) { self.pin = pin?.lowercased().replacingOccurrences(of: ":", with: "") }
    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let pin else { completionHandler(.performDefaultHandling, nil); return }
        guard let trust = challenge.protectionSpace.serverTrust, Self.validate(trust: trust, pin: pin) else {
            lock.lock()
            _didRejectPin = true
            lock.unlock()
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        lock.lock()
        _didRejectPin = false
        lock.unlock()
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
    static func validate(trust: SecTrust, pin: String, date: Date? = nil) -> Bool {
        guard let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = certificates.first else { return false }
        let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
        guard digest == pin else { return false }
        if let date { SecTrustSetVerifyDate(trust, date as CFDate) }
        return SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess &&
            SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess &&
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess &&
            SecTrustEvaluateWithError(trust, nil)
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        takeWebSocketOpenWaiter(for: webSocketTask)?.resolve(.success(()))
    }
    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        takeWebSocketOpenWaiter(for: webSocketTask)?.resolve(.failure(URLError(.networkConnectionLost)))
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let waiter = takeWebSocketOpenWaiter(for: task) else { return }
        if let http = task.response as? HTTPURLResponse, http.statusCode != 101 {
            waiter.resolve(.failure(ServiceError(L10n.string(.errorHostWebSocketUpgradeFailed, Int64(http.statusCode)), httpStatus: http.statusCode)))
        } else {
            waiter.resolve(.failure(error ?? URLError(.badServerResponse)))
        }
    }
}

private actor ProxiedSessionCache {
    private var endpoint: TailscaleProxyEndpoint?
    private var networkGeneration: UInt64 = 0
    private var session: URLSession?
    private var delegate: PinnedSessionDelegate?

    func session(for proxy: TailscaleProxyEndpoint, networkGeneration: UInt64, pin: String?) -> (URLSession, PinnedSessionDelegate) {
        if endpoint == proxy, self.networkGeneration == networkGeneration, let session, let delegate {
            return (session, delegate)
        }
        session?.invalidateAndCancel()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        if let nwPort = NWEndpoint.Port(rawValue: proxy.port) {
            let nwEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(proxy.host), port: nwPort)
            let proxyConfig = ProxyConfiguration(socksv5Proxy: nwEndpoint)
            proxyConfig.applyCredential(username: proxy.username, password: proxy.password)
            configuration.proxyConfigurations = [proxyConfig]
        }
        let pinDelegate = PinnedSessionDelegate(pin: pin)
        let created = URLSession(configuration: configuration, delegate: pinDelegate, delegateQueue: nil)
        endpoint = proxy
        self.networkGeneration = networkGeneration
        session = created
        delegate = pinDelegate
        return (created, pinDelegate)
    }

    func didRejectPin() -> Bool {
        delegate?.didRejectPin ?? false
    }

    func resetPool() async {
        if let session {
            await session.reset()
        }
    }

    func invalidate() {
        session?.invalidateAndCancel()
        session = nil
        delegate = nil
        endpoint = nil
    }
}

private actor DirectPoolTracker {
    private var lastNetworkGeneration: UInt64?

    func consumeGenerationChange(_ current: UInt64) -> Bool {
        defer { lastNetworkGeneration = current }
        guard let last = lastNetworkGeneration else { return false }
        return last != current
    }
}

public final class HostClient: Sendable {
    public let connection: HostConnection
    public let session: URLSession
    private let directDelegate: PinnedSessionDelegate
    private let directPoolTracker = DirectPoolTracker()
    private let requiresPin: Bool
    private let proxiedSessions = ProxiedSessionCache()
    private let tailscaleProxyProvider: @Sendable () async throws -> TailscaleProxyEndpoint?
    #if os(macOS)
    private let sshBridge = SSHBridge()
    private let sshConfigurationFile: String?
    #endif
    public convenience init(connection: HostConnection, requiresPin: Bool = true) {
        self.init(
            connection: connection,
            requiresPin: requiresPin,
            sshConfigurationFile: nil,
            tailscaleProxyProvider: {
                try await EmbeddedTailscaleManager.shared.activeLoopbackProxy()
            }
        )
    }
    init(
        connection: HostConnection,
        requiresPin: Bool = true,
        sshConfigurationFile: String?,
        tailscaleProxyProvider: @escaping @Sendable () async throws -> TailscaleProxyEndpoint? = {
            try await EmbeddedTailscaleManager.shared.activeLoopbackProxy()
        }
    ) {
        #if os(macOS)
        self.sshConfigurationFile = sshConfigurationFile
        #endif
        self.requiresPin = requiresPin
        self.connection = connection
        self.tailscaleProxyProvider = tailscaleProxyProvider
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        let pinDelegate = PinnedSessionDelegate(pin: connection.certificateSHA256)
        self.directDelegate = pinDelegate
        session = URLSession(configuration: configuration, delegate: pinDelegate, delegateQueue: nil)
    }
    deinit {
        session.invalidateAndCancel()
        let cache = proxiedSessions
        Task { await cache.invalidate() }
        #if os(macOS)
        let ssh = sshBridge; Task { await ssh.stop() }
        #endif
    }

    /// Returns the `URLSession` appropriate for the current connection transport.
    /// Tailscale endpoints (`100.64.0.0/10` and `*.ts.net`) automatically route via the embedded
    /// `TailscaleKit` SOCKS5 loopback proxy when built-in Tailscale is running.
    public func activeSession() async throws -> URLSession {
        let (resolved, _) = try await activeSessionAndDelegate()
        return resolved
    }

    /// CFNetwork can report a SOCKS5 CONNECT refusal as badURL (-1000).
    /// Only translate errors from the embedded proxy after building a valid
    /// request. A malformed URL or a direct connection keeps its original error.
    package static func transportError(_ error: Error, viaTailscaleProxy: Bool) -> Error {
        guard viaTailscaleProxy, (error as? URLError)?.code == .badURL else { return error }
        return URLError(.cannotConnectToHost, userInfo: [
            NSLocalizedDescriptionKey: L10n.string(.errorDirectUnreachableMac),
            NSUnderlyingErrorKey: error,
        ])
    }

    private func activeSessionAndDelegate() async throws -> (URLSession, PinnedSessionDelegate) {
        // Loopback does not change when Wi-Fi or the VPN changes. Avoid
        // queueing behind SwiftUI's pane update to read the network generation.
        if connection.isLocal && connection.tailscaleNodeID == nil {
            return (session, directDelegate)
        }
        let netGen = await MainActor.run { NetworkPathMonitor.shared.generation }
        guard connection.ssh == nil,
              HostEndpoints.isTailscaleAddress(connection.baseURL),
              let proxy = try await tailscaleProxyProvider() else {
            if await directPoolTracker.consumeGenerationChange(netGen) {
                await session.reset()
            }
            return (session, directDelegate)
        }
        return await proxiedSessions.session(for: proxy, networkGeneration: netGen, pin: connection.certificateSHA256)
    }

    /// Whether the most recent TLS handshake on this client was rejected due to a certificate pin mismatch.
    public func didRejectCertificatePin() async -> Bool {
        if directDelegate.didRejectPin { return true }
        return await proxiedSessions.didRejectPin()
    }

    /// Flushes cached keep-alive connections after a network drop or foreground resume.
    public func resetConnectionPool() async {
        await session.reset()
        await proxiedSessions.resetPool()
    }

    static func applyClientIdentityHeaders(to request: inout URLRequest, deviceName: String) {
        let encodedName = DevicePlatform.percentEncodedHeaderValue(deviceName)
        if !encodedName.isEmpty {
            request.setValue(encodedName, forHTTPHeaderField: "X-Tentacle-Client-Name")
        }
        let encodedModel = DevicePlatform.percentEncodedHeaderValue(DevicePlatform.localDeviceModel)
        if !encodedModel.isEmpty {
            request.setValue(encodedModel, forHTTPHeaderField: "X-Tentacle-Client-Model")
        }
        request.setValue(DevicePlatform.current.rawValue, forHTTPHeaderField: "X-Tentacle-Client-Platform")
    }

    public func request(_ path: String, method: String = "GET", body: Data? = nil, query: [URLQueryItem] = [], timeout: TimeInterval = 15) throws -> URLRequest {
        guard let url = Self.appending(query: query, to: connection.baseURL.appendingPathComponent(path)) else {
            throw URLError(.badURL)
        }
        let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url.host ?? "")
        guard url.scheme == "https" || (url.scheme == "http" && loopback), url.user == nil, url.password == nil else {
            throw ServiceError(L10n.string(.errorHostHTTPSRequired))
        }
        if requiresPin && url.scheme == "https" {
            guard let pin = connection.certificateSHA256, pin.count == 64, pin.allSatisfy({ $0.isHexDigit }) else {
                throw ServiceError(L10n.string(.errorHostPinRequired))
            }
        }
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        Self.applyClientIdentityHeaders(to: &request, deviceName: DevicePlatform.cachedDeviceName)
        return request
    }
    public func routedRequest(_ path: String, method: String = "GET", body: Data? = nil, query: [URLQueryItem] = [], timeout: TimeInterval = 15) async throws -> URLRequest {
        var result = try request(path, method: method, body: body, query: query, timeout: timeout)
        #if !os(macOS)
        // On macOS request() already used the current computer name.
        let deviceName = await DevicePlatform.currentDeviceName()
        Self.applyClientIdentityHeaders(to: &result, deviceName: deviceName)
        #endif
        if let ssh = connection.ssh {
            guard connection.baseURL.scheme == "https",
                  ["127.0.0.1", "localhost", "[::1]", "::1"].contains(connection.baseURL.host ?? "") else { throw ServiceError(L10n.string(.errorHostSSHLoopbackRequired)) }
            #if os(macOS)
            let bridge = sshBridge
            let endpoint = try await withTaskCancellationHandler {
                try await bridge.start(configuration: ssh, remotePort: connection.baseURL.port ?? 443, configurationFile: sshConfigurationFile)
            } onCancel: { Task { await bridge.stop() } }
            try Task.checkCancellation()
            guard let url = Self.appending(query: query, to: endpoint.appendingPathComponent(path)) else {
                throw URLError(.badURL)
            }
            result.url = url
            #else
            _ = ssh
            throw ServiceError(L10n.string(.errorHostSSHMacOSOnly))
            #endif
        } else if let nodeID = connection.tailscaleNodeID, let url = result.url {
            result.url = try await EmbeddedTailscaleManager.shared.routedURL(url, nodeID: nodeID)
        }
        return result
    }

    /// Builds a query string manually so `+`, `&`, `=`, `#`, `?`, `%`, and
    /// `;` survive Go's query parser. `URLComponents.queryItems` leaves `+`
    /// unescaped, and Go decodes a bare `+` as a space.
    static func appending(query: [URLQueryItem], to base: URL) -> URL? {
        guard !query.isEmpty else { return base }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedQuery = query.map { item in
            "\(percentEncodedQueryComponent(item.name))=\(percentEncodedQueryComponent(item.value ?? ""))"
        }.joined(separator: "&")
        return components.url
    }

    static func percentEncodedQueryComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#%;")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
    public func fetch<T: Decodable & Sendable>(_ type: T.Type, path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 15) async throws -> T {
        let (data, _) = try await fetchData(path: path, method: method, body: body, timeout: timeout)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func fetchData(path: String, method: String = "GET", body: Data? = nil, query: [URLQueryItem] = [], timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let isTailscaleTarget = HostEndpoints.isTailscaleAddress(connection.baseURL)
        let maxAttempts = method == "GET" ? 2 : 1
        var attempt = 0
        while true {
            attempt += 1
            let (active, delegate) = try await activeSessionAndDelegate()
            delegate.resetPinRejection()
            let req = try await routedRequest(path, method: method, body: body, query: query, timeout: timeout)
            do {
                let (data, response) = try await active.data(for: req)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if isTailscaleTarget {
                    await EmbeddedTailscaleManager.shared.reportTransportSuccess(for: connection.baseURL)
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw Self.backendError(from: data, response: http)
                }
                return (data, http)
            } catch {
                if delegate.didRejectPin {
                    throw ServiceError(L10n.string(.errorHostIdentityMismatch), retryable: false)
                }
                if let urlError = error as? URLError {
                    // Stale HTTP keep-alive socket after background or NAT timeout: flush and retry GET once immediately.
                    if attempt < maxAttempts, urlError.code == .networkConnectionLost {
                        await resetConnectionPool()
                        continue
                    }
                    if isTailscaleTarget, [.timedOut, .cannotConnectToHost, .networkConnectionLost, .secureConnectionFailed].contains(urlError.code) {
                        await EmbeddedTailscaleManager.shared.reportTransportFailure(
                            for: connection.baseURL,
                            timedOut: urlError.code == .timedOut
                        )
                    }
                }
                throw Self.transportError(error, viaTailscaleProxy: active !== session)
            }
        }
    }

    static func backendError(from data: Data, response: HTTPURLResponse) -> ServiceError {
        let detail = try? JSONDecoder().decode(Envelope.self, from: data).error
        let message = L10n.localizedBackendError(code: detail?.code, message: detail?.message)
        return ServiceError(
            message,
            retryable: response.statusCode == 429 || response.statusCode >= 500,
            httpStatus: response.statusCode,
            code: detail?.code
        )
    }

    /// Verifies TLS-pinned reachability to this endpoint without requiring an approved session token.
    /// Succeeds as soon as any HTTP response (including 401) is returned over a verified pinned TLS channel.
    public func probeReachability(timeout: TimeInterval = 5) async throws {
        let (active, delegate) = try await activeSessionAndDelegate()
        delegate.resetPinRejection()
        let req = try await routedRequest("v1/info", method: "GET", body: nil, timeout: timeout)
        do {
            let (_, response) = try await active.data(for: req)
            guard response is HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
        } catch {
            if delegate.didRejectPin {
                throw ServiceError(L10n.string(.errorHostIdentityMismatch), retryable: false)
            }
            throw Self.transportError(error, viaTailscaleProxy: active !== session)
        }
    }

    public func info() async throws -> HostInfo {
        let info = try await fetch(HostInfo.self, path: "v1/info", timeout: 10)
        guard info.hostId == connection.hostId, info.protocolVersion == 1 else { throw ServiceError(L10n.string(.errorHostIdentityMismatch)) }
        return info
    }

    public func screenSharingStatus(timeout: TimeInterval = 10) async throws -> RemoteScreenSharingStatus {
        try await fetch(RemoteScreenSharingStatus.self, path: "v1/screen-sharing/status", timeout: timeout)
    }

    public func lockRemoteScreen(timeout: TimeInterval = 10) async throws {
        struct Response: Decodable, Sendable { let locked: Bool }
        let response = try await fetch(Response.self, path: "v1/screen-sharing/lock", method: "POST", timeout: timeout)
        guard response.locked else { throw ServiceError(L10n.string(.hostScreenLockUnconfirmed)) }
    }

    /// Creates a dedicated, isolated `URLSession` and binary WebSocket task to the Host's
    /// `/v1/screen-sharing/tunnel` endpoint so VNC frame traffic never competes with terminal I/O.
    /// The caller owns the returned `URLSession` and must call `invalidateAndCancel()` when closing.
    public func openScreenSharingTunnel() async throws -> (URLSession, URLSessionWebSocketTask, PinnedSessionDelegate) {
        var request = try await routedRequest("v1/screen-sharing/tunnel", timeout: 20)
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        components.scheme = url.scheme == "https" ? "wss" : "ws"
        request.url = components.url

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.waitsForConnectivity = false
        if connection.ssh == nil,
           HostEndpoints.isTailscaleAddress(connection.baseURL),
           let proxy = try await tailscaleProxyProvider(),
           let nwPort = NWEndpoint.Port(rawValue: proxy.port) {
            let nwEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(proxy.host), port: nwPort)
            let proxyConfig = ProxyConfiguration(socksv5Proxy: nwEndpoint)
            proxyConfig.applyCredential(username: proxy.username, password: proxy.password)
            configuration.proxyConfigurations = [proxyConfig]
        }

        let pinDelegate = PinnedSessionDelegate(pin: connection.certificateSHA256)
        let isolatedSession = URLSession(configuration: configuration, delegate: pinDelegate, delegateQueue: nil)
        let task = isolatedSession.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        return (isolatedSession, task, pinDelegate)
    }
    public func sessions() async throws -> [RemoteSession] {
        try await sessions(query: [])
    }

    /// Hosts predating this view ignore the query and return the full list.
    public func sessionSnapshot() async throws -> [RemoteSession] {
        try await sessions(query: [URLQueryItem(name: "view", value: "snapshot")])
    }

    private func sessions(query: [URLQueryItem]) async throws -> [RemoteSession] {
        struct Response: Decodable, Sendable { let sessions: [RemoteSession] }
        let (data, _) = try await fetchData(path: "v1/sessions", query: query)
        return try JSONDecoder().decode(Response.self, from: data).sessions
    }
    public func create(title: String, cwd: String, script: String, requestId: String = UUID().uuidString) async throws -> RemoteSession {
        try await create(title: title, cwd: cwd, script: script, preset: nil, permissionProfile: nil, worktreeID: nil, requestId: requestId)
    }

    public func create(
        title: String,
        cwd: String,
        script: String,
        preset: String?,
        permissionProfile: String? = nil,
        worktreeID: String? = nil,
        requestId: String = UUID().uuidString
    ) async throws -> RemoteSession {
        struct Request: Encodable {
            let requestId: String
            let title: String
            let cwd: String?
            let cols = 120
            let rows = 36
            let command: [String]?
            let preset: String?
            let permissionProfile: String?
            let worktreeId: String?
        }
        struct Response: Decodable, Sendable { let session: RemoteSession }
        let usePreset = preset != nil && !(preset?.isEmpty ?? true)
        let request = Request(
            requestId: requestId,
            title: title,
            cwd: cwd.isEmpty ? nil : cwd,
            command: (usePreset || script.isEmpty) ? nil : ["/bin/zsh", "-lc", script],
            preset: usePreset ? preset : nil,
            permissionProfile: usePreset ? permissionProfile : nil,
            worktreeId: worktreeID
        )
        return try await fetch(Response.self, path: "v1/sessions", method: "POST", body: JSONEncoder().encode(request)).session
    }
    public func close(_ id: String) async throws {
        struct Request: Encodable { let requestId = UUID().uuidString }
        struct Response: Decodable, Sendable { let closed: Bool }
        _ = try await fetch(Response.self, path: "v1/sessions/\(id)", method: "DELETE", body: JSONEncoder().encode(Request()))
    }
    public func history(_ id: String) async throws -> String {
        struct Response: Decodable, Sendable { let text: String; let truncated: Bool }
        let response = try await fetch(Response.self, path: "v1/sessions/\(id)/history")
        return response.truncated ? L10n.string(.terminalHistoryTruncatedBanner) + response.text : response.text
    }

    public func sessionDiff(sessionID: String, timeout: TimeInterval = 20) async throws -> RemoteSessionDiff {
        try await fetch(RemoteSessionDiff.self, path: "v1/sessions/\(sessionID)/diff", timeout: timeout)
    }

    public func sessionTranscript(sessionID: String, turns: Int = 0, before: Int? = nil, timeout: TimeInterval = 120) async throws -> RemoteSessionTranscript {
        var query = [URLQueryItem(name: "turns", value: String(max(0, turns)))]
        if let before {
            query.append(URLQueryItem(name: "before", value: String(max(0, before))))
        }
        let (data, _) = try await fetchData(
            path: "v1/sessions/\(sessionID)/transcript",
            query: query,
            timeout: timeout
        )
        return try JSONDecoder().decode(RemoteSessionTranscript.self, from: data)
    }

    public func agentSessions(
        query: String = "",
        offset: Int = 0,
        limit: Int = 50,
        refresh: Bool = false,
        deep: Bool = false,
        timeout: TimeInterval = 30
    ) async throws -> RemoteAgentSessionPage {
        var items = [
            URLQueryItem(name: "offset", value: String(max(0, offset))),
            URLQueryItem(name: "limit", value: String(min(200, max(1, limit))))
        ]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items.append(URLQueryItem(name: "q", value: trimmed))
        }
        if refresh {
            items.append(URLQueryItem(name: "refresh", value: "1"))
        }
        if deep {
            items.append(URLQueryItem(name: "deep", value: "1"))
        }
        let (data, _) = try await fetchData(path: "v1/agent-sessions", query: items, timeout: timeout)
        return try JSONDecoder().decode(RemoteAgentSessionPage.self, from: data)
    }

    public func agentSessionTranscript(
        id: String,
        turns: Int = 1000,
        before: Int? = nil,
        timeout: TimeInterval = 120
    ) async throws -> RemoteAgentSessionTranscript {
        var query = [URLQueryItem(name: "turns", value: String(max(0, turns)))]
        if let before {
            query.append(URLQueryItem(name: "before", value: String(max(0, before))))
        }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let (data, _) = try await fetchData(
            path: "v1/agent-sessions/\(encoded)/transcript",
            query: query,
            timeout: timeout
        )
        return try JSONDecoder().decode(RemoteAgentSessionTranscript.self, from: data)
    }

    public func tokenUsage(days: Int = 30, timeout: TimeInterval = 30) async throws -> RemoteHostTokenUsage {
        let clamped = max(0, min(365, days))
        let (data, _) = try await fetchData(
            path: "v1/token-usage",
            query: [URLQueryItem(name: "days", value: String(clamped))],
            timeout: timeout
        )
        let decoded = try JSONDecoder().decode(RemoteHostTokenUsage.self, from: data)
        if let returnedHostID = decoded.hostId, !returnedHostID.isEmpty, returnedHostID != connection.hostId {
            throw ServiceError(L10n.string(.errorHostIdentityMismatch))
        }
        return decoded
    }

    /// Fetches image-sized file content into memory for the native image viewer.
    public func previewFile(sessionID: String, path: String, timeout: TimeInterval = 30) async throws -> RemoteFilePreview {
        let (data, response) = try await fetchData(
            path: "v1/sessions/\(sessionID)/file",
            query: [URLQueryItem(name: "path", value: path)],
            timeout: timeout
        )
        let contentType = response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let fileName = Self.preferredFileName(
            header: response.value(forHTTPHeaderField: "X-Tentacle-File-Name"),
            fallbackPath: path,
            contentType: contentType
        )
        return RemoteFilePreview(data: data, contentType: contentType, fileName: fileName, byteCount: data.count)
    }

    /// Downloads a file to a unique temp directory for QuickLook. The caller
    /// owns the returned URL and should remove its parent directory on dismiss.
    public func downloadFile(sessionID: String, path: String, timeout: TimeInterval = 60) async throws -> RemoteFileDownload {
        try await download(sessionID: sessionID, path: path, route: "file", extraQuery: [], timeout: timeout)
    }

    /// Downloads a host-generated thumbnail. Falls back to the full file on the
    /// caller side when the source is not a thumbnailable image or host
    /// generation is unavailable.
    public func downloadThumbnail(
        sessionID: String,
        path: String,
        maxDimension: Int = 2048,
        timeout: TimeInterval = 45
    ) async throws -> RemoteFileDownload {
        try await download(
            sessionID: sessionID,
            path: path,
            route: "thumbnail",
            extraQuery: [URLQueryItem(name: "max", value: String(maxDimension))],
            timeout: timeout
        )
    }

    private func download(
        sessionID: String,
        path: String,
        route: String,
        extraQuery: [URLQueryItem],
        timeout: TimeInterval
    ) async throws -> RemoteFileDownload {
        let isTailscaleTarget = HostEndpoints.isTailscaleAddress(connection.baseURL)
        var attempt = 0
        while true {
            attempt += 1
            let (active, delegate) = try await activeSessionAndDelegate()
            delegate.resetPinRejection()
            let req = try await routedRequest(
                "v1/sessions/\(sessionID)/\(route)",
                query: [URLQueryItem(name: "path", value: path)] + extraQuery,
                timeout: timeout
            )
            do {
                let (location, response) = try await active.download(for: req)
                guard let http = response as? HTTPURLResponse else {
                    try? FileManager.default.removeItem(at: location)
                    throw URLError(.badServerResponse)
                }
                if isTailscaleTarget {
                    await EmbeddedTailscaleManager.shared.reportTransportSuccess(for: connection.baseURL)
                }
                guard (200..<300).contains(http.statusCode) else {
                    let data = (try? Data(contentsOf: location, options: .mappedIfSafe)) ?? Data()
                    try? FileManager.default.removeItem(at: location)
                    throw Self.backendError(from: data, response: http)
                }
                let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                let fileName = Self.preferredFileName(
                    header: http.value(forHTTPHeaderField: "X-Tentacle-File-Name"),
                    fallbackPath: path,
                    contentType: contentType
                )
                let destination: URL
                do {
                    destination = try Self.moveDownloadedFile(from: location, fileName: fileName)
                } catch {
                    try? FileManager.default.removeItem(at: location)
                    throw error
                }
                let byteCount = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return RemoteFileDownload(
                    fileURL: destination,
                    fileName: fileName,
                    contentType: contentType,
                    byteCount: byteCount
                )
            } catch {
                if delegate.didRejectPin {
                    throw ServiceError(L10n.string(.errorHostIdentityMismatch), retryable: false)
                }
                if let urlError = error as? URLError {
                    if attempt < 2, urlError.code == .networkConnectionLost {
                        await resetConnectionPool()
                        continue
                    }
                    if isTailscaleTarget, [.timedOut, .cannotConnectToHost, .networkConnectionLost, .secureConnectionFailed].contains(urlError.code) {
                        await EmbeddedTailscaleManager.shared.reportTransportFailure(
                            for: connection.baseURL,
                            timedOut: urlError.code == .timedOut
                        )
                    }
                }
                throw Self.transportError(error, viaTailscaleProxy: active !== session)
            }
        }
    }

    /// Forwards one HTTP request to a loopback service on the host. Used by the
    /// client-side localhost preview proxy so the WebView keeps its origin.
    public func proxyRequest(
        sessionID: String,
        request: RemoteProxyRequest,
        timeout: TimeInterval = 30
    ) async throws -> RemoteProxyResponse {
        struct Request: Encodable, Sendable {
            let url: String
            let method: String
            let headers: [String: [String]]
            let body: String
        }
        struct Response: Decodable, Sendable {
            let status: Int
            let headers: [String: [String]]
            let body: String
        }
        let payload = try JSONEncoder().encode(Request(
            url: request.url,
            method: request.method,
            headers: request.headers,
            body: request.body.base64EncodedString()
        ))
        let response = try await fetch(
            Response.self,
            path: "v1/sessions/\(sessionID)/proxy",
            method: "POST",
            body: payload,
            timeout: timeout
        )
        guard let body = Data(base64Encoded: response.body) else {
            throw ServiceError(L10n.string(.errorBackendInvalidRequest))
        }
        return RemoteProxyResponse(status: response.status, headers: response.headers, body: body)
    }

    /// Batch-resolves candidate paths without fetching content.
    public func resolveFiles(sessionID: String, paths: [String], timeout: TimeInterval = 15) async throws -> [RemoteFileMetadata] {
        struct Request: Encodable, Sendable { let paths: [String] }
        struct Response: Decodable, Sendable { let files: [RemoteFileMetadata] }
        let validPaths = paths.filter { !$0.isEmpty && $0.utf8.count <= 4096 && !$0.contains("\0") }
        guard !validPaths.isEmpty else { return [] }
        var resolved: [RemoteFileMetadata] = []
        let batchSize = 100
        for start in stride(from: 0, to: validPaths.count, by: batchSize) {
            let chunk = Array(validPaths[start..<min(validPaths.count, start + batchSize)])
            let body = try JSONEncoder().encode(Request(paths: chunk))
            let batch = try await fetch(
                Response.self,
                path: "v1/sessions/\(sessionID)/files/resolve",
                method: "POST",
                body: body,
                timeout: timeout
            ).files
            resolved.append(contentsOf: batch)
        }
        return resolved
    }

    /// Fetches an http(s) address through the Host for preview. The terminal
    /// runs on the Host, so printed addresses such as localhost, private DNS
    /// names, or container services often resolve only there.
    /// Older hosts without URL fetching can use a credential-free HTTPS request.
    /// The delegate rejects redirects, including a downgrade or a change of host.
    public static func directImageSession(for url: URL) throws -> URLSession {
        guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil,
              !HostEndpoints.isLoopbackEndpoint(url.absoluteString) else { throw URLError(.unsupportedURL) }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: PinnedSessionDelegate(pin: nil), delegateQueue: nil)
    }

    public func fetchURLPreview(
        sessionID: String,
        url: URL,
        timeout: TimeInterval = 30
    ) async throws -> RemoteFilePreview {
        let (data, response) = try await fetchData(
            path: "v1/sessions/\(sessionID)/fetch",
            query: [URLQueryItem(name: "url", value: url.absoluteString)],
            timeout: timeout
        )
        let contentType = response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let fileName = Self.preferredFileName(
            header: response.value(forHTTPHeaderField: "X-Tentacle-File-Name"),
            fallbackPath: url.path,
            contentType: contentType
        )
        return RemoteFilePreview(data: data, contentType: contentType, fileName: fileName, byteCount: data.count)
    }

    static func preferredFileName(header: String?, fallbackPath: String, contentType: String) -> String {
        var name = header?.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty {
            name = (fallbackPath as NSString).lastPathComponent
        }
        name = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name == "." || name == ".." {
            name = "preview"
        }
        if (name as NSString).pathExtension.isEmpty, let ext = fileExtension(forContentType: contentType) {
            name += "." + ext
        }
        if name.utf8.count > 200 {
            let ext = (name as NSString).pathExtension
            if !ext.isEmpty, ext.utf8.count < 40 {
                let stemBudget = max(1, 190 - ext.utf8.count)
                let stem = truncateUTF8((name as NSString).deletingPathExtension, maxBytes: stemBudget)
                name = (stem.isEmpty ? "preview" : stem) + "." + ext
            } else {
                name = truncateUTF8(name, maxBytes: 190)
            }
        }
        return name.isEmpty ? "preview" : name
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var result = ""
        var used = 0
        for char in value {
            let size = char.utf8.count
            if used + size > maxBytes { break }
            result.append(char)
            used += size
        }
        return result
    }

    static func fileExtension(forContentType contentType: String) -> String? {
        let type = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? contentType.lowercased()
        switch type {
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/heif": return "heif"
        case "image/avif": return "avif"
        case "image/bmp": return "bmp"
        case "image/tiff": return "tiff"
        case "image/svg+xml": return "svg"
        case "application/pdf": return "pdf"
        case "text/plain": return "txt"
        case "text/markdown": return "md"
        case "application/json": return "json"
        case "text/html": return "html"
        default: return nil
        }
    }

    static func moveDownloadedFile(from source: URL, fileName: String) throws -> URL {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("TentaclePreview", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var destination = directory.appendingPathComponent(fileName)
        if fileManager.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent(UUID().uuidString + "-" + fileName)
        }
        try fileManager.moveItem(at: source, to: destination)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? destination.setResourceValues(values)
        return destination
    }
}

private struct Envelope: Decodable { struct Detail: Decodable { let code: String?; let message: String }; let error: Detail }

public enum RemoteFilePreviewStorage {
    /// `downloadFile` creates one UUID directory per preview so sharing the
    /// file URL does not expose unrelated previews. Remove that directory.
    public static func removeDirectory(for fileURL: URL) {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    /// Clears previews left behind by a crash or a force-quit.
    public static func cleanStale(olderThan age: TimeInterval = 24 * 60 * 60) {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent("TentaclePreview", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? fileManager.removeItem(at: entry)
            }
        }
    }
}
