import SwiftUI
import AppKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

/// Cross-agent catalog of on-disk session transcripts. Unlike the in-terminal
/// full-history sheet, this panel can list sessions whose tmux terminal is gone.
struct AgentSessionHistoryView: View {
    private enum SearchScope: Hashable {
        case sessions
        case messages
    }

    let connection: HostConnection
    var onCreated: (RemoteSession) -> Void = { _ in }
    var onOpenSession: (String) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.terminalTheme) private var theme
    private let client: HostClient

    @State private var query = ""
    @State private var items: [RemoteAgentSession] = []
    @State private var total = 0
    @State private var hasMore = false
    @State private var nextOffset = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var notice: String?
    @State private var detail: RemoteAgentSession?
    @State private var searchScope: SearchScope = .sessions
    @State private var deepTruncated = false
    @State private var conflict: RemoteAgentSession?
    @State private var usingCachedCatalog = false
    @FocusState private var searchFocused: Bool
    private let catalogCache = AgentSessionCatalogCache.shared
    private var deepSearch: Bool { searchScope == .messages }

    init(
        connection: HostConnection,
        onCreated: @escaping (RemoteSession) -> Void = { _ in },
        onOpenSession: @escaping (String) -> Void = { _ in }
    ) {
        self.connection = connection
        self.onCreated = onCreated
        self.onOpenSession = onOpenSession
        self.client = HostClient(connection: connection)
    }

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    private var hairlineWidth: CGFloat {
        1 / max(displayScale, 1)
    }

    private var chromeDivider: some View {
        Rectangle()
            .fill(WorkspaceChrome.border(for: theme))
            .frame(height: hairlineWidth)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            chromeDivider
            contentArea
            if usingCachedCatalog {
                chromeDivider
                statusStrip(
                    L10n.string(.agentHistoryOffline),
                    systemImage: "wifi.slash",
                    tint: WorkspaceChrome.warning(for: theme)
                )
            } else if deepTruncated {
                chromeDivider
                statusStrip(
                    L10n.string(.agentHistoryDeepTruncated),
                    systemImage: "exclamationmark.triangle",
                    tint: WorkspaceChrome.warning(for: theme)
                )
            }
        }
        .background(WorkspaceChrome.canvas(for: theme).ignoresSafeArea())
        .tint(WorkspaceChrome.focus(for: theme))
        .frame(minWidth: 760, idealWidth: 840, minHeight: 540, idealHeight: 640)
        .background {
            Button("") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task(id: "\(query)|\(searchScope)") {
            if query.isEmpty {
                await load(reset: true)
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await load(reset: true)
        }
        .sheet(item: $detail) { item in
            AgentSessionTranscriptView(client: client, item: item)
                .modifier(AppPreferences())
        }
        .alert(L10n.string(.agentHistoryTitle), isPresented: Binding(
            get: { notice != nil || error != nil },
            set: { if !$0 { notice = nil; error = nil } }
        )) {
            Button(L10n.string(.commonOk)) { notice = nil; error = nil }
        } message: {
            Text(notice ?? error ?? "")
        }
        .confirmationDialog(
            L10n.string(.agentHistoryActiveTitle),
            isPresented: Binding(
                get: { conflict != nil },
                set: { if !$0 { conflict = nil } }
            ),
            presenting: conflict
        ) { item in
            Button(L10n.string(.agentHistoryOpenSession)) { openExisting(item) }
            Button(L10n.string(.agentHistoryStopResume), role: .destructive) { stopAndResume(item) }
            Button(L10n.string(.commonCancel), role: .cancel) { conflict = nil }
        } message: { item in
            Text(L10n.string(.agentHistoryActiveMessage, item.activeSessionTitle ?? item.title))
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Text(L10n.string(.agentHistoryTitle))
                    .font(.headline)
                    .foregroundStyle(primaryInk)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if total > 0 {
                    Text("\(total)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(primaryInk.opacity(0.55))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            primaryInk.opacity(theme.isDark ? 0.08 : 0.06),
                            in: Capsule()
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            searchField
                .frame(minWidth: 180, maxWidth: .infinity)

            scopePicker

            HStack(spacing: 4) {
                HistoryHeaderIconButton(
                    systemName: "arrow.clockwise",
                    help: L10n.string(.agentHistoryRefresh),
                    isLoading: loading && !loadingMore && !items.isEmpty,
                    isDisabled: loading
                ) {
                    Task { await load(reset: true, refresh: true) }
                }
                .keyboardShortcut("r", modifiers: .command)

                HistoryHeaderIconButton(
                    systemName: "xmark",
                    help: L10n.string(.commonClose)
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(primaryInk.opacity(searchFocused ? 0.78 : 0.48))
                .accessibilityHidden(true)

            TextField(
                L10n.string(.agentHistorySearch),
                text: $query,
                prompt: Text(L10n.string(.agentHistorySearch))
                    .foregroundStyle(primaryInk.opacity(0.40))
            )
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .font(.system(size: 12.5))
            .foregroundStyle(primaryInk)
            .focused($searchFocused)
            .onExitCommand {
                if !query.isEmpty {
                    query = ""
                } else {
                    dismiss()
                }
            }
            .accessibilityIdentifier("agent-history-search-field")

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(primaryInk.opacity(0.45))
                }
                .buttonStyle(.plain)
                .help(L10n.string(.commonClear))
                .accessibilityLabel(L10n.string(.commonClear))
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(
            WorkspaceChrome.surface(for: theme),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    searchFocused
                        ? WorkspaceChrome.focus(for: theme).opacity(0.85)
                        : WorkspaceChrome.border(for: theme),
                    lineWidth: searchFocused ? 1 : 0.75
                )
        }
    }

    private var scopePicker: some View {
        HStack(spacing: 2) {
            HistoryScopeSegment(
                title: L10n.string(.agentHistoryScopeSessions),
                isSelected: searchScope == .sessions
            ) {
                searchScope = .sessions
            }
            HistoryScopeSegment(
                title: L10n.string(.agentHistoryScopeMessages),
                isSelected: searchScope == .messages
            ) {
                searchScope = .messages
            }
        }
        .padding(2)
        .frame(height: 28)
        .background(
            WorkspaceChrome.surface(for: theme),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(WorkspaceChrome.border(for: theme), lineWidth: 0.75)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var contentArea: some View {
        if items.isEmpty {
            statePlaceholder
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(items) { item in
                        AgentSessionRowCard(
                            item: item,
                            displayPath: displayPath(item.cwd),
                            formattedDate: formattedDate(item.updatedAt),
                            onOpen: { detail = item },
                            onResume: item.resumeCommand.flatMap { cmd in
                                cmd.isEmpty ? nil : { resume(item, command: cmd) }
                            }
                        )
                    }

                    if hasMore {
                        loadMoreFooter
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollContentBackground(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var loadMoreFooter: some View {
        HStack {
            Spacer()
            HistoryLoadMoreButton(
                loadedCount: items.count,
                totalCount: total,
                isLoading: loadingMore
            ) {
                Task { await load(reset: false) }
            }
            Spacer()
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var statePlaceholder: some View {
        if loading {
            VStack(spacing: 10) {
                ProgressView()
                Text(L10n.string(.agentHistoryLoading))
                    .font(.subheadline)
                    .foregroundStyle(primaryInk.opacity(0.60))
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: query.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(primaryInk.opacity(0.35))

                VStack(spacing: 4) {
                    Text(L10n.string(.agentHistoryTitle))
                        .font(.headline)
                        .foregroundStyle(primaryInk)
                    Text(error ?? (query.isEmpty
                        ? L10n.string(.agentHistoryEmpty)
                        : L10n.string(.agentHistoryNoResults)))
                        .font(.subheadline)
                        .foregroundStyle(primaryInk.opacity(0.58))
                        .multilineTextAlignment(.center)
                }

                HistoryPillActionButton(
                    title: L10n.string(.agentHistoryRefresh),
                    systemImage: "arrow.clockwise"
                ) {
                    Task { await load(reset: true, refresh: true) }
                }
                .padding(.top, 2)
            }
            .padding(24)
        }
    }

    private func statusStrip(_ text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(primaryInk.opacity(0.68))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(WorkspaceChrome.surface(for: theme))
    }

    // MARK: - Data & Actions

    private func displayPath(_ path: String) -> String {
        guard connection.isLocal else { return path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func load(reset: Bool, refresh: Bool = false) async {
        if loading { return }
        loading = true
        loadingMore = !reset
        defer {
            loading = false
            loadingMore = false
        }
        if reset, items.isEmpty, query.isEmpty,
           let cached = catalogCache.load(connection: connection) {
            items = cached.items
            total = cached.items.count
            usingCachedCatalog = true
        }
        do {
            let page = try await client.agentSessions(
                query: query,
                offset: reset ? 0 : nextOffset,
                limit: 50,
                refresh: refresh,
                deep: deepSearch && !query.isEmpty
            )
            if reset {
                items = page.sessions
            } else {
                items.append(contentsOf: page.sessions)
            }
            total = page.total
            hasMore = page.hasMore
            nextOffset = page.nextOffset ?? items.count
            deepTruncated = page.deepTruncated == true
            usingCachedCatalog = false
            error = nil
            if reset, query.isEmpty {
                let client = self.client
                let connection = self.connection
                Task {
                    _ = await AgentSessionCatalogSync.shared.refreshIfNeeded(
                        connection: connection,
                        force: refresh
                    ) { offset, limit in
                        try await client.agentSessions(query: "", offset: offset, limit: limit)
                    }
                }
            }
        } catch {
            if let cached = catalogCache.load(connection: connection) {
                items = filterCached(cached.items, query: query)
                total = items.count
                hasMore = false
                deepTruncated = false
                usingCachedCatalog = true
                self.error = nil
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    private func filterCached(_ items: [RemoteAgentSession], query: String) -> [RemoteAgentSession] {
        guard !query.isEmpty else { return items }
        let needle = query.lowercased()
        return items.filter { item in
            [item.agent, item.title, item.preview ?? "", item.cwd, item.branch ?? "", item.model ?? "", item.sessionKey ?? ""]
                .contains { $0.lowercased().contains(needle) }
        }
    }

    private func resume(_ item: RemoteAgentSession, command: String) {
        if item.activeSessionId != nil {
            conflict = item
            return
        }
        createResume(item, command: command)
    }

    private func stopAndResume(_ item: RemoteAgentSession) {
        guard let activeID = item.activeSessionId, let command = item.resumeCommand else {
            conflict = nil
            return
        }
        Task {
            do {
                try await client.close(activeID)
                try? await Task.sleep(for: .milliseconds(250))
                conflict = nil
                createResume(item, command: command)
            } catch {
                self.error = error.localizedDescription
                conflict = nil
            }
        }
    }

    private func openExisting(_ item: RemoteAgentSession) {
        guard let activeID = item.activeSessionId else { return }
        conflict = nil
        onOpenSession(activeID)
        dismiss()
    }

    private func createResume(_ item: RemoteAgentSession, command: String) {
        Task {
            do {
                let session = try await client.create(
                    title: "\(item.agent) · \(String(item.title.prefix(120)))",
                    cwd: item.cwd,
                    script: command
                )
                notice = L10n.string(.agentHistoryResumed)
                onCreated(session)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private static let isoFractionalParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoStandardParser = ISO8601DateFormatter()

    private func formattedDate(_ raw: String) -> String {
        guard let date = Self.isoFractionalParser.date(from: raw)
            ?? Self.isoStandardParser.date(from: raw) else {
            return raw
        }
        var style = Date.RelativeFormatStyle(presentation: .named)
        style.locale = Locale(identifier: L10n.currentLanguage.rawValue)
        return date.formatted(style)
    }
}

// MARK: - Session Row Card

private struct AgentSessionRowCard: View {
    @Environment(\.terminalTheme) private var theme
    @State private var isHovered = false

    let item: RemoteAgentSession
    let displayPath: String
    let formattedDate: String
    let onOpen: () -> Void
    let onResume: (() -> Void)?

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    private var agentIdentity: TerminalAgentIdentity? {
        TerminalAgentIdentity(rawIdentifier: item.agent)
    }

    private var agentDisplayName: String {
        agentIdentity?.displayName ?? item.agent.uppercased()
    }

    private var previewText: String? {
        guard let raw = item.match ?? item.preview else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 8) {
                agentBadge

                Text(item.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryInk)
                    .lineLimit(1)

                Spacer(minLength: 10)

                Text(formattedDate)
                    .font(.system(size: 11.5))
                    .foregroundStyle(primaryInk.opacity(0.45))
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
            }

            if let previewText {
                Text(previewText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(primaryInk.opacity(0.66))
                    .lineLimit(2)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .center, spacing: 12) {
                if let activeState = item.activeSessionState {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(WorkspaceChrome.positive(for: theme))
                            .frame(width: 6, height: 6)
                        Text(L10n.sessionStateLabel(activeState))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WorkspaceChrome.positive(for: theme))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        WorkspaceChrome.positive(for: theme).opacity(theme.isDark ? 0.14 : 0.10),
                        in: Capsule()
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 10.5))
                    Text(displayPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(primaryInk.opacity(0.50))

                if let branch = item.branch, !branch.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 10.5))
                        Text(branch)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(primaryInk.opacity(0.50))
                    .layoutPriority(1)
                }

                HStack(spacing: 4) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 10.5))
                    Text(L10n.string(.agentHistoryMessages, item.messageCount))
                        .monospacedDigit()
                }
                .foregroundStyle(primaryInk.opacity(0.50))
                .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 8)

                if let onResume {
                    HistoryResumeButton(action: onResume)
                }
            }
            .font(.system(size: 11.5))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WorkspaceChrome.surface(for: theme))
                if isHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(WorkspaceChrome.hover(for: theme))
                }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isHovered
                        ? WorkspaceChrome.focus(for: theme).opacity(theme.isDark ? 0.42 : 0.36)
                        : WorkspaceChrome.border(for: theme),
                    lineWidth: 0.75
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .onTapGesture(perform: onOpen)
        .contextMenu {
            Button(L10n.string(.agentHistoryOpen), action: onOpen)
            if let onResume {
                Button(L10n.string(.agentHistoryResume), action: onResume)
            }
        }
    }

    private var agentBadge: some View {
        HStack(spacing: 5) {
            if let agentIdentity {
                TerminalAgentIconView(identity: agentIdentity, selected: true, size: 12)
            }
            Text(agentDisplayName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(primaryInk.opacity(0.86))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            primaryInk.opacity(theme.isDark ? 0.08 : 0.06),
            in: Capsule()
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Chrome Controls

private struct HistoryHeaderIconButton: View {
    @Environment(\.terminalTheme) private var theme
    @State private var isHovered = false

    let systemName: String
    let help: String
    var isLoading = false
    var isDisabled = false
    let action: () -> Void

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    var body: some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: systemName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryInk.opacity(isDisabled ? 0.32 : (isHovered ? 0.95 : 0.68)))
                }
            }
            .frame(width: 28, height: 28)
            .background(
                !isDisabled && isHovered ? WorkspaceChrome.hover(for: theme) : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.10)) {
                isHovered = hovering
            }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct HistoryScopeSegment: View {
    @Environment(\.terminalTheme) private var theme
    @State private var isHovered = false

    let title: String
    let isSelected: Bool
    let action: () -> Void

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    isSelected
                        ? WorkspaceChrome.focus(for: theme)
                        : primaryInk.opacity(isHovered ? 0.85 : 0.60)
                )
                .padding(.horizontal, 9)
                .frame(maxHeight: .infinity)
                .background(
                    isSelected
                        ? WorkspaceChrome.selection(for: theme)
                        : (isHovered ? WorkspaceChrome.hover(for: theme) : .clear),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.10)) {
                isHovered = hovering
            }
        }
    }
}

private struct HistoryResumeButton: View {
    @Environment(\.terminalTheme) private var theme
    @State private var isHovered = false

    let action: () -> Void

    private var accent: Color {
        WorkspaceChrome.focus(for: theme)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(L10n.string(.agentHistoryResume))
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                accent.opacity(isHovered ? (theme.isDark ? 0.24 : 0.18) : (theme.isDark ? 0.13 : 0.09)),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        accent.opacity(isHovered ? 0.52 : 0.24),
                        lineWidth: 0.75
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.10)) {
                isHovered = hovering
            }
        }
        .help(L10n.string(.agentHistoryResume))
    }
}

private struct HistoryLoadMoreButton: View {
    @Environment(\.terminalTheme) private var theme
    @State private var isHovered = false

    let loadedCount: Int
    let totalCount: Int
    let isLoading: Bool
    let action: () -> Void

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.string(.agentHistoryLoading))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryInk.opacity(0.72))
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WorkspaceChrome.focus(for: theme))
                    Text(L10n.string(.agentHistoryLoadMore))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryInk.opacity(isHovered ? 0.96 : 0.82))
                    if totalCount > loadedCount {
                        Text("\(loadedCount)/\(totalCount)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(primaryInk.opacity(0.45))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background {
                ZStack {
                    Capsule()
                        .fill(WorkspaceChrome.surface(for: theme))
                    if isHovered && !isLoading {
                        Capsule()
                            .fill(WorkspaceChrome.hover(for: theme))
                    }
                }
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        isHovered && !isLoading
                            ? WorkspaceChrome.focus(for: theme).opacity(0.48)
                            : WorkspaceChrome.border(for: theme),
                        lineWidth: 0.75
                    )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct HistoryPillActionButton: View {
    @Environment(\.terminalTheme) private var theme
    @State private var isHovered = false

    let title: String
    var systemImage: String?
    var isDisabled = false
    let action: () -> Void

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(primaryInk.opacity(isDisabled ? 0.40 : (isHovered ? 0.96 : 0.82)))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background {
                ZStack {
                    Capsule()
                        .fill(WorkspaceChrome.surface(for: theme))
                    if isHovered && !isDisabled {
                        Capsule()
                            .fill(WorkspaceChrome.hover(for: theme))
                    }
                }
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        isHovered && !isDisabled
                            ? WorkspaceChrome.focus(for: theme).opacity(0.45)
                            : WorkspaceChrome.border(for: theme),
                        lineWidth: 0.75
                    )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Session Transcript Detail Sheet

private struct AgentSessionTranscriptView: View {
    let client: HostClient
    let item: RemoteAgentSession

    @Environment(\.terminalTheme) private var theme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [SessionHistoryRow] = []
    @State private var hasMore = false
    @State private var nextBefore: Int?
    @State private var loading = false
    @State private var error: String?
    @State private var truncated = false
    @State private var mermaid: MermaidDiagramPayload?

    private var primaryInk: Color {
        WorkspaceChrome.foreground(for: theme)
    }

    private var agentIdentity: TerminalAgentIdentity? {
        TerminalAgentIdentity(rawIdentifier: item.agent)
    }

    var body: some View {
        VStack(spacing: 0) {
            transcriptHeader
            Rectangle()
                .fill(WorkspaceChrome.border(for: theme))
                .frame(height: 1 / max(displayScale, 1))

            ScrollViewReader { proxy in
                ZStack(alignment: .trailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if loading && rows.isEmpty {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(24)
                            }
                            if hasMore {
                                HStack {
                                    Spacer()
                                    HistoryPillActionButton(
                                        title: L10n.string(.terminalHistoryLoadEarlier),
                                        systemImage: "arrow.up.to.line",
                                        isDisabled: loading
                                    ) {
                                        Task { await load(before: nextBefore) }
                                    }
                                    Spacer()
                                }
                                .padding(.bottom, 4)
                            }
                            ForEach(rows) { row in
                                Group {
                                    if row.kind == .message {
                                        messageRow(row)
                                    } else {
                                        toolRow(row)
                                    }
                                }
                                .id(row.id)
                            }
                            if truncated {
                                Text(L10n.string(.terminalHistoryTruncatedNote))
                                    .font(.caption)
                                    .foregroundStyle(primaryInk.opacity(0.55))
                            }
                        }
                        .padding(EdgeInsets(top: 14, leading: 16, bottom: 16, trailing: promptIDs.count > 1 ? 30 : 16))
                    }
                    .scrollContentBackground(.hidden)

                    if promptIDs.count > 1 {
                        promptRail(proxy)
                    }
                }
                .overlay {
                    if let error {
                        Text(error)
                            .foregroundStyle(primaryInk.opacity(0.65))
                            .padding(24)
                    }
                }
            }
        }
        .background(WorkspaceChrome.canvas(for: theme).ignoresSafeArea())
        .tint(WorkspaceChrome.focus(for: theme))
        .frame(minWidth: 720, idealWidth: 800, minHeight: 520, idealHeight: 600)
        .task { await load(before: nil) }
        .sheet(item: $mermaid) { payload in
            MermaidFullscreenSheetView(title: payload.title, code: payload.code) {
                mermaid = nil
            }
            .modifier(AppPreferences())
        }
    }

    private var transcriptHeader: some View {
        HStack(spacing: 10) {
            if let agentIdentity {
                TerminalAgentIconView(identity: agentIdentity, selected: true, size: 15)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.headline)
                    .foregroundStyle(primaryInk)
                    .lineLimit(1)
                Text(item.cwd)
                    .font(.system(size: 11))
                    .foregroundStyle(primaryInk.opacity(0.50))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            HistoryHeaderIconButton(
                systemName: "xmark",
                help: L10n.string(.commonClose)
            ) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func messageRow(_ row: SessionHistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.localizedHistoryRole(row.role))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(primaryInk.opacity(0.55))
            TranscriptRichContentView(text: row.text, theme: theme) { code in
                mermaid = MermaidDiagramPayload(code: code)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(WorkspaceChrome.surface(for: theme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WorkspaceChrome.border(for: theme), lineWidth: 0.75)
        }
    }

    private var promptIDs: [String] {
        rows.compactMap { row in
            row.kind == .message
                && row.role.lowercased() == "user"
                && !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? row.id
                : nil
        }
    }

    private func promptRail(_ proxy: ScrollViewProxy) -> some View {
        let ids = sampled(promptIDs, maximum: 24)
        return VStack(spacing: 6) {
            ForEach(ids, id: \.self) { id in
                Button {
                    withAnimation {
                        proxy.scrollTo(id, anchor: .top)
                    }
                } label: {
                    Circle()
                        .fill(theme.accent.swiftUIColor.opacity(0.65))
                        .frame(width: 6, height: 6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(WorkspaceChrome.surface(for: theme), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(WorkspaceChrome.border(for: theme), lineWidth: 0.75)
        }
        .padding(.trailing, 6)
    }

    private func sampled(_ ids: [String], maximum: Int) -> [String] {
        guard ids.count > maximum else { return ids }
        return (0..<maximum).map {
            ids[$0 * (ids.count - 1) / (maximum - 1)]
        }
    }

    private func toolRow(_ row: SessionHistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let tool = row.tool {
                Text("▸ \(tool.name)\(tool.summary.isEmpty ? "" : " · \(tool.summary)")")
                    .font(.caption.monospaced())
                    .foregroundStyle(primaryInk.opacity(0.60))
                if let detail = tool.detail, !detail.isEmpty {
                    Text(historySnippet(detail))
                        .font(.caption.monospaced())
                        .foregroundStyle(primaryInk.opacity(0.82))
                        .textSelection(.enabled)
                }
                if let output = tool.output, !output.isEmpty {
                    Text(historySnippet(output))
                        .font(.caption.monospaced())
                        .foregroundStyle(primaryInk.opacity(0.82))
                        .textSelection(.enabled)
                }
                if let diff = tool.diff, !diff.isEmpty {
                    Text(historySnippet(diff))
                        .font(.caption.monospaced())
                        .foregroundStyle(primaryInk.opacity(0.82))
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(WorkspaceChrome.surface(for: theme).opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WorkspaceChrome.border(for: theme).opacity(0.75), lineWidth: 0.5)
        }
    }

    private func load(before: Int?) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await client.agentSessionTranscript(id: item.id, turns: 1000, before: before)
            let pageRows = SessionHistoryRowBuilder.rows(for: page.turns)
            rows = before == nil ? pageRows : pageRows + rows
            hasMore = page.hasMore
            nextBefore = page.nextBefore
            truncated = truncated || page.truncated
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func historySnippet(_ text: String, max: Int = 4000) -> String {
        guard text.count > max else { return text }
        return String(text.prefix(max)) + "\n…"
    }
}
