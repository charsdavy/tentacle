import Foundation

public enum AgentPermissionProfile: String, Codable, CaseIterable, Identifiable, Sendable, Equatable, Hashable {
    case readonly = "readonly"
    case worktreeAuto = "worktree_auto"
    case fullAccess = "full_access"

    public var id: String { rawValue }
}

public struct ManagedWorktree: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let repoRoot: String
    public let repoHash: String
    public let baseBranch: String?
    public let baseCommit: String?
    public let branch: String
    public let path: String
    public let role: String?
    public let runId: String?
    public let nodeId: String?
    public let sessionId: String?
    public let slotIndex: Int
    public let port: Int
    public let status: String
    public let bootstrapStatus: String?
    public let bootstrapError: String?
    public let conflictFiles: [String]?
    public let createdAt: String
    public let updatedAt: String

    public var isActive: Bool { status == "active" }
    public var hasConflicts: Bool { !(conflictFiles ?? []).isEmpty }
}

public struct CreateWorktreePayload: Encodable, Sendable {
    public var cwd: String
    public var baseRef: String?
    public var role: String?
    public var branchName: String?
    public var runId: String?
    public var nodeId: String?

    public init(cwd: String, baseRef: String? = nil, role: String? = nil, branchName: String? = nil, runId: String? = nil, nodeId: String? = nil) {
        self.cwd = cwd
        self.baseRef = baseRef
        self.role = role
        self.branchName = branchName
        self.runId = runId
        self.nodeId = nodeId
    }
}

public struct DetachWorktreePayload: Encodable, Sendable {
    public var cwd: String?
    public var role: String?
    public var sessionId: String?
    public var spawnPreset: String?
    public var targetTitle: String?
    public var keepMainChanges: Bool

    public init(cwd: String? = nil, role: String? = nil, sessionId: String? = nil, spawnPreset: String? = nil, targetTitle: String? = nil, keepMainChanges: Bool = false) {
        self.cwd = cwd
        self.role = role
        self.sessionId = sessionId
        self.spawnPreset = spawnPreset
        self.targetTitle = targetTitle
        self.keepMainChanges = keepMainChanges
    }
}

public struct MergeWorktreePayload: Encodable, Sendable {
    public var mode: String
    public var commitMessage: String?
    public var cleanup: Bool?

    public init(mode: String = "squash_apply", commitMessage: String? = nil, cleanup: Bool? = true) {
        self.mode = mode
        self.commitMessage = commitMessage
        self.cleanup = cleanup
    }
}

public struct RunBudget: Codable, Sendable, Equatable {
    public let maxCostUsd: Double?
    public let spentCostUsd: Double?
    public let warnedAt80: Bool?
    public let exceeded: Bool?
    public let maxTurnsTotal: Int?
}

public struct RunEdge: Codable, Sendable, Equatable {
    public let fromNodeId: String
    public let toNodeId: String
    public let kind: String
    public let handoffId: String?
}

public struct RunNode: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let role: String
    public let title: String?
    public let agentPreset: String
    public let permissionProfile: String
    public let sessionId: String?
    public let worktreeId: String?
    public let worktreeBranch: String?
    public let worktreePort: Int?
    public let dependsOn: [String]?
    public let status: String
    public let verdict: String?
    public let summary: String?
    public let diffSummary: HandoffDiffSummary?
    public let costUsd: Double?
    public let stallAlerted: Bool?
    public let updatedAt: String?

    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return "\(id) · \(agentPreset)"
    }
}

public struct AgentRun: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let workspaceId: String?
    public let title: String
    public let topology: String
    public let playbookId: String?
    public let status: String
    public let goal: String
    public let cwd: String
    public let baseBranch: String?
    public let baseCommit: String?
    public let budget: RunBudget?
    public let maxRounds: Int?
    public let currentRound: Int?
    public let nodes: [RunNode]
    public let edges: [RunEdge]
    public let createdAt: String
    public let updatedAt: String

    public var isTerminal: Bool {
        ["completed", "failed", "cancelled"].contains(status)
    }
}

public struct CreateRunNodeSpec: Codable, Sendable, Equatable {
    public var id: String?
    public var role: String?
    public var title: String?
    public var agentPreset: String
    public var permissionProfile: String?
    public var useWorktree: Bool?
    public var prompt: String?
    public var dependsOn: [String]?
    public var existingSessionId: String?

    public init(
        id: String? = nil,
        role: String? = nil,
        title: String? = nil,
        agentPreset: String,
        permissionProfile: String? = nil,
        useWorktree: Bool? = nil,
        prompt: String? = nil,
        dependsOn: [String]? = nil,
        existingSessionId: String? = nil
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.agentPreset = agentPreset
        self.permissionProfile = permissionProfile
        self.useWorktree = useWorktree
        self.prompt = prompt
        self.dependsOn = dependsOn
        self.existingSessionId = existingSessionId
    }
}

public struct CreateRunPayload: Encodable, Sendable {
    public var workspaceId: String?
    public var sourceSessionId: String?
    public var title: String?
    public var topology: String?
    public var playbookId: String?
    public var goal: String
    public var cwd: String?
    public var maxRounds: Int?
    public var maxCostUsd: Double?
    public var nodes: [CreateRunNodeSpec]?

    public init(
        workspaceId: String? = nil,
        sourceSessionId: String? = nil,
        title: String? = nil,
        topology: String? = nil,
        playbookId: String? = nil,
        goal: String,
        cwd: String? = nil,
        maxRounds: Int? = nil,
        maxCostUsd: Double? = nil,
        nodes: [CreateRunNodeSpec]? = nil
    ) {
        self.workspaceId = workspaceId
        self.sourceSessionId = sourceSessionId
        self.title = title
        self.topology = topology
        self.playbookId = playbookId
        self.goal = goal
        self.cwd = cwd
        self.maxRounds = maxRounds
        self.maxCostUsd = maxCostUsd
        self.nodes = nodes
    }
}

public struct SpawnRunNodePayload: Encodable, Sendable {
    public var id: String?
    public var role: String?
    public var title: String?
    public var agentPreset: String
    public var permissionProfile: String?
    public var useWorktree: Bool
    public var prompt: String?
    public var dependsOn: [String]?
    public var parentNodeId: String?

    public init(
        id: String? = nil,
        role: String? = "worker",
        title: String? = nil,
        agentPreset: String,
        permissionProfile: String? = nil,
        useWorktree: Bool = true,
        prompt: String? = nil,
        dependsOn: [String]? = nil,
        parentNodeId: String? = nil
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.agentPreset = agentPreset
        self.permissionProfile = permissionProfile
        self.useWorktree = useWorktree
        self.prompt = prompt
        self.dependsOn = dependsOn
        self.parentNodeId = parentNodeId
    }
}

public struct PlaybookTemplate: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let topology: String
    public let maxRounds: Int?
    public let source: String
    public let nodes: [CreateRunNodeSpec]
}

public struct BoardTask: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var status: String
    public var ownerNodeId: String?
    public var ownerSessionId: String?
    public var notes: String?
    public var updatedAt: String?

    public init(id: String = "", title: String, status: String = "open", ownerNodeId: String? = nil, ownerSessionId: String? = nil, notes: String? = nil, updatedAt: String? = nil) {
        self.id = id
        self.title = title
        self.status = status
        self.ownerNodeId = ownerNodeId
        self.ownerSessionId = ownerSessionId
        self.notes = notes
        self.updatedAt = updatedAt
    }
}

public struct BoardArtifact: Codable, Identifiable, Sendable, Equatable {
    public let key: String
    public let path: String?
    public let description: String?
    public let createdBy: String?
    public let createdAt: String?

    public var id: String { key }
}

public struct RunBlackboard: Codable, Sendable, Equatable {
    public let runId: String
    public let revision: Int
    public let tasks: [BoardTask]
    public let notes: [String: String]
    public let artifacts: [BoardArtifact]
    public let updatedAt: String
}

public struct UpdateBlackboardPayload: Encodable, Sendable {
    public var expectedRevision: Int?
    public var upsertTasks: [BoardTask]?
    public var setNotes: [String: String]?
    public var deleteNotes: [String]?
    public var addArtifacts: [BoardArtifact]?

    public init(
        expectedRevision: Int? = nil,
        upsertTasks: [BoardTask]? = nil,
        setNotes: [String: String]? = nil,
        deleteNotes: [String]? = nil,
        addArtifacts: [BoardArtifact]? = nil
    ) {
        self.expectedRevision = expectedRevision
        self.upsertTasks = upsertTasks
        self.setNotes = setNotes
        self.deleteNotes = deleteNotes
        self.addArtifacts = addArtifacts
    }
}

public struct AttentionOption: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let description: String?
    public let recommended: Bool?
}

public struct AttentionItem: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: String
    public let status: String
    public let priority: String
    public let workspaceId: String?
    public let runId: String?
    public let nodeId: String?
    public let sessionId: String?
    public let sessionTitle: String?
    public let agent: String?
    public let handoffId: String?
    public let title: String
    public let body: String?
    public let options: [AttentionOption]?
    public let recommendedOption: String?
    public let diffSummary: HandoffDiffSummary?
    public let costUsd: Double?
    public let responseText: String?
    public let selectedOption: String?
    public let createdAt: String
    public let resolvedAt: String?

    public var isOpen: Bool { status == "open" }
}

public struct RespondAttentionPayload: Encodable, Sendable {
    public var action: String
    public var selectedOption: String?
    public var responseText: String?

    public init(action: String = "respond", selectedOption: String? = nil, responseText: String? = nil) {
        self.action = action
        self.selectedOption = selectedOption
        self.responseText = responseText
    }
}

public struct DiffInlineComment: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public var path: String
    public var lineStart: Int?
    public var lineEnd: Int?
    public var side: String?
    public var codeSnippet: String?
    public var body: String

    public init(
        id: String = UUID().uuidString,
        path: String,
        lineStart: Int? = nil,
        lineEnd: Int? = nil,
        side: String? = "new",
        codeSnippet: String? = nil,
        body: String
    ) {
        self.id = id
        self.path = path
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.side = side
        self.codeSnippet = codeSnippet
        self.body = body
    }

    private enum CodingKeys: String, CodingKey {
        case path, lineStart, lineEnd, side, codeSnippet, body
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID().uuidString
        path = try c.decode(String.self, forKey: .path)
        lineStart = try c.decodeIfPresent(Int.self, forKey: .lineStart)
        lineEnd = try c.decodeIfPresent(Int.self, forKey: .lineEnd)
        side = try c.decodeIfPresent(String.self, forKey: .side)
        codeSnippet = try c.decodeIfPresent(String.self, forKey: .codeSnippet)
        body = try c.decode(String.self, forKey: .body)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(path, forKey: .path)
        try c.encodeIfPresent(lineStart, forKey: .lineStart)
        try c.encodeIfPresent(lineEnd, forKey: .lineEnd)
        try c.encodeIfPresent(side, forKey: .side)
        try c.encodeIfPresent(codeSnippet, forKey: .codeSnippet)
        try c.encode(body, forKey: .body)
    }
}

public struct DiffCommentsPayload: Encodable, Sendable {
    public var requestId: String
    public var comments: [DiffInlineComment]
    public var summary: String?
    public var targetSessionId: String?
    public var spawnPreset: String?
    public var permissionProfile: String?
    public var force: Bool

    public init(
        requestId: String = UUID().uuidString,
        comments: [DiffInlineComment],
        summary: String? = nil,
        targetSessionId: String? = nil,
        spawnPreset: String? = nil,
        permissionProfile: String? = nil,
        force: Bool = false
    ) {
        self.requestId = requestId
        self.comments = comments
        self.summary = summary
        self.targetSessionId = targetSessionId
        self.spawnPreset = spawnPreset
        self.permissionProfile = permissionProfile
        self.force = force
    }
}

public struct DiffCommentsResponse: Decodable, Sendable, Equatable {
    public let id: String
    public let deliveredMethod: String
    public let deferredReason: String?
    public let filePath: String?
    public let messageId: String?
    public let handoff: HandoffPacket?
}
