import Foundation
import ConnectAPI

public struct SidebarTerminalMetadata: Sendable, Equatable {
    public let path: String
    public let gitBranch: String?

    public init(path: String, gitBranch: String?) {
        self.path = path
        self.gitBranch = Self.normalizedBranch(gitBranch)
    }

    public static func normalizedBranch(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public static func displayPath(_ rawPath: String, homeDirectory: String?) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let normalized = trimmed.count > 1 && trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let rawHome = homeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHome.isEmpty else {
            return normalized
        }
        let home = rawHome.count > 1 && rawHome.hasSuffix("/") ? String(rawHome.dropLast()) : rawHome
        if normalized == home {
            return "~"
        }
        if normalized.hasPrefix(home + "/") {
            return "~" + normalized.dropFirst(home.count)
        }
        return normalized
    }

    /// Abbreviates either an explicit `homeDirectory` or a standard remote user home prefix
    /// (`/Users/<user>` or `/home/<user>`, excluding `/Users/Shared`) to `~` for compact display.
    public static func abbreviatingUserHome(_ rawPath: String, homeDirectory: String? = nil) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let rawHome = homeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHome.isEmpty {
            return displayPath(trimmed, homeDirectory: rawHome)
        }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        for root in ["/Users/", "/home/"] {
            guard normalized.hasPrefix(root) else { continue }
            let remainder = normalized.dropFirst(root.count)
            let userEnd = remainder.firstIndex(of: "/") ?? remainder.endIndex
            let user = remainder[..<userEnd]
            guard !user.isEmpty else { return normalized }
            if root == "/Users/" && user.caseInsensitiveCompare("Shared") == .orderedSame {
                return normalized
            }
            if userEnd == remainder.endIndex {
                return "~"
            }
            return "~" + remainder[userEnd...]
        }
        return normalized
    }

    public static func resolveWorkspace(
        workspace: RemoteWorkspace,
        sessions: [RemoteSession],
        selectedSessionID: String? = nil,
        rememberedSessionID: String? = nil
    ) -> SidebarTerminalMetadata {
        let sessionByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var seen = Set<String>()
        let workspaceSessions: [RemoteSession] = workspace.tabs.flatMap(\.sessionIds).compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return sessionByID[id]
        }

        let activeSession: RemoteSession? =
            selectedSessionID.flatMap { id in workspaceSessions.first { $0.id == id } }
            ?? rememberedSessionID.flatMap { id in workspaceSessions.first { $0.id == id } }
            ?? workspaceSessions.first { $0.state == "running" }
            ?? workspaceSessions.first

        let resolvedPath: String = {
            if let cwd = activeSession?.cwd.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
                return cwd
            }
            return workspace.cwd
        }()
        return SidebarTerminalMetadata(path: resolvedPath, gitBranch: activeSession?.gitBranch)
    }

    public static func tooltip(
        path: String,
        gitBranch: String?,
        hostLabel: String? = nil,
        workspaceName: String? = nil,
        agentName: String? = nil,
        tokenUsage: RemoteSessionTokenUsage? = nil,
        lastOutputAt: String? = nil
    ) -> String {
        var parts: [String] = []
        if let host = hostLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            parts.append(host)
        }
        if let ws = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty, ws != "—" {
            parts.append(ws)
        }
        if let agent = agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty {
            parts.append(agent)
        }
        if let tokenSummary = TokenUsageFormatter.tooltipSummary(tokenUsage) {
            parts.append(tokenSummary)
        }
        if let activityTime = SessionActivityFormatter.relativeTime(lastOutputAt) {
            parts.append(activityTime)
        }
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPath.isEmpty {
            parts.append(cleanPath)
        }
        if let branch = normalizedBranch(gitBranch) {
            parts.append("git:\(branch)")
        }
        return parts.joined(separator: " · ")
    }
}
