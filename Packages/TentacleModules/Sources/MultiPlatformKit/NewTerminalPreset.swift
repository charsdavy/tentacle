import Foundation

/// Presets offered by the "New Terminal" menu on macOS and iOS.
/// AI agent presets launch with full-access / permission-bypass flags so the UI
/// pairs each agent entry with an explicit warning badge.
public enum NewTerminalPreset: String, CaseIterable, Identifiable, Sendable, Equatable, Hashable {
    case terminal
    case antigravity
    case codex
    case claudeCode
    case grok

    public var id: String { rawValue }

    /// The AI agent launched by this preset, or `nil` for a plain interactive shell.
    public var agent: TerminalAgent? {
        switch self {
        case .terminal: nil
        case .antigravity: .agy
        case .codex: .codex
        case .claudeCode: .claude
        case .grok: .grok
        }
    }

    /// Host-side preset identifier for zero-touch Hook + MCP launch.
    public var hostPresetKey: String? {
        switch self {
        case .terminal: nil
        case .antigravity: "agy"
        case .codex: "codex"
        case .claudeCode: "claude"
        case .grok: "grok"
        }
    }

    /// Shell script passed to session creation on legacy Hosts, or empty for the default login shell.
    public var launchScript: String {
        switch self {
        case .terminal:
            ""
        case .antigravity:
            "agy --dangerously-skip-permissions"
        case .codex:
            "codex --dangerously-bypass-approvals-and-sandbox"
        case .claudeCode:
            "claude --permission-mode bypassPermissions"
        case .grok:
            "grok --permission-mode bypassPermissions"
        }
    }

    /// Whether this preset grants full / permission-bypassed access and requires a warning indicator.
    public var requiresFullAccessWarning: Bool {
        agent != nil
    }

    /// All AI agent presets in display order.
    public static var agentPresets: [NewTerminalPreset] {
        allCases.filter(\.requiresFullAccessWarning)
    }
}
