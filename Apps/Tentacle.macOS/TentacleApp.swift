import SwiftUI
import Observation
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

@main
struct TentacleApp: App {
    @NSApplicationDelegateAdaptor(TentacleAppDelegate.self) private var appDelegate
    @State private var settingsContext = WorkspaceSettingsContext()

    init() {
        EmbeddedTailscaleManager.shared.configureExternalBackend(HostManager.makeExternalTailscaleBackend())
    }

    var body: some Scene {
        WindowGroup(id: "workspace") {
            DeviceDirectoryScreen(settingsContext: settingsContext)
                .modifier(AppPreferences())
                .frame(minWidth: 800, minHeight: 480)
                .task { EmbeddedTailscaleManager.shared.restoreIfEnabled() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1180, height: 760)
        .commands { WorkspaceCommands() }
        Settings { AppSettingsView(settingsContext: settingsContext).modifier(AppPreferences(transparentTitlebar: true)) }
            .windowResizability(.contentSize)
    }
}

@MainActor
private final class TentacleAppDelegate: NSObject, NSApplicationDelegate {
    private static weak var shared: TentacleAppDelegate?
    private var isTerminating = false
    private var forceCloseAllOnTerminate = false

    override init() {
        super.init()
        Self.shared = self
    }

    static func requestQuitAndCloseAllTerminals() {
        let count = HostManager.savedLocalSessionCount()
        if count > 0 {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string(.quitCloseAllConfirmTitle)
            alert.informativeText = L10n.string(.quitCloseAllConfirmMessage, Int64(count))
            let confirm = alert.addButton(withTitle: L10n.string(.quitCloseAllConfirmAction))
            confirm.hasDestructiveAction = true
            alert.addButton(withTitle: L10n.string(.commonCancel))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        shared?.forceCloseAllOnTerminate = true
        NSApp.terminate(nil)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        TerminalNotificationRouter.shared.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        MacAppIconManager.apply(AppIconPreferences.current())
        RemoteFilePreviewStorage.cleanStale()
        Task { await HostManager.refreshPowerHelperIfNeeded() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        let forceCloseAll = forceCloseAllOnTerminate
        let policy = LocalSessionQuitPolicy.current()
        Task {
            do {
                await SystemScreenSharingBridge.shared.stopAll()
                try await HostManager.quit(policy: policy, forceCloseAll: forceCloseAll)
                await HostClient.closeSSHProcessesForApplicationExit()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                isTerminating = false
                forceCloseAllOnTerminate = false
                sender.reply(toApplicationShouldTerminate: false)
                sender.presentError(error)
            }
        }
        return .terminateLater
    }
}

@MainActor @Observable final class WorkspaceCommandState {
    typealias Action = WorkbenchCommand
    var action: Action?
    var sequence = 0
    func send(_ action: Action) { self.action = action; sequence += 1 }
}
struct WorkspaceCommandContext {
    let model: WorkspaceModel
    let state: WorkspaceCommandState
}
struct WorkspaceCommandKey: FocusedValueKey { typealias Value = WorkspaceCommandContext }
extension FocusedValues {
    var workspaceCommands: WorkspaceCommandContext? {
        get { self[WorkspaceCommandKey.self] }
        set { self[WorkspaceCommandKey.self] = newValue }
    }
}
struct WorkspaceCommands: Commands {
    @FocusedValue(\.workspaceCommands) private var context
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    private func command(_ action: WorkspaceCommandState.Action) -> some View {
        Button(action.title) { context?.state.send(action) }
            .keyboardShortcut(CommandRegistry.shared.binding(action)?.keyboardShortcut)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L10n.string(.menuNewWindow)) { openWindow(id: "workspace") }.keyboardShortcut("n", modifiers: [.command, .shift])
            command(.newTerminal)
                .disabled(
                    context?.model.isSaving == true
                    || (context?.model.selectedConnection != nil
                        && context?.model.selectedConnection?.isLocal != true
                        && context?.model.hasLoadedSessions != true)
                )
            command(.newTab)
                .disabled(context?.model.isSaving == true)
        }
        CommandMenu(L10n.string(.menuTerminal)) {
            command(.palette)
            Divider()
            command(.previousTerminal)
            command(.nextTerminal)
            command(.compose)
            command(.search)
            command(.rename)
            Divider()
            command(.reconnect)
            command(.history)
            command(.previewLinks)
            command(.showSessionDiff)
            Divider()
            command(.splitHorizontal)
            command(.splitVertical)
            command(.toggleZoomPane)
            command(.nextPane)
            command(.previousPane)
            command(.swapPane)
            command(.rotatePane)
            command(.balancePanes)
            command(.closeSplitPane)
            Divider()
            command(.close)
        }
        CommandMenu(L10n.string(.multiAgentTitle)) {
            command(.toggleActivity)
            command(.showPlaybooks)
            command(.quickCrossModelReview)
            Divider()
            command(.showAttentionInbox)
            command(.jumpNextAttention)
        }
        CommandMenu(L10n.string(.menuWorkspace)) {
            command(.toggleCompact)
            command(.showSidebar)
            Divider()
            command(.showTokenUsage)
        }
        CommandGroup(after: .appTermination) {
            Button(L10n.string(.menuQuitAndCloseTerminals)) {
                TentacleAppDelegate.requestQuitAndCloseAllTerminals()
            }
            .keyboardShortcut("q", modifiers: [.command, .option])
        }
        CommandGroup(after: .help) {
            Button(L10n.string(.menuTelegram)) {
                openURL(AppMetadata.telegramURL)
            }
        }
    }
}

/// Retain live workspace windows and the last active model while the Settings window has focus.
/// Each workspace continues to own its independent navigation and terminals.
@MainActor @Observable final class WorkspaceSettingsContext {
    private struct Entry {
        weak var window: NSWindow?
        weak var model: WorkspaceModel?
    }

    private var entries: [Entry] = []
    var model = WorkspaceModel()
    var pendingHostID: String?

    func register(model: WorkspaceModel, window: NSWindow?) {
        entries.removeAll { $0.model == nil }
        if let index = entries.firstIndex(where: { $0.model === model }) {
            if let window { entries[index].window = window }
        } else {
            entries.append(Entry(window: window, model: model))
        }
        self.model = model
    }

    func unregister(model: WorkspaceModel) {
        entries.removeAll { $0.model == nil || $0.model === model }
        if self.model === model, let fallback = entries.last?.model {
            self.model = fallback
        }
    }

    /// Focuses the active workspace window (or any remaining live workspace window) and switches
    /// it to `hostID`. Returns `false` if no live workspace window exists so the caller can open one.
    @discardableResult
    func focusWorkspace(hostID: String) -> Bool {
        entries.removeAll { $0.model == nil }
        let preferred = entries.first { entry in
            entry.model === model && entry.window.map { $0.isVisible || $0.isMiniaturized } == true
        }
        let target = preferred ?? entries.last { entry in
            entry.window.map { $0.isVisible || $0.isMiniaturized } == true
        }
        guard let target, let targetModel = target.model, let targetWindow = target.window else {
            pendingHostID = hostID
            return false
        }
        self.model = targetModel
        let alreadySelected = targetModel.selectedHostID == hostID
        targetModel.selectedHostID = hostID
        if alreadySelected {
            Task { await targetModel.refreshHost(hostID, reportError: false, background: true) }
        }
        if targetWindow.isMiniaturized {
            targetWindow.deminiaturize(nil)
        }
        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }
}

struct WorkspacePalette: View {
    @Environment(\.terminalTheme) private var theme
    typealias Action = WorkspaceCommandState.Action
    let model: WorkspaceModel
    let commands: WorkspaceCommandState
    let isSplit: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection = 0
    @State private var shortcuts = false
    @FocusState private var searching: Bool
    @AppStorage("palette.recentActions") private var recent = ""

    private struct Result: Identifiable {
        let id, title, detail, symbol: String
        let run: () -> Void
    }

    private var results: [Result] {
        var rows: [Result] = []
        let recentActions = recent.split(separator: ",").compactMap { Action(rawValue: String($0)) }
        let actions = recentActions + Action.allCases.filter { !recentActions.contains($0) }
        for action in actions where action != .palette && (isSplit || !action.requiresSplit) {
            if model.selectedSessionID == nil && [.splitHorizontal, .splitVertical, .search, .close, .rename, .history, .reconnect, .showSessionDiff, .quickCrossModelReview, .previewLinks].contains(action) { continue }
            rows.append(Result(id: "cmd/" + action.rawValue, title: action.title, detail: CommandRegistry.shared.binding(action)?.label ?? "",
                               symbol: recentActions.contains(action) ? "clock" : "command") {
                recent = ([action] + recentActions.filter { $0 != action }).prefix(5).map(\.rawValue).joined(separator: ",")
                commands.send(action)
            })
        }
        for host in model.connections {
            rows.append(Result(id: "host/" + host.id, title: host.localizedDisplayLabel, detail: "", symbol: "desktopcomputer") {
                model.focus(hostID: host.id, workspaceID: nil)
            })
            let snapshot = model.hosts[host.id]
            let pending = Set(model.activityStore.state(for: host.id).tabs.filter(\.needsAttention).map(\.sessionId))
            for workspace in snapshot?.document.workspaces ?? [] {
                rows.append(Result(id: "ws/" + host.id + "/" + workspace.id, title: workspace.name,
                                   detail: host.localizedDisplayLabel, symbol: "folder") {
                    model.focus(hostID: host.id, workspaceID: workspace.id)
                })
            }
            for session in snapshot?.sessions ?? [] {
                let detail = [host.localizedDisplayLabel, session.agent ?? "", session.cwd].filter { !$0.isEmpty }.joined(separator: " · ")
                let attention = pending.contains(session.id)
                rows.append(Result(id: (attention ? "attention/" : "session/") + host.id + "/" + session.id, title: session.title,
                                   detail: detail, symbol: attention ? "bell.badge.fill" : "terminal") {
                    model.focus(hostID: host.id, sessionID: session.id)
                    model.activityStore.acknowledge(hostID: host.id, sessionID: session.id)
                })
            }
        }
        return PaletteQuery(query).rank(rows, id: { $0.id }, title: { $0.title }, detail: { $0.detail })
    }

    private func choose(_ item: Result) {
        dismiss()
        Task { @MainActor in
            await Task.yield()
            item.run()
        }
    }

    var body: some View {
        let items = results
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                WorkspaceIcon(systemName: "magnifyingglass")
                TextField(L10n.string(.commandSearch), text: $query)
                    .textFieldStyle(.plain).font(.title3).focused($searching)
                    .onSubmit { if items.indices.contains(selection) { choose(items[selection]) } }
                    .onKeyPress(.downArrow) {
                        selection = min(max(0, items.count - 1), selection + 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) { selection = max(0, selection - 1); return .handled }
                Button { shortcuts = true } label: { WorkspaceIcon(systemName: "keyboard") }
                    .help(L10n.string(.settingsAboutShortcutsSection))
                    .sheet(isPresented: $shortcuts) { ShortcutSettings() }
                Button { dismiss() } label: { WorkspaceIcon(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(L10n.string(.commonClose))
            }.padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            Button { choose(item) } label: {
                                HStack(spacing: 10) {
                                    WorkspaceIcon(systemName: item.symbol).frame(width: 18)
                                    Text(item.title).lineLimit(1)
                                    Spacer()
                                    Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                .padding(9).contentShape(Rectangle())
                                .background(selection == index ? WorkspaceChrome.selection(for: theme) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain).id(index)
                        }
                    }.padding(8)
                }
                .overlay { if items.isEmpty { ContentUnavailableView.search(text: query) } }
                .onChange(of: selection) { _, index in proxy.scrollTo(index) }
                .onChange(of: query) { _, _ in selection = 0; proxy.scrollTo(0) }
            }
        }
        .frame(width: 520, height: 390)
        .foregroundStyle(WorkspaceChrome.foreground(for: theme))
        .background(WorkspaceChrome.canvas(for: theme))
        .presentationBackground(WorkspaceChrome.canvas(for: theme))
        .onAppear { searching = true }
        .onExitCommand { dismiss() }
    }
}
