import SwiftUI
import AppKit
import Observation
import OSLog
import TentacleKit
import MultiPlatformKit
import ConnectAPI
import TerminalUI

struct DeviceDirectoryScreen: View {
    let settingsContext: WorkspaceSettingsContext
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalTheme) private var activeTerminalTheme
    @State private var commands = WorkspaceCommandState()
    @State private var model = WorkspaceModel()
    @State private var localHost = HostManager()
    @State private var tailscale = EmbeddedTailscaleManager.shared
    @State private var localBusy = false
    @State private var didAttemptInitialLocalBootstrap = false
    @State private var localRecovering = false
    @State private var localRecoveryFailures = 0
    @State private var nextLocalRecoveryAttempt = Date.distantPast
    @State private var pendingLocalCreate: PendingLocalCreate?
    @State private var terminals = WorkspaceTerminalStore()
    @State private var showingNewTerminalMenu = false
    @AppStorage("workspace.compactSidebar") private var compactSidebar = false
    @AppStorage("workspace.promptNewTab") private var promptNewTab = true
    @AppStorage("workspace.promptNewWorkspace") private var promptNewWorkspace = false
    private var currentDirectory: String {
        terminals.directory(hostID: model.selectedHostID, sessionID: model.selectedSessionID)
            ?? model.sessions.first(where: { $0.id == model.selectedSessionID })?.cwd
            ?? model.selectedWorkspace?.cwd ?? ""
    }
    private var canCreateTerminal: Bool {
        guard !model.isSaving else { return false }
        guard let selected = model.selectedConnection else { return true }
        return selected.isLocal || model.hasLoadedSessions
    }
    @State private var titlebarLayout = WorkspaceTitlebarLayout()
    @State private var workspaceWindow: NSWindow?
    @State private var columns: NavigationSplitViewVisibility = .all
    private var workspaceToolbar: some View {
        WorkspaceToolbar(model: model, commands: commands, localBusy: localBusy, canCreateTerminal: canCreateTerminal,
                         relayStore: relayStore,
                         showingAttentionInbox: $showingAttentionInbox,
                         edit: beginEdit, create: { preset in quickCreate(directory: currentDirectory, preset: preset) }, refresh: refreshSelectedHost,
                         history: { showingAgentHistory = true },
                         diffReview: {
                             if let session = model.terminalTabs.first(where: { $0.id == model.selectedSessionID }) {
                                 diffReviewSession = session
                             }
                         },
                         relay: {
                             if let session = model.terminalTabs.first(where: { $0.id == model.selectedSessionID }) {
                                 relayingSession = session
                             }
                         },
                         launchPlaybook: { showingPlaybookLauncher = true },
                         quickReview: { quickCrossModelReview() },
                         detachWorktree: { quickDetachWorktree() },
                         jumpToSession: { hostID, sessionID in
                             model.focus(hostID: hostID, sessionID: sessionID)
                             relayStore.acknowledge(hostID: hostID, sessionID: sessionID)
                         },
                         compactSidebar: $compactSidebar, columns: $columns)
    }
    private var relayStore: SessionRelayStore { model.activityStore }
    @State private var showingActivity = false
    @State private var relayingSession: RemoteSession?
    @State private var inspectingHandoff: HandoffPacket?
    @State private var diffReviewSession: RemoteSession?
    @State private var showingAttentionInbox = false
    @State private var showingPlaybookLauncher = false
    @State private var showingRunInspector = false
    @State private var showingPalette = false
    @State private var splitLayout: PaneLayout?
    @State private var paneLayoutStore = WorkspacePaneLayoutStore()
    @State private var zoomedSessionID: String?
    private var currentSplitLayoutKey: String {
        WorkspacePaneLayoutStore.splitKey(hostID: model.selectedHostID, workspaceID: model.selectedWorkspaceID)
            + "." + model.paneScope
    }
    @State private var pairing = false
    @State private var hostConnections = false
    @State private var showingTokenUsage = false
    @State private var showingAgentHistory = false
    @State private var creating = false
    @State private var title = ""
    @State private var cwd = ""
    @State private var script = ""
    @State private var closingAll: (hostID: String, sessions: [RemoteSession])?
    @State private var closing: RemoteSession?
    @State private var editing: String?
    @State private var editName = ""
    @State private var editPath = ""

    private var sidebar: some View {
        VStack(spacing: 0) {
            // VSplitView does not consume a SwiftUI safe-area inset.
            // Reserve real layout space above both sidebar modes.
            if !compactSidebar {
                SidebarModePicker(model: model, showingActivity: $showingActivity)
                    .padding(8)
            }
            if compactSidebar {
                CompactWorkspaceSidebar(
                    model: model,
                    local: { openLocal() },
                    onSystemScreenShare: { launchSystemScreenSharing($0) },
                    expand: { compactSidebar = false },
                    showingActivity: $showingActivity,
                    openInbox: { showingAttentionInbox = true }
                )
            } else if showingActivity {
                ActivitySidebar(model: model, openInbox: { showingAttentionInbox = true })
            } else {
                WorkspaceSidebar(
                    model: model,
                    edit: beginEdit,
                    direct: { pairing = true },
                    local: { openLocal() },
                    onSystemScreenShare: { launchSystemScreenSharing($0) },
                    localBusy: localBusy
                )
            }
            SidebarFooter(
                compact: compactSidebar,
                direct: { pairing = true },
                connect: { hostConnections = true },
                tokenUsage: { showingTokenUsage = true }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(activeTerminalTheme.foreground.swiftUIColor)
        .background(WorkspaceChrome.sidebar(for: activeTerminalTheme).ignoresSafeArea())
        .scrollContentBackground(.hidden)
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: compactSidebar ? 52 : 180, ideal: compactSidebar ? 52 : 210, max: compactSidebar ? 52 : 300)
    }

    private var workspaceSplitView: some View {
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
        } detail: {
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    WorkspaceTabBar(
                        model: model,
                        commands: commands,
                        splitLayout: $splitLayout,
                        canCreate: canCreateTerminal,
                        showingNewTerminalMenu: $showingNewTerminalMenu,
                        newTerminal: { preset in quickCreate(directory: currentDirectory, preset: preset) },
                        relay: { session in relayingSession = session },
                        close: requestClose,
                        closeAll: {
                            if let hostID = model.selectedHostID {
                                closingAll = (hostID, model.terminalTabs)
                            }
                        }
                    )
                    // Resolve clearance from this frame's detail position, not an
                    // asynchronous measurement of the previous split-view frame.
                    .padding(.leading, max(16, titlebarLayout.trailingEdge(titleVisible: columns != .detailOnly && !compactSidebar)
                                           - geometry.frame(in: .global).minX))
                    .padding(.trailing, 16)
                    .padding(.vertical, 6)
                    .frame(height: titlebarLayout.height)
                }
                .frame(height: titlebarLayout.height)
                Divider()
                Group {
                    if let connection = model.selectedConnection {
                        MacWorkspaceSurface(
                            model: model,
                            commands: commands,
                            connection: connection,
                            localBusy: localBusy,
                            terminals: terminals,
                            relayStore: relayStore,
                            splitLayout: $splitLayout,
                            zoomedSessionID: $zoomedSessionID,
                            showingRunInspector: $showingRunInspector,
                            onInspectHandoff: { inspectingHandoff = $0 },
                            onOpenDiff: { session in diffReviewSession = session },
                            onDetachWorktree: { quickDetachWorktree() },
                            close: requestClose,
                            rename: { session in editName = TerminalTabTitle.resolve(session: session, workspace: model.selectedWorkspace); editing = "session:" + session.id },
                            create: { directory in quickCreate(directory: directory) }
                        )
                        .id(connection.id)
                    } else {
                        ContentUnavailableView {
                            Label(L10n.string(.workspaceEmptyTitle), systemImage: "terminal")
                        } description: { Text(L10n.string(.workspaceEmptyDescription)) }
                        actions: { Button(L10n.string(localBusy ? .sidebarOpeningLocal : .sidebarOpenLocalLabel), action: { openLocal() }).buttonStyle(TerminalPrimaryButtonStyle()).disabled(localBusy); Button(L10n.string(.workspaceConnectOtherDevices)) { hostConnections = true } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(.bottom, 6)
                workspaceToolbar
            }
            .background(WorkspaceChrome.canvas(for: activeTerminalTheme))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                WorkspaceTitlebarProbe(
                    titleVisible: columns != .detailOnly && !compactSidebar,
                    titleColor: activeTerminalTheme.foreground.platformColor,
                    onWindow: { window in
                        if workspaceWindow !== window {
                            workspaceWindow = window
                        }
                        if let window {
                            settingsContext.register(model: model, window: window)
                        }
                    }
                ) { layout in
                    if titlebarLayout != layout { titlebarLayout = layout }
                }
            }
            .ignoresSafeArea(.container, edges: .top)
        }
    }

    private func installFocusHandler() {
        relayStore.onFocusRequested = { [weak workspace = model, weak context = settingsContext] host, session in
            guard let workspace, context?.model === workspace else { return }
            guard workspace.connections.first(where: { $0.id == host })?.isLocal == true else { return }
            Task { @MainActor in
                @MainActor func available() -> Bool {
                    let sessions = workspace.hosts[host]?.sessions ?? []
                    return sessions.contains(where: { $0.id == session })
                }
                if !available() { await workspace.refreshHost(host, background: true) }
                guard available(), context?.model === workspace else { return }
                workspace.focus(hostID: host, sessionID: session)
            }
        }
    }

    var body: some View {
        workspaceSplitView
        .onChange(of: controlActiveState, initial: true) { _, state in
            if state == .key { settingsContext.register(model: model, window: workspaceWindow) }
        }
        .task(id: settingsContext.pendingHostID) {
            guard let pendingHostID = settingsContext.pendingHostID else { return }
            settingsContext.pendingHostID = nil
            if model.connections.contains(where: { $0.id == pendingHostID }) {
                model.selectedHostID = pendingHostID
            }
        }
        .focusedSceneValue(\.workspaceCommands, WorkspaceCommandContext(model: model, state: commands))
        .onChange(of: commands.sequence) { _, _ in
            switch commands.action {
            case .newTerminal: quickCreate(directory: currentDirectory)
            case .newTab:
                if model.selectedWorkspace == nil { quickCreate(directory: currentDirectory) }
                else { beginEdit("quick-tab") }
            case .palette: showingPalette.toggle()
            case .nextPane, .previousPane, .swapPane, .balancePanes, .rotatePane:
                if let action = commands.action { performPaneAction(action) }
            case .toggleCompact: compactSidebar.toggle(); columns = .all
            case .showSidebar: columns = .all
            case .showTokenUsage: showingTokenUsage = true
            case .toggleActivity:
                columns = .all
                showingActivity.toggle()
            case .showAttentionInbox: showingAttentionInbox.toggle()
            case .jumpNextAttention: jumpToNextAttentionSession()
            case .showSessionDiff:
                if let session = model.terminalTabs.first(where: { $0.id == model.selectedSessionID }) {
                    diffReviewSession = session
                }
            case .showPlaybooks: showingPlaybookLauncher = true
            case .quickCrossModelReview: quickCrossModelReview()
            case .splitHorizontal: splitCurrentSession(axis: .horizontal)
            case .splitVertical: splitCurrentSession(axis: .vertical)
            case .toggleZoomPane: toggleZoomFocusedPane()
            case .closeSplitPane: closeCurrentSplitPane()
            default: break
            }
        }
        .tint(WorkspaceChrome.focus(for: activeTerminalTheme))
        .background(WorkspaceChrome.canvas(for: activeTerminalTheme))
        .environment(\.terminalTheme, activeTerminalTheme)
        .toolbar(removing: .title)
        .toolbar(removing: .sidebarToggle)
        .toolbarVisibility(.visible, for: .windowToolbar)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .task(id: model.selectedHostID) {
            if !localBusy { await syncSelectedHost() }
            if let connection = model.selectedConnection, model.supportsSessionRelay(for: connection.id) != false {
                relayStore.connect(to: connection)
            }
        }
        .task(id: model.connections.map(\.id)) {
            if model.connections.isEmpty {
                if !didAttemptInitialLocalBootstrap {
                    didAttemptInitialLocalBootstrap = true
                    openLocal(ensureInitialSession: true)
                }
            } else {
                didAttemptInitialLocalBootstrap = true
                if !localBusy {
                    await model.refreshAllHosts(excluding: model.selectedHostID)
                }
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                if !localBusy { await model.refreshAllHosts() }
            }
        }
        .task(id: model.connections.first(where: \.isLocal)?.id) {
            #if DEBUG
            if usesExternalFixture || ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_OPEN_SCREEN"] != nil { return }
            #endif
            guard model.connections.contains(where: \.isLocal) else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await restartLocalHostIfNeeded()
            }
        }
        .onChange(of: activeTerminalTheme, initial: true) { _, theme in
            terminals.applyTheme(theme)
        }
        .onChange(of: model.hosts.mapValues(\.updatedAt)) { _, _ in
            terminals.reconcile(model)
            relayStore.reconcile(model)
            openNotification(refreshIfMissing: false)
        }
        .onChange(of: compactSidebar) { _, _ in showingActivity = false }
        .onReceive(NotificationCenter.default.publisher(for: TerminalNotificationRouter.route)) { _ in openNotification() }
        .onChange(of: model.connections, initial: true) { _, _ in
            relayStore.reconcile(model)
            openNotification()
        }
        .onChange(of: model.connections) { _, _ in terminals.reconcile(model) }
        .sheet(isPresented: $showingPalette) {
            WorkspacePalette(model: model, commands: commands, isSplit: splitLayout?.sessions.contains(model.selectedSessionID ?? "") == true)
        }
        .modifier(SplitLayoutPersistenceModifier(
            model: model,
            remote: model.remotePaneNodes,
            key: currentSplitLayoutKey,
            hasLoadedSessions: model.hasLoadedSessions,
            isLoading: model.isLoading,
            liveSessionIDs: model.scopedPaneIDs,
            splitLayout: $splitLayout,
            zoomedSessionID: $zoomedSessionID,
            store: paneLayoutStore
        ))
        .onChange(of: tailscale.isRunning) { _, running in
            if running {
                Task { await model.refreshAllHosts() }
            }
        }
        #if DEBUG
        .task {
            switch ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_OPEN_SCREEN"] {
            case "memory_bench" where usesExternalFixture:
                while model.sessions.count != 14 {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                await terminals.measureTabCycle(model, window: workspaceWindow)
            case "token_usage":
                try? await Task.sleep(for: .milliseconds(900))
                showingTokenUsage = true
            case "new_terminal_menu":
                try? await Task.sleep(for: .milliseconds(1200))
                showingNewTerminalMenu = true
            case "agent_history":
                try? await Task.sleep(for: .milliseconds(900))
                showingAgentHistory = true
            default:
                break
            }
        }
        #endif
        .task {
            model.onConnectionInvalidated = { [weak workspace = model, history = $showingAgentHistory, usage = $showingTokenUsage] hostID in
                if workspace?.selectedHostID == hostID {
                    history.wrappedValue = false
                    usage.wrappedValue = false
                }
                SystemScreenSharingBridge.shared.invalidate(hostID: hostID)
            }
            model.startCatalogSync()
            installFocusHandler()
            relayStore.onWorkspaceRefreshNeeded = { [weak workspace = model] hostID in
                workspace?.scheduleCatalogRefresh(hostID)
            }
        }
        .onDisappear {
            terminals.disconnectAll()
            relayStore.onFocusRequested = nil
            relayStore.disconnectAll()
            model.onConnectionInvalidated = nil
            model.stopCatalogSync()
            settingsContext.unregister(model: model)
        }
        .sheet(item: $relayingSession) { sourceSession in
            if let connection = model.selectedConnection {
                RelayHandoffSheet(
                    connection: connection,
                    sourceSession: sourceSession,
                    siblingSessions: model.terminalTabs,
                    relayStore: relayStore
                ) { packet in
                    Task {
                        await model.refreshHost(connection.id)
                        if let targetID = packet.target.sessionId, !targetID.isEmpty, packet.parsedStatus == .running {
                            model.focus(hostID: connection.id, sessionID: targetID)
                        }
                    }
                }
                .modifier(AppPreferences())
            }
        }
        .sheet(item: $inspectingHandoff) { packet in
            if let connection = model.selectedConnection {
                RelayHandoffDetailSheet(
                    connection: connection,
                    handoff: packet,
                    relayStore: relayStore
                )
                .modifier(AppPreferences())
            }
        }
        .sheet(item: $diffReviewSession) { session in
            if let connection = model.selectedConnection {
                DiffInlineReviewSheet(
                    connection: connection,
                    session: session,
                    worktree: relayStore.worktree(hostID: connection.id, sessionID: session.id),
                    relayStore: relayStore
                )
                .modifier(AppPreferences())
            }
        }
        .sheet(isPresented: $showingPlaybookLauncher) {
            if let connection = model.selectedConnection {
                PlaybookLauncherSheet(
                    connection: connection,
                    workspaceID: model.selectedWorkspaceID,
                    sourceSession: model.terminalTabs.first(where: { $0.id == model.selectedSessionID }),
                    cwd: currentDirectory,
                    relayStore: relayStore
                ) { run in
                    Task {
                        await model.refreshHost(connection.id)
                        let nodeSessionIDs = run.nodes.compactMap(\.sessionId).filter { !$0.isEmpty }
                        if nodeSessionIDs.count >= 2 {
                            var tree = PaneLayout.pane(nodeSessionIDs[0])
                            for sid in nodeSessionIDs.dropFirst() {
                                tree = tree.inserting(sid, nextTo: tree.sessions.last ?? nodeSessionIDs[0], axis: .horizontal)
                            }
                            splitLayout = tree
                            zoomedSessionID = nil
                        }
                        if let firstSID = nodeSessionIDs.first {
                            model.focus(hostID: connection.id, sessionID: firstSID)
                        }
                        showingRunInspector = true
                    }
                }
                .modifier(AppPreferences())
            }
        }
        .sheet(isPresented: $hostConnections) { HostConnectionsView(model: model, onPair: { hostConnections = false; pairing = true }).modifier(AppPreferences()) }
        .sheet(isPresented: $pairing) { DirectConnectionView(model: model).modifier(AppPreferences()) }
        .sheet(isPresented: $showingAgentHistory) {
            if let connection = model.selectedConnection {
                AgentSessionHistoryView(
                    connection: connection,
                    onCreated: { _ in
                        Task { await model.refreshHost(connection.id) }
                    },
                    onOpenSession: { sessionID in
                        model.focus(hostID: connection.id, sessionID: sessionID)
                        showingAgentHistory = false
                    }
                )
                .modifier(AppPreferences())
            }
        }
        .sheet(isPresented: $showingTokenUsage) {
            TokenUsageDashboardView(
                model: model,
                initialHostID: model.selectedHostID,
                onClose: { showingTokenUsage = false }
            )
            .modifier(AppPreferences())
        }
        .sheet(isPresented: $creating) {
            Form { TextField(L10n.string(.commonTitle), text: $title); TextField(L10n.string(.workspaceCreateCwdPlaceholder), text: $cwd); TextField(L10n.string(.workspaceCreateScriptPlaceholder), text: $script)
                HStack { Button(L10n.string(.commonCancel)) { creating = false }; Button(L10n.string(.commonCreate)) { Task {
                    if await model.create(title: title, cwd: cwd, script: script) != nil {
                        creating = false
                    } } }.disabled(model.isSaving) }
            }
            .padding()
            .frame(width: 500)
            .themedCanvasBackground()
            .modifier(AppPreferences())
        }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            Form { TextField(L10n.string(.commonName), text: $editName)
                if editing == "workspace" || editing == "rename-workspace" { TextField(L10n.string(.workspaceDefaultCwdPlaceholder), text: $editPath) }
                HStack { Button(L10n.string(.commonCancel)) { editing = nil }; Button(L10n.string(.commonSave)) { saveEdit() }.disabled(editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isSaving) }
            }
            .padding()
            .frame(width: 420)
            .themedCanvasBackground()
            .modifier(AppPreferences())
        }
        .alert(L10n.string(.workspaceCloseTerminalTitle), isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } })) {
            Button(L10n.string(.commonCancel), role: .cancel) { closing = nil }; Button(L10n.string(.workspaceCloseTerminalConfirm), role: .destructive) { if let session = closing { Task { await model.close(session) } }; closing = nil }
        } message: { Text(L10n.string(.workspaceCloseTerminalMessage)) }
        .alert(L10n.string(.workspaceCloseAllTabsTitle), isPresented: Binding(get: { closingAll != nil }, set: { if !$0 { closingAll = nil } })) {
            Button(L10n.string(.commonCancel), role: .cancel) { closingAll = nil }
            Button(L10n.string(.workspaceCloseAllTabsConfirm), role: .destructive) {
                if let target = closingAll {
                    Task { await model.closeAll(target.sessions, hostID: target.hostID) }
                }
                closingAll = nil
            }
        } message: { Text(L10n.string(.workspaceCloseAllTabsMessage)) }
        .alert(L10n.string(.commonAlertTitle), isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) { Button(L10n.string(.commonOk)) { model.error = nil } } message: { Text(model.error ?? "") }
        .onContinueUserActivity("com.tentacle.session") { activity in
            guard let host = activity.userInfo?["hostId"] as? String, let id = activity.userInfo?["sessionId"] as? String, model.connections.contains(where: { $0.id == host }) else { pairing = true; return }
            model.selectedHostID = host
            Task { await model.refresh(); model.selectedWorkspaceID = nil; model.selectedTabID = nil; model.selectedSessionID = id }
        }
    }

    private func openNotification(refreshIfMissing: Bool = true) {
        let router = TerminalNotificationRouter.shared
        guard let target = router.pending, model.connections.contains(where: { $0.id == target.host }) else { return }
        if model.hosts[target.host]?.sessions.contains(where: { $0.id == target.session }) == true {
            guard router.consume(target) else { return }
            model.focus(hostID: target.host, sessionID: target.session)
            relayStore.acknowledge(hostID: target.host, sessionID: target.session, activityUpdatedAt: target.activityUpdatedAt)
        } else if refreshIfMissing {
            // A cold launch may still be loading the catalog. The snapshot
            // observer above also retries if this refresh is superseded.
            Task {
                guard router.pending?.id == target.id else { return }
                await model.refreshForNotification(target.host)
                guard router.pending?.id == target.id else { return }
                openNotification(refreshIfMissing: false)
            }
        }
    }

    private func launchSystemScreenSharing(_ host: HostConnection) {
        Task {
            do {
                try await SystemScreenSharingBridge.shared.launch(for: host)
            } catch {
                model.error = error.localizedDescription
            }
        }
    }
    // A loopback fixture can have a different identity from the app-managed
    // local service. Never bootstrap or replace a supplied fixture on failure.
    private var usesExternalFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_CONNECTION_FILE"] != nil
        #else
        false
        #endif
    }

    private func syncSelectedHost() async {
        guard let connection = model.selectedConnection else { return }
        if connection.isLocal && !usesExternalFixture {
            if localHost.needsLocalBootstrap() {
                openLocal(ensureInitialSession: true)
                return
            }
        }
        if TerminalNotificationRouter.shared.pending?.host == connection.id {
            await model.refreshForNotification(connection.id, reportError: !connection.isLocal)
        } else {
            await model.refreshHost(connection.id, reportError: !connection.isLocal)
        }
        if connection.isLocal, !usesExternalFixture, !Task.isCancelled, model.selectedHostID == connection.id, model.hosts[connection.id]?.phase == .failed {
            openLocal(ensureInitialSession: true)
        }
    }

    private func refreshSelectedHost() {
        if let connection = model.selectedConnection, connection.isLocal, !usesExternalFixture,
           localHost.needsLocalBootstrap() || model.hosts[connection.id]?.phase != .online {
            openLocal(ensureInitialSession: false)
            return
        }
        Task { await model.refresh() }
    }

    private struct PendingLocalCreate {
        let directory: String
        let preset: NewTerminalPreset
    }

    private func openLocal(
        ensureInitialSession: Bool = true,
        createNewTerminalIn directory: String? = nil,
        preset: NewTerminalPreset = .terminal
    ) {
        if localBusy {
            if let directory { pendingLocalCreate = PendingLocalCreate(directory: directory, preset: preset) }
            return
        }
        Task {
            await bootstrapLocal(
                ensureInitialSession: ensureInitialSession,
                createNewTerminalIn: directory,
                preset: preset
            )
        }
    }

    private func bootstrapLocal(
        ensureInitialSession: Bool = true,
        createNewTerminalIn directory: String? = nil,
        preset: NewTerminalPreset = .terminal
    ) async {
        guard !localBusy else { return }
        localBusy = true
        defer { localBusy = false; pendingLocalCreate = nil }
        Logger(subsystem: "com.tentacle", category: "interaction").info("[INTERACTION] local_terminal_open")
        do {
            let previousHostID = model.selectedHostID
            let existingLocal = model.connections.first(where: \.isLocal)
            let connection = try await localHost.localConnection(existingLocal: existingLocal)
            guard !Task.isCancelled, model.selectedHostID == previousHostID else { return }
            model.error = nil
            try await model.pair(connection: connection)
            guard !Task.isCancelled, model.selectedHostID == connection.id,
                  model.hosts[connection.id]?.phase == .online, model.error == nil else { return }
            let home = FileManager.default.homeDirectoryForCurrentUser
            if model.workspaceSupported, model.document.workspaces.isEmpty {
                await model.editWorkspace(name: home.lastPathComponent, cwd: home.path)
            }
            guard !Task.isCancelled, model.selectedHostID == connection.id, model.error == nil else { return }
            let requestedCreate: PendingLocalCreate? = directory.map { PendingLocalCreate(directory: $0, preset: preset) } ?? pendingLocalCreate
            if let requestedCreate {
                let cwd = requestedCreate.directory.isEmpty ? home.path : requestedCreate.directory
                _ = await model.create(
                    title: L10n.string(.workspaceDefaultTabName),
                    cwd: cwd,
                    script: requestedCreate.preset.launchScript
                )
            } else if ensureInitialSession && model.sessions.allSatisfy({ $0.state == "lost" }) {
                let initialCwd: String = {
                    if let wsCwd = model.selectedWorkspace?.cwd, !wsCwd.isEmpty {
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: wsCwd, isDirectory: &isDir), isDir.boolValue {
                            return wsCwd
                        }
                    }
                    return home.path
                }()
                _ = await model.create(title: L10n.string(.workspaceDefaultTabName), cwd: initialCwd, script: "")
            }
        } catch is CancellationError {
            return
        } catch {
            model.error = error.localizedDescription
        }
    }

    /// The local host is app-managed: it can be killed out from under us (for
    /// example when another app instance takes it over), and a rebuilt helper
    /// only takes effect after a restart. Terminals only retry their WebSocket,
    /// so a killed host leaves them on "连接中断：无法连接服务器" indefinitely.
    ///
    /// This watcher restarts the host when its process disappeared, and also
    /// when the bundled helper is newer than the running one, so Xcode builds
    /// pick up host changes automatically.
    @MainActor
    private func restartLocalHostIfNeeded() async {
        guard !localBusy, !localRecovering, !localHost.busy, !HostManager.isAnyBusy else { return }
        guard !HostManager.isLocalHostUserStopped else { return }
        guard Date() >= nextLocalRecoveryAttempt else { return }
        guard let existingLocal = model.connections.first(where: \.isLocal) else { return }
        guard localHost.needsLocalBootstrap() else {
            localRecoveryFailures = 0
            nextLocalRecoveryAttempt = .distantPast
            return
        }
        let reason = localHost.isLocalHostStopped() ? "stopped" : "upgrade"
        localRecovering = true
        defer { localRecovering = false }
        Logger(subsystem: "com.tentacle", category: "host")
            .info("[INTERACTION] local_host_restart reason=\(reason, privacy: .public)")
        do {
            let connection = try await localHost.localConnection(existingLocal: existingLocal)
            // A failed stop leaves the old host in place; require the helper to
            // actually switch so this cannot retry in a tight loop.
            guard !localHost.needsLocalBootstrap() else {
                localHostRestartFailed("the previously running host did not exit")
                return
            }
            if connection != existingLocal {
                try await model.pair(connection: connection)
            }
            localRecoveryFailures = 0
            nextLocalRecoveryAttempt = .distantPast
            // The backoff can be up to 15s; retry the affected terminals now.
            terminals.retryInterrupted(hostID: connection.id)
            if model.selectedHostID == connection.id {
                await model.refreshHost(connection.id, reportError: false)
            }
        } catch is CancellationError {
            return
        } catch {
            localHostRestartFailed(error.localizedDescription)
        }
    }

    @MainActor
    private func localHostRestartFailed(_ message: String) {
        localRecoveryFailures += 1
        let delay = min(60, 3 * pow(2, Double(localRecoveryFailures)))
        nextLocalRecoveryAttempt = Date().addingTimeInterval(delay)
        Logger(subsystem: "com.tentacle", category: "host")
            .error("Local host restart failed: \(message, privacy: .public)")
    }

    private func requestClose(_ session: RemoteSession) {
        let state = session.state.lowercased()
        if state == "lost" || state == "dormant" {
            Task { await model.close(session) }
        } else {
            closing = session
        }
    }

    private func quickCreate(directory: String, preset: NewTerminalPreset = .terminal) {
        guard !model.isSaving else { return }
        if !model.hasLoadedSessions {
            if model.connections.isEmpty || model.selectedConnection?.isLocal == true {
                openLocal(ensureInitialSession: true, createNewTerminalIn: directory, preset: preset)
            }
            return
        }
        let target = model.creationTarget
        Task {
            guard let created = await model.create(
                title: L10n.string(.workspaceDefaultTabName),
                cwd: directory,
                preset: preset,
                target: target
            ), let connection = model.selectedConnection,
               connection.isLocal, connection.id == target?.hostID,
               model.selectedSessionID == created.id, created.state == "running" else { return }
            // Start the local handshake while SwiftUI mounts the selected tab.
            // The pane reuses this surface and start() is idempotent.
            terminals.entry(
                connection: connection, sessionID: created.id,
                supportsTerminalReplies: model.supportsTerminalReplies(for: connection.id)
            ).start()
        }
    }

    private func quickCrossModelReview() {
        guard let connection = model.selectedConnection,
              let source = model.terminalTabs.first(where: { $0.id == model.selectedSessionID }) else { return }
        let currentAgent = TerminalAgent(rawIdentifier: source.agent)
        let reviewerPreset = (currentAgent == .codex) ? "claude" : "codex"
        let reviewerAgentName = (reviewerPreset == "claude") ? "Claude" : "Codex"
        let reviewerLabel = L10n.string(.multiAgentQuickReviewNodeTitleFormat, reviewerAgentName)
        let reviewTarget = source.title.isEmpty ? source.cwd : source.title
        let payload = CreateRunPayload(
            workspaceId: model.selectedWorkspaceID,
            sourceSessionId: source.id,
            title: L10n.string(.multiAgentQuickReview),
            topology: "review_loop",
            goal: L10n.string(.multiAgentQuickReviewGoalFormat, reviewTarget),
            cwd: source.cwd,
            maxRounds: 3,
            nodes: [
                CreateRunNodeSpec(
                    id: "reviewer",
                    role: "reviewer",
                    title: reviewerLabel,
                    agentPreset: reviewerPreset,
                    permissionProfile: AgentPermissionProfile.readonly.rawValue,
                    useWorktree: false,
                    prompt: "Inspect sibling diff for session \(source.id) via `tentacle_get_sibling_diff` and submit your structured review verdict via `tentacle_submit_verdict`."
                )
            ]
        )
        Task {
            do {
                let run = try await relayStore.createRun(connection: connection, payload: payload)
                await model.refreshHost(connection.id)
                if let revSID = run.nodes.first(where: { $0.role == "reviewer" })?.sessionId, !revSID.isEmpty {
                    splitLayout = PaneLayout.pane(source.id).inserting(revSID, nextTo: source.id, axis: .horizontal)
                    zoomedSessionID = nil
                    model.focus(hostID: connection.id, sessionID: revSID)
                }
            } catch {
                model.error = error.localizedDescription
            }
        }
    }

    private func quickDetachWorktree() {
        guard let connection = model.selectedConnection,
              let source = model.terminalTabs.first(where: { $0.id == model.selectedSessionID }) else { return }
        let presetKey = TerminalAgent(rawIdentifier: source.agent).flatMap { agent -> String? in
            switch agent {
            case .claude: "claude"
            case .codex: "codex"
            case .agy: "agy"
            case .grok: "grok"
            default: "claude"
            }
        } ?? "claude"
        Task {
            do {
                let result = try await relayStore.detachToWorktree(
                    connection: connection,
                    payload: DetachWorktreePayload(
                        cwd: source.cwd,
                        role: "detached",
                        sessionId: source.id,
                        spawnPreset: presetKey
                    )
                )
                await model.refreshHost(connection.id)
                if let newSession = result.session {
                    model.focus(hostID: connection.id, sessionID: newSession.id)
                }
            } catch {
                model.error = error.localizedDescription
            }
        }
    }

    private func jumpToNextAttentionSession() {
        var targets = [(host: String, session: String)]()
        func append(_ host: String, _ session: String) {
            guard !session.isEmpty, !targets.contains(where: { $0.host == host && $0.session == session }) else { return }
            targets.append((host, session))
        }
        for entry in relayStore.allOpenAttentionEntries() {
            if let id = entry.item.sessionId { append(entry.hostID, id) }
        }
        for section in relayStore.activitySections(model.connections, byHost: false) {
            for row in section.entries where row.tab.programState == .blocked || row.tab.programState == .error {
                append(row.hostID, row.tab.id)
            }
        }
        guard !targets.isEmpty else { showingAttentionInbox = true; return }
        let current = targets.firstIndex { $0.host == model.selectedHostID && $0.session == model.selectedSessionID }
        let target = targets[((current ?? -1) + 1) % targets.count]
        model.focus(hostID: target.host, sessionID: target.session)
        relayStore.acknowledge(hostID: target.host, sessionID: target.session)
    }

    private func splitCurrentSession(axis: PaneSplitAxis) {
        guard let currentID = model.selectedSessionID else { return }
        guard !model.isSaving, let target = model.creationTarget else { return }
        let dir = currentDirectory
        let base = splitLayout.flatMap { $0.sessions.contains(currentID) ? $0 : nil } ?? .pane(currentID)
        Task {
            guard let created = await model.create(title: L10n.string(.workspaceDefaultTabName),
                    cwd: dir, preset: .terminal, target: target),
                  model.selectedHostID == target.hostID, model.selectedWorkspaceID == target.workspaceID,
                  model.selectedTabID == target.tabID, model.scopedPaneIDs.contains(created.id) else { return }
            splitLayout = base.inserting(created.id, nextTo: currentID, axis: axis)
            zoomedSessionID = nil
            model.selectedSessionID = created.id
        }
    }

    private func performPaneAction(_ action: WorkspaceCommandState.Action) {
        guard let tree = splitLayout, let id = model.selectedSessionID,
              let next = tree.neighbor(of: id, offset: action == .previousPane ? -1 : 1) else { return }
        zoomedSessionID = nil
        switch action {
        case .nextPane, .previousPane: model.selectedSessionID = next
        case .swapPane: splitLayout = tree.swapping(id, next)
        case .rotatePane: splitLayout = tree.rotatingParent(of: id)
        case .balancePanes: splitLayout = tree.balanced
        default: break
        }
    }

    private func toggleZoomFocusedPane() {
        guard let currentID = model.selectedSessionID, splitLayout?.sessions.contains(currentID) == true else { return }
        zoomedSessionID = (zoomedSessionID == currentID) ? nil : currentID
    }

    private func closeCurrentSplitPane() {
        guard let tree = splitLayout, let currentID = model.selectedSessionID, tree.sessions.contains(currentID) else { return }
        let remaining = Set(tree.sessions.filter { $0 != currentID })
        if remaining.count <= 1 {
            splitLayout = nil
            zoomedSessionID = nil
        } else {
            splitLayout = tree.retaining(remaining)
            if zoomedSessionID == currentID { zoomedSessionID = nil }
        }
        if let next = tree.neighbor(of: currentID, offset: 1) {
            model.selectedSessionID = next
        }
    }
    private func beginEdit(_ kind: String) {
        if kind == "custom-terminal" { title = L10n.string(.workspaceDefaultTabName); cwd = model.selectedWorkspace?.cwd ?? ""; creating = true; return }
        if kind == "workspace" && !promptNewWorkspace {
            guard model.workspaceSupported, !model.isSaving else { return }
            let directory = currentDirectory
            let name = (directory as NSString).lastPathComponent
            let host = model.selectedHostID
            let previous = Set(model.document.workspaces.map(\.id))
            Task {
                await model.editWorkspace(name: name.isEmpty ? L10n.string(.workspaceDefaultWorkspaceName) : name, cwd: directory)
                guard model.selectedHostID == host, let workspace = model.selectedWorkspace, !previous.contains(workspace.id) else { return }
                quickCreate(directory: directory)
            }
            return
        }
        if kind == "quick-tab" {
            if promptNewTab { editName = ""; editing = "tab"; return }
            guard model.workspaceSupported, !model.isSaving else { return }
            let host = model.selectedHostID, workspace = model.selectedWorkspaceID
            let previous = Set(model.selectedWorkspace?.tabs.map(\.id) ?? [])
            Task {
                await model.editTab(name: L10n.string(.workspaceDefaultTabName))
                guard model.selectedHostID == host, model.selectedWorkspaceID == workspace,
                      let tab = model.selectedTab, !previous.contains(tab.id) else { return }
                quickCreate(directory: currentDirectory)
            }
            return
        }
        editName = kind == "rename-workspace" ? model.selectedWorkspace?.name ?? "" : kind == "rename-tab" ? model.selectedTab?.name ?? "" : ""
        editPath = model.selectedWorkspace?.cwd ?? ""; editing = kind
    }
    private func saveEdit() {
        guard let kind = editing else { return }
        let host = model.selectedHostID
        Task {
            if kind == "workspace" || kind == "rename-workspace" { await model.editWorkspace(id: kind == "workspace" ? nil : model.selectedWorkspaceID, name: editName, cwd: editPath) }
            else if kind.hasPrefix("session:"), let session = model.sessions.first(where: { "session:" + $0.id == kind }) { await model.rename(session, title: editName) }
            else { await model.editTab(id: kind == "tab" ? nil : model.selectedTabID, name: editName) }
            guard model.selectedHostID == host, model.error == nil else { return }
            if ["workspace", "tab"].contains(kind) { quickCreate(directory: kind == "workspace" ? editPath : currentDirectory) }
            editing = nil
        }
    }
}

private struct SidebarModePicker: View {
    let model: WorkspaceModel
    @Binding var showingActivity: Bool

    var body: some View {
        let pending = model.activityStore.hasPendingActivity(in: model.connections)
        let picker = Picker("", selection: $showingActivity) {
            Label(L10n.string(.menuWorkspace), systemImage: "rectangle.3.group")
                .help(L10n.string(.menuWorkspace))
                .tag(false)
            Label(L10n.string(.activityTitle), systemImage: "waveform.path.ecg")
                .help(L10n.string(.activityTitle))
                .accessibilityValue(L10n.string(.activityBlocked), isEnabled: pending)
                .tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)

        ViewThatFits(in: .horizontal) {
            picker.labelStyle(.titleOnly)
            picker.labelStyle(.titleOnly).controlSize(.small)
            picker.labelStyle(.iconOnly)
        }
        .overlay(alignment: .topTrailing) { SidebarActivityDot(pending: pending) }
    }
}

/// Persists and restores user-created split layouts per (host, workspace) without
/// overwriting saved layouts before sessions finish loading.
private struct SplitLayoutPersistenceModifier: ViewModifier {
    let model: WorkspaceModel
    let remote: [RemotePaneNode]?
    let key: String
    let hasLoadedSessions: Bool
    let isLoading: Bool
    let liveSessionIDs: [String]
    @Binding var splitLayout: PaneLayout?
    @Binding var zoomedSessionID: String?
    let store: WorkspacePaneLayoutStore

    @State private var lastSyncedKey: String?
    @State private var lastSyncedTree: PaneLayout?

    func body(content: Content) -> some View {
        content
            .onChange(of: key, initial: true) { _, _ in
                restoreForCurrentWorkspace()
            }
            .onChange(of: remote) { _, _ in restoreForCurrentWorkspace() }
            .onChange(of: isLoading) { _, loading in
                if !loading { restoreForCurrentWorkspace() }
            }
            .onChange(of: model.selectedSessionID) { _, id in
                if zoomedSessionID != id { zoomedSessionID = nil }
                if let id, let host = model.selectedHostID {
                    model.activityStore.acknowledge(hostID: host, sessionID: id)
                }
            }
            .onChange(of: hasLoadedSessions) { _, loaded in
                if loaded {
                    restoreForCurrentWorkspace()
                }
            }
            .onChange(of: liveSessionIDs) { _, ids in
                reconcileWithLiveSessions(ids)
            }
            .onChange(of: splitLayout) { _, newValue in
                guard hasLoadedSessions else { return }
                guard lastSyncedKey == key else { return }
                guard newValue != lastSyncedTree else { return }
                lastSyncedTree = newValue
                store.saveSplitTree(newValue, key: key)
                persist(newValue)
            }
    }

    private func persist(_ layout: PaneLayout?) {
        guard let host = model.selectedHostID else { return }
        let scope = model.paneScope
        Task { await model.savePaneLayout(layout, hostID: host, scope: scope) }
    }

    private func restoreForCurrentWorkspace() {
        if lastSyncedKey != key { zoomedSessionID = nil }
        guard hasLoadedSessions else {
            lastSyncedKey = nil
            lastSyncedTree = nil
            splitLayout = nil
            zoomedSessionID = nil
            return
        }
        let restored: PaneLayout?
        if let remote {
            let live = Set(liveSessionIDs)
            let retained = PaneLayout.decodeNodes(remote)?.retaining(live)
            restored = (retained?.sessions.count ?? 0) > 1 ? retained : nil
            store.saveSplitTree(restored, key: key)
        } else {
            let legacy = WorkspacePaneLayoutStore.splitKey(hostID: model.selectedHostID, workspaceID: model.selectedWorkspaceID)
            restored = store.restoredSplitTree(key: key, liveSessions: liveSessionIDs)
                ?? store.restoredSplitTree(key: legacy, liveSessions: liveSessionIDs)
            if let restored {
                store.saveSplitTree(restored, key: key)
                store.saveSplitTree(nil, key: legacy)
                persist(restored)
            }
        }
        lastSyncedKey = key
        lastSyncedTree = restored
        if splitLayout != restored {
            splitLayout = restored
            if let zoomedSessionID, restored?.sessions.contains(zoomedSessionID) != true { self.zoomedSessionID = nil }
        }
    }

    private func reconcileWithLiveSessions(_ liveIDs: [String]) {
        guard hasLoadedSessions, !isLoading else { return }
        if lastSyncedKey != key || remote != nil && splitLayout == lastSyncedTree {
            restoreForCurrentWorkspace()
            return
        }
        if let tree = splitLayout {
            let retained = tree.retaining(Set(liveIDs))
            let normalized = (retained?.sessions.count ?? 0) > 1 ? retained : nil
            if normalized != splitLayout {
                splitLayout = normalized
                if let zoomed = zoomedSessionID, normalized?.sessions.contains(zoomed) != true {
                    zoomedSessionID = nil
                }
            }
        } else if let restored = store.restoredSplitTree(key: key, liveSessions: liveIDs) {
            lastSyncedTree = restored
            splitLayout = restored
        }
    }
}

/// Align terminal tabs with the native toolbar, including when the sidebar is collapsed.
private struct WorkspaceTitlebarLayout: Equatable {
    var height: CGFloat = 40
    var buttonsTrailingEdge: CGFloat = 0
    var titleTrailingEdge: CGFloat = 0

    func trailingEdge(titleVisible: Bool) -> CGFloat {
        (titleVisible ? titleTrailingEdge : buttonsTrailingEdge) + 16
    }
}

private struct WorkspaceTitlebarProbe: NSViewRepresentable {
    var titleVisible: Bool? = nil
    var titleColor: NSColor = .labelColor
    var onWindow: ((NSWindow?) -> Void)? = nil
    let update: (WorkspaceTitlebarLayout) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.update = update
        view.onWindow = onWindow
        view.titleVisible = titleVisible
        view.titleColor = titleColor
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.update = update
        view.onWindow = onWindow
        view.titleVisible = titleVisible
        view.titleColor = titleColor
        if titleVisible == false { view.removeTitle() }
        view.scheduleMeasurement()
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        view.removeTitle()
    }

    final class ProbeView: NSView {
        var titleVisible: Bool?
        var titleColor: NSColor = .labelColor {
            didSet { brandLabel.textColor = titleColor }
        }
        private let brandLabel: NSTextField = {
            let label = NSTextField(labelWithString: "Tentacle")
            label.font = .systemFont(ofSize: 13)
            label.textColor = .labelColor
            label.sizeToFit()
            return label
        }()
        var update: ((WorkspaceTitlebarLayout) -> Void)?
        var onWindow: ((NSWindow?) -> Void)?
        private var measurementPending = false
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { removeTitle() }
            let currentWindow = window
            Task { @MainActor [weak self, weak currentWindow] in
                self?.onWindow?(currentWindow)
            }
            scheduleMeasurement()
        }
        override func layout() { super.layout(); scheduleMeasurement() }
        override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(point); scheduleMeasurement() }

        // Read the native controls' geometry; AppKit owns their placement.
        private func positionTitle(after buttons: [NSButton], close: NSButton) {
            guard let titlebar = close.superview else { return }
            guard titleVisible == true else { removeTitle(); return }
            if brandLabel.superview !== titlebar { titlebar.addSubview(brandLabel) }
            let buttonRight = buttons.map { $0.convert($0.bounds, to: titlebar).maxX }.max() ?? 0
            let buttonCenter = close.convert(close.bounds, to: titlebar).midY
            brandLabel.setFrameOrigin(NSPoint(x: buttonRight + 12,
                                             y: buttonCenter - brandLabel.frame.height / 2))
        }

        func removeTitle() {
            brandLabel.removeFromSuperview()
        }

        private func insetSidebarBelowTitlebar(in view: NSView?) {
            guard let view else { return }
            // SwiftUI's split controller isn't necessarily a child of the window controller.
            if let splitView = view as? NSSplitView,
               let split = splitView.delegate as? NSSplitViewController {
                for item in split.splitViewItems where item.behavior == .sidebar {
                    if item.allowsFullHeightLayout { item.allowsFullHeightLayout = false }
                    if #available(macOS 26.0, *) {
                        matchSidebarCornerRadius(for: item, in: split)
                    }
                }
            }
            for child in view.subviews {
                insetSidebarBelowTitlebar(in: child)
            }
        }

        @available(macOS 26.0, *)
        private func matchSidebarCornerRadius(for item: NSSplitViewItem, in split: NSSplitViewController) {
            // Style the existing glass panel so its border and shadow share the same curve.
            var ancestor = item.viewController.view.superview
            while let view = ancestor, view !== split.splitView {
                if let glass = view as? NSGlassEffectView {
                    let radius: CGFloat = 16
                    if glass.cornerRadius != radius { glass.cornerRadius = radius }
                    return
                }
                ancestor = view.superview
            }
        }

        func scheduleMeasurement() {
            guard !measurementPending else { return }
            measurementPending = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.measurementPending = false
                guard let window = self.window else { return }
                self.insetSidebarBelowTitlebar(in: window.contentView)
                let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                    .compactMap { window.standardWindowButton($0) }
                    .filter { !$0.isHidden && $0.superview != nil }
                guard !window.styleMask.contains(.fullScreen), let close = buttons.first else {
                    self.removeTitle()
                    self.update?(WorkspaceTitlebarLayout())
                    return
                }
                self.brandLabel.isHidden = false
                let nativeCenterY = close.convert(close.bounds, to: self).midY
                let headerHeight = max(40, nativeCenterY * 2)
                self.positionTitle(after: buttons, close: close)
                // Window coordinates stay stable while the detail column moves.
                // SwiftUI's global coordinates share the content view's horizontal origin.
                let buttonRight = buttons.map { $0.convert($0.bounds, to: window.contentView).maxX }.max() ?? 0
                self.update?(WorkspaceTitlebarLayout(
                    // A 28-point tab has 6 points of clearance above and below.
                    height: headerHeight,
                    buttonsTrailingEdge: buttonRight,
                    titleTrailingEdge: buttonRight + 12 + self.brandLabel.frame.width
                ))
            }
        }
    }
}

@MainActor
private final class TabBarScrollController {
    var state = TabBarOverflowState()
    weak var scrollView: NSScrollView?
    private var animationTask: Task<Void, Never>?
    private var activeTargetX: CGFloat?

    var effectiveOffsetX: CGFloat {
        activeTargetX ?? scrollView?.contentView.bounds.origin.x ?? state.contentOffsetX
    }

    func effectiveState() -> TabBarOverflowState {
        var current = state
        current.contentOffsetX = effectiveOffsetX
        return current
    }

    func scrollTo(x: CGFloat, animated: Bool) {
        animationTask?.cancel()
        animationTask = nil
        activeTargetX = nil

        guard let scrollView else { return }
        let clipView = scrollView.contentView
        let documentWidth = scrollView.documentView?.bounds.width ?? state.contentWidth
        let maxX = max(0, documentWidth - clipView.bounds.width)
        let clampedX = min(max(0, x), maxX)
        let startX = clipView.bounds.origin.x

        guard animated, abs(clampedX - startX) > 0.5 else {
            clipView.scroll(to: NSPoint(x: clampedX, y: clipView.bounds.origin.y))
            scrollView.reflectScrolledClipView(clipView)
            return
        }

        activeTargetX = clampedX
        let duration: TimeInterval = 0.20
        let startTime = CACurrentMediaTime()

        animationTask = Task { @MainActor [weak self, weak scrollView] in
            var lastWrittenX = startX
            while !Task.isCancelled {
                guard let self, let scrollView else { return }
                let clipView = scrollView.contentView
                // Yield immediately if the user began a manual trackpad/wheel scroll.
                if abs(clipView.bounds.origin.x - lastWrittenX) > 2.0 {
                    self.activeTargetX = nil
                    return
                }
                let elapsed = CACurrentMediaTime() - startTime
                let progress = min(1.0, max(0.0, elapsed / duration))
                let eased = 1.0 - pow(1.0 - progress, 3.0)
                let nextX = progress >= 1.0 ? clampedX : startX + (clampedX - startX) * eased
                clipView.scroll(to: NSPoint(x: nextX, y: clipView.bounds.origin.y))
                scrollView.reflectScrolledClipView(clipView)
                lastWrittenX = clipView.bounds.origin.x
                if progress >= 1.0 {
                    self.activeTargetX = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            self?.activeTargetX = nil
        }
    }
}

private struct TabBarScrollBridge: NSViewRepresentable {
    let controller: TabBarScrollController

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: BridgeView, context: Context) {
        view.controller = controller
        view.attachScrollView()
    }

    final class BridgeView: NSView {
        weak var controller: TabBarScrollController?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachScrollView()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachScrollView()
        }

        override func layout() {
            super.layout()
            attachScrollView()
        }

        func attachScrollView() {
            if let scrollView = enclosingScrollView {
                controller?.scrollView = scrollView
            }
        }
    }
}

private struct WorkspaceTabBar: View {
    private static let tabMinWidth: CGFloat = 84
    private static let tabMaxWidth: CGFloat = 260
    private static let tabSpacing: CGFloat = 8
    private static let horizontalPadding: CGFloat = 4
    private static let tabTitleFontSize: CGFloat = 12
    private static let tabChromeWidth: CGFloat = 70
    private static let tabTitleSlack: CGFloat = 2

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var overflowEdges = TabBarOverflowEdges()
    @State private var scrollController = TabBarScrollController()

    let model: WorkspaceModel
    let commands: WorkspaceCommandState
    @Binding var splitLayout: PaneLayout?
    let canCreate: Bool
    @Binding var showingNewTerminalMenu: Bool
    let newTerminal: (NewTerminalPreset) -> Void
    let relay: (RemoteSession) -> Void
    let close: (RemoteSession) -> Void
    let closeAll: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            tabs
            Button {
                showingNewTerminalMenu.toggle()
            } label: {
                WorkspaceIcon(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .workspaceButtonHover(isActive: showingNewTerminalMenu)
            .help(L10n.string(.workspaceNewTerminalShortcutHelp))
            .accessibilityLabel(L10n.string(.menuNewTerminal))
            .accessibilityIdentifier("new-terminal-tab")
            .disabled(!canCreate)
            .popover(
                isPresented: $showingNewTerminalMenu,
                attachmentAnchor: .rect(.bounds),
                arrowEdge: .bottom
            ) {
                NewTerminalMenuView { preset in
                    showingNewTerminalMenu = false
                    newTerminal(preset)
                }
                .environment(\.terminalTheme, terminalTheme)
                .preferredColorScheme(terminalTheme.isDark ? .dark : .light)
                .presentationBackground(WorkspaceChrome.surface(for: terminalTheme))
            }
            Button { commands.send(.palette) } label: {
                WorkspaceIcon(systemName: "command").frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .workspaceButtonHover()
            .accessibilityLabel(L10n.string(.commandPalette))
            .help(L10n.string(.commandPalette))
            .accessibilityIdentifier("workspace-palette")
            Button(action: closeAll) {
                WorkspaceIcon(systemName: "xmark.square")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .workspaceButtonHover()
            .help(L10n.string(.workspaceCloseAllTabs))
            .accessibilityLabel(L10n.string(.workspaceCloseAllTabs))
            .accessibilityIdentifier("close-all-terminal-tabs")
            .disabled(model.terminalTabs.isEmpty || model.isSaving)
        }
    }

    // Represent each split group once. The active pane supplies its title and actions.
    private var displayedTabs: [RemoteSession] {
        let sessions = model.terminalTabs
        var hidden = Set<String>()
        for tab in model.selectedWorkspace?.tabs ?? [] where tab.id != model.selectedTabID {
            if let nodes = model.document.paneLayouts?["tab/" + tab.id], let tree = PaneLayout.decodeNodes(nodes) {
                hidden.formUnion(tree.sessions.dropFirst())
            }
        }
        if let tree = splitLayout {
            let representative = tree.sessions.first(where: { $0 == model.selectedSessionID }) ?? tree.sessions.first
            hidden.formUnion(tree.sessions.filter { $0 != representative })
        }
        return sessions.filter { !hidden.contains($0.id) }
    }

    private var tabs: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: Self.tabSpacing) {
                    ForEach(displayedTabs) { session in
                        let title = tabTitle(session)
                        let agent = TerminalAgentIdentity(rawIdentifier: session.agent)
                        WorkspaceTerminalTab(
                            title: title,
                            agent: agent,
                            tooltip: tabTooltip(session, title: title, agent: agent),
                            selected: model.selectedSessionID == session.id,
                            canClose: !model.isSaving,
                            width: tabWidth(for: title),
                            select: {
                                model.selectedSessionID = session.id
                                if let tab = model.selectedWorkspace?.tabs.first(where: { $0.sessionIds.contains(session.id) }) {
                                    model.selectedTabID = tab.id
                                }
                            },
                            close: { close(session) }
                        )
                        .draggable("tentacle-pane/" + session.id)
                        .contextMenu {
                            if let current = model.selectedSessionID, current != session.id,
                               model.scopedPaneIDs.contains(session.id) {
                                Button(L10n.string(.paneJoin)) {
                                    let base = splitLayout.flatMap { $0.sessions.contains(current) ? $0 : nil } ?? .pane(current)
                                    splitLayout = base.inserting(session.id, nextTo: current, axis: .horizontal)
                                    model.selectedSessionID = session.id
                                }
                            }
                            if let hostID = model.selectedHostID, model.supportsSessionRelay(for: hostID) != false {
                                Button(L10n.string(.relayActionTitle)) { relay(session) }
                                Divider()
                            }
                            Button(L10n.string(.menuCloseTerminal), role: .destructive) { close(session) }
                        }
                        .id(session.id)
                        .accessibilityIdentifier("terminal-tab-" + session.id)
                    }
                }
                .padding(.horizontal, Self.horizontalPadding)
                .background {
                    TabBarScrollBridge(controller: scrollController)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .scrollIndicators(.never)
            .onScrollGeometryChange(for: TabBarOverflowState.self) { geometry in
                TabBarOverflowState(
                    contentOffsetX: geometry.contentOffset.x,
                    contentWidth: geometry.contentSize.width,
                    containerWidth: geometry.containerSize.width,
                    leadingInset: geometry.contentInsets.leading,
                    trailingInset: geometry.contentInsets.trailing
                )
            } action: { _, newState in
                scrollController.state = newState
                refreshOverflowEdges()
            }
            .mask {
                TabBarEdgeFadeMask(
                    hasLeading: overflowEdges.hasLeading,
                    hasTrailing: overflowEdges.hasTrailing
                )
            }
            .task(id: displayedTabs.first(where: { $0.id == model.selectedSessionID })?.id) {
                await revealSelectedTab(proxy: scroll)
                refreshOverflowEdges()
            }
            .onChange(of: displayedTabs.map(\.id)) { _, _ in
                refreshOverflowEdges()
            }
        }
        .overlay(alignment: .leading) {
            if overflowEdges.hasLeading {
                TabBarOverflowButton(
                    direction: .leading,
                    highlightsActiveTab: overflowEdges.selectedOffscreenDirection == .leading,
                    action: { scrollTabs(.leading) }
                )
                .padding(.leading, 2)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .trailing) {
            if overflowEdges.hasTrailing {
                TabBarOverflowButton(
                    direction: .trailing,
                    highlightsActiveTab: overflowEdges.selectedOffscreenDirection == .trailing,
                    action: { scrollTabs(.trailing) }
                )
                .padding(.trailing, 2)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: reduceMotion ? 0.08 : 0.16), value: overflowEdges)
        .frame(height: 28)
    }

    private func refreshOverflowEdges() {
        let sessions = displayedTabs
        let widths = sessions.map { tabWidth(for: tabTitle($0)) }
        let selectedIndex = model.selectedSessionID.flatMap { id in
            sessions.firstIndex(where: { $0.id == id })
        }
        let next = scrollController.state.edges(
            selectedIndex: selectedIndex,
            widths: widths,
            spacing: Self.tabSpacing,
            horizontalPadding: Self.horizontalPadding
        )
        if overflowEdges != next {
            overflowEdges = next
        }
    }

    private func scrollTabs(_ direction: TabBarScrollDirection) {
        let widths = displayedTabs.map { tabWidth(for: tabTitle($0)) }
        let targetX = scrollController.effectiveState().stepTargetX(
            direction: direction,
            tabStep: TabBarOverflowState.averageTabStep(widths: widths, spacing: Self.tabSpacing)
        )
        scrollController.scrollTo(x: targetX, animated: !reduceMotion)
    }

    private func revealSelectedTab(proxy: ScrollViewProxy) async {
        let sessions = displayedTabs
        guard let id = model.selectedSessionID,
              let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let widths = sessions.map { tabWidth(for: tabTitle($0)) }
        let expected = TabBarOverflowState.expectedContentWidth(
            widths: widths, spacing: Self.tabSpacing, horizontalPadding: Self.horizontalPadding
        )
        // On restore the selection precedes the catalog. On insertion it
        // precedes AppKit's document resize. Never clamp to the old width.
        for _ in 0..<12 {
            guard !Task.isCancelled, id == model.selectedSessionID else { return }
            if let view = scrollController.scrollView, let document = view.documentView,
               view.contentView.bounds.width > 0, document.bounds.width >= expected - 1 {
                var state = scrollController.effectiveState()
                state.containerWidth = view.contentView.bounds.width
                state.contentWidth = document.bounds.width
                if let x = state.targetXToRevealTab(
                    at: index, widths: widths, spacing: Self.tabSpacing, horizontalPadding: Self.horizontalPadding
                ) {
                    scrollController.scrollTo(x: x, animated: !reduceMotion)
                }
                return
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
        if !Task.isCancelled, id == model.selectedSessionID { proxy.scrollTo(id) }
    }

    private func tabWidth(for title: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: Self.tabTitleFontSize, weight: .semibold)
        let titleWidth = (title as NSString).size(withAttributes: [.font: font]).width
        let width = ceil(titleWidth) + Self.tabChromeWidth + Self.tabTitleSlack
        return min(Self.tabMaxWidth, max(Self.tabMinWidth, width))
    }

    private func tabTitle(_ session: RemoteSession) -> String {
        TerminalTabTitle.resolve(session: session, workspace: model.selectedWorkspace)
    }
    private func tabTooltip(_ session: RemoteSession, title: String, agent: TerminalAgentIdentity?) -> String {
        let detail = SidebarTerminalMetadata.tooltip(
            path: session.cwd,
            gitBranch: session.gitBranch,
            hostLabel: model.selectedConnection?.localizedDisplayLabel,
            workspaceName: TerminalTabTitle.folderName(from: session.cwd) == title ? nil : title,
            agentName: agent?.displayName,
            tokenUsage: session.tokenUsage,
            lastOutputAt: session.lastOutputAt
        )
        return detail.isEmpty ? title : detail
    }
}

private struct TabBarEdgeFadeMask: View {
    let hasLeading: Bool
    let hasTrailing: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            if width > 1 {
                let clearInset = min(28, width * 0.12) / width
                let fadeEnd = min(68, width * 0.30) / width
                let leadingAlpha: Double = hasLeading ? 0 : 1
                let trailingAlpha: Double = hasTrailing ? 0 : 1
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(leadingAlpha), location: 0),
                        .init(color: .black.opacity(leadingAlpha), location: clearInset),
                        .init(color: .black, location: fadeEnd),
                        .init(color: .black, location: 1 - fadeEnd),
                        .init(color: .black.opacity(trailingAlpha), location: 1 - clearInset),
                        .init(color: .black.opacity(trailingAlpha), location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            } else {
                Color.black
            }
        }
    }
}

private struct TabBarOverflowButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var hovered = false

    let direction: TabBarScrollDirection
    let highlightsActiveTab: Bool
    let action: () -> Void

    private var fillColor: Color {
        if colorScheme == .dark {
            return hovered
                ? WorkspaceChrome.surface(for: terminalTheme)
                : WorkspaceChrome.canvas(for: terminalTheme).opacity(0.92)
        }
        return WorkspaceChrome.surface(for: terminalTheme).opacity(hovered ? 1.0 : 0.96)
    }

    private var borderColor: Color {
        if highlightsActiveTab {
            return WorkspaceChrome.focus(for: terminalTheme).opacity(hovered ? 0.85 : 0.65)
        }
        return WorkspaceChrome.foreground(for: terminalTheme).opacity(
            colorScheme == .dark ? (hovered ? 0.30 : 0.20) : (hovered ? 0.22 : 0.13)
        )
    }

    private var iconColor: Color {
        if hovered || highlightsActiveTab {
            return WorkspaceChrome.focus(for: terminalTheme)
        }
        return WorkspaceChrome.focus(for: terminalTheme).opacity(0.85)
    }

    private var labelKey: L10nKey {
        direction == .leading ? .workspaceScrollTabsLeft : .workspaceScrollTabsRight
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(fillColor)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
                Image(systemName: direction == .leading ? "chevron.left" : "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(iconColor)
            }
            .frame(width: 24, height: 24)
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.40 : 0.11),
                radius: 4,
                x: 0,
                y: 1
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(L10n.string(labelKey))
        .accessibilityLabel(L10n.string(labelKey))
        .accessibilityIdentifier(direction == .leading ? "terminal-tabs-scroll-left" : "terminal-tabs-scroll-right")
    }
}

private struct WorkspaceTerminalTab: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var hovered = false
    @State private var closeHovered = false
    let title: String
    let agent: TerminalAgentIdentity?
    let tooltip: String
    let selected: Bool
    let canClose: Bool
    let width: CGFloat
    let select: () -> Void
    let close: () -> Void

    private var accent: Color {
        WorkspaceChrome.focus(for: terminalTheme)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 8) {
                    if let agent {
                        TerminalAgentIconView(identity: agent, selected: selected)
                    } else {
                        Image(systemName: "terminal")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(selected ? accent : WorkspaceChrome.foreground(for: terminalTheme).opacity(0.65))
                    }
                    Text(title)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme).opacity(selected ? 1 : 0.75))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(tooltip)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme).opacity(closeHovered ? 1 : selected || hovered ? 0.7 : 0.45))
                    .frame(width: 22, height: 22)
                    .background(closeHovered ? WorkspaceChrome.foreground(for: terminalTheme).opacity(0.10) : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .onHover { closeHovered = $0 }
            .disabled(!canClose)
            .help(L10n.string(.workspaceCloseTerminalTooltip))
            .accessibilityLabel(L10n.string(.workspaceCloseTerminalAccessibility, title))
            .padding(.horizontal, 6)
        }
        .buttonStyle(.plain)
        .frame(width: width, height: 28)
        .background(selected ? accent.opacity(colorScheme == .dark ? 0.18 : 0.10)
                    : Color.primary.opacity(hovered ? 0.055 : 0),
                    in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(selected ? accent.opacity(0.5) : .clear, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .onHover { hovered = $0 }
    }
}

private struct WorkspaceToolbar: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let model: WorkspaceModel
    let commands: WorkspaceCommandState
    let localBusy: Bool
    let canCreateTerminal: Bool
    let relayStore: SessionRelayStore
    @Binding var showingAttentionInbox: Bool
    let edit: (String) -> Void
    let create: (NewTerminalPreset) -> Void
    let refresh: () -> Void
    let history: () -> Void
    let diffReview: () -> Void
    let relay: () -> Void
    let launchPlaybook: () -> Void
    let quickReview: () -> Void
    let detachWorktree: () -> Void
    let jumpToSession: (String, String) -> Void
    @Binding var compactSidebar: Bool
    @Binding var columns: NavigationSplitViewVisibility
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 4) {
                if columns == .detailOnly {
                    SettingsLink {
                        Label { Text(L10n.string(.commonSettings)) } icon: { WorkspaceIcon(systemName: "gearshape") }
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .contentShape(Rectangle())
                    }
                    .workspaceButtonHover()
                    .help(L10n.string(.commonSettings))
                    .accessibilityIdentifier("settings-entry")
                }
                Spacer(minLength: 0)
                Button { edit("quick-tab") } label: {
                    WorkspaceIcon(systemName: "plus")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .workspaceButtonHover()
                .help(L10n.string(.workspaceNewTabShortcutHelp))
                .accessibilityLabel(L10n.string(.menuNewTab))
                .disabled(model.selectedWorkspace == nil || !model.workspaceSupported || model.isSaving)
                toolbarActions
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .frame(height: 34)
        }
        .background(WorkspaceChrome.canvas(for: terminalTheme))
    }
    private var toolbarActions: some View {
        HStack(spacing: 4) {
            Menu {
                Button(L10n.string(.menuSearchTerminal)) { commands.send(.search) }
                Button(L10n.string(.commonRename)) { commands.send(.rename) }
                Button(L10n.string(.menuReconnect)) { commands.send(.reconnect) }
                Button(L10n.string(.menuHistory)) { commands.send(.history) }
                Button(L10n.string(.previewMenuLinksFiles)) { commands.send(.previewLinks) }
                Button(L10n.string(.menuCloseTerminal), role: .destructive) { commands.send(.close) }
            } label: {
                WorkspaceIcon(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .workspaceButtonHover()
            .help(L10n.string(.workspaceTerminalActions))
            .accessibilityLabel(L10n.string(.workspaceTerminalActions))
            .disabled(model.selectedSessionID == nil)
            Menu {
                Toggle(L10n.string(.settingsWorkspaceCompactSidebar), isOn: $compactSidebar)
                Button(L10n.string(columns == .detailOnly ? .sidebarExpandSidebar : .sidebarHideSidebar)) { columns = columns == .detailOnly ? .all : .detailOnly }
            } label: {
                WorkspaceIcon(systemName: "rectangle.3.group")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .workspaceButtonHover()
            .help(L10n.string(.workspaceLayoutDisplay))
            .accessibilityLabel(L10n.string(.workspaceLayoutDisplay))
            // Reserve the busy slot so creating/refreshing never shifts the actions or tabs.
            Color.clear.frame(width: 16, height: 16)
                .overlay {
                    if localBusy || (model.isLoading && !model.hasLoadedSessions) || model.isSaving { ProgressView().controlSize(.mini) }
                }
                .accessibilityHidden(true)
            let openAttentionCount = relayStore.totalOpenAttentionCount
            let badgeColor = terminalTheme.ansi.indices.contains(3) ? terminalTheme.symbolColor(terminalTheme.ansi[3]) : terminalTheme.accent
            Button {
                showingAttentionInbox.toggle()
            } label: {
                ZStack(alignment: .topTrailing) {
                    WorkspaceIcon(systemName: openAttentionCount > 0 ? "bell.badge.fill" : "bell")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                    if openAttentionCount > 0 {
                        Text("\(min(openAttentionCount, 99))")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(TerminalTheme.labelColor(on: badgeColor).swiftUIColor)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 1)
                            .background(badgeColor.swiftUIColor, in: Capsule())
                            .offset(x: 2, y: -1)
                    }
                }
            }
            .workspaceButtonHover(isActive: showingAttentionInbox)
            .help(L10n.string(.multiAgentAttentionInbox))
            .accessibilityLabel(L10n.string(.multiAgentAttentionInbox))
            .popover(isPresented: $showingAttentionInbox, arrowEdge: .top) {
                AttentionInboxPopover(
                    model: model,
                    relayStore: relayStore,
                    onJumpToSession: jumpToSession,
                    onDismissPopover: { showingAttentionInbox = false }
                )
            }

            if let hostID = model.selectedHostID, model.supportsSessionDiff(for: hostID) != false, model.selectedSessionID != nil {
                Button(action: diffReview) {
                    WorkspaceIcon(systemName: "doc.text.magnifyingglass")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .workspaceButtonHover()
                .help(L10n.string(.multiAgentDiffTitle))
                .accessibilityLabel(L10n.string(.multiAgentDiffTitle))
            }

            if let hostID = model.selectedHostID, model.supportsSessionRelay(for: hostID) != false, model.selectedSessionID != nil {
                Menu {
                    Button(L10n.string(.multiAgentQuickReview)) { quickReview() }
                    Button(L10n.string(.multiAgentPlaybooksLaunch)) { launchPlaybook() }
                    if model.supportsGitWorktree(for: hostID) != false {
                        Button(L10n.string(.multiAgentQuickDetachWorktree)) { detachWorktree() }
                    }
                    Divider()
                    Button(L10n.string(.relayActionTitle)) { relay() }
                } label: {
                    WorkspaceIcon(systemName: "arrow.triangle.branch")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .workspaceButtonHover()
                .help(L10n.string(.multiAgentTitle))
                .accessibilityLabel(L10n.string(.relayActionTitle))
                .accessibilityIdentifier("relay-task-button")
            }
            if let hostID = model.selectedHostID, model.supportsAgentSessionCatalog(for: hostID) != false {
                Button(action: history) {
                    WorkspaceIcon(systemName: "clock.arrow.circlepath")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .workspaceButtonHover()
                .help(L10n.string(.agentHistoryTitle))
                .accessibilityLabel(L10n.string(.agentHistoryTitle))
            }
            Button(action: refresh) {
                WorkspaceIcon(systemName: "arrow.clockwise")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .workspaceButtonHover()
            .help(L10n.string(.workspaceRefresh))
            .accessibilityLabel(L10n.string(.workspaceRefresh))
            Menu {
                Button(L10n.string(.workspaceOpenShell)) { create(.terminal) }
                Divider()
                Section(L10n.string(.workspaceNewTerminalAgentsSection)) {
                    ForEach(NewTerminalPreset.agentPresets) { preset in
                        if let agent = preset.agent {
                            Button(L10n.string(.workspaceNewTerminalAgentAccessibility, agent.displayName)) {
                                create(preset)
                            }
                        }
                    }
                }
                Divider()
                Section(L10n.string(.multiAgentPlaybooksSection)) {
                    Button(L10n.string(.multiAgentPlaybooksLaunch)) { launchPlaybook() }
                        .disabled(!model.hasLoadedSessions)
                }
                Divider()
                Button(L10n.string(.workspaceCustomTerminalEllipsis)) { edit("custom-terminal") }
                    .disabled(!model.hasLoadedSessions)
            } label: {
                WorkspaceIcon(systemName: "plus.rectangle")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .workspaceButtonHover()
            .help(L10n.string(.workspaceNewTerminalShortcutHelp))
            .accessibilityLabel(L10n.string(.menuNewTerminal))
            .disabled(!canCreateTerminal)
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct MacWorkspaceSurface: View {
    @GestureState private var swapTarget: String?
    @Environment(\.terminalTheme) private var terminalTheme
    let model: WorkspaceModel
    let commands: WorkspaceCommandState
    let connection: HostConnection
    let localBusy: Bool
    let terminals: WorkspaceTerminalStore
    let relayStore: SessionRelayStore
    @Binding var splitLayout: PaneLayout?
    @Binding var zoomedSessionID: String?
    @Binding var showingRunInspector: Bool
    let onInspectHandoff: (HandoffPacket) -> Void
    let onOpenDiff: (RemoteSession) -> Void
    let onDetachWorktree: () -> Void
    let close: (RemoteSession) -> Void
    let rename: (RemoteSession) -> Void
    let create: (String) -> Void
    private var sessions: [RemoteSession] { model.terminalTabs }
    private var focused: RemoteSession? { sessions.first { $0.id == model.selectedSessionID } ?? sessions.first }
    private var isBootstrapping: Bool {
        (connection.isLocal && localBusy) || (model.isLoading && !model.hasLoadedSessions)
    }
    private var activeSplitTree: PaneLayout? {
        guard zoomedSessionID == nil, let tree = splitLayout else { return nil }
        let liveIDs = Set(sessions.map(\.id))
        return tree.visibleSplit(focused: focused?.id, live: liveIDs)
    }
    var body: some View {
        let activeRun = focused.flatMap { relayStore.activeRun(hostID: connection.id, sessionID: $0.id) }
        let activeWorktree = focused.flatMap { relayStore.worktree(hostID: connection.id, sessionID: $0.id) }
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let session = focused {
                    OrchestrationPillBar(
                        connection: connection,
                        run: activeRun,
                        worktree: activeWorktree,
                        activeSessionID: session.id,
                        relayStore: relayStore,
                        showingInspector: showingRunInspector,
                        onSelectSession: { sid, splitSide in
                            if splitSide, sid != session.id {
                                let base = splitLayout ?? .pane(session.id)
                                splitLayout = base.inserting(sid, nextTo: session.id, axis: .horizontal)
                                zoomedSessionID = nil
                            }
                            model.focus(hostID: connection.id, sessionID: sid)
                        },
                        onSplitAllRunNodes: { run in
                            let ids = run.nodes.compactMap(\.sessionId).filter { !$0.isEmpty }
                            guard ids.count >= 2 else { return }
                            var tree = PaneLayout.pane(ids[0])
                            for sid in ids.dropFirst() {
                                tree = tree.inserting(sid, nextTo: tree.sessions.last ?? ids[0], axis: .horizontal)
                            }
                            splitLayout = tree
                            zoomedSessionID = nil
                        },
                        onToggleInspector: { showingRunInspector.toggle() },
                        onOpenDiff: { onOpenDiff(session) },
                        onDetachWorktree: onDetachWorktree
                    )
                }

                Group {
                    if let tree = activeSplitTree {
                        GeometryReader { geo in
                            let layout = tree.geometry(in: CGRect(origin: .zero, size: geo.size), gap: 6)
                            ZStack(alignment: .topLeading) {
                                ForEach(layout.panes) { placement in
                                    if let session = sessions.first(where: { $0.id == placement.id }) {
                                        let isFocused = session.id == focused?.id
                                        let severity = isFocused ? .none : relayStore.notificationSeverity(hostID: connection.id, sessionID: session.id)
                                        VStack(spacing: 0) {
                                            splitPaneHeader(session: session, isFocused: isFocused, severity: severity)
                                                .simultaneousGesture(paneSwapGesture(from: session.id, panes: layout.panes))
                                            MacTerminalPane(commands: commands, connection: connection, session: session, workspace: model, terminals: terminals,
                                                            relayStore: relayStore, onInspectHandoff: onInspectHandoff,
                                                            close: { close(session) }, rename: { rename(session) }, create: create)
                                                .id(session.id)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(paneBorderColor(isFocused: isFocused, severity: severity), lineWidth: paneBorderWidth(isFocused: isFocused, severity: severity))
                                                .allowsHitTesting(false)
                                        }
                                        .frame(width: placement.rect.width, height: placement.rect.height)
                                        .overlay {
                                            if swapTarget == session.id {
                                                RoundedRectangle(cornerRadius: 6)
                                                    .strokeBorder(WorkspaceChrome.focus(for: terminalTheme), lineWidth: 3)
                                                    .allowsHitTesting(false)
                                            }
                                        }
                                        .dropDestination(for: String.self) { items, _ in
                                            guard let item = items.first, item.hasPrefix("tentacle-pane/") else { return false }
                                            let id = String(item.dropFirst("tentacle-pane/".count))
                                            guard id != session.id, model.scopedPaneIDs.contains(id) else { return false }
                                            splitLayout = tree.sessions.contains(id)
                                                ? tree.swapping(id, session.id)
                                                : tree.inserting(id, nextTo: session.id, axis: .horizontal)
                                            model.selectedSessionID = id
                                            return true
                                        }
                                        .position(x: placement.rect.midX, y: placement.rect.midY)
                                    }
                                }
                                ForEach(layout.dividers) { divider in
                                    PaneDividerHandle(divider: divider) { ratio in
                                        splitLayout = tree.resizing(divider.id, ratio: ratio)
                                    }
                                }
                            }
                            .coordinateSpace(name: "pane-area")
                        }
                        .padding(6)
                    } else if let session = focused {
                        MacTerminalPane(commands: commands, connection: connection, session: session, workspace: model, terminals: terminals,
                                        relayStore: relayStore, onInspectHandoff: onInspectHandoff,
                                        close: { close(session) }, rename: { rename(session) }, create: create)
                            .id(session.id)
                    } else if isBootstrapping {
                        VStack(spacing: 12) {
                            ProgressView().controlSize(.regular)
                            Text(L10n.string(connection.isLocal ? .sidebarOpeningLocal : .connectStatusConnecting))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView {
                            Label(L10n.string(.menuNewTerminal), systemImage: "terminal")
                        } actions: {
                            Button(L10n.string(.workspaceOpenShell)) { create(model.selectedWorkspace?.cwd ?? "") }
                                .buttonStyle(TerminalPrimaryButtonStyle())
                                .disabled(model.isSaving || (!connection.isLocal && !model.hasLoadedSessions))
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if showingRunInspector, let activeRun {
                RunInspectorDrawer(
                    connection: connection,
                    run: activeRun,
                    relayStore: relayStore,
                    onSelectSession: { sid in model.focus(hostID: connection.id, sessionID: sid) },
                    onClose: { showingRunInspector = false }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
        .onChange(of: focused?.id, initial: true) { _, id in
            // The first render has no tabs until the device's catalog arrives.
            // Do not persist that placeholder over the last focused pane.
            guard model.hasLoadedSessions, let id else { return }
            if model.selectedSessionID != id { model.selectedSessionID = id }
        }
        .onChange(of: commands.sequence) { _, _ in
            switch commands.action {
            case .previousTerminal: focus(offset: -1)
            case .nextTerminal: focus(offset: 1)
            default: break
            }
        }
    }

    // Keep header drags inside the pane grid. Passing a string through AppKit
    // drag and drop lets the embedded terminal intercept the drop as text.
    private func paneSwapGesture(from source: String, panes: [PaneLayout.Placement]) -> some Gesture {
        func target(at location: CGPoint) -> String? {
            panes.first { $0.id != source && $0.rect.contains(location) }?.id
        }
        return DragGesture(minimumDistance: 5, coordinateSpace: .named("pane-area"))
            .updating($swapTarget) { value, state, _ in
                state = target(at: value.location)
            }
            .onEnded { value in
                guard let destination = target(at: value.location), let tree = activeSplitTree,
                      tree.sessions.contains(source), tree.sessions.contains(destination) else { return }
                splitLayout = tree.swapping(source, destination)
                model.selectedSessionID = source
            }
    }

    @ViewBuilder
    private func splitPaneHeader(session: RemoteSession, isFocused: Bool, severity: SessionRelayStore.PaneNotificationSeverity) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(paneIndicatorColor(isFocused: isFocused, severity: severity))
                .frame(width: 6, height: 6)
            Text(TerminalTabTitle.resolve(session: session, workspace: model.selectedWorkspace))
                .font(.system(size: 11, weight: isFocused ? .semibold : .regular, design: .monospaced))
                .lineLimit(1)
            if let branch = session.gitBranch, !branch.isEmpty {
                Text(branch)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                zoomedSessionID = (zoomedSessionID == session.id) ? nil : session.id
                model.selectedSessionID = session.id
            } label: {
                WorkspaceIcon(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string(.multiAgentSplitZoom))
            .help(L10n.string(.multiAgentSplitZoom))

            Button {
                if let tree = splitLayout {
                    let remaining = Set(tree.sessions.filter { $0 != session.id })
                    splitLayout = remaining.count <= 1 ? nil : tree.retaining(remaining)
                    if let next = tree.neighbor(of: session.id, offset: 1), model.selectedSessionID == session.id {
                        model.selectedSessionID = next
                    }
                }
            } label: {
                WorkspaceIcon(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string(.multiAgentSplitClose))
            .help(L10n.string(.multiAgentSplitClose))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme))
        .background(isFocused ? WorkspaceChrome.selection(for: terminalTheme) : WorkspaceChrome.surface(for: terminalTheme))
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedSessionID = session.id
        }
    }

    private func paneBorderColor(isFocused: Bool, severity: SessionRelayStore.PaneNotificationSeverity) -> Color {
        switch severity {
        case .error: return WorkspaceChrome.destructive(for: terminalTheme)
        case .waiting: return WorkspaceChrome.warning(for: terminalTheme)
        case .completed: return WorkspaceChrome.positive(for: terminalTheme)
        case .none: return isFocused ? WorkspaceChrome.focus(for: terminalTheme).opacity(0.65) : WorkspaceChrome.border(for: terminalTheme)
        }
    }

    private func paneBorderWidth(isFocused: Bool, severity: SessionRelayStore.PaneNotificationSeverity) -> CGFloat {
        severity != .none ? 1.75 : (isFocused ? 1.25 : 0.75)
    }

    private func paneIndicatorColor(isFocused: Bool, severity: SessionRelayStore.PaneNotificationSeverity) -> Color {
        switch severity {
        case .error: return WorkspaceChrome.destructive(for: terminalTheme)
        case .waiting: return WorkspaceChrome.warning(for: terminalTheme)
        case .completed: return WorkspaceChrome.positive(for: terminalTheme)
        case .none: return isFocused ? WorkspaceChrome.focus(for: terminalTheme) : .secondary.opacity(0.5)
        }
    }

    private func focus(offset: Int) {
        guard let focused, let index = sessions.firstIndex(where: { $0.id == focused.id }) else { return }
        let session = sessions[(index + offset + sessions.count) % sessions.count]
        model.selectedSessionID = session.id
        if let tab = model.selectedWorkspace?.tabs.first(where: { $0.sessionIds.contains(session.id) }) { model.selectedTabID = tab.id }
    }
}

private struct PaneDividerHandle: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let divider: PaneLayout.Divider
    let resize: (Double) -> Void
    @State private var offset: CGFloat = 0
    @State private var hovering = false

    var body: some View {
        let horizontal = divider.axis == .horizontal
        let area = divider.area
        let length = max(1, horizontal ? area.width - divider.rect.width : area.height - divider.rect.height)
        Rectangle()
            .fill(hovering || offset != 0 ? WorkspaceChrome.focus(for: terminalTheme).opacity(0.6) : .clear)
            .frame(width: divider.rect.width, height: divider.rect.height)
            .contentShape(Rectangle())
            .position(x: divider.rect.midX + (horizontal ? offset : 0), y: divider.rect.midY + (horizontal ? 0 : offset))
            .onHover { hovering = $0 }
            .onTapGesture(count: 2) { resize(0.5) }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("pane-area"))
                .onChanged { drag in
                    let delta = horizontal ? drag.translation.width : drag.translation.height
                    offset = min((0.85 - divider.ratio) * length, max((0.15 - divider.ratio) * length, delta))
                }
                .onEnded { drag in
                    let delta = horizontal ? drag.translation.width : drag.translation.height
                    offset = 0
                    resize(divider.ratio + delta / length)
                })
            .accessibilityLabel(L10n.string(horizontal ? .multiAgentSplitHorizontal : .multiAgentSplitVertical))
            .accessibilityAdjustableAction { direction in resize(divider.ratio + (direction == .increment ? 0.05 : -0.05)) }
    }
}

private struct MacTerminalPane: View {
    @Environment(\.terminalTheme) private var terminalTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let commands: WorkspaceCommandState
    let connection: HostConnection
    let session: RemoteSession
    let workspace: WorkspaceModel
    let relayStore: SessionRelayStore
    let onInspectHandoff: (HandoffPacket) -> Void
    let close: () -> Void
    let rename: () -> Void
    let create: (String) -> Void
    private let entry: WorkspaceTerminalStore.Entry
    private var model: TerminalModel { entry.model }
    private var focused: Bool { workspace.selectedSessionID == session.id }
    private var isSessionLost: Bool { session.state.lowercased() == "lost" || model.statusKind.isLost }
    @State private var query = ""
    @State private var searching = false
    @State private var history: String?
    @State private var previewSheet: MacPreviewSheet?
    @State private var pendingPreview: TerminalPreviewRequest?
    @State private var scrollState: TerminalScrollToBottomState
    @State private var relayActionBusy = false
    init(commands: WorkspaceCommandState, connection: HostConnection, session: RemoteSession, workspace: WorkspaceModel, terminals: WorkspaceTerminalStore, relayStore: SessionRelayStore, onInspectHandoff: @escaping (HandoffPacket) -> Void, close: @escaping () -> Void, rename: @escaping () -> Void, create: @escaping (String) -> Void) {
        self.commands = commands
        self.connection = connection; self.session = session; self.workspace = workspace; self.relayStore = relayStore; self.onInspectHandoff = onInspectHandoff; self.close = close; self.rename = rename; self.create = create
        let resolvedEntry = terminals.entry(
            connection: connection,
            sessionID: session.id,
            supportsTerminalReplies: workspace.supportsTerminalReplies(for: connection.id),
            onMetadataChanged: { [weak workspace] cwd, gitBranch, agent in
                workspace?.updateSessionMetadata(
                    hostID: connection.id,
                    sessionID: session.id,
                    cwd: cwd,
                    gitBranch: gitBranch,
                    agent: agent
                )
            },
            onTokenUsageChanged: { [weak workspace] tokenUsage in
                workspace?.updateSessionTokenUsage(
                    hostID: connection.id,
                    sessionID: session.id,
                    tokenUsage: tokenUsage
                )
            }
        )
        entry = resolvedEntry
        _scrollState = State(initialValue: resolvedEntry.surface.scrollState)
    }
    var body: some View {
        VStack(spacing: 0) {
            if let activeHandoff = relayStore.activeBannerHandoff(hostID: connection.id, sessionID: session.id) {
                RelayBannerView(
                    handoff: activeHandoff,
                    isSourceSession: activeHandoff.source.sessionId == session.id && activeHandoff.target.sessionId != session.id,
                    busy: relayActionBusy,
                    onDeliverNow: {
                        relayActionBusy = true
                        Task {
                            _ = try? await relayStore.deliverHandoff(connection: connection, id: activeHandoff.id, force: true)
                            relayActionBusy = false
                        }
                    },
                    onInspect: { onInspectHandoff(activeHandoff) },
                    onComplete: {
                        relayActionBusy = true
                        Task {
                            _ = try? await relayStore.updateHandoffStatus(connection: connection, id: activeHandoff.id, action: "complete", sessionID: session.id)
                            relayActionBusy = false
                        }
                    },
                    onCancel: {
                        relayActionBusy = true
                        Task {
                            _ = try? await relayStore.updateHandoffStatus(connection: connection, id: activeHandoff.id, action: "cancel", sessionID: session.id)
                            relayActionBusy = false
                        }
                    }
                )
            }
            if let name = model.resumeAgentName, model.isConnected {
                HStack(spacing: 10) {
                    Label(name, systemImage: "arrow.counterclockwise")
                    Spacer()
                    Button(L10n.string(.workspaceOpenShell)) { model.resolveResume(continueAgent: false) }
                    Button(L10n.string(.agentHistoryResume)) { model.resolveResume(continueAgent: true) }
                        .buttonStyle(TerminalPrimaryButtonStyle())
                }
                .font(.callout)
                .padding(8)
                .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme))
                .background(WorkspaceChrome.surface(for: terminalTheme))
            }
            MacTerminalView(surface: entry.surface, acceptsInput: focused && (model.isConnected || model.statusKind == .connecting), focus: {
                workspace.selectedSessionID = session.id
                model.reclaimViewport()
            }, onPreview: { request in
                previewSheet = .preview(request)
            })
                .id(ObjectIdentifier(entry.surface))
                .padding(.top, 4)
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
            .onChange(of: session.title, initial: true) { _, value in model.sessionLabel = value }
            .onChange(of: focused, initial: true) { _, isFocused in
                model.isFocused = isFocused
                model.onInputRejected = { [weak workspace] in workspace?.error = $0 }
                model.onSessionAlert = { [weak owner = workspace, connection, session] kind, title, body in
                    guard !NSApp.isActive || owner?.selectedSessionID != session.id else { return }
                    TerminalNotificationRouter.shared.postTerminalAlert(
                        hostID: connection.id,
                        sessionID: session.id,
                        sessionTitle: session.title.isEmpty ? session.cwd : session.title,
                        kind: kind,
                        title: title,
                        body: body
                    )
                }
                if isFocused && NSApp.isActive && !model.isParkedForMobile {
                    model.reclaimViewport()
                }
            }
            .onChange(of: model.layoutDriver, initial: true) { _, driver in
                entry.surface.updateDesktopGridParking(driver: driver, remoteSize: model.remoteSize)
            }
            .onChange(of: model.remoteSize?.cols) { _, _ in
                entry.surface.updateDesktopGridParking(driver: model.layoutDriver, remoteSize: model.remoteSize)
            }
            .onChange(of: model.remoteSize?.rows) { _, _ in
                entry.surface.updateDesktopGridParking(driver: model.layoutDriver, remoteSize: model.remoteSize)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if focused && !model.isParkedForMobile {
                    model.reclaimViewport()
                }
            }
        .overlay(alignment: .topTrailing) {
            VStack(alignment: .trailing, spacing: 8) {
                if searching {
                    MacTerminalSearchBar(
                        query: $query,
                        previous: { _ = model.search?(query, false) },
                        next: { _ = model.search?(query, true) },
                        close: { query = ""; _ = model.search?("", true); searching = false }
                    )
                }
                if model.isParkedForMobile, let remote = model.remoteSize {
                    HStack(spacing: 8) {
                        Image(systemName: "iphone")
                            .font(.caption.weight(.semibold))
                        Text("\(model.mobileDriverDeviceName) (\(remote.cols)×\(remote.rows))")
                            .font(.caption.monospacedDigit())
                        Button(L10n.string(.terminalMobileRestoreWidth)) {
                            model.reclaimViewport()
                        }
                        .buttonStyle(TerminalPrimaryButtonStyle())
                        .controlSize(.mini)
                    }
                    .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(WorkspaceChrome.surface(for: terminalTheme), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
                    }
                }
            }
            .padding(12)
        }
        .overlay(alignment: .bottomLeading) {
            if isSessionLost {
                HStack(spacing: 8) {
                    Text(model.statusKind.isLost ? model.status : L10n.string(.errorTerminalSessionGone)).lineLimit(2)
                    Button(L10n.string(.iosSessionLostClearAction), action: close)
                    Button(L10n.string(.menuNewTerminal)) { create(session.cwd) }
                }
                .font(.caption)
                .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
                }
                .padding(12)
            } else if !model.isConnected && model.statusKind != .disconnected {
                HStack(spacing: 8) {
                    Text(model.status).lineLimit(2)
                    if model.statusKind.needsReconnect {
                        Button(L10n.string(.menuReconnect)) { model.connect() }
                    }
                }
                .font(.caption)
                .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
                }
                .padding(12)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if scrollState.isVisible {
                MacScrollToBottomButton(state: scrollState) {
                    entry.surface.scrollToBottom()
                    entry.surface.window?.makeFirstResponder(entry.surface.terminal)
                }
                .padding(.trailing, 20)
                .padding(.bottom, 14)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .opacity.combined(with: .scale(scale: 0.88)).combined(with: .offset(y: 6))
                )
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.24, dampingFraction: 0.86),
            value: scrollState.isVisible
        )
        .contextMenu {
            Button(L10n.string(.workspaceNewTerminalHere)) { create(model.currentDirectory.isEmpty ? session.cwd : model.currentDirectory) }
            Button(L10n.string(.commonRename), action: rename)
            MacMoveSessionMenu(workspace: workspace, hostID: connection.id, sessionID: session.id)
            Button(L10n.string(.menuReconnect)) { model.connect() }
                .disabled(isSessionLost)
            Button(L10n.string(.menuHistory)) { Task { do { history = try await model.history() } catch { history = error.localizedDescription } } }
                .disabled(isSessionLost)
            Button(L10n.string(.previewMenuLinksFiles)) { openOutputPreview() }
                .disabled(isSessionLost)
            Button(L10n.string(isSessionLost ? .iosSessionLostClearAction : .menuCloseTerminal), role: .destructive, action: close)
        }
        .onChange(of: commands.sequence) { _, _ in
            guard focused else { return }
            switch commands.action {
            case .compose: entry.surface.compose()
            case .search: searching.toggle()
            case .rename: rename()
            case .reconnect: if !isSessionLost { model.connect() }
            case .history: if !isSessionLost { Task { do { history = try await model.history() } catch { history = error.localizedDescription } } }
            case .previewLinks: if !isSessionLost { openOutputPreview() }
            case .close: close()
            default: break
            }
        }
        .task(id: ObjectIdentifier(entry)) {
            entry.surface.onScrollStateChanged = { state in
                scrollState = state
            }
            entry.surface.refreshScrollState()
            scrollState = entry.surface.scrollState
            entry.surface.applyTheme(terminalTheme, notifyHost: false)
            if session.state.lowercased() == "lost" {
                model.markLost()
            } else {
                entry.start()
            }
            #if DEBUG
            let env = ProcessInfo.processInfo.environment
            if let command = env["TENTACLE_UI_TEST_SEND_COMMAND"], !command.isEmpty {
                let delay = Double(env["TENTACLE_UI_TEST_SEND_DELAY"] ?? "2.0") ?? 2.0
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled {
                    entry.surface.send(source: entry.surface.terminal, data: Array((command + "\r").utf8)[...])
                }
            }
            #endif
        }
        .onChange(of: session.state) { _, newState in
            if newState.lowercased() == "lost" {
                model.markLost()
            }
        }
        .onChange(of: model.isConnected) { _, connected in
            if connected, session.state.lowercased() == "dormant" {
                workspace.updateSessionState(hostID: connection.id, sessionID: session.id, state: "running")
            }
        }
        .onDisappear {
            entry.surface.onScrollStateChanged = nil
        }
        .userActivity("com.tentacle.session", isActive: workspace.selectedSessionID == session.id) { activity in
            activity.title = TerminalTabTitle.resolve(session: session, workspace: workspace.selectedWorkspace); activity.isEligibleForHandoff = true
            activity.userInfo = ["hostId": connection.hostId, "sessionId": session.id, "version": 1]
        }
        .sheet(isPresented: Binding(get: { history != nil }, set: { if !$0 { history = nil } })) {
            MacSessionHistoryView(model: model)
                .frame(width: 760, height: 560)
            .themedCanvasBackground()
            .modifier(AppPreferences())
        }
        .sheet(item: $previewSheet, onDismiss: {
            if let pendingPreview {
                self.pendingPreview = nil
                previewSheet = .preview(pendingPreview)
            }
        }) { route in
            Group {
                switch route {
                case .preview(let request):
                    TerminalPreviewSheetView(
                        request: request,
                        model: entry.model,
                        supportsFilePreview: workspace.supportsFilePreview(for: connection.id) ?? true,
                        supportsLocalhostProxy: workspace.supportsLocalhostProxy(for: connection.id) ?? true,
                        supportsURLFetch: workspace.supportsURLFetch(for: connection.id) ?? false
                    )
                case .output(let context):
                    MacOutputPreviewListView(context: context) { request in
                        pendingPreview = request
                        previewSheet = nil
                    }
                }
            }
            .modifier(AppPreferences())
        }
    }

    private func openOutputPreview() {
        let cwd = model.currentDirectory.isEmpty ? session.cwd : model.currentDirectory
        previewSheet = .output(
            TerminalOutputPreviewContext(
                surface: entry.surface,
                model: model,
                cwd: cwd,
                supportsFilePreview: workspace.supportsFilePreview(for: connection.id) ?? true
            )
        )
    }
}

/// Terminal search input styled with the active terminal palette instead of
/// AppKit's default field and button appearance.
private struct MacTerminalSearchBar: View {
    @Environment(\.terminalTheme) private var terminalTheme
    @Binding var query: String
    let previous: () -> Void
    let next: () -> Void
    let close: () -> Void
    @FocusState private var fieldFocused: Bool

    private var foreground: Color {
        WorkspaceChrome.foreground(for: terminalTheme)
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(foreground.opacity(0.55))
                    .accessibilityHidden(true)
                TextField(
                    L10n.string(.menuSearchTerminal),
                    text: $query,
                    prompt: Text(L10n.string(.menuSearchTerminal))
                        .foregroundStyle(foreground.opacity(0.42))
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(foreground)
                .focused($fieldFocused)
                .onSubmit(next)
                .accessibilityIdentifier("terminal-search-field")
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                WorkspaceChrome.canvas(for: terminalTheme),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        fieldFocused
                            ? WorkspaceChrome.focus(for: terminalTheme).opacity(0.9)
                            : WorkspaceChrome.border(for: terminalTheme),
                        lineWidth: fieldFocused ? 1 : 0.75
                    )
            }

            MacTerminalSearchButton(
                systemName: "chevron.up",
                help: L10n.string(.workspacePreviousMatch),
                action: previous
            )
            MacTerminalSearchButton(
                systemName: "chevron.down",
                help: L10n.string(.workspaceNextMatch),
                action: next
            )
            MacTerminalSearchButton(
                title: L10n.string(.commonClear),
                help: L10n.string(.commonClear),
                action: close
            )
        }
        .padding(6)
        .frame(minWidth: 280, maxWidth: 360)
        .background(
            WorkspaceChrome.surface(for: terminalTheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
        }
        .shadow(
            color: Color.black.opacity(terminalTheme.isDark ? 0.35 : 0.12),
            radius: 8,
            x: 0,
            y: 2
        )
        .tint(WorkspaceChrome.focus(for: terminalTheme))
        .onAppear { fieldFocused = true }
        .onExitCommand(perform: close)
    }
}

private struct MacTerminalSearchButton: View {
    @Environment(\.terminalTheme) private var terminalTheme
    var systemName: String?
    var title: String?
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if let systemName {
                    Image(systemName: systemName)
                        .font(.system(size: 11, weight: .semibold))
                } else {
                    Text(title ?? "")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .foregroundStyle(
                WorkspaceChrome.foreground(for: terminalTheme)
                    .opacity(hovered ? 0.95 : 0.70)
            )
            .frame(width: title == nil ? 28 : nil, height: 30)
            .padding(.horizontal, title == nil ? 0 : 7)
            .background(
                hovered ? WorkspaceChrome.hover(for: terminalTheme) : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct MacScrollToBottomButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalTheme) private var terminalTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    let state: TerminalScrollToBottomState
    let action: () -> Void

    private var accentColor: Color {
        terminalTheme.accent.swiftUIColor
    }

    private var borderColor: Color {
        if hovered {
            return WorkspaceChrome.foreground(for: terminalTheme).opacity(colorScheme == .dark ? 0.28 : 0.22)
        }
        return WorkspaceChrome.foreground(for: terminalTheme).opacity(colorScheme == .dark ? 0.16 : 0.12)
    }

    private var effectiveOpacity: Double {
        (state.isDimmed && !hovered) ? 0.62 : 1.0
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(WorkspaceChrome.surface(for: terminalTheme).opacity(hovered ? 1.0 : 0.94))
                Circle()
                    .strokeBorder(borderColor, lineWidth: 0.75)
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme).opacity(hovered ? 1.0 : 0.88))
            }
            .frame(width: 32, height: 32)
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                radius: 8,
                x: 0,
                y: 3
            )
            .overlay(alignment: .topTrailing) {
                if state.hasUnreadOutput {
                    Circle()
                        .fill(accentColor)
                        .frame(width: 7, height: 7)
                        .overlay {
                            Circle()
                                .stroke(WorkspaceChrome.canvas(for: terminalTheme), lineWidth: 1.5)
                        }
                        .offset(x: 1, y: -1)
                        .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(effectiveOpacity)
        .animation(.easeInOut(duration: 0.22), value: effectiveOpacity)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.22, dampingFraction: 0.75), value: state.hasUnreadOutput)
        .onHover { hovered = $0 }
        .help(L10n.string(.terminalScrollToBottomAccessibility))
        .accessibilityLabel(L10n.string(.terminalScrollToBottomAccessibility))
        .accessibilityIdentifier("terminal-scroll-to-bottom")
    }
}

/// Read observable destinations in `body`, before Menu's deferred content builder.
/// This keeps an already-created terminal's menu in sync with workspace edits.
private struct MacMoveSessionMenu: View {
    let workspace: WorkspaceModel
    let hostID: String
    let sessionID: String

    var body: some View {
        let groups = workspace.terminalMoveDestinations
        Menu(L10n.string(.workspaceMoveToTab)) {
            ForEach(groups) { group in
                ForEach(group.tabs) { tab in
                    Button(group.name + " / " + tab.name) { move(to: tab.id) }
                }
            }
            Button(L10n.string(.workspaceMoveToUngrouped)) { move(to: nil) }
        }
        .disabled(workspace.selectedHostID != hostID || !workspace.workspaceSupported || workspace.isSaving)
    }

    private func move(to tabID: String?) {
        Task {
            // The host or destination may change while a native menu is open.
            guard workspace.selectedHostID == hostID else { return }
            if let tabID {
                guard workspace.terminalMoveDestinations.contains(where: { $0.tabs.contains(where: { $0.id == tabID }) }) else { return }
            }
            await workspace.moveSession(sessionID, tabID: tabID)
        }
    }
}

private struct MacTerminalView: NSViewRepresentable {
    @Environment(\.terminalTheme) private var terminalTheme
    let surface: TerminalSurface
    let acceptsInput: Bool
    let focus: () -> Void
    let onPreview: (TerminalPreviewRequest) -> Void
    @AppStorage("terminal.fontSize") private var fontSize = 13.0
    final class Coordinator { var wasWriter = false }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> TerminalSurface {
        applyAppearance(surface)
        surface.onFocus = focus
        surface.onPreviewRequest = onPreview
        // updateNSView handles the first focus request and later changes.
        return surface
    }
    private func applyAppearance(_ surface: TerminalSurface) {
        surface.applyTheme(terminalTheme, notifyHost: true)
        let size = min(24, max(10, fontSize))
        if surface.terminal.font.pointSize != size { surface.terminal.font = .monospacedSystemFont(ofSize: size, weight: .regular) }
    }
    func updateNSView(_ nsView: TerminalSurface, context: Context) {
        applyAppearance(nsView)
        nsView.onFocus = focus
        nsView.onPreviewRequest = onPreview
        if acceptsInput && !context.coordinator.wasWriter {
            // A cached surface may not yet be attached to the window during a
            // tab switch; the surface retries until it can take focus.
            nsView.requestInitialFocus()
        } else if !acceptsInput {
            nsView.cancelInitialFocus()
        }
        context.coordinator.wasWriter = acceptsInput
    }

    static func dismantleNSView(_ nsView: TerminalSurface, coordinator: Coordinator) {
        nsView.onFocus = nil
        nsView.onPreviewRequest = nil
    }
}
