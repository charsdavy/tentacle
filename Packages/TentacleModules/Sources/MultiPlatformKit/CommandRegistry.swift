import Foundation
import Observation
import TentacleKit

public enum WorkbenchCommand: String, CaseIterable, Sendable, Codable { case newTerminal, newTab, toggleCompact, showSidebar, showTokenUsage
    case search, rename, reconnect, history, previewLinks, close, previousTerminal, nextTerminal
    case splitHorizontal, splitVertical, toggleZoomPane, closeSplitPane
    case toggleActivity, showAttentionInbox, jumpNextAttention, showSessionDiff, showPlaybooks, quickCrossModelReview
    case compose, palette, nextPane, previousPane, swapPane, rotatePane, balancePanes

    public var title: String {
        switch self {
        case .newTerminal: L10n.string(.menuNewTerminal)
        case .newTab: L10n.string(.menuNewTab)
        case .previousTerminal: L10n.string(.menuPreviousTerminal)
        case .nextTerminal: L10n.string(.menuNextTerminal)
        case .search: L10n.string(.menuSearchTerminal)
        case .rename: L10n.string(.commonRename)
        case .reconnect: L10n.string(.menuReconnect)
        case .history: L10n.string(.menuHistory)
        case .previewLinks: L10n.string(.previewMenuLinksFiles)
        case .showSessionDiff: L10n.string(.multiAgentDiffTitle)
        case .splitHorizontal: L10n.string(.multiAgentSplitHorizontal)
        case .splitVertical: L10n.string(.multiAgentSplitVertical)
        case .toggleZoomPane: L10n.string(.multiAgentSplitZoom)
        case .closeSplitPane: L10n.string(.multiAgentSplitClose)
        case .close: L10n.string(.menuCloseTerminal)
        case .toggleActivity: L10n.string(.activityTitle)
        case .showPlaybooks: L10n.string(.multiAgentPlaybooksLaunch)
        case .quickCrossModelReview: L10n.string(.multiAgentQuickReview)
        case .showAttentionInbox: L10n.string(.multiAgentAttentionInbox)
        case .jumpNextAttention: L10n.string(.multiAgentAttentionJumpNext)
        case .toggleCompact: L10n.string(.menuToggleCompactSidebar)
        case .showSidebar: L10n.string(.menuShowSidebar)
        case .showTokenUsage: L10n.string(.tokenUsageMenuEntry)
        case .compose: L10n.string(.composeText)
        case .palette: L10n.string(.commandPalette)
        case .nextPane: L10n.string(.paneNext)
        case .previousPane: L10n.string(.panePrevious)
        case .swapPane: L10n.string(.paneSwap)
        case .rotatePane: L10n.string(.paneRotate)
        case .balancePanes: L10n.string(.paneBalance)
        }
    }
    public var requiresSplit: Bool {
        [.nextPane, .previousPane, .swapPane, .rotatePane, .balancePanes, .toggleZoomPane, .closeSplitPane].contains(self)
    }
}

public struct CommandKey: Codable, Hashable, Sendable {
    public let key: String
    public let shift, option, control: Bool
    public init(_ key: String, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.key = key.lowercased()
        self.shift = shift
        self.option = option
        self.control = control
    }
    public var label: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + "⌘" + (key == "\r" ? "↩" : key.uppercased())
    }
}

@MainActor @Observable public final class CommandRegistry {
    public static let shared = CommandRegistry()
    public let commands: [WorkbenchCommand]
    private let store: UserDefaults
    private let storageKey: String
    private let base: [WorkbenchCommand: CommandKey]
    private var overrides: [WorkbenchCommand: CommandKey]
    public init(store: UserDefaults = .standard, mobile: Bool? = nil) {
        #if os(iOS)
        let isMobile = mobile ?? true
        #else
        let isMobile = mobile ?? false
        #endif
        self.store = store
        storageKey = "workbench.bindings.v1." + (isMobile ? "mobile" : "desktop")
        commands = isMobile ? [.palette, .compose, .search, .history, .previousTerminal, .nextTerminal, .toggleZoomPane] : WorkbenchCommand.allCases
        var keys: [WorkbenchCommand: CommandKey] = [
            .palette: .init("p", shift: true), .compose: .init("e", shift: true), .search: .init("f"),
            .toggleZoomPane: .init("\r", shift: true),
            .previousTerminal: .init("[", shift: isMobile, option: !isMobile),
            .nextTerminal: .init("]", shift: isMobile, option: !isMobile)
        ]
        if !isMobile {
            keys.merge([
                .newTerminal: .init("n"), .newTab: .init("t"), .showSessionDiff: .init("d", option: true),
                .splitHorizontal: .init("d"), .splitVertical: .init("d", shift: true),
                .nextPane: .init("]", control: true), .previousPane: .init("[", control: true),
                .toggleActivity: .init("."), .quickCrossModelReview: .init("r", shift: true),
                .showAttentionInbox: .init("i", shift: true), .jumpNextAttention: .init("u", control: true),
                .showTokenUsage: .init("u", shift: true)
            ]) { current, _ in current }
        }
        base = keys
        overrides = store.data(forKey: storageKey).flatMap {
            try? JSONDecoder().decode([WorkbenchCommand: CommandKey].self, from: $0)
        } ?? [:]
    }

    public func binding(_ command: WorkbenchCommand) -> CommandKey? {
        guard let key = overrides[command] ?? base[command], !key.key.isEmpty else { return nil }
        return key
    }

    @discardableResult public func assign(_ key: CommandKey?, to action: WorkbenchCommand) -> Bool {
        guard commands.contains(action) else { return false }
        if let key {
            guard key.key.count == 1, key.key == "\r" || !key.key.first!.isWhitespace,
                  !["q", "w", "h", "m", "v", "c", "x", "z", "a", ",", "s", "o", "tab"].contains(key.key),
                  ![CommandKey("n", shift: true), CommandKey("\r")].contains(key),
                  !commands.contains(where: { $0 != action && binding($0) == key }) else { return false }
        }
        overrides[action] = key ?? CommandKey("")
        store.set(try? JSONEncoder().encode(overrides), forKey: storageKey)
        return true
    }

    public func reset() {
        overrides = [:]
        store.removeObject(forKey: storageKey)
    }
}

public struct PaletteQuery {
    private let scope: String?
    private let words: [String]
    public init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: nil)
        let scopes: [Character: String] = ["》": "cmd/", ">": "cmd/", "@": "host/", "#": "ws/", "!": "attention/"]
        scope = trimmed.first.flatMap { scopes[$0] }
        words = trimmed.dropFirst(scope == nil ? 0 : 1).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public func rank<T>(_ rows: [T], id: (T) -> String, title: (T) -> String, detail: (T) -> String) -> [T] {
        let matches: [(Int, T)] = rows.compactMap { item in
            let identifier = id(item)
            if let scope, !identifier.hasPrefix(scope) { return nil }
            var score = identifier.hasPrefix("attention/") ? 3 : 0
            if words.isEmpty { return (score, item) }
            let name = title(item).lowercased()
            let info = (detail(item) + " " + identifier).lowercased()
            for word in words {
                if name.hasPrefix(word) { score += 100 }
                else if name.contains(word) { score += 50 }
                else if info.contains(word) { score += 20 }
                else {
                    var suffix = name[...]
                    for c in word {
                        guard let index = suffix.firstIndex(of: c) else { return nil }
                        suffix = suffix[suffix.index(after: index)...]
                    }
                    score += 10
                }
            }
            return (score, item)
        }
        return matches.sorted { $0.0 > $1.0 }.map(\.1)
    }
}
