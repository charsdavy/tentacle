import Foundation

public enum RelayPolicy: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case workspaceAuto = "workspace-auto"
    case workspaceConfirm = "workspace-confirm"
    case off = "off"
}

public struct RelaySettings: Codable, Sendable, Equatable {
    public var policy: RelayPolicy
    public var maxChainDepth: Int

    public init(policy: RelayPolicy = .workspaceAuto, maxChainDepth: Int = 8) {
        self.policy = policy
        self.maxChainDepth = maxChainDepth
    }
}

public enum SessionActivityState: String, Codable, Sendable, Equatable, Hashable {
    case idleShell = "idle_shell"
    case agentBusy = "agent_busy"
    case agentWaitingInput = "agent_waiting_input"
    case exited = "exited"
    case lost = "lost"
}

public enum ProgramState: String, Codable, Sendable, CaseIterable {
    case blocked, error, working, done, idle

    public var label: String {
        switch self {
        case .blocked: L10n.string(.activityBlocked)
        case .error: L10n.string(.activityError)
        case .working: L10n.string(.activityWorking)
        case .done: L10n.string(.activityDone)
        case .idle: L10n.string(.activityIdle)
        }
    }
    public var symbol: String {
        switch self {
        case .blocked: "hand.raised.fill"
        case .error: "exclamationmark.triangle.fill"
        case .working: "bolt.fill"
        case .done: "checkmark.circle.fill"
        case .idle: "circle"
        }
    }
}

public struct ProgramActivity: Codable, Equatable, Sendable {
    public let state: ProgramState
    public let source, updatedAt: String
    public let message, kind, title, app: String?
    public let progress: Int?
    public let acknowledged: Bool?
}

public struct RelayTabSummary: Codable, Identifiable, Sendable, Equatable {
    public let sessionId: String
    public let workspaceId: String?
    public let tabId: String?
    public let tabName: String?
    public let alias: String?
    public let title: String
    public let cwd: String
    public let gitBranch: String?
    public let agent: String?
    public let lastAgent: String?
    public let state: String
    public let activityState: String
    public var program: ProgramActivity?
    public var programState: ProgramState {
        if let program { return program.state }
        switch parsedActivity {
        case .agentWaitingInput: return .blocked
        case .agentBusy: return .working
        case .exited: return .done
        case .lost: return .error
        case .idleShell: return .idle
        }
    }
    public let hookActive: Bool?
    public let lastOutputAt: String?

    public init(
        sessionId: String,
        workspaceId: String? = nil,
        tabId: String? = nil,
        tabName: String? = nil,
        alias: String? = nil,
        title: String,
        cwd: String,
        gitBranch: String? = nil,
        agent: String? = nil,
        lastAgent: String? = nil,
        state: String = "running",
        activityState: String = SessionActivityState.idleShell.rawValue,
        hookActive: Bool? = nil,
        lastOutputAt: String? = nil
    ) {
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.tabId = tabId
        self.tabName = tabName
        self.alias = alias
        self.title = title
        self.cwd = cwd
        self.gitBranch = gitBranch
        self.agent = agent
        self.lastAgent = lastAgent
        self.state = state
        self.activityState = activityState
        self.hookActive = hookActive
        self.lastOutputAt = lastOutputAt
    }

    public var id: String { sessionId }

    public var parsedActivity: SessionActivityState {
        SessionActivityState(rawValue: activityState) ?? .idleShell
    }
}

public enum HandoffStatus: String, Codable, Sendable, Equatable, Hashable {
    case draft = "draft"
    case pendingTrigger = "pending_trigger"
    case published = "published"
    case claimed = "claimed"
    case running = "running"
    case completed = "completed"
    case failed = "failed"
    case cancelled = "cancelled"
    case expired = "expired"

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .expired:
            return true
        default:
            return false
        }
    }
}

public struct HandoffSource: Codable, Sendable, Equatable {
    public let sessionId: String
    public let workspaceId: String?
    public let tabName: String?
    public let agent: String?
    public let cwd: String?
    public let gitBranch: String?
    public let gitHead: String?

    public init(
        sessionId: String,
        workspaceId: String? = nil,
        tabName: String? = nil,
        agent: String? = nil,
        cwd: String? = nil,
        gitBranch: String? = nil,
        gitHead: String? = nil
    ) {
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.tabName = tabName
        self.agent = agent
        self.cwd = cwd
        self.gitBranch = gitBranch
        self.gitHead = gitHead
    }
}

public struct HandoffTrigger: Codable, Sendable, Equatable {
    public let mode: String
    public let minConfidence: String?
    public let timeoutSeconds: Int?
    public let firedBy: String?
    public let firedAt: String?

    public init(
        mode: String = "immediate",
        minConfidence: String? = nil,
        timeoutSeconds: Int? = nil,
        firedBy: String? = nil,
        firedAt: String? = nil
    ) {
        self.mode = mode
        self.minConfidence = minConfidence
        self.timeoutSeconds = timeoutSeconds
        self.firedBy = firedBy
        self.firedAt = firedAt
    }
}

public struct HandoffTarget: Codable, Sendable, Equatable {
    public let mode: String
    public let sessionId: String?
    public let preset: String?
    public let command: [String]?
    public let cwd: String?
    public let title: String?
    public let deliveryPolicy: String?

    public init(
        mode: String,
        sessionId: String? = nil,
        preset: String? = nil,
        command: [String]? = nil,
        cwd: String? = nil,
        title: String? = nil,
        deliveryPolicy: String? = nil
    ) {
        self.mode = mode
        self.sessionId = sessionId
        self.preset = preset
        self.command = command
        self.cwd = cwd
        self.title = title
        self.deliveryPolicy = deliveryPolicy
    }
}

public struct HandoffTask: Codable, Sendable, Equatable {
    public let goal: String
    public let summary: String?
    public let decisions: [String]?
    public let remainingSteps: [String]?
    public let nextInstruction: String?
    public let openQuestions: [String]?

    public init(
        goal: String,
        summary: String? = nil,
        decisions: [String]? = nil,
        remainingSteps: [String]? = nil,
        nextInstruction: String? = nil,
        openQuestions: [String]? = nil
    ) {
        self.goal = goal
        self.summary = summary
        self.decisions = decisions
        self.remainingSteps = remainingSteps
        self.nextInstruction = nextInstruction
        self.openQuestions = openQuestions
    }
}

public struct HandoffDiffSummary: Codable, Sendable, Equatable {
    public let files: Int
    public let additions: Int
    public let deletions: Int

    public init(files: Int, additions: Int, deletions: Int) {
        self.files = files
        self.additions = additions
        self.deletions = deletions
    }
}

public struct HandoffEvidence: Codable, Sendable, Equatable {
    public let autoCollect: [String]?
    public let touchedFiles: [String]?
    public let diffSummary: HandoffDiffSummary?
    public let briefPath: String?
    public let diffPath: String?
    public let transcriptDigestPath: String?
    public let terminalTailPath: String?

    public init(
        autoCollect: [String]? = nil,
        touchedFiles: [String]? = nil,
        diffSummary: HandoffDiffSummary? = nil,
        briefPath: String? = nil,
        diffPath: String? = nil,
        transcriptDigestPath: String? = nil,
        terminalTailPath: String? = nil
    ) {
        self.autoCollect = autoCollect
        self.touchedFiles = touchedFiles
        self.diffSummary = diffSummary
        self.briefPath = briefPath
        self.diffPath = diffPath
        self.transcriptDigestPath = transcriptDigestPath
        self.terminalTailPath = terminalTailPath
    }
}

public struct HandoffDelivery: Codable, Sendable, Equatable {
    public let attemptCount: Int
    public let lastAttemptAt: String?
    public let deliveredMethod: String?
    public let deferredReason: String?
    public let claimedBy: String?
    public let claimedAt: String?

    public init(
        attemptCount: Int = 0,
        lastAttemptAt: String? = nil,
        deliveredMethod: String? = nil,
        deferredReason: String? = nil,
        claimedBy: String? = nil,
        claimedAt: String? = nil
    ) {
        self.attemptCount = attemptCount
        self.lastAttemptAt = lastAttemptAt
        self.deliveredMethod = deliveredMethod
        self.deferredReason = deferredReason
        self.claimedBy = claimedBy
        self.claimedAt = claimedAt
    }
}

public struct HandoffPacket: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let version: Int
    public let parentHandoffId: String?
    public let chainDepth: Int
    public let status: String
    public let createdAt: String
    public let updatedAt: String
    public let createdBy: String?
    public let source: HandoffSource
    public let trigger: HandoffTrigger
    public let target: HandoffTarget
    public let task: HandoffTask
    public let evidence: HandoffEvidence
    public let delivery: HandoffDelivery
    public let completionSummary: String?
    public let failureReason: String?

    public var parsedStatus: HandoffStatus {
        HandoffStatus(rawValue: status) ?? .published
    }

    public var isDeferred: Bool {
        guard let reason = delivery.deferredReason else { return false }
        return !reason.isEmpty && !parsedStatus.isTerminal
    }
}

public struct HandoffDetail: Codable, Sendable, Equatable {
    public let handoff: HandoffPacket
    public let brief: String?
    public let diff: String?
    public let transcriptDigest: String?
    public let terminalTail: String?
}

public struct CreateHandoffPayload: Encodable, Sendable {
    public var requestId: String
    public var sourceSessionId: String
    public var parentHandoffId: String?
    public var triggerMode: String
    public var minConfidence: String?
    public var targetMode: String
    public var targetSessionId: String?
    public var targetPreset: String?
    public var targetTitle: String?
    public var deliveryPolicy: String?
    public var goal: String
    public var summary: String?
    public var remainingSteps: [String]?
    public var nextInstruction: String?
    public var autoCollect: [String]?

    public init(
        requestId: String = UUID().uuidString,
        sourceSessionId: String,
        parentHandoffId: String? = nil,
        triggerMode: String = "immediate",
        minConfidence: String? = nil,
        targetMode: String,
        targetSessionId: String? = nil,
        targetPreset: String? = nil,
        targetTitle: String? = nil,
        deliveryPolicy: String? = nil,
        goal: String,
        summary: String? = nil,
        remainingSteps: [String]? = nil,
        nextInstruction: String? = nil,
        autoCollect: [String]? = ["diff", "transcript", "terminalTail"]
    ) {
        self.requestId = requestId
        self.sourceSessionId = sourceSessionId
        self.parentHandoffId = parentHandoffId
        self.triggerMode = triggerMode
        self.minConfidence = minConfidence
        self.targetMode = targetMode
        self.targetSessionId = targetSessionId
        self.targetPreset = targetPreset
        self.targetTitle = targetTitle
        self.deliveryPolicy = deliveryPolicy
        self.goal = goal
        self.summary = summary
        self.remainingSteps = remainingSteps
        self.nextInstruction = nextInstruction
        self.autoCollect = autoCollect
    }
}

public struct DeliverHandoffPayload: Encodable, Sendable {
    public var requestId: String
    public var force: Bool
    public var targetMode: String?
    public var targetSessionId: String?
    public var targetPreset: String?
    public var targetTitle: String?

    public init(
        requestId: String = UUID().uuidString,
        force: Bool = true,
        targetMode: String? = nil,
        targetSessionId: String? = nil,
        targetPreset: String? = nil,
        targetTitle: String? = nil
    ) {
        self.requestId = requestId
        self.force = force
        self.targetMode = targetMode
        self.targetSessionId = targetSessionId
        self.targetPreset = targetPreset
        self.targetTitle = targetTitle
    }
}

public struct TabMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let workspaceId: String?
    public let fromSessionId: String
    public let fromTitle: String?
    public let toSessionId: String
    public let kind: String
    public let body: String
    public let handoffId: String?
    public let replyTo: String?
    public let createdAt: String
    public let ackedAt: String?
}

public struct AgentHookStatus: Codable, Identifiable, Sendable, Equatable {
    public let agent: String
    public let supportsHook: Bool
    public let presetZeroTouch: Bool
    public let globalInstalled: Bool
    public let configPath: String?
    public let detail: String?

    public var id: String { agent }
}

public struct RelayAuditEntry: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let timestamp: String
    public let action: String
    public let handoffId: String?
    public let fromSessionId: String?
    public let toSessionId: String?
    public let triggerSource: String?
    public let detail: String?
}
