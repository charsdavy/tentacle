import Foundation
import TentacleKit
import ConnectAPI

public enum TerminalTabTitle: Sendable {
    public static let defaultTitles: Set<String> = ["Shell", "Terminal", "终端", "終端機", "終端", "ターミナル", "터미널"]

    public static func isDefaultTitle(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || defaultTitles.contains(trimmed)
    }

    /// Extracts the last folder name from an explicit absolute path.
    /// Returns `nil` when no explicit path is available.
    public static func folderName(from rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        if normalized == "/" {
            return "/"
        }
        let name = (normalized as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return name
    }

    /// Resolves the display title for a terminal tab.
    /// - Preserves explicit custom session titles.
    /// - Preserves explicit custom single-session tab names.
    /// - Otherwise, uses the last folder name of `session.cwd` once an explicit path is known.
    /// - Falls back to the default title when no explicit path is available.
    public static func resolve(
        session: RemoteSession,
        workspace: RemoteWorkspace? = nil,
        fallback: String? = nil
    ) -> String {
        let sessionTitle = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isDefaultTitle(sessionTitle) {
            return sessionTitle
        }

        let singleTabName: String? = {
            guard let tab = workspace?.tabs.first(where: { $0.sessionIds.contains(session.id) }),
                  tab.sessionIds.count == 1 else {
                return nil
            }
            let name = tab.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }()

        if let singleTabName, !isDefaultTitle(singleTabName) {
            return singleTabName
        }

        if let folder = folderName(from: session.cwd) {
            return folder
        }

        if let singleTabName {
            return singleTabName
        }
        if !sessionTitle.isEmpty {
            return sessionTitle
        }
        return fallback ?? L10n.string(.workspaceDefaultTabName)
    }

    public static func workspace(
        for sessionID: String,
        in workspaces: [RemoteWorkspace],
        preferredWorkspace: RemoteWorkspace? = nil
    ) -> RemoteWorkspace? {
        if let preferredWorkspace,
           preferredWorkspace.tabs.contains(where: { $0.sessionIds.contains(sessionID) }) {
            return preferredWorkspace
        }
        return workspaces.first { $0.tabs.contains { $0.sessionIds.contains(sessionID) } }
    }

    public static func resolve(
        session: RemoteSession,
        workspaces: [RemoteWorkspace],
        preferredWorkspace: RemoteWorkspace? = nil,
        fallback: String? = nil
    ) -> String {
        let matchedWorkspace = workspace(
            for: session.id,
            in: workspaces,
            preferredWorkspace: preferredWorkspace
        )
        return resolve(session: session, workspace: matchedWorkspace, fallback: fallback)
    }
}
