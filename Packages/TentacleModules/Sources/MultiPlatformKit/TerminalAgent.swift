import Foundation

public enum TerminalAgent: String, CaseIterable, Sendable, Equatable, Hashable {
    case agy
    case codex
    case claude
    case gemini
    case opencode
    case aider
    case cursor
    case copilot
    case amp
    case goose
    case kiro
    case qwen
    case droid
    case grok

    public static func normalized(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public init?(rawIdentifier: String?) {
        guard let normalized = Self.normalized(rawIdentifier) else {
            return nil
        }
        self.init(rawValue: normalized)
    }

    public var displayName: String {
        switch self {
        case .agy: "Antigravity"
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .gemini: "Gemini CLI"
        case .opencode: "OpenCode"
        case .aider: "Aider"
        case .cursor: "Cursor Agent"
        case .copilot: "GitHub Copilot"
        case .amp: "Amp"
        case .goose: "Goose"
        case .kiro: "Kiro"
        case .qwen: "Qwen Code"
        case .droid: "Droid"
        case .grok: "Grok"
        }
    }
}

/// A host-reported agent identity. Unlike `TerminalAgent`, an identity keeps
/// the raw identifier for agents this app version does not recognize yet, so
/// the UI can show a neutral fallback badge instead of a blank slot or the
/// terminal glyph that means "no agent at all".
public enum TerminalAgentIdentity: Sendable, Equatable, Hashable {
    case known(TerminalAgent)
    /// A non-empty agent identifier from a newer or third-party host.
    case unsupported(rawIdentifier: String)

    public init?(rawIdentifier: String?) {
        guard let normalized = TerminalAgent.normalized(rawIdentifier) else {
            return nil
        }
        if let agent = TerminalAgent(rawValue: normalized) {
            self = .known(agent)
        } else {
            self = .unsupported(rawIdentifier: normalized)
        }
    }

    public var agent: TerminalAgent? {
        guard case .known(let agent) = self else { return nil }
        return agent
    }

    public var rawIdentifier: String {
        switch self {
        case .known(let agent): agent.rawValue
        case .unsupported(let rawIdentifier): rawIdentifier
        }
    }

    public var displayName: String {
        switch self {
        case .known(let agent): agent.displayName
        case .unsupported(let rawIdentifier): rawIdentifier
        }
    }
}
