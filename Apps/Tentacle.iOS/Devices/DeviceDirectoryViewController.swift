import UIKit
import SwiftUI
import OSLog
import Observation
import TentacleKit
import MultiPlatformKit
import ConnectAPI
import TerminalUI

final class DeviceDirectoryViewController: UITableViewController, UISearchResultsUpdating {
    private static let collapsedHostsStorageKey = "ios.home.collapsedHosts"
    private static let compactHeaderActionThreshold: CGFloat = 350

    let model: WorkspaceModel
    var onOpenSession: ((HostConnection, RemoteSession, Bool) -> Void)?

    private let tailscale = EmbeddedTailscaleManager.shared
    private var searchQuery = ""
    private var statusDelayTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var activeRefreshID: UUID?
    private var isRefreshing = false
    private var lastRefreshCompletedAt: Date?
    private var isVisible = false
    private var showingDelayedStatus = false
    private var lastObservedBannerState: BannerStatus?
    private var wasTailscaleRunning = false
    private var connectingPeerID: String?
    private var quickCreating = false
    private var isFilteringBySpecificTab = false
    private var isFilteringBySpecificWorkspace = false
    private var hostScopePreference: HomeHostScopePreference
    private var collapsedHostIDs: Set<String>
    private var sections: [HomeDirectorySection] = []
    private var pendingRevealSession: HomeSessionKey?
    /// In-memory anchor for the row the user last opened. `selectedSessionID`
    /// also gets populated by automatic selection, which would highlight the
    /// first terminal on launch even though it was never opened.
    private var lastOpenedSession: HomeSessionKey?

    private enum BannerStatus: Equatable {
        case none
        case connecting
        case failed
    }

    private var effectiveScope: HomeHostScope {
        HomeHostScope.resolve(preference: hostScopePreference, connections: model.connections)
    }

    private var isShowingAllDevices: Bool {
        effectiveScope.isAllDevices
    }

    private var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showingTailscaleDevicePicker: Bool {
        model.connections.isEmpty && tailscale.isRunning && !tailscale.peers.isEmpty
    }

    private var activeSingleConnection: HostConnection? {
        guard let hostID = effectiveScope.hostID else { return nil }
        return model.connections.first { $0.id == hostID }
    }

    private var isCompactSidebarWidth: Bool {
        tableView.bounds.width > 0 && tableView.bounds.width < Self.compactHeaderActionThreshold
    }

    private let headerContainer = HomeAdaptiveHeaderView()
    private let searchController = UISearchController(searchResultsController: nil)

    init(model: WorkspaceModel = WorkspaceModel()) {
        self.model = model
        self.hostScopePreference = HomeHostScopeStorage.decode(
            UserDefaults.standard.string(forKey: HomeHostScopeStorage.defaultKey)
        )
        self.collapsedHostIDs = SidebarCollapsedStorage.decode(
            UserDefaults.standard.string(forKey: Self.collapsedHostsStorageKey) ?? "[]"
        )
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        statusDelayTask?.cancel()
        refreshTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    private func setHostScopePreference(_ next: HomeHostScopePreference) {
        hostScopePreference = next
        if let encoded = HomeHostScopeStorage.encode(next) {
            UserDefaults.standard.set(encoded, forKey: HomeHostScopeStorage.defaultKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HomeHostScopeStorage.defaultKey)
        }
    }

    private func toggleCollapsed(hostID: String) {
        if collapsedHostIDs.contains(hostID) {
            collapsedHostIDs.remove(hostID)
        } else {
            collapsedHostIDs.insert(hostID)
        }
        UserDefaults.standard.set(
            SidebarCollapsedStorage.encode(collapsedHostIDs),
            forKey: Self.collapsedHostsStorageKey
        )
        let previousCount = sections.count
        let targetIndex = sections.firstIndex { $0.id == hostID }
        rebuildSections()
        if let targetIndex, sections.count == previousCount {
            tableView.reloadSections(IndexSet(integer: targetIndex), with: .automatic)
        } else {
            tableView.reloadData()
        }
    }

    private func expandHostIfCollapsed(_ hostID: String) {
        guard collapsedHostIDs.remove(hostID) != nil else { return }
        UserDefaults.standard.set(
            SidebarCollapsedStorage.encode(collapsedHostIDs),
            forKey: Self.collapsedHostsStorageKey
        )
    }

    private var singleHostScopedSessions: [RemoteSession]? {
        guard let hostID = effectiveScope.hostID, hostID == model.selectedHostID else { return nil }
        if isFilteringBySpecificTab, model.selectedTab != nil {
            return model.visibleSessions
        }
        if isFilteringBySpecificWorkspace, model.selectedWorkspace != nil {
            return model.terminalTabs
        }
        // A host's default view lists every terminal. The automatically
        // selected workspace must not silently hide the rest of the Host.
        return model.allTerminalSessions
    }

    private func rebuildSections() {
        model.activityStore.reconcile(model)
        let scope = effectiveScope
        let singleHostDoc: RemoteWorkspaceDocument? = {
            guard let hostID = scope.hostID else { return nil }
            return hostID == model.selectedHostID ? model.document : model.hosts[hostID]?.document
        }()
        let preferredWorkspace: RemoteWorkspace? = {
            guard let hostID = scope.hostID, hostID == model.selectedHostID else { return nil }
            return model.selectedWorkspace
        }()
        sections = HomeDirectorySectionBuilder.build(
            scope: scope,
            connections: model.connections,
            hosts: model.hosts,
            singleHostScopedSessions: singleHostScopedSessions,
            singleHostDocument: singleHostDoc,
            preferredWorkspace: preferredWorkspace,
            searchQuery: searchQuery,
            collapsedHostIDs: collapsedHostIDs,
            isRefreshing: isRefreshing,
            tailscaleStarting: tailscale.enabled && tailscale.state == .starting
        )
    }

    private var displayedSessionCount: Int {
        sections.reduce(0) { total, section in
            total + section.rows.reduce(0) { rowTotal, row in
                if case .session = row { return rowTotal + 1 }
                return rowTotal
            }
        }
    }

    private func syncSingleHostSelectionIfNeeded() {
        guard let hostID = effectiveScope.hostID, model.selectedHostID != hostID else { return }
        Task { @MainActor [weak self] in
            guard let self, self.effectiveScope.hostID == hostID, self.model.selectedHostID != hostID else { return }
            self.model.selectedHostID = hostID
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Tentacle"
        navigationController?.navigationBar.prefersLargeTitles = false

        configureNavigationButtons()
        model.startCatalogSync()

        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = L10n.string(.iosSearchSessionsPlaceholder)
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = true
        definesPresentationContext = true

        tableView.register(SessionListCell.self, forCellReuseIdentifier: SessionListCell.reuseID)
        tableView.register(DeviceStatusCell.self, forCellReuseIdentifier: DeviceStatusCell.reuseID)
        tableView.register(CollapsedDeviceCardCell.self, forCellReuseIdentifier: CollapsedDeviceCardCell.reuseID)
        tableView.register(DeviceSectionHeaderView.self, forHeaderFooterViewReuseIdentifier: DeviceSectionHeaderView.reuseID)
        tableView.register(SingleHostSectionHeaderView.self, forHeaderFooterViewReuseIdentifier: SingleHostSectionHeaderView.reuseID)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "TailscaleDeviceCell")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 74
        tableView.sectionHeaderHeight = UITableView.automaticDimension
        tableView.estimatedSectionHeaderHeight = 36
        tableView.sectionHeaderTopPadding = 6
        tableView.sectionFooterHeight = 6

        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)

        configureAdaptiveHeader()
        applyThemeAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        observeState()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChanged(_:)),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged(_:)),
            name: LocalizationStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground(_:)),
            name: UIScene.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleNetworkPathChanged(_:)),
            name: NetworkPathMonitor.pathDidChangeNotification,
            object: NetworkPathMonitor.shared
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
        isVisible = true
        if let pending = pendingRevealSession {
            // The terminal may have switched to another session before popping.
            // iPad keeps the sidebar visible next to the detail, so only the
            // collapsed iPhone stack needs to scroll back to the last row.
            if splitViewController?.isCollapsed == false {
                pendingRevealSession = nil
            } else if model.selectedHostID == pending.hostID, let currentID = model.selectedSessionID {
                let updated = HomeSessionKey(hostID: pending.hostID, sessionID: currentID)
                pendingRevealSession = updated
                if updated != lastOpenedSession {
                    lastOpenedSession = updated
                    tableView.reloadData()
                }
            }
        }
        let isFresh = lastRefreshCompletedAt.map { Date().timeIntervalSince($0) < 2.0 } ?? false
        if !isFresh {
            performRefresh(userInitiated: false)
        }
        DispatchQueue.main.async { [weak self] in
            self?.revealPendingSessionIfNeeded()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isVisible = false
    }

    #if DEBUG
    private var didRunDebugScreenHook = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didRunDebugScreenHook,
              let screen = ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_OPEN_SCREEN"] else { return }
        didRunDebugScreenHook = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            switch screen {
            case "connections":
                self.hosts()
            case "direct":
                let form = ConnectionFormViewController(model: self.model) {}
                self.navigationController?.pushViewController(form, animated: false)
            case "new_session":
                self.presentCustomSessionSheet()
            case "token_usage":
                self.presentTokenUsageDashboard()
            case "output_selection":
                let sample = (1...30).map { String(format: "[%02d] Sample terminal output line for selection test", $0) }.joined(separator: "\n")
                let sheet = TerminalOutputSelectionViewController(title: L10n.string(.terminalSelectOutputTitle), text: sample)
                let nav = UINavigationController(rootViewController: sheet)
                if let presentation = nav.sheetPresentationController {
                    presentation.detents = [.medium(), .large()]
                    presentation.prefersGrabberVisible = true
                }
                self.present(nav, animated: false)
            default:
                break
            }
        }
    }
    #endif

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutAdaptiveHeaderIfNeeded()
    }

    func showScope(hostID: String, workspace: RemoteWorkspace?) {
        switchToSingleHost(hostID)
        if let workspace { selectWorkspaceFilter(workspace) }
    }

    func refreshSidebarSelection() {
        if isViewLoaded {
            tableView.reloadData()
            if let key = (splitViewController as? WorkspaceSplitViewController)?.activeDetailSession {
                pendingRevealSession = key
                revealPendingSessionIfNeeded()
            }
        }
    }

    /// Returns from a terminal to the row that was opened. Stable ordering keeps
    /// it in place in the common case, so this only scrolls when it is offscreen.
    private func revealPendingSessionIfNeeded() {
        guard isVisible, !showingTailscaleDevicePicker,
              let key = pendingRevealSession else { return }
        guard let match = HomeDirectorySectionBuilder.indexPath(for: key, in: sections) else {
            pendingRevealSession = nil
            return
        }
        guard match.section < tableView.numberOfSections,
              match.row < tableView.numberOfRows(inSection: match.section) else { return }
        pendingRevealSession = nil
        let indexPath = IndexPath(row: match.row, section: match.section)
        if tableView.indexPathsForVisibleRows?.contains(indexPath) == true { return }
        tableView.scrollToRow(at: indexPath, at: .middle, animated: false)
    }

    private func layoutAdaptiveHeaderIfNeeded() {
        guard let header = tableView.tableHeaderView, header === headerContainer else { return }
        let targetWidth = tableView.bounds.width
        guard targetWidth > 0 else { return }
        let horizontalInset = max(16, tableView.directionalLayoutMargins.leading)
        headerContainer.updateHorizontalInset(horizontalInset)
        headerContainer.setCompactHistory(isCompactSidebarWidth)
        let size = header.systemLayoutSizeFitting(
            CGSize(width: targetWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let targetHeight = ceil(size.height)
        if abs(header.frame.width - targetWidth) > 0.5 || abs(header.frame.height - targetHeight) > 0.5 {
            header.frame = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            tableView.tableHeaderView = header
        }
    }

    // MARK: - Navigation Bar

    private let createButton = UIBarButtonItem()
    private let activityDot = UIView()
    private lazy var activityButton: UIButton = {
        let action = UIAction { [weak self] _ in self?.presentAttentionInbox() }
        let button = UIButton(type: .system, primaryAction: action)
        button.tintColor = currentTheme().controlTint
        let symbol = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        button.setImage(UIImage(systemName: "waveform.path.ecg", withConfiguration: symbol), for: .normal)
        let dot = activityDot
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.isUserInteractionEnabled = false
        dot.backgroundColor = currentTheme().destructiveColor
        dot.layer.cornerRadius = 4
        button.addSubview(dot)
        let height = button.heightAnchor.constraint(equalToConstant: 44)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            height,
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            dot.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -11),
        ])
        return button
    }()

    private func updateActivityBadge() {
        let pending = model.activityStore.hasPendingActivity(in: model.connections)
        activityDot.isHidden = !pending
        activityButton.accessibilityValue = pending ? L10n.string(.activityBlocked) : nil
    }

    private func configureNavigationButtons() {
        activityButton.accessibilityLabel = L10n.string(.activityTitle)
        updateActivityBadge()
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: activityButton)

        createButton.image = UIImage(systemName: "square.and.pencil")
        createButton.accessibilityLabel = L10n.string(.menuNewTerminal)
        createButton.tintColor = currentTheme().controlTint
        createButton.target = self

        let tokenUsage = UIAction(title: L10n.string(.tokenUsageTitle), image: UIImage(systemName: "chart.bar.xaxis")) { [weak self] _ in
            self?.presentTokenUsageDashboard()
        }
        tokenUsage.accessibilityIdentifier = "token-usage-entry"
        let settings = UIAction(title: L10n.string(.commonSettings), image: UIImage(systemName: "gearshape")) { [weak self] _ in
            self?.hosts()
        }
        let moreButton = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: UIMenu(children: [tokenUsage, settings])
        )
        moreButton.tintColor = currentTheme().controlTint
        moreButton.accessibilityLabel = L10n.string(.commonMoreActions)
        navigationItem.rightBarButtonItems = [moreButton, createButton]
    }

    private func updateCreateButton() {
        if model.connections.isEmpty {
            guard createButton.action == nil else { return }
            createButton.menu = nil
            createButton.action = #selector(pair)
        } else if createButton.menu == nil {
            createButton.action = nil
            createButton.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] complete in
                    complete(self?.newTerminalActions() ?? [])
                },
            ])
        }
    }

    private func newTerminalActions() -> [UIMenuElement] {
        var actions: [UIMenuElement] = []
        if isShowingAllDevices && model.connections.count > 1 {
            let deviceActions = model.connections.map { connection in
                UIAction(
                    title: connection.localizedDisplayLabel,
                    subtitle: hostPhaseSubtitle(for: connection),
                    image: UIImage(systemName: "terminal")
                ) { [weak self] _ in
                    self?.quickCreateTerminal(on: connection)
                }
            }
            actions.append(contentsOf: deviceActions)
        } else {
            let isDark = traitCollection.userInterfaceStyle == .dark
            let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3.0
            let agentActions: [UIAction] = NewTerminalPreset.agentPresets.compactMap { preset in
                guard let agent = preset.agent else { return nil }
                let icon = TerminalAgentIconImage.image(for: agent, isDark: isDark, size: 18, scale: scale)
                return UIAction(
                    title: agent.displayName,
                    subtitle: L10n.string(.workspaceNewTerminalFullAccessBadge),
                    image: icon ?? UIImage(systemName: "terminal")
                ) { [weak self] _ in
                    self?.quickCreateTerminal(preset: preset)
                }
            }
            actions.append(UIAction(title: L10n.string(.menuTerminal), image: UIImage(systemName: "terminal")) { [weak self] _ in
                self?.quickCreateTerminal()
            })
            actions.append(UIMenu(title: L10n.string(.workspaceNewTerminalAgentsSection), options: .displayInline, children: agentActions))
        }
        actions.append(UIMenu(options: .displayInline, children: [
            UIAction(title: L10n.string(.iosCustomTerminalEllipsis), image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in
                self?.presentCustomSessionSheet()
            },
        ]))
        return actions
    }

    // MARK: - Adaptive Home Header (Single Device / Multi-Device Switcher / Workspaces)

    private func configureAdaptiveHeader() {
        headerContainer.frame = CGRect(x: 0, y: 0, width: max(320, view.bounds.width), height: 64)
        headerContainer.onSelectAllDevices = { [weak self] in
            self?.switchToAllDevices()
        }
        headerContainer.onSelectHost = { [weak self] hostID in
            self?.switchToSingleHost(hostID)
        }
        headerContainer.onAddDevice = { [weak self] in
            self?.hosts()
        }
        headerContainer.onHostMenu = { [weak self] connection in
            self?.buildDeviceActionsMenu(for: connection, includeFocusAction: false)
        }
        headerContainer.onOpenHistory = { [weak self] connection in
            self?.presentAgentHistory(for: connection)
        }
        headerContainer.onSelectAllWorkspaces = { [weak self] in
            self?.resetWorkspaceFilter()
        }
        headerContainer.onSelectWorkspace = { [weak self] workspace in
            self?.selectWorkspaceFilter(workspace)
        }
        headerContainer.onSelectTab = { [weak self] workspace, tab in
            self?.selectTabFilter(workspace: workspace, tab: tab)
        }
    }

    @objc private func handleAppearanceChanged(_ note: Notification) {
        applyThemeAppearance()
    }

    @objc private func handleLanguageChanged(_ note: Notification) {
        configureNavigationButtons()
        searchController.searchBar.placeholder = L10n.string(.iosSearchSessionsPlaceholder)
        updateAdaptiveHeader()
        tableView.reloadData()
        updateEmptyState(loading: model.isLoading)
    }

    private func currentTheme() -> TerminalTheme {
        AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
    }

    private var appliedTheme: TerminalTheme?

    private func applyThemeAppearance() {
        let theme = currentTheme()
        guard appliedTheme != theme else { return }
        appliedTheme = theme
        let sidebarColor = theme.sidebarBackground.platformColor
        view.backgroundColor = sidebarColor
        tableView.backgroundColor = sidebarColor
        tableView.separatorColor = theme.borderColor
        activityButton.tintColor = theme.controlTint
        activityDot.backgroundColor = theme.destructiveColor
        let field = searchController.searchBar.searchTextField
        field.textColor = theme.foreground.platformColor
        field.tintColor = theme.controlTint

        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: sidebarColor,
            theme: theme
        )

        updateAdaptiveHeader()
        for section in 0..<tableView.numberOfSections {
            let header = tableView.headerView(forSection: section)
            (header as? SingleHostSectionHeaderView)?.applyAppearance(theme)
            (header as? DeviceSectionHeaderView)?.applyAppearance(theme)
        }
        for cell in tableView.visibleCells {
            if let sessionCell = cell as? SessionListCell {
                sessionCell.applyAppearance()
            } else if let collapsedCell = cell as? CollapsedDeviceCardCell {
                collapsedCell.applyAppearance()
            } else if let statusCell = cell as? DeviceStatusCell {
                statusCell.applyAppearance()
            } else {
                var bg = UIBackgroundConfiguration.listGroupedCell()
                bg.backgroundColor = theme.surfaceBackground.platformColor
                cell.backgroundConfiguration = bg
            }
        }
    }

    private func hostPhaseSubtitle(for connection: HostConnection) -> String {
        let snapshot = model.hosts[connection.id]
        switch snapshot?.phase {
        case .online:
            let count = snapshot?.sessions.count ?? 0
            if count > 0 {
                return "\(L10n.string(.iosHostPhaseOnline)) · \(count)"
            }
            return L10n.string(.iosHostPhaseOnline)
        case .connecting:
            return L10n.string(.iosHostPhaseConnecting)
        case .failed:
            return L10n.string(.iosHostPhaseFailed)
        default:
            return L10n.string(.iosHostPhaseSaved)
        }
    }

    private func updateAdaptiveHeader() {
        let connections = model.connections
        let shouldShowHeader = !connections.isEmpty && !showingTailscaleDevicePicker && !isSearching
        guard shouldShowHeader else {
            if tableView.tableHeaderView != nil {
                tableView.tableHeaderView = nil
            }
            return
        }

        let scope = effectiveScope
        if !scope.isAllDevices, (model.selectedWorkspace == nil || model.selectedTab == nil) {
            isFilteringBySpecificTab = false
        }

        let theme = currentTheme()
        let isMultiDevice = connections.count > 1
        let activeConnection = activeSingleConnection
        let activeSnapshot = activeConnection.flatMap { model.hosts[$0.id] }

        let activeSessions: [RemoteSession] = {
            guard let hostID = activeConnection?.id else { return [] }
            return hostID == model.selectedHostID ? model.allTerminalSessions : (model.hosts[hostID]?.sessions ?? [])
        }()
        let activeWorkspaces: [RemoteWorkspace] = {
            guard !scope.isAllDevices,
                  let hostID = activeConnection?.id,
                  hostID == model.selectedHostID,
                  model.workspaceSupported else { return [] }
            return model.document.workspaces
        }()

        let chipItems: [HomeDeviceChipModel] = isMultiDevice ? connections.map { connection in
            let snapshot = model.hosts[connection.id]
            return HomeDeviceChipModel(
                connection: connection,
                phase: snapshot?.phase ?? .idle,
                sessionCount: snapshot?.sessions.count ?? 0,
                isSelected: scope == .host(connection.id)
            )
        } : []

        let workspaceChips: [HomeWorkspaceChipModel] = activeWorkspaces.map { workspace in
            let isSelected = (isFilteringBySpecificWorkspace || isFilteringBySpecificTab)
                && workspace.id == model.selectedWorkspaceID
            let activeTabName = (isSelected && isFilteringBySpecificTab) ? model.selectedTab?.name : nil
            let hasCustomTabs = workspace.tabs.count > 1
                || workspace.tabs.contains(where: { !TerminalTabTitle.isDefaultTitle($0.name) })
            return HomeWorkspaceChipModel(
                workspace: workspace,
                sessionCount: HomeDirectorySectionBuilder.sessionCount(in: workspace, sessions: activeSessions),
                isSelected: isSelected,
                activeTabName: activeTabName,
                selectableTabs: hasCustomTabs ? workspace.tabs : []
            )
        }

        let activeHostMenu: UIMenu? = activeConnection.map { connection in
            buildSingleHostOverflowMenu(for: connection, includeTailscalePeers: !isMultiDevice)
        }

        let manageWorkspacesMenu: UIMenu? = (!scope.isAllDevices && model.workspaceSupported)
            ? buildWorkspaceMenu()
            : nil

        let state = HomeAdaptiveHeaderState(
            isMultiDevice: isMultiDevice,
            isAllDevicesSelected: scope.isAllDevices,
            totalSessionCount: HomeDirectorySectionBuilder.totalSessionCount(connections: connections, hosts: model.hosts),
            deviceChips: chipItems,
            activeConnection: activeConnection,
            activeSnapshot: activeSnapshot,
            activeRunningCount: activeSessions.reduce(0) { $0 + ($1.sessionStateIsRunning ? 1 : 0) },
            activeChannelLabel: activeConnection.flatMap { HomeDirectorySectionBuilder.connectionChannelLabel(for: $0) },
            activeHostMenu: activeHostMenu,
            allSessionsCount: activeSessions.count,
            isShowingAllWorkspaces: !isFilteringBySpecificWorkspace && !isFilteringBySpecificTab,
            workspaceChips: workspaceChips,
            manageWorkspacesMenu: manageWorkspacesMenu
        )

        headerContainer.configure(state: state, theme: theme)
        // Pending requests stay visible even when a different host is pinned or collapsed.
        let eligible = Set(connections.flatMap { connection -> [HomeSessionKey] in
            guard let host = model.hosts[connection.id], host.phase == .online else { return [] }
            return host.sessions.map { HomeSessionKey(hostID: connection.id, sessionID: $0.id) }
        })
        let pending = HomeDirectorySectionBuilder.pendingActivity(
            model.activityStore.activitySections(connections, byHost: false), eligible: eligible
        )
        headerContainer.showPriority(pending, theme: theme, showAll: { [weak self] in self?.presentAttentionInbox() }) { [weak self] entry in
            guard let self, let connection = model.connections.first(where: { $0.id == entry.hostID }),
                  let session = model.hosts[entry.hostID]?.sessions.first(where: { $0.id == entry.tab.id }) else { return }
            if !isShowingAllDevices, effectiveScope.hostID != connection.id {
                setHostScopePreference(.host(connection.id))
                isFilteringBySpecificTab = false
                isFilteringBySpecificWorkspace = false
            }
            expandHostIfCollapsed(connection.id)
            open(session, on: connection)
        }
        if tableView.tableHeaderView !== headerContainer {
            tableView.tableHeaderView = headerContainer
        }
        layoutAdaptiveHeaderIfNeeded()
    }

    private func resetWorkspaceFilter() {
        isFilteringBySpecificTab = false
        isFilteringBySpecificWorkspace = false
        model.selectedWorkspaceID = nil
        model.selectedTabID = nil
        applyLocalFilterChange()
    }

    private func selectWorkspaceFilter(_ workspace: RemoteWorkspace) {
        isFilteringBySpecificTab = false
        isFilteringBySpecificWorkspace = true
        model.selectedWorkspaceID = workspace.id
        model.selectedTabID = workspace.tabs.first?.id
        applyLocalFilterChange()
    }

    private func selectTabFilter(workspace: RemoteWorkspace, tab: RemoteTab) {
        isFilteringBySpecificWorkspace = true
        isFilteringBySpecificTab = true
        model.selectedWorkspaceID = workspace.id
        model.selectedTabID = tab.id
        applyLocalFilterChange()
    }

    private func switchToAllDevices() {
        isFilteringBySpecificTab = false
        isFilteringBySpecificWorkspace = false
        setHostScopePreference(.allDevices)
        applyLocalFilterChange()
        performRefresh(userInitiated: false)
    }

    private func switchToSingleHost(_ hostID: String) {
        isFilteringBySpecificTab = false
        isFilteringBySpecificWorkspace = false
        setHostScopePreference(.host(hostID))
        model.selectedHostID = hostID
        applyLocalFilterChange()
        performRefresh(userInitiated: false)
    }

    private func buildDeviceActionsMenu(for connection: HostConnection, includeFocusAction: Bool) -> UIMenu {
        var primaryActions: [UIMenuElement] = []
        if includeFocusAction {
            primaryActions.append(
                UIAction(
                    title: L10n.string(.iosShowOnlyThisDevice),
                    image: UIImage(systemName: "line.3.horizontal.decrease.circle")
                ) { [weak self] _ in
                    self?.switchToSingleHost(connection.id)
                }
            )
        }
        primaryActions.append(
            UIAction(
                title: L10n.string(.multiAgentAttentionInbox),
                image: UIImage(systemName: "bell.badge")
            ) { [weak self] _ in
                self?.presentAttentionInbox(for: connection)
            }
        )
        primaryActions.append(
            UIAction(
                title: L10n.string(.multiAgentPlaybooksLaunch),
                image: UIImage(systemName: "sparkles")
            ) { [weak self] _ in
                self?.presentPlaybookLauncher(for: connection)
            }
        )
        primaryActions.append(
            UIAction(
                title: L10n.string(.agentHistoryTitle),
                image: UIImage(systemName: "clock.arrow.circlepath")
            ) { [weak self] _ in
                self?.presentAgentHistory(for: connection)
            }
        )
        primaryActions.append(
            UIAction(
                title: L10n.string(.tokenUsageTitle),
                image: UIImage(systemName: "chart.bar.xaxis")
            ) { [weak self] _ in
                self?.presentTokenUsageDashboard(hostID: connection.id)
            }
        )
        primaryActions.append(
            UIAction(
                title: L10n.string(.iosCustomTerminalEllipsis),
                image: UIImage(systemName: "slider.horizontal.3")
            ) { [weak self] _ in
                self?.presentCustomSessionSheet(initialHostID: connection.id)
            }
        )
        primaryActions.append(
            UIAction(
                title: L10n.string(.menuReconnect),
                image: UIImage(systemName: "arrow.clockwise")
            ) { [weak self] _ in
                self?.refreshSingleHost(connection.id, userInitiated: true)
            }
        )
        return UIMenu(children: primaryActions)
    }

    private func buildSingleHostOverflowMenu(for connection: HostConnection, includeTailscalePeers: Bool) -> UIMenu {
        var elements: [UIMenuElement] = [
            UIAction(
                title: L10n.string(.iosCustomTerminalEllipsis),
                image: UIImage(systemName: "slider.horizontal.3")
            ) { [weak self] _ in
                self?.presentCustomSessionSheet(initialHostID: connection.id)
            },
            UIAction(
                title: L10n.string(.tokenUsageTitle),
                image: UIImage(systemName: "chart.bar.xaxis")
            ) { [weak self] _ in
                self?.presentTokenUsageDashboard(hostID: connection.id)
            },
            UIAction(
                title: L10n.string(.menuReconnect),
                image: UIImage(systemName: "arrow.clockwise")
            ) { [weak self] _ in
                self?.refreshSingleHost(connection.id, userInitiated: true)
            },
        ]

        if model.workspaceSupported && model.document.workspaces.isEmpty {
            elements.append(
                UIMenu(options: .displayInline, children: [
                    UIAction(title: L10n.string(.sidebarNewWorkspace), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in
                        self?.prompt(L10n.string(.iosPromptWorkspaceName)) { name in
                            self?.prompt(L10n.string(.iosPromptDefaultRemoteDir), value: "/") { cwd in
                                Task { await self?.model.editWorkspace(name: name, cwd: cwd); self?.refresh() }
                            }
                        }
                    },
                ])
            )
        }

        if includeTailscalePeers && tailscale.isRunning {
            let unsavedPeers = tailscale.peers.filter { model.existingConnection(for: $0) == nil }
            if !unsavedPeers.isEmpty {
                let peerActions = unsavedPeers.map { peer in
                    UIAction(
                        title: peer.displayName,
                        subtitle: peer.online
                            ? (peer.ipv4.map { L10n.string(.tailscaleDeviceOnlineIPDetail, $0) } ?? L10n.string(.tailscaleDeviceOnlineDetail))
                            : L10n.string(.tailscaleDeviceOfflineDetail),
                        image: UIImage(systemName: "desktopcomputer")
                    ) { [weak self] _ in
                        self?.connectTailscalePeer(peer)
                    }
                }
                elements.append(
                    UIMenu(title: L10n.string(.tailscaleDevicesSection), options: .displayInline, children: peerActions)
                )
            }
        }

        elements.append(
            UIMenu(options: .displayInline, children: [
                UIAction(title: L10n.string(.iosManageDevicesConnect), image: UIImage(systemName: "network")) { [weak self] _ in
                    self?.hosts()
                },
            ])
        )
        return UIMenu(children: elements)
    }

    private func buildWorkspaceMenu() -> UIMenu {
        var elements: [UIMenuElement] = [
            UIAction(
                title: L10n.string(.sidebarAllTerminals),
                image: UIImage(systemName: "terminal"),
                state: !isFilteringBySpecificWorkspace && !isFilteringBySpecificTab ? .on : .off
            ) { [weak self] _ in
                self?.resetWorkspaceFilter()
            },
        ]

        let workspaceItems = model.document.workspaces.map { workspace in
            let displayPath = SidebarTerminalMetadata.abbreviatingUserHome(workspace.cwd)
            return UIAction(
                title: workspace.name,
                subtitle: displayPath.isEmpty ? nil : displayPath,
                image: UIImage(systemName: "folder"),
                state: workspace.id == model.selectedWorkspaceID && isFilteringBySpecificWorkspace && !isFilteringBySpecificTab ? .on : .off
            ) { [weak self] _ in
                self?.selectWorkspaceFilter(workspace)
            }
        }
        if !workspaceItems.isEmpty {
            elements.append(UIMenu(title: L10n.string(.iosWorkspacesMenuTitle), options: .displayInline, children: workspaceItems))
        }

        if let workspace = model.selectedWorkspace,
           workspace.tabs.count > 1 || workspace.tabs.contains(where: { !TerminalTabTitle.isDefaultTitle($0.name) }) {
            let tabItems = workspace.tabs.map { tab in
                UIAction(
                    title: tab.name,
                    image: UIImage(systemName: "rectangle.stack"),
                    state: isFilteringBySpecificTab && tab.id == model.selectedTabID ? .on : .off
                ) { [weak self] _ in
                    self?.selectTabFilter(workspace: workspace, tab: tab)
                }
            }
            elements.append(UIMenu(title: L10n.string(.iosTabsForWorkspaceFormat, workspace.name), options: .displayInline, children: tabItems))
        }

        var manageActions: [UIAction] = [
            UIAction(title: L10n.string(.sidebarNewWorkspace), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in
                self?.prompt(L10n.string(.iosPromptWorkspaceName)) { name in
                    self?.prompt(L10n.string(.iosPromptDefaultRemoteDir), value: "/") { cwd in
                        Task { await self?.model.editWorkspace(name: name, cwd: cwd); self?.refresh() }
                    }
                }
            },
        ]
        if let workspace = model.selectedWorkspace {
            manageActions.append(UIAction(title: L10n.string(.sidebarRenameWorkspace), image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.prompt(L10n.string(.iosPromptWorkspaceName), value: workspace.name) { name in
                    Task { await self?.model.editWorkspace(id: workspace.id, name: name, cwd: workspace.cwd); self?.refresh() }
                }
            })
            manageActions.append(UIAction(title: L10n.string(.menuNewTab), image: UIImage(systemName: "plus.rectangle")) { [weak self] _ in
                self?.prompt(L10n.string(.iosPromptTabName)) { name in
                    Task { await self?.model.editTab(name: name); self?.refresh() }
                }
            })
            if let tab = model.selectedTab {
                manageActions.append(UIAction(title: L10n.string(.iosRenameTab), image: UIImage(systemName: "pencil")) { [weak self] _ in
                    self?.prompt(L10n.string(.iosPromptTabName), value: tab.name) { name in
                        Task { await self?.model.editTab(id: tab.id, name: name); self?.refresh() }
                    }
                })
                manageActions.append(UIAction(title: L10n.string(.iosMoveTabLeft), image: UIImage(systemName: "arrow.left")) { [weak self] _ in
                    Task { await self?.model.editTab(id: tab.id, name: "", move: -1); self?.refresh() }
                })
                manageActions.append(UIAction(title: L10n.string(.iosMoveTabRight), image: UIImage(systemName: "arrow.right")) { [weak self] _ in
                    Task { await self?.model.editTab(id: tab.id, name: "", move: 1); self?.refresh() }
                })
                manageActions.append(UIAction(title: L10n.string(.iosRemoveTabKeepTerminals), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    Task { await self?.model.editTab(id: tab.id, name: "", remove: true); self?.refresh() }
                })
            }
            manageActions.append(UIAction(title: L10n.string(.sidebarRemoveWorkspaceKeepTerminals), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                Task { await self?.model.editWorkspace(id: workspace.id, name: "", remove: true); self?.refresh() }
            })
        }
        elements.append(UIMenu(title: L10n.string(.iosManageWorkspacesTabs), image: UIImage(systemName: "slider.horizontal.3"), children: manageActions))

        return UIMenu(title: L10n.string(.iosWorkspacesAndTabsMenuTitle), children: elements)
    }

    // MARK: - Connection-Aware Title

    private func resolvedBannerStatus() -> BannerStatus {
        switch effectiveScope {
        case .none:
            return .none
        case .allDevices:
            switch HomeDirectorySectionBuilder.aggregateStatus(connections: model.connections, hosts: model.hosts) {
            case .normal: return .none
            case .connecting: return .connecting
            case .failed: return .failed
            }
        case .host(let hostID):
            switch model.hosts[hostID]?.phase {
            case .connecting: return .connecting
            case .failed: return .failed
            default: return .none
            }
        }
    }

    private func updateConnectionTitle(status: BannerStatus) {
        title = "Tentacle"

        if status == .none {
            statusDelayTask?.cancel()
            statusDelayTask = nil
            showingDelayedStatus = false
            lastObservedBannerState = status
            navigationItem.titleView = nil
            return
        }

        if lastObservedBannerState != status {
            lastObservedBannerState = status
            if !showingDelayedStatus {
                statusDelayTask?.cancel()
                statusDelayTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(800))
                    guard !Task.isCancelled, let self else { return }
                    self.showingDelayedStatus = true
                    self.applyStatusTitleView(status: status)
                }
                return
            }
        }

        if showingDelayedStatus {
            applyStatusTitleView(status: status)
        }
    }

    private func applyStatusTitleView(status: BannerStatus) {
        var config = UIButton.Configuration.plain()
        let theme = currentTheme()
        config.baseForegroundColor = status == .failed ? theme.destructiveColor : theme.secondaryForegroundColor
        config.imagePadding = 6
        config.titleLineBreakMode = .byTruncatingTail
        if status == .failed {
            config.image = UIImage(systemName: "wifi.slash", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
            var attr = AttributedString(L10n.string(.iosStatusBannerDisconnected))
            attr.font = .systemFont(ofSize: 14, weight: .semibold)
            config.attributedTitle = attr
        } else {
            config.showsActivityIndicator = true
            var attr = AttributedString(L10n.string(.iosStatusBannerConnecting))
            attr.font = .systemFont(ofSize: 14, weight: .semibold)
            config.attributedTitle = attr
        }
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
            self?.hosts()
        })
        navigationItem.titleView = button
    }

    // MARK: - Observation & Empty State

    private func observeState() {
        withObservationTracking {
            let loading = model.isLoading
            _ = model.sessions
            _ = model.hasLoadedSessions
            _ = model.document
            _ = model.connections
            _ = model.hosts
            _ = model.activityStore.states
            _ = model.selectedHostID
            _ = model.selectedSessionID
            _ = model.selectedWorkspaceID
            _ = model.selectedTabID
            _ = tailscale.enabled
            _ = tailscale.state
            _ = tailscale.peers
            let nowRunning = tailscale.isRunning
            let becameRunning = nowRunning && !wasTailscaleRunning
            wasTailscaleRunning = nowRunning

            syncSingleHostSelectionIfNeeded()
            rebuildSections()
            updateActivityBadge()
            updateCreateButton()
            updateConnectionTitle(status: resolvedBannerStatus())
            updateAdaptiveHeader()
            tableView.reloadData()
            updateEmptyState(loading: loading)
            if becameRunning && !model.connections.isEmpty && isVisible && !isRefreshing {
                performRefresh(userInitiated: false)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeState() }
        }
    }

    private func updateEmptyState(loading: Bool) {
        if showingTailscaleDevicePicker {
            contentUnavailableConfiguration = nil
            return
        }

        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if isShowingAllDevices {
            if !trimmedSearch.isEmpty && sections.isEmpty {
                var config = UIContentUnavailableConfiguration.empty()
                config.image = UIImage(systemName: "magnifyingglass")
                config.text = L10n.string(.iosEmptySearchTitle)
                config.secondaryText = L10n.string(.iosEmptySearchMessage, searchQuery)
                contentUnavailableConfiguration = config
            } else {
                contentUnavailableConfiguration = nil
            }
            return
        }

        let connection = activeSingleConnection
        let paired = connection != nil
        let selectedPhase = connection.flatMap { model.hosts[$0.id]?.phase }
        let selectedIsTailscale = connection.map { HostEndpoints.isTailscaleAddress($0.baseURL) } ?? false
        let waitingForTailscale = paired && selectedIsTailscale && tailscale.enabled && tailscale.state == .starting
        let hasLoadedSingleHost = connection.flatMap { model.hosts[$0.id]?.updatedAt } != nil || model.hasLoadedSessions
        let waitingForInitialRefresh = paired && isRefreshing && !hasLoadedSingleHost && selectedPhase != .failed
        let hasSessions = displayedSessionCount > 0

        if (loading || waitingForTailscale || waitingForInitialRefresh) && !hasSessions {
            contentUnavailableConfiguration = UIContentUnavailableConfiguration.loading()
        } else if !hasSessions {
            var config = UIContentUnavailableConfiguration.empty()
            if !trimmedSearch.isEmpty {
                config.image = UIImage(systemName: "magnifyingglass")
                config.text = L10n.string(.iosEmptySearchTitle)
                config.secondaryText = L10n.string(.iosEmptySearchMessage, searchQuery)
            } else if paired && selectedPhase == .failed {
                config.image = UIImage(systemName: "wifi.slash")
                config.text = L10n.string(.sidebarConnectionFailed)
                config.secondaryText = connection.flatMap { model.hosts[$0.id]?.error }
                var button = UIButton.Configuration.filled()
                button.title = L10n.string(.menuReconnect)
                config.button = button
                config.buttonProperties.primaryAction = UIAction { [weak self] _ in
                    self?.performRefresh(userInitiated: true)
                }
            } else if paired {
                config.image = UIImage(systemName: "terminal")
                config.text = L10n.string(.iosEmptyNoSessionsTitle)
                config.secondaryText = L10n.string(.iosEmptyNoSessionsMessage)
                var button = UIButton.Configuration.filled()
                button.title = L10n.string(.menuNewTerminal)
                config.button = button
                config.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.quickCreateTerminal() }
            } else {
                config.image = UIImage(systemName: "desktopcomputer")
                config.text = L10n.string(.iosEmptyNoHostTitle)
                config.secondaryText = L10n.string(.iosEmptyNoHostMessage)
                var button = UIButton.Configuration.filled()
                button.title = L10n.string(.iosOpenConnectButton)
                config.button = button
                config.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.hosts() }
            }
            contentUnavailableConfiguration = config
        } else {
            contentUnavailableConfiguration = nil
        }
    }

    // MARK: - Search

    func updateSearchResults(for searchController: UISearchController) {
        searchQuery = searchController.searchBar.text ?? ""
        rebuildSections()
        updateAdaptiveHeader()
        tableView.reloadData()
        updateEmptyState(loading: model.isLoading)
    }

    // MARK: - Actions

    private func applyLocalFilterChange() {
        rebuildSections()
        updateAdaptiveHeader()
        tableView.reloadData()
        updateEmptyState(loading: model.isLoading)
    }

    @objc private func handleWillEnterForeground(_ note: Notification) {
        guard isVisible, note.object as? UIScene === viewIfLoaded?.window?.windowScene else { return }
        performRefresh(userInitiated: false, waitForForegroundRecovery: true)
    }

    @objc private func handleNetworkPathChanged(_ note: Notification) {
        guard isVisible else { return }
        let isOnline = note.userInfo?[NetworkPathMonitor.isOnlineUserInfoKey] as? Bool ?? false
        let requiresRecovery = note.userInfo?[NetworkPathMonitor.requiresRecoveryUserInfoKey] as? Bool ?? false
        guard isOnline, requiresRecovery else { return }
        performRefresh(userInitiated: false)
    }

    @objc private func refresh() {
        performRefresh(userInitiated: true)
    }

    private func performRefresh(userInitiated: Bool, waitForForegroundRecovery: Bool = false) {
        refreshTask?.cancel()
        let refreshID = UUID()
        activeRefreshID = refreshID
        isRefreshing = true
        rebuildSections()
        updateAdaptiveHeader()
        tableView.reloadData()
        updateEmptyState(loading: model.isLoading)

        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeRefreshID == refreshID {
                    self.activeRefreshID = nil
                    self.isRefreshing = false
                    self.refreshControl?.endRefreshing()
                    self.rebuildSections()
                    self.updateAdaptiveHeader()
                    self.tableView.reloadData()
                    self.updateEmptyState(loading: self.model.isLoading)
                }
            }

            let scope = self.effectiveScope
            if scope.isAllDevices {
                let connections = self.model.connections
                let lanIDs = connections.filter { !HostEndpoints.isTailscaleAddress($0.baseURL) }.map(\.id)
                let tailscaleIDs = connections.filter { HostEndpoints.isTailscaleAddress($0.baseURL) }.map(\.id)
                let background = !userInitiated

                // Refresh LAN hosts immediately without waiting on Tailscale peer discovery.
                await withTaskGroup(of: Void.self) { group in
                    for hostID in lanIDs {
                        group.addTask {
                            await self.model.refreshHost(hostID, reportError: false, background: background)
                        }
                    }
                    group.addTask {
                        await self.refreshTailscaleHosts(
                            tailscaleIDs,
                            waitForForegroundRecovery: waitForForegroundRecovery,
                            background: background
                        )
                    }
                }
                guard !Task.isCancelled else { return }
                let anyOnline = connections.isEmpty || connections.contains { self.model.hosts[$0.id]?.phase == .online }
                if anyOnline {
                    self.lastRefreshCompletedAt = Date()
                }
                self.rebuildSections()
                self.updateAdaptiveHeader()
                self.tableView.reloadData()
                self.revealPendingSessionIfNeeded()
                return
            }

            let targetConnection = self.activeSingleConnection
            let needsTailscaleFirst = targetConnection.map {
                HostEndpoints.isTailscaleAddress($0.baseURL)
            } ?? true

            if self.tailscale.enabled {
                if waitForForegroundRecovery && needsTailscaleFirst {
                    await self.tailscale.handleForegroundResume()
                } else if needsTailscaleFirst {
                    await self.tailscale.refreshPeers()
                } else {
                    // Don't block direct LAN refresh on Tailscale peer polling.
                    Task { @MainActor [weak self] in
                        await self?.tailscale.refreshPeers()
                    }
                }
            }
            guard !Task.isCancelled else { return }
            let hostID = targetConnection?.id ?? self.model.selectedHostID
            if self.model.connections.count > 1 {
                Task { [weak self] in await self?.model.refreshAllHosts(excluding: hostID) }
            }
            if let hostID {
                await self.model.refreshHost(hostID, reportError: userInitiated, background: false)
            }
            guard !Task.isCancelled else { return }
            if hostID == nil || self.model.hosts[hostID!]?.phase == .online {
                self.lastRefreshCompletedAt = Date()
            }
            self.rebuildSections()
            self.updateAdaptiveHeader()
            self.tableView.reloadData()
            self.revealPendingSessionIfNeeded()
            if userInitiated {
                self.showError(for: hostID)
            }
        }
    }

    private func refreshTailscaleHosts(
        _ tailscaleIDs: [String],
        waitForForegroundRecovery: Bool,
        background: Bool
    ) async {
        if tailscale.enabled {
            if !tailscaleIDs.isEmpty {
                if waitForForegroundRecovery {
                    await tailscale.handleForegroundResume()
                } else {
                    await tailscale.refreshPeers()
                }
            } else {
                let ts = tailscale
                Task { @MainActor in
                    await ts.refreshPeers()
                }
            }
        }
        guard !Task.isCancelled, !tailscaleIDs.isEmpty else { return }
        await withTaskGroup(of: Void.self) { tsGroup in
            for hostID in tailscaleIDs {
                tsGroup.addTask {
                    await self.model.refreshHost(hostID, reportError: false, background: background)
                }
            }
        }
    }

    private func refreshSingleHost(_ hostID: String, userInitiated: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let reportError = userInitiated && !self.isShowingAllDevices
            await self.model.refreshHost(hostID, reportError: reportError, background: !userInitiated)
            self.rebuildSections()
            self.updateAdaptiveHeader()
            self.tableView.reloadData()
            if reportError {
                self.showError(for: hostID)
            }
        }
    }

    private func showError(for hostID: String? = nil) {
        let message: String?
        if let modelError = model.error {
            model.error = nil
            message = modelError
        } else if let hostID, hostID != model.selectedHostID {
            message = model.hosts[hostID]?.error
        } else {
            message = nil
        }
        guard let message, !message.isEmpty else { return }
        let alert = UIAlertController(title: L10n.string(.commonConnectionNotice), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
        present(alert, animated: true)
    }

    private func hosts() {
        let controller = ConnectionsViewController(model: model) { [weak self] in
            guard let self else { return }
            if let connectedHostID = self.model.selectedHostID {
                let updatedPreference = self.hostScopePreference.afterConnectingHost(
                    connectedHostID,
                    currentEffectiveScope: self.effectiveScope
                )
                self.setHostScopePreference(updatedPreference)
            }
            self.lastRefreshCompletedAt = nil
            self.navigationController?.popToViewController(self, animated: true)
        }
        navigationController?.pushViewController(controller, animated: true)
    }

    @objc private func pair() { hosts() }

    private func connectTailscalePeer(_ peer: TailscalePeerDevice) {
        guard connectingPeerID == nil else { return }
        connectingPeerID = peer.id
        tableView.reloadData()
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.connectingPeerID = nil
                self.tableView.reloadData()
            }
            do {
                let connected = try await self.model.connectTailscalePeer(peer)
                let updatedPreference = self.hostScopePreference.afterConnectingHost(
                    connected.id,
                    currentEffectiveScope: self.effectiveScope
                )
                self.setHostScopePreference(updatedPreference)
                self.rebuildSections()
                self.updateAdaptiveHeader()
            } catch {
                self.model.error = error.localizedDescription
                self.showError()
            }
        }
    }

    @objc private func quickCreateTerminal() {
        quickCreateTerminal(preset: .terminal)
    }

    private func quickCreateTerminal(preset: NewTerminalPreset) {
        guard let connection = HomeDirectorySectionBuilder.preferredCreationConnection(
            scope: effectiveScope,
            connections: model.connections,
            hosts: model.hosts,
            selectedHostID: model.selectedHostID
        ) else {
            pair()
            return
        }
        quickCreateTerminal(on: connection, preset: preset)
    }

    private func quickCreateTerminal(on connection: HostConnection, preset: NewTerminalPreset = .terminal) {
        guard !quickCreating else { return }
        quickCreating = true
        let useSelectedWorkspace = !isShowingAllDevices && connection.id == model.selectedHostID
        let cwd = useSelectedWorkspace ? (model.selectedWorkspace?.cwd ?? "") : ""
        let target = WorkspaceCreationTarget(
            hostID: connection.id,
            workspaceID: useSelectedWorkspace ? model.selectedWorkspaceID : nil,
            tabID: useSelectedWorkspace ? model.selectedTabID : nil
        )
        let title = preset.agent?.displayName ?? L10n.string(.workspaceDefaultTabName)
        Task { [weak self] in
            guard let self else { return }
            defer { self.quickCreating = false }
            if let session = await self.model.create(
                title: title,
                cwd: cwd,
                preset: preset,
                target: target
            ) {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.expandHostIfCollapsed(connection.id)
                self.rebuildSections()
                self.updateAdaptiveHeader()
                self.tableView.reloadData()
                self.open(session, on: connection, autoFocusKeyboard: true)
            } else {
                self.showError(for: connection.id)
            }
        }
    }

    @objc private func presentCustomSessionSheet() {
        presentCustomSessionSheet(initialHostID: nil)
    }

    private func presentCustomSessionSheet(initialHostID: String?) {
        guard !model.connections.isEmpty else { pair(); return }
        let resolvedHostID = initialHostID ?? HomeDirectorySectionBuilder.preferredCreationConnection(
            scope: effectiveScope,
            connections: model.connections,
            hosts: model.hosts,
            selectedHostID: model.selectedHostID
        )?.id
        let sheet = NewSessionSheetViewController(model: model, initialHostID: resolvedHostID) { [weak self] connection, session in
            guard let self else { return }
            self.expandHostIfCollapsed(connection.id)
            self.rebuildSections()
            self.updateAdaptiveHeader()
            self.tableView.reloadData()
            self.open(session, on: connection, autoFocusKeyboard: true)
        }
        let nav = UINavigationController(rootViewController: sheet)
        if let presentation = nav.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }

    private var pendingContinuation: UUID?

    func continueSession(hostID: String, sessionID: String) {
        let request = UUID()
        pendingContinuation = request
        guard let connection = model.connections.first(where: { $0.id == hostID }) else { pair(); return }
        if !isShowingAllDevices {
            setHostScopePreference(.host(hostID))
        }
        model.selectedHostID = hostID
        if let host = model.hosts[hostID], host.phase == .online,
           let session = host.sessions.first(where: { $0.id == sessionID }) {
            expandHostIfCollapsed(hostID)
            open(session, on: connection)
            return
        }
        Task {
            await model.refreshHost(hostID, reportError: true, background: false)
            guard pendingContinuation == request else { return }
            pendingContinuation = nil
            rebuildSections()
            updateAdaptiveHeader()
            tableView.reloadData()
            guard model.selectedHostID == hostID else { return }
            guard let snapshot = model.hosts[hostID], snapshot.phase == .online else {
                showError(for: hostID)
                return
            }
            if let session = snapshot.sessions.first(where: { $0.id == sessionID }) {
                expandHostIfCollapsed(hostID)
                open(session, on: connection, autoFocusKeyboard: false)
            } else {
                model.error = L10n.string(.errorBackendSessionNotFound)
                showError(for: hostID)
            }
        }
    }

    private func open(_ session: RemoteSession, on connection: HostConnection, autoFocusKeyboard: Bool = false) {
        pendingContinuation = nil
        model.focus(hostID: connection.id, sessionID: session.id)
        model.activityStore.acknowledge(hostID: connection.id, sessionID: session.id)
        let key = HomeSessionKey(hostID: connection.id, sessionID: session.id)
        lastOpenedSession = key
        pendingRevealSession = key
        if let onOpenSession {
            onOpenSession(connection, session, autoFocusKeyboard)
            return
        }
        navigationController?.pushViewController(
            RemoteTerminalViewController(
                connection: connection,
                session: session,
                workspace: model,
                autoFocusKeyboard: autoFocusKeyboard
            ),
            animated: true
        )
    }

    private func prompt(_ title: String, value: String = "", action: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        alert.addTextField { $0.text = value }
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.string(.commonSave), style: .default) { [weak alert] _ in
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty { action(text) }
        })
        present(alert, animated: true)
    }

    // MARK: - Table DataSource & Delegate

    private func isShowingCollapsedCard(in section: Int) -> Bool {
        !showingTailscaleDevicePicker
            && isShowingAllDevices
            && !isSearching
            && sections.indices.contains(section)
            && sections[section].isCollapsed
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        showingTailscaleDevicePicker ? 1 : sections.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        showingTailscaleDevicePicker ? L10n.string(.tailscaleDevicesSection) : nil
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        if showingTailscaleDevicePicker {
            return UITableView.automaticDimension
        }
        if isShowingCollapsedCard(in: section) {
            return section == 0 ? 4 : 6
        }
        if !isShowingAllDevices {
            guard !isSearching, displayedSessionCount > 0 else {
                return CGFloat.leastNonzeroMagnitude
            }
            return UITableView.automaticDimension
        }
        return UITableView.automaticDimension
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard !showingTailscaleDevicePicker, sections.indices.contains(section) else {
            return nil
        }
        if isShowingAllDevices {
            guard !isShowingCollapsedCard(in: section) else { return nil }
            guard let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: DeviceSectionHeaderView.reuseID) as? DeviceSectionHeaderView else {
                return nil
            }
            let sectionModel = sections[section]
            let connection = sectionModel.connection
            let deviceMenu = buildDeviceActionsMenu(for: connection, includeFocusAction: true)
            let showInlineHistory = !isCompactSidebarWidth && sectionModel.phase != .failed
            header.configure(
                section: sectionModel,
                isSearching: isSearching,
                showInlineHistory: showInlineHistory,
                menu: deviceMenu,
                onToggleCollapse: { [weak self] in
                    self?.toggleCollapsed(hostID: connection.id)
                },
                onOpenHistory: { [weak self] in
                    self?.presentAgentHistory(for: connection)
                },
                onQuickCreate: { [weak self] in
                    self?.quickCreateTerminal(on: connection)
                }
            )
            return header
        }

        guard !isSearching, displayedSessionCount > 0,
              let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: SingleHostSectionHeaderView.reuseID) as? SingleHostSectionHeaderView else {
            return nil
        }
        let isFiltered = isFilteringBySpecificWorkspace || isFilteringBySpecificTab
        let titleText: String
        if isFilteringBySpecificTab, let tab = model.selectedTab {
            titleText = L10n.string(.iosFilteredSectionHeader, tab.name, displayedSessionCount)
        } else if isFilteringBySpecificWorkspace, let ws = model.selectedWorkspace {
            titleText = L10n.string(.iosFilteredSectionHeader, ws.name, displayedSessionCount)
        } else {
            titleText = L10n.string(.iosSessionsSectionHeader, displayedSessionCount)
        }
        header.configure(
            title: titleText,
            showReset: isFiltered,
            onReset: { [weak self] in
                self?.resetWorkspaceFilter()
            }
        )
        return header
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        showingTailscaleDevicePicker ? L10n.string(.iosDevicesEmptySelectPrompt) : nil
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if showingTailscaleDevicePicker {
            return tailscale.peers.count
        }
        guard sections.indices.contains(section) else { return 0 }
        if isShowingCollapsedCard(in: section) {
            return 1
        }
        return sections[section].rows.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if showingTailscaleDevicePicker {
            let cell = tableView.dequeueReusableCell(withIdentifier: "TailscaleDeviceCell", for: indexPath)
            let peer = tailscale.peers[indexPath.row]
            var config = cell.defaultContentConfiguration()
            config.text = peer.displayName
            if connectingPeerID == peer.id {
                config.secondaryText = L10n.string(.tailscaleDeviceConnecting)
            } else if peer.online {
                config.secondaryText = peer.ipv4.map { L10n.string(.tailscaleDeviceOnlineIPDetail, $0) }
                    ?? L10n.string(.tailscaleDeviceOnlineDetail)
            } else {
                config.secondaryText = peer.ipv4.map { L10n.string(.tailscaleDeviceOfflineIPDetail, $0) }
                    ?? L10n.string(.tailscaleDeviceOfflineDetail)
            }
            let base = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
            let peerTheme = currentTheme()
            let color = UIImage.SymbolConfiguration(hierarchicalColor: peer.online ? peerTheme.positiveColor : .tertiaryLabel)
            config.image = UIImage(systemName: "desktopcomputer", withConfiguration: base.applying(color))
            cell.contentConfiguration = config
            if connectingPeerID == peer.id {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            } else {
                cell.accessoryView = nil
                cell.accessoryType = peer.online ? .disclosureIndicator : .none
            }
            return cell
        }

        if isShowingCollapsedCard(in: indexPath.section) {
            guard let cell = tableView.dequeueReusableCell(withIdentifier: CollapsedDeviceCardCell.reuseID, for: indexPath) as? CollapsedDeviceCardCell else {
                return UITableViewCell()
            }
            cell.configure(section: sections[indexPath.section])
            return cell
        }

        let row = sections[indexPath.section].rows[indexPath.row]
        switch row {
        case .session(let item):
            guard let cell = tableView.dequeueReusableCell(withIdentifier: SessionListCell.reuseID, for: indexPath) as? SessionListCell else {
                return UITableViewCell()
            }
            let activeDetail = (splitViewController as? WorkspaceSplitViewController)?.activeDetailSession
            let highlightedKey = activeDetail ?? lastOpenedSession
            let isRecent = highlightedKey == item.key
            let isSplitSelection = activeDetail == item.key && splitViewController?.isCollapsed == false
            let abbreviatedPath = SidebarTerminalMetadata.abbreviatingUserHome(item.session.cwd)
            let subtitle: String = {
                if !abbreviatedPath.isEmpty { return abbreviatedPath }
                if let wsName = item.workspace?.name, !wsName.isEmpty { return wsName }
                return "~"
            }()
            // Avoid repeating the workspace name inside every row when already filtered to that workspace.
            let displayedWorkspaceName: String? = {
                guard let wsName = item.workspace?.name else { return nil }
                if !isShowingAllDevices && isFilteringBySpecificWorkspace && item.workspace?.id == model.selectedWorkspaceID {
                    return nil
                }
                return wsName
            }()
            cell.configure(
                session: item.session,
                title: item.resolvedTitle,
                subtitle: subtitle,
                workspaceName: displayedWorkspaceName,
                gitBranch: SidebarTerminalMetadata.normalizedBranch(item.session.gitBranch),
                agent: TerminalAgentIdentity(rawIdentifier: item.session.agent),
                tokenUsage: item.session.tokenUsage,
                lastOutputAt: item.session.lastOutputAt,
                isRecent: isRecent,
                program: model.activityStore.state(for: item.connection.id).tabs.first { $0.sessionId == item.session.id }?.program,
                isSplitSelection: isSplitSelection
            )
            return cell

        case .connecting:
            guard let cell = tableView.dequeueReusableCell(withIdentifier: DeviceStatusCell.reuseID, for: indexPath) as? DeviceStatusCell else {
                return UITableViewCell()
            }
            cell.configureConnecting()
            return cell

        case .failed(let hostID, let message):
            guard let cell = tableView.dequeueReusableCell(withIdentifier: DeviceStatusCell.reuseID, for: indexPath) as? DeviceStatusCell else {
                return UITableViewCell()
            }
            cell.configureFailed(message: message) { [weak self] in
                self?.refreshSingleHost(hostID, userInitiated: true)
            }
            return cell

        case .empty(let hostID):
            guard let cell = tableView.dequeueReusableCell(withIdentifier: DeviceStatusCell.reuseID, for: indexPath) as? DeviceStatusCell else {
                return UITableViewCell()
            }
            cell.configureEmpty { [weak self] in
                guard let self, let connection = self.model.connections.first(where: { $0.id == hostID }) else { return }
                self.quickCreateTerminal(on: connection)
            }
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if showingTailscaleDevicePicker {
            let peer = tailscale.peers[indexPath.row]
            connectTailscalePeer(peer)
            return
        }
        guard sections.indices.contains(indexPath.section) else { return }
        if isShowingCollapsedCard(in: indexPath.section) {
            toggleCollapsed(hostID: sections[indexPath.section].id)
            return
        }
        guard sections[indexPath.section].rows.indices.contains(indexPath.row) else { return }
        let row = sections[indexPath.section].rows[indexPath.row]
        switch row {
        case .session(let item):
            if item.session.state.lowercased() == "lost" {
                let alert = UIAlertController(
                    title: L10n.string(.iosSessionLostTitle),
                    message: L10n.string(.iosSessionLostMessage, item.resolvedTitle),
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
                alert.addAction(UIAlertAction(title: L10n.string(.iosSessionLostClearAction), style: .destructive) { [weak self] _ in
                    Task {
                        await self?.model.close(item.session, hostID: item.connection.id)
                        self?.rebuildSections()
                        self?.updateAdaptiveHeader()
                        self?.tableView.reloadData()
                        self?.showError(for: item.connection.id)
                    }
                })
                present(alert, animated: true)
                return
            }
            open(item.session, on: item.connection)

        case .connecting:
            break

        case .failed(let hostID, _):
            refreshSingleHost(hostID, userInitiated: true)

        case .empty(let hostID):
            if let connection = model.connections.first(where: { $0.id == hostID }) {
                quickCreateTerminal(on: connection)
            }
        }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !showingTailscaleDevicePicker,
              !isShowingCollapsedCard(in: indexPath.section),
              sections.indices.contains(indexPath.section),
              sections[indexPath.section].rows.indices.contains(indexPath.row),
              case .session(let item) = sections[indexPath.section].rows[indexPath.row] else {
            return nil
        }
        return UISwipeActionsConfiguration(actions: [
            UIContextualAction(style: .destructive, title: L10n.string(.commonEnd)) { [weak self] _, _, completion in
                guard let self else { completion(false); return }
                let alert = UIAlertController(
                    title: L10n.string(.iosEndSessionTitle),
                    message: L10n.string(.iosEndSessionMessage),
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel) { _ in completion(false) })
                alert.addAction(UIAlertAction(title: L10n.string(.commonEnd), style: .destructive) { _ in
                    Task {
                        await self.model.close(item.session, hostID: item.connection.id)
                        self.rebuildSections()
                        self.updateAdaptiveHeader()
                        self.tableView.reloadData()
                        self.showError(for: item.connection.id)
                        completion(true)
                    }
                })
                self.present(alert, animated: true)
            },
        ])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard !showingTailscaleDevicePicker,
              sections.indices.contains(indexPath.section) else {
            return nil
        }
        if isShowingCollapsedCard(in: indexPath.section) {
            let connection = sections[indexPath.section].connection
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                self?.buildDeviceActionsMenu(for: connection, includeFocusAction: true) ?? UIMenu()
            }
        }
        guard sections[indexPath.section].rows.indices.contains(indexPath.row),
              case .session(let item) = sections[indexPath.section].rows[indexPath.row] else {
            return nil
        }
        let hostID = item.connection.id
        let workspaces = hostID == model.selectedHostID
            ? model.document.workspaces
            : (model.hosts[hostID]?.document.workspaces ?? [])
        let showFocusHostAction = isShowingAllDevices

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return UIMenu() }
            var actions: [UIMenuElement] = [
                UIAction(title: L10n.string(.terminalShowKeyboard), image: UIImage(systemName: "keyboard")) { [weak self] _ in
                    self?.open(item.session, on: item.connection, autoFocusKeyboard: true)
                },
                UIAction(title: L10n.string(.commonRename), image: UIImage(systemName: "pencil")) { [weak self] _ in
                    guard let self else { return }
                    self.prompt(L10n.string(.iosPromptTerminalName), value: item.resolvedTitle) { name in
                        Task {
                            await self.model.rename(item.session, hostID: hostID, title: name)
                            self.refreshSingleHost(hostID, userInitiated: false)
                        }
                    }
                },
            ]
            var moveActions: [UIAction] = []
            for group in workspaces {
                for tab in group.tabs {
                    moveActions.append(UIAction(title: "\(group.name) / \(tab.name)") { [weak self] _ in
                        Task {
                            await self?.model.moveSession(item.session.id, hostID: hostID, tabID: tab.id)
                            self?.refreshSingleHost(hostID, userInitiated: false)
                        }
                    })
                }
            }
            if !workspaces.isEmpty {
                moveActions.append(UIAction(title: L10n.string(.iosUngrouped)) { [weak self] _ in
                    Task {
                        await self?.model.moveSession(item.session.id, hostID: hostID, tabID: nil)
                        self?.refreshSingleHost(hostID, userInitiated: false)
                    }
                })
            }
            if !moveActions.isEmpty {
                actions.append(UIMenu(title: L10n.string(.iosMoveTo), image: UIImage(systemName: "folder"), children: moveActions))
            }
            actions.append(UIAction(title: L10n.string(.iosMoveUp), image: UIImage(systemName: "arrow.up")) { [weak self] _ in
                Task {
                    await self?.model.moveSession(item.session.id, hostID: hostID, tabID: nil, offset: -1)
                    self?.refreshSingleHost(hostID, userInitiated: false)
                }
            })
            actions.append(UIAction(title: L10n.string(.iosMoveDown), image: UIImage(systemName: "arrow.down")) { [weak self] _ in
                Task {
                    await self?.model.moveSession(item.session.id, hostID: hostID, tabID: nil, offset: 1)
                    self?.refreshSingleHost(hostID, userInitiated: false)
                }
            })
            if showFocusHostAction {
                actions.append(
                    UIMenu(options: .displayInline, children: [
                        UIAction(
                            title: L10n.string(.iosShowOnlyThisDevice),
                            image: UIImage(systemName: "desktopcomputer")
                        ) { [weak self] _ in
                            self?.switchToSingleHost(hostID)
                        },
                    ])
                )
            }
            return UIMenu(children: actions)
        }
    }

    private func presentAttentionInbox(for connection: HostConnection? = nil) {
        let store = model.activityStore
        let vc = AttentionInboxViewController(
            connections: model.connections.isEmpty ? [connection].compactMap { $0 } : model.connections,
            relayStore: store
        ) { [weak self] conn, sessionID in
            self?.continueSession(hostID: conn.id, sessionID: sessionID)
        }
        present(UINavigationController(rootViewController: vc), animated: true)
    }

    private func presentPlaybookLauncher(for connection: HostConnection) {
        let cwd = model.selectedWorkspace?.cwd ?? ""
        let vc = PlaybookLaunchViewController(connection: connection, cwd: cwd) { [weak self] run in
            guard let self else { return }
            Task {
                await self.model.refreshHost(connection.id)
                self.rebuildSections()
                self.tableView.reloadData()
                if let firstSID = run.nodes.compactMap(\.sessionId).first,
                   let session = self.model.hosts[connection.id]?.sessions.first(where: { $0.id == firstSID }) {
                    self.open(session, on: connection, autoFocusKeyboard: false)
                }
            }
        }
        present(UINavigationController(rootViewController: vc), animated: true)
    }

    private func presentTokenUsageDashboard(hostID: String? = nil) {
        let initialHostID = hostID ?? effectiveScope.hostID ?? model.selectedHostID ?? model.connections.first?.id
        let dashboard = TokenUsageDashboardView(
            model: model,
            initialHostID: initialHostID,
            onClose: { [weak self] in
                self?.dismiss(animated: true)
            }
        )
        let hosting = UIHostingController(rootView: dashboard)
        hosting.view.backgroundColor = currentTheme().sidebarBackground.platformColor
        hosting.modalPresentationStyle = .pageSheet
        if let sheet = hosting.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        present(hosting, animated: true)
    }

    private func presentAgentHistory(for connection: HostConnection) {
        if model.supportsAgentSessionCatalog(for: connection.id) == false {
            let alert = UIAlertController(
                title: L10n.string(.agentHistoryTitle),
                message: L10n.string(.errorHostOperationFailed),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
            present(alert, animated: true)
            return
        }
        let controller = AgentSessionHistoryViewController(
            connection: connection,
            onCreated: { [weak self] _ in
                Task { @MainActor in
                    await self?.model.refreshHost(connection.id)
                }
            },
            onOpenSession: { [weak self] sessionID in
                guard let self else { return }
                self.dismiss(animated: true) {
                    self.openExistingSession(sessionID, connection: connection)
                }
            }
        )
        let nav = UINavigationController(rootViewController: controller)
        nav.modalPresentationStyle = .pageSheet
        nav.isModalInPresentation = true
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
        }
        present(nav, animated: true)
    }

    private func openExistingSession(_ sessionID: String, connection: HostConnection) {
        let hostSessions = model.hosts[connection.id]?.sessions ?? model.sessions
        if let session = hostSessions.first(where: { $0.id == sessionID }) {
            open(session, on: connection)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.model.refreshHost(connection.id)
            let refreshed = self.model.hosts[connection.id]?.sessions ?? self.model.sessions
            if let session = refreshed.first(where: { $0.id == sessionID }) {
                self.open(session, on: connection)
            }
        }
    }
}

// MARK: - Adaptive Home Header Views

private extension RemoteSession {
    var sessionStateIsRunning: Bool {
        state.lowercased() == "running"
    }
}

private struct HomeDeviceChipModel {
    let connection: HostConnection
    let phase: WorkspaceHostSnapshot.Phase
    let sessionCount: Int
    let isSelected: Bool
}

private struct HomeWorkspaceChipModel {
    let workspace: RemoteWorkspace
    let sessionCount: Int
    let isSelected: Bool
    let activeTabName: String?
    let selectableTabs: [RemoteTab]
}

private struct HomeAdaptiveHeaderState {
    let isMultiDevice: Bool
    let isAllDevicesSelected: Bool
    let totalSessionCount: Int
    let deviceChips: [HomeDeviceChipModel]
    let activeConnection: HostConnection?
    let activeSnapshot: WorkspaceHostSnapshot?
    let activeRunningCount: Int
    let activeChannelLabel: String?
    let activeHostMenu: UIMenu?
    let allSessionsCount: Int
    let isShowingAllWorkspaces: Bool
    let workspaceChips: [HomeWorkspaceChipModel]
    let manageWorkspacesMenu: UIMenu?
}

private final class HomeAdaptiveHeaderView: UIView {
    var onSelectAllDevices: (() -> Void)?
    var onSelectHost: ((String) -> Void)?
    var onAddDevice: (() -> Void)?
    var onHostMenu: ((HostConnection) -> UIMenu?)?
    var onOpenHistory: ((HostConnection) -> Void)?
    var onSelectAllWorkspaces: (() -> Void)?
    var onSelectWorkspace: ((RemoteWorkspace) -> Void)?
    var onSelectTab: ((RemoteWorkspace, RemoteTab) -> Void)?

    private let rootStack = UIStackView()
    private let deviceStrip = DeviceSwitcherStripView()
    private let hostHeroWrapper = UIView()
    private let hostHeroCard = HostHeroCardView()
    private let hostContextWrapper = UIView()
    private let hostContextBar = HostContextBarView()
    private let workspaceStrip = WorkspaceFilterStripView()
    private var heroLeadingConstraint: NSLayoutConstraint?
    private var heroTrailingConstraint: NSLayoutConstraint?
    private var contextLeadingConstraint: NSLayoutConstraint?
    private var contextTrailingConstraint: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        rootStack.axis = .vertical
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        hostHeroCard.translatesAutoresizingMaskIntoConstraints = false
        hostHeroWrapper.addSubview(hostHeroCard)
        let heroLeading = hostHeroCard.leadingAnchor.constraint(equalTo: hostHeroWrapper.leadingAnchor, constant: 20)
        let heroTrailing = hostHeroCard.trailingAnchor.constraint(equalTo: hostHeroWrapper.trailingAnchor, constant: -20)
        heroLeadingConstraint = heroLeading
        heroTrailingConstraint = heroTrailing
        NSLayoutConstraint.activate([
            hostHeroCard.topAnchor.constraint(equalTo: hostHeroWrapper.topAnchor),
            hostHeroCard.bottomAnchor.constraint(equalTo: hostHeroWrapper.bottomAnchor),
            heroLeading,
            heroTrailing,
        ])

        hostContextBar.translatesAutoresizingMaskIntoConstraints = false
        hostContextWrapper.addSubview(hostContextBar)
        let ctxLeading = hostContextBar.leadingAnchor.constraint(equalTo: hostContextWrapper.leadingAnchor, constant: 20)
        let ctxTrailing = hostContextBar.trailingAnchor.constraint(equalTo: hostContextWrapper.trailingAnchor, constant: -20)
        contextLeadingConstraint = ctxLeading
        contextTrailingConstraint = ctxTrailing
        NSLayoutConstraint.activate([
            hostContextBar.topAnchor.constraint(equalTo: hostContextWrapper.topAnchor),
            hostContextBar.bottomAnchor.constraint(equalTo: hostContextWrapper.bottomAnchor),
            ctxLeading,
            ctxTrailing,
        ])

        priority.axis = .vertical
        priority.spacing = 4
        priority.isLayoutMarginsRelativeArrangement = true
        priority.directionalLayoutMargins = .init(top: 0, leading: 18, bottom: 0, trailing: 18)
        rootStack.addArrangedSubview(priority)
        rootStack.addArrangedSubview(deviceStrip)
        rootStack.addArrangedSubview(hostHeroWrapper)
        rootStack.addArrangedSubview(hostContextWrapper)
        rootStack.addArrangedSubview(workspaceStrip)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    private let priority = UIStackView()

    func showPriority(_ entries: [ActivityEntry], theme: TerminalTheme, showAll: @escaping () -> Void, open: @escaping (ActivityEntry) -> Void) {
        priority.arrangedSubviews.forEach { $0.removeFromSuperview() }
        priority.isHidden = entries.isEmpty
        guard !entries.isEmpty else { return }
        var heading = UIButton.Configuration.plain()
        heading.title = "\(L10n.string(.multiAgentAttentionInbox)) · \(entries.count)"
        heading.image = UIImage(systemName: "chevron.right")
        heading.imagePlacement = .trailing
        heading.imagePadding = 5
        heading.preferredSymbolConfigurationForImage = .init(textStyle: .caption1)
        let all = UIButton(configuration: heading, primaryAction: UIAction { _ in showAll() })
        all.contentHorizontalAlignment = .leading
        priority.addArrangedSubview(all)
        for entry in entries.prefix(2) {
            let state = entry.tab.programState
            var config = UIButton.Configuration.tinted()
            config.baseForegroundColor = theme.foreground.platformColor
            let color = state == .error ? theme.destructiveColor : theme.warningColor
            config.baseBackgroundColor = color
            config.imageColorTransformer = UIConfigurationColorTransformer { _ in color }
            config.image = UIImage(systemName: state.symbol)
            config.imagePadding = 10
            config.title = entry.tab.title + " · " + state.label
            config.subtitle = entry.detail
            config.titleLineBreakMode = .byTruncatingTail
            config.subtitleLineBreakMode = .byTruncatingTail
            config.cornerStyle = .large
            config.contentInsets = .init(top: 9, leading: 14, bottom: 9, trailing: 14)
            let button = UIButton(configuration: config, primaryAction: UIAction { _ in open(entry) })
            button.accessibilityIdentifier = "attention-" + entry.id
            button.contentHorizontalAlignment = .leading
            priority.addArrangedSubview(button)
        }
    }

    func setCompactHistory(_ compact: Bool) {
        hostHeroCard.compactHistory = compact
    }

    func updateHorizontalInset(_ inset: CGFloat) {
        if heroLeadingConstraint?.constant != inset {
            heroLeadingConstraint?.constant = inset
            heroTrailingConstraint?.constant = -inset
            contextLeadingConstraint?.constant = inset
            contextTrailingConstraint?.constant = -inset
        }
        deviceStrip.updateHorizontalInset(inset)
        workspaceStrip.updateHorizontalInset(inset)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(state: HomeAdaptiveHeaderState, theme: TerminalTheme) {
        deviceStrip.isHidden = !state.isMultiDevice
        if state.isMultiDevice {
            deviceStrip.configure(
                isAllSelected: state.isAllDevicesSelected,
                totalSessions: state.totalSessionCount,
                chips: state.deviceChips,
                theme: theme,
                onSelectAll: { [weak self] in self?.onSelectAllDevices?() },
                onSelectHost: { [weak self] id in self?.onSelectHost?(id) },
                onAddDevice: { [weak self] in self?.onAddDevice?() },
                onHostMenu: { [weak self] conn in self?.onHostMenu?(conn) }
            )
        }

        let showSingleHero = !state.isMultiDevice && state.activeConnection != nil
        let showFocusedContextBar = state.isMultiDevice && !state.isAllDevicesSelected && state.activeConnection != nil

        hostHeroWrapper.isHidden = !showSingleHero
        if showSingleHero, let connection = state.activeConnection {
            hostHeroCard.configure(
                connection: connection,
                snapshot: state.activeSnapshot,
                runningCount: state.activeRunningCount,
                channelLabel: state.activeChannelLabel,
                moreMenu: state.activeHostMenu,
                theme: theme,
                onOpenHistory: { [weak self] in self?.onOpenHistory?(connection) }
            )
        }

        hostContextWrapper.isHidden = !showFocusedContextBar
        if showFocusedContextBar, let connection = state.activeConnection {
            hostContextBar.configure(
                connection: connection,
                snapshot: state.activeSnapshot,
                runningCount: state.activeRunningCount,
                channelLabel: state.activeChannelLabel,
                moreMenu: state.activeHostMenu,
                theme: theme,
                onOpenHistory: { [weak self] in self?.onOpenHistory?(connection) }
            )
        }

        let showWorkspaces = !state.isAllDevicesSelected && !state.workspaceChips.isEmpty
        workspaceStrip.isHidden = !showWorkspaces
        if showWorkspaces {
            workspaceStrip.configure(
                allCount: state.allSessionsCount,
                isAllSelected: state.isShowingAllWorkspaces,
                workspaces: state.workspaceChips,
                manageMenu: state.manageWorkspacesMenu,
                theme: theme,
                onSelectAll: { [weak self] in self?.onSelectAllWorkspaces?() },
                onSelectWorkspace: { [weak self] ws in self?.onSelectWorkspace?(ws) },
                onSelectTab: { [weak self] ws, tab in self?.onSelectTab?(ws, tab) }
            )
        }
    }
}

private final class DeviceSwitcherStripView: UIView {
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var leadingConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.clipsToBounds = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        let leading = stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 20)
        let trailing = stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -20)
        leadingConstraint = leading
        trailingConstraint = trailing

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 38),

            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            leading,
            trailing,
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
    }

    func updateHorizontalInset(_ inset: CGFloat) {
        if leadingConstraint?.constant != inset {
            leadingConstraint?.constant = inset
            trailingConstraint?.constant = -inset
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var revealedHostID: String?

    func configure(
        isAllSelected: Bool,
        totalSessions: Int,
        chips: [HomeDeviceChipModel],
        theme: TerminalTheme,
        onSelectAll: @escaping () -> Void,
        onSelectHost: @escaping (String) -> Void,
        onAddDevice: @escaping () -> Void,
        onHostMenu: @escaping (HostConnection) -> UIMenu?
    ) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let allChip = DeviceChipButton(
            kind: .allDevices(count: totalSessions),
            isSelected: isAllSelected,
            theme: theme,
            onTap: onSelectAll,
            contextMenuProvider: nil
        )
        stack.addArrangedSubview(allChip)

        for item in chips {
            let chip = DeviceChipButton(
                kind: .host(item.connection, phase: item.phase, count: item.sessionCount),
                isSelected: item.isSelected,
                theme: theme,
                onTap: { onSelectHost(item.connection.id) },
                contextMenuProvider: { onHostMenu(item.connection) }
            )
            stack.addArrangedSubview(chip)
        }
        let selectedID = chips.first(where: { $0.isSelected })?.connection.id ?? ""
        if selectedID != revealedHostID {
            revealedHostID = selectedID
            DispatchQueue.main.async { [weak self] in
                guard let self, revealedHostID == selectedID, !scrollView.isDragging else { return }
                layoutIfNeeded()
                let index = selectedID.isEmpty ? 0 : chips.firstIndex(where: { $0.connection.id == selectedID }).map { $0 + 1 }
                guard let index, stack.arrangedSubviews.indices.contains(index) else { return }
                let item = stack.arrangedSubviews[index]
                scrollView.scrollRectToVisible(item.convert(item.bounds, to: scrollView).insetBy(dx: -10, dy: 0), animated: false)
            }
        }

        let addButton = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.baseForegroundColor = theme.secondaryForegroundColor
        addButton.configuration = config
        addButton.backgroundColor = .clear
        addButton.layer.cornerRadius = 12
        addButton.layer.cornerCurve = .continuous
        addButton.layer.borderWidth = 1
        addButton.layer.borderColor = theme.borderColor.cgColor
        addButton.accessibilityLabel = L10n.string(.iosAddDeviceAccessibility)
        addButton.addAction(UIAction { _ in onAddDevice() }, for: .touchUpInside)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            addButton.widthAnchor.constraint(equalToConstant: 36),
            addButton.heightAnchor.constraint(equalToConstant: 36),
        ])
        stack.addArrangedSubview(addButton)
    }
}

private final class DeviceChipButton: UIControl {
    enum Kind {
        case allDevices(count: Int)
        case host(HostConnection, phase: WorkspaceHostSnapshot.Phase, count: Int)
    }

    private let onTap: () -> Void
    private let contextMenuProvider: (() -> UIMenu?)?

    init(
        kind: Kind,
        isSelected: Bool,
        theme: TerminalTheme,
        onTap: @escaping () -> Void,
        contextMenuProvider: (() -> UIMenu?)?
    ) {
        self.onTap = onTap
        self.contextMenuProvider = contextMenuProvider
        super.init(frame: .zero)

        let accent = theme.controlTint
        backgroundColor = isSelected
            ? accent.withAlphaComponent(theme.isDark ? 0.18 : 0.12)
            : theme.surfaceBackground.platformColor
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = isSelected ? 1.0 : 0.0
        layer.borderColor = isSelected ? accent.cgColor : UIColor.clear.cgColor

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])

        let label = UILabel()
        label.font = .systemFont(ofSize: 13, weight: isSelected ? .semibold : .medium)
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 148).isActive = true

        switch kind {
        case .allDevices(let count):
            let iconView = UIImageView(image: UIImage(
                systemName: "display.2",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            ))
            iconView.tintColor = isSelected ? accent : theme.secondaryForegroundColor
            row.addArrangedSubview(iconView)

            label.text = L10n.string(.iosAllShort)
            label.textColor = isSelected ? accent : theme.foreground.platformColor
            row.addArrangedSubview(label)

            let badge = makeCountBadge(text: "\(count)", isSelected: isSelected, isError: false, theme: theme)
            row.addArrangedSubview(badge)
            accessibilityLabel = "\(L10n.string(.iosAllDevices)), \(count)"

        case .host(let connection, let phase, let count):
            if phase == .connecting {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.transform = CGAffineTransform(scaleX: 0.62, y: 0.62)
                spinner.startAnimating()
                let holder = UIView()
                holder.translatesAutoresizingMaskIntoConstraints = false
                holder.addSubview(spinner)
                spinner.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    holder.widthAnchor.constraint(equalToConstant: 10),
                    holder.heightAnchor.constraint(equalToConstant: 10),
                    spinner.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
                    spinner.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                ])
                row.addArrangedSubview(holder)
            } else {
                let dot = UIView()
                dot.layer.cornerRadius = 3.5
                dot.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    dot.widthAnchor.constraint(equalToConstant: 7),
                    dot.heightAnchor.constraint(equalToConstant: 7),
                ])
                switch phase {
                case .online: dot.backgroundColor = theme.positiveColor
                case .failed: dot.backgroundColor = theme.destructiveColor
                default: dot.backgroundColor = .tertiaryLabel
                }
                row.addArrangedSubview(dot)
            }

            label.text = connection.localizedDisplayLabel
            if isSelected {
                label.textColor = accent
            } else if phase == .failed {
                label.textColor = theme.secondaryForegroundColor
            } else {
                label.textColor = theme.foreground.platformColor
            }
            row.addArrangedSubview(label)

            if phase == .failed {
                let errBadge = makeCountBadge(text: "!", isSelected: isSelected, isError: true, theme: theme)
                row.addArrangedSubview(errBadge)
            } else {
                let badge = makeCountBadge(text: "\(count)", isSelected: isSelected, isError: false, theme: theme)
                row.addArrangedSubview(badge)
            }
            accessibilityLabel = "\(connection.localizedDisplayLabel), \(count)"
        }

        isAccessibilityElement = true
        accessibilityTraits = isSelected ? [.button, .selected] : .button
        addAction(UIAction { [weak self] _ in self?.onTap() }, for: .touchUpInside)

        if contextMenuProvider != nil {
            isContextMenuInteractionEnabled = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet {
            alpha = isHighlighted ? 0.72 : 1.0
        }
    }

    private func makeCountBadge(text: String, isSelected: Bool, isError: Bool, theme: TerminalTheme) -> CapsulePillLabel {
        let pill = CapsulePillLabel()
        pill.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        pill.text = text
        if isError {
            pill.applyStyle(
                foreground: theme.destructiveColor,
                background: theme.destructiveColor.withAlphaComponent(theme.isDark ? 0.20 : 0.12)
            )
        } else if isSelected {
            let accent = theme.controlTint
            pill.applyStyle(
                foreground: accent,
                background: accent.withAlphaComponent(theme.isDark ? 0.24 : 0.18)
            )
        } else {
            pill.applyStyle(
                foreground: theme.secondaryForegroundColor,
                background: theme.foreground.platformColor.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
            )
        }
        return pill
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let menu = contextMenuProvider?() else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }
}

private final class HostHeroCardView: UIView {
    private let avatarContainer = UIView()
    private let avatarIcon = UIImageView()
    private let statusDot = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let nameLabel = UILabel()
    private let statusLabel = UILabel()
    private let historyButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)
    private var onOpenHistory: (() -> Void)?

    var compactHistory = false {
        didSet {
            guard oldValue != compactHistory, var config = historyButton.configuration else { return }
            setHistoryTitle(&config)
            historyButton.configuration = config
        }
    }

    private func setHistoryTitle(_ config: inout UIButton.Configuration) {
        var title = AttributedString(L10n.string(.iosHistoryShort))
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        config.attributedTitle = compactHistory ? nil : title
        let inset: CGFloat = compactHistory ? 7 : 10
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: inset, bottom: 5, trailing: inset)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous

        avatarContainer.layer.cornerRadius = 10
        avatarContainer.layer.cornerCurve = .continuous
        avatarContainer.translatesAutoresizingMaskIntoConstraints = false

        avatarIcon.image = UIImage(
            systemName: "desktopcomputer",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        )
        avatarIcon.contentMode = .scaleAspectFit
        avatarIcon.translatesAutoresizingMaskIntoConstraints = false
        avatarContainer.addSubview(avatarIcon)

        statusDot.layer.cornerRadius = 5
        statusDot.layer.borderWidth = 2
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let avatarWrap = UIView()
        avatarWrap.translatesAutoresizingMaskIntoConstraints = false
        avatarWrap.addSubview(avatarContainer)
        avatarWrap.addSubview(statusDot)
        avatarWrap.addSubview(spinner)

        NSLayoutConstraint.activate([
            avatarWrap.widthAnchor.constraint(equalToConstant: 38),
            avatarWrap.heightAnchor.constraint(equalToConstant: 38),
            avatarContainer.widthAnchor.constraint(equalToConstant: 36),
            avatarContainer.heightAnchor.constraint(equalToConstant: 36),
            avatarContainer.leadingAnchor.constraint(equalTo: avatarWrap.leadingAnchor),
            avatarContainer.centerYAnchor.constraint(equalTo: avatarWrap.centerYAnchor),
            avatarIcon.centerXAnchor.constraint(equalTo: avatarContainer.centerXAnchor),
            avatarIcon.centerYAnchor.constraint(equalTo: avatarContainer.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 10),
            statusDot.heightAnchor.constraint(equalToConstant: 10),
            statusDot.trailingAnchor.constraint(equalTo: avatarContainer.trailingAnchor, constant: 2),
            statusDot.bottomAnchor.constraint(equalTo: avatarContainer.bottomAnchor, constant: 2),
            spinner.trailingAnchor.constraint(equalTo: avatarContainer.trailingAnchor, constant: 4),
            spinner.bottomAnchor.constraint(equalTo: avatarContainer.bottomAnchor, constant: 4),
        ])

        nameLabel.font = .systemFont(ofSize: 15.5, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.numberOfLines = 1
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusLabel.font = .systemFont(ofSize: 12, weight: .regular)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.numberOfLines = 1
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = UIStackView(arrangedSubviews: [nameLabel, statusLabel])
        textStack.axis = .vertical
        textStack.spacing = 2

        historyButton.setContentHuggingPriority(.required, for: .horizontal)
        historyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        historyButton.accessibilityIdentifier = "agent-history-entry"
        historyButton.addAction(UIAction { [weak self] _ in
            self?.onOpenHistory?()
        }, for: .touchUpInside)

        moreButton.showsMenuAsPrimaryAction = true
        moreButton.setContentHuggingPriority(.required, for: .horizontal)
        moreButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        moreButton.accessibilityLabel = L10n.string(.iosDeviceActionsAccessibility)

        let actionsStack = UIStackView(arrangedSubviews: [historyButton, moreButton])
        actionsStack.axis = .horizontal
        actionsStack.alignment = .center
        actionsStack.spacing = 6

        let root = UIStackView(arrangedSubviews: [avatarWrap, textStack, actionsStack])
        root.axis = .horizontal
        root.alignment = .center
        root.spacing = 11
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            historyButton.heightAnchor.constraint(equalToConstant: 30),
            moreButton.widthAnchor.constraint(equalToConstant: 30),
            moreButton.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        connection: HostConnection,
        snapshot: WorkspaceHostSnapshot?,
        runningCount: Int,
        channelLabel: String?,
        moreMenu: UIMenu?,
        theme: TerminalTheme,
        onOpenHistory: @escaping () -> Void
    ) {
        self.onOpenHistory = onOpenHistory
        let surface = theme.surfaceBackground.platformColor
        let fill = theme.foreground.platformColor.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
        backgroundColor = surface
        avatarContainer.backgroundColor = fill
        avatarIcon.tintColor = theme.foreground.platformColor
        statusDot.layer.borderColor = surface.cgColor
        nameLabel.text = connection.localizedDisplayLabel
        nameLabel.textColor = theme.foreground.platformColor

        let phase = snapshot?.phase ?? .idle
        statusLabel.attributedText = HomeHostStatusFormatter.attributedSummary(
            phase: phase,
            runningCount: runningCount,
            channelLabel: channelLabel,
            error: snapshot?.error,
            theme: theme
        )
        switch phase {
        case .online:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.positiveColor
        case .connecting:
            statusDot.isHidden = true
            spinner.startAnimating()
        case .failed:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.destructiveColor
        case .idle:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = .tertiaryLabel
        }

        var histConfig = UIButton.Configuration.filled()
        histConfig.cornerStyle = .capsule
        histConfig.baseBackgroundColor = fill
        histConfig.baseForegroundColor = theme.foreground.platformColor
        histConfig.image = UIImage(
            systemName: "clock.arrow.circlepath",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        )
        histConfig.imagePadding = 4
        setHistoryTitle(&histConfig)
        historyButton.configuration = histConfig
        historyButton.accessibilityLabel = L10n.string(.iosHistoryOnHostAccessibility, connection.localizedDisplayLabel)

        var moreConfig = UIButton.Configuration.filled()
        moreConfig.cornerStyle = .capsule
        moreConfig.baseBackgroundColor = fill
        moreConfig.baseForegroundColor = theme.secondaryForegroundColor
        moreConfig.image = UIImage(
            systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        )
        moreConfig.contentInsets = .zero
        moreButton.configuration = moreConfig
        moreButton.menu = moreMenu
    }
}

/// Compact single-row host status + actions bar shown when focused on 1 host in Multi-Device mode,
/// avoiding duplicating the host name already highlighted in the Device Switcher Strip above.
private final class HostContextBarView: UIView {
    private let statusDot = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let statusLabel = UILabel()
    private let historyButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)
    private var onOpenHistory: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 13
        layer.cornerCurve = .continuous

        statusDot.layer.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let statusHolder = UIView()
        statusHolder.translatesAutoresizingMaskIntoConstraints = false
        statusHolder.addSubview(statusDot)
        statusHolder.addSubview(spinner)
        NSLayoutConstraint.activate([
            statusHolder.widthAnchor.constraint(equalToConstant: 12),
            statusHolder.heightAnchor.constraint(equalToConstant: 12),
            statusDot.centerXAnchor.constraint(equalTo: statusHolder.centerXAnchor),
            statusDot.centerYAnchor.constraint(equalTo: statusHolder.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: statusHolder.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: statusHolder.centerYAnchor),
        ])

        statusLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.numberOfLines = 1
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        historyButton.setContentHuggingPriority(.required, for: .horizontal)
        historyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        historyButton.accessibilityIdentifier = "agent-history-entry"
        historyButton.addAction(UIAction { [weak self] _ in
            self?.onOpenHistory?()
        }, for: .touchUpInside)

        moreButton.showsMenuAsPrimaryAction = true
        moreButton.setContentHuggingPriority(.required, for: .horizontal)
        moreButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        moreButton.accessibilityLabel = L10n.string(.iosDeviceActionsAccessibility)

        let leftStack = UIStackView(arrangedSubviews: [statusHolder, statusLabel])
        leftStack.axis = .horizontal
        leftStack.alignment = .center
        leftStack.spacing = 6

        let actionsStack = UIStackView(arrangedSubviews: [historyButton, moreButton])
        actionsStack.axis = .horizontal
        actionsStack.alignment = .center
        actionsStack.spacing = 6

        let root = UIStackView(arrangedSubviews: [leftStack, actionsStack])
        root.axis = .horizontal
        root.alignment = .center
        root.spacing = 8
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            historyButton.heightAnchor.constraint(equalToConstant: 30),
            moreButton.widthAnchor.constraint(equalToConstant: 30),
            moreButton.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        connection: HostConnection,
        snapshot: WorkspaceHostSnapshot?,
        runningCount: Int,
        channelLabel: String?,
        moreMenu: UIMenu?,
        theme: TerminalTheme,
        onOpenHistory: @escaping () -> Void
    ) {
        self.onOpenHistory = onOpenHistory
        let fill = theme.foreground.platformColor.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
        backgroundColor = theme.surfaceBackground.platformColor

        let phase = snapshot?.phase ?? .idle
        statusLabel.attributedText = HomeHostStatusFormatter.attributedSummary(
            phase: phase,
            runningCount: runningCount,
            channelLabel: channelLabel,
            error: snapshot?.error,
            theme: theme
        )
        switch phase {
        case .online:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.positiveColor
        case .connecting:
            statusDot.isHidden = true
            spinner.startAnimating()
        case .failed:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.destructiveColor
        case .idle:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = .tertiaryLabel
        }

        var histConfig = UIButton.Configuration.filled()
        histConfig.cornerStyle = .capsule
        histConfig.baseBackgroundColor = fill
        histConfig.baseForegroundColor = theme.foreground.platformColor
        histConfig.image = UIImage(
            systemName: "clock.arrow.circlepath",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        )
        histConfig.imagePadding = 4
        histConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
        var histTitle = AttributedString(L10n.string(.iosHistoryShort))
        histTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        histConfig.attributedTitle = histTitle
        historyButton.configuration = histConfig
        historyButton.accessibilityLabel = L10n.string(.iosHistoryOnHostAccessibility, connection.localizedDisplayLabel)

        var moreConfig = UIButton.Configuration.filled()
        moreConfig.cornerStyle = .capsule
        moreConfig.baseBackgroundColor = fill
        moreConfig.baseForegroundColor = theme.secondaryForegroundColor
        moreConfig.image = UIImage(
            systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        )
        moreConfig.contentInsets = .zero
        moreButton.configuration = moreConfig
        moreButton.menu = moreMenu
    }
}

private enum HomeHostStatusFormatter {
    static func attributedSummary(
        phase: WorkspaceHostSnapshot.Phase,
        runningCount: Int,
        channelLabel: String?,
        error: String?,
        theme: TerminalTheme
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let secondaryAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: theme.secondaryForegroundColor,
        ]
        let sep = NSAttributedString(string: " · ", attributes: secondaryAttrs)

        switch phase {
        case .online:
            result.append(NSAttributedString(
                string: L10n.string(.iosHostPhaseOnline),
                attributes: [
                    .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: theme.positiveColor,
                ]
            ))
            result.append(sep)
            result.append(NSAttributedString(
                string: L10n.string(.iosHostRunningSummary, runningCount),
                attributes: secondaryAttrs
            ))
            if let channelLabel, !channelLabel.isEmpty {
                result.append(sep)
                result.append(NSAttributedString(string: channelLabel, attributes: secondaryAttrs))
            }
        case .connecting:
            result.append(NSAttributedString(
                string: L10n.string(.iosHostPhaseConnecting),
                attributes: secondaryAttrs
            ))
        case .failed:
            result.append(NSAttributedString(
                string: L10n.string(.iosHostPhaseFailed),
                attributes: [
                    .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: theme.destructiveColor,
                ]
            ))
            if let trimmed = error?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                result.append(sep)
                result.append(NSAttributedString(string: trimmed, attributes: secondaryAttrs))
            }
        case .idle:
            result.append(NSAttributedString(
                string: L10n.string(.iosHostPhaseSaved),
                attributes: secondaryAttrs
            ))
            if let channelLabel, !channelLabel.isEmpty {
                result.append(sep)
                result.append(NSAttributedString(string: channelLabel, attributes: secondaryAttrs))
            }
        }
        return result
    }
}

private final class WorkspaceFilterStripView: UIView {
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var leadingConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.clipsToBounds = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        let leading = stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 20)
        let trailing = stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -20)
        leadingConstraint = leading
        trailingConstraint = trailing

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 32),

            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            leading,
            trailing,
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
    }

    func updateHorizontalInset(_ inset: CGFloat) {
        if leadingConstraint?.constant != inset {
            leadingConstraint?.constant = inset
            trailingConstraint?.constant = -inset
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        allCount: Int,
        isAllSelected: Bool,
        workspaces: [HomeWorkspaceChipModel],
        manageMenu: UIMenu?,
        theme: TerminalTheme,
        onSelectAll: @escaping () -> Void,
        onSelectWorkspace: @escaping (RemoteWorkspace) -> Void,
        onSelectTab: @escaping (RemoteWorkspace, RemoteTab) -> Void
    ) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        stack.addArrangedSubview(
            makeChipButton(
                title: L10n.string(.iosAllShort),
                count: allCount,
                isSelected: isAllSelected,
                theme: theme,
                menu: nil,
                onTap: onSelectAll
            )
        )

        for item in workspaces {
            let displayName: String
            if let tabName = item.activeTabName {
                displayName = "\(item.workspace.name) / \(tabName)"
            } else {
                displayName = item.workspace.name
            }
            let tabMenu: UIMenu? = {
                guard item.isSelected, !item.selectableTabs.isEmpty else { return nil }
                var children: [UIAction] = [
                    UIAction(
                        title: L10n.string(.sidebarAllTerminals),
                        image: UIImage(systemName: "folder"),
                        state: item.activeTabName == nil ? .on : .off
                    ) { _ in
                        onSelectWorkspace(item.workspace)
                    },
                ]
                children.append(contentsOf: item.selectableTabs.map { tab in
                    UIAction(
                        title: tab.name,
                        image: UIImage(systemName: "rectangle.stack"),
                        state: item.activeTabName == tab.name ? .on : .off
                    ) { _ in
                        onSelectTab(item.workspace, tab)
                    }
                })
                return UIMenu(title: L10n.string(.iosTabsForWorkspaceFormat, item.workspace.name), children: children)
            }()

            stack.addArrangedSubview(
                makeChipButton(
                    title: displayName,
                    count: item.sessionCount,
                    isSelected: item.isSelected,
                    theme: theme,
                    menu: tabMenu,
                    onTap: { onSelectWorkspace(item.workspace) }
                )
            )
        }

        if let manageMenu {
            let manageButton = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = theme.secondaryForegroundColor
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
            var attr = AttributedString(L10n.string(.iosManageShort))
            attr.font = .systemFont(ofSize: 12.5, weight: .medium)
            config.attributedTitle = attr
            manageButton.configuration = config
            manageButton.menu = manageMenu
            manageButton.showsMenuAsPrimaryAction = true
            manageButton.accessibilityLabel = L10n.string(.iosManageWorkspacesTabs)
            stack.addArrangedSubview(manageButton)
        }
    }

    private func makeChipButton(
        title: String,
        count: Int,
        isSelected: Bool,
        theme: TerminalTheme,
        menu: UIMenu?,
        onTap: @escaping () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        let accent = theme.controlTint
        let activeForeground: UIColor = theme.isDark
            ? theme.sidebarBackground.platformColor
            : .white
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = isSelected ? accent : theme.surfaceBackground.platformColor
        config.baseForegroundColor = isSelected ? activeForeground : theme.secondaryForegroundColor
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)

        var full = AttributedString(title)
        full.font = .systemFont(ofSize: 12.5, weight: isSelected ? .semibold : .medium)
        var countAttr = AttributedString(" \(count)")
        countAttr.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        countAttr.foregroundColor = (isSelected ? activeForeground : theme.secondaryForegroundColor).withAlphaComponent(isSelected ? 0.85 : 0.65)
        full.append(countAttr)
        config.attributedTitle = full

        button.configuration = config
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        if let menu {
            button.menu = menu
            button.showsMenuAsPrimaryAction = true
        } else {
            button.addAction(UIAction { _ in onTap() }, for: .touchUpInside)
        }
        return button
    }
}

// MARK: - Section Headers & Collapsed Card

private final class SingleHostSectionHeaderView: UITableViewHeaderFooterView {
    static let reuseID = "SingleHostSectionHeaderView"

    private let titleLabel = UILabel()
    private let resetButton = UIButton(type: .system)
    private var onReset: (() -> Void)?

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        var resetConfig = UIButton.Configuration.plain()
        resetConfig.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 2)
        var resetAttr = AttributedString(L10n.string(.iosShowAll))
        resetAttr.font = .systemFont(ofSize: 12, weight: .semibold)
        resetConfig.attributedTitle = resetAttr
        resetButton.configuration = resetConfig
        resetButton.addAction(UIAction { [weak self] _ in
            self?.onReset?()
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, resetButton])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, showReset: Bool, onReset: @escaping () -> Void) {
        self.onReset = onReset
        titleLabel.text = title
        resetButton.isHidden = !showReset
        applyAppearance(AppAppearanceManager.shared.resolvedTheme(for: traitCollection))
    }

    func applyAppearance(_ theme: TerminalTheme) {
        titleLabel.textColor = theme.secondaryForegroundColor
        resetButton.tintColor = theme.controlTint
    }
}

private final class DeviceSectionHeaderView: UITableViewHeaderFooterView {
    static let reuseID = "DeviceSectionHeaderView"

    private let toggleButton = UIButton(type: .system)
    private let statusDot = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let countLabel = UILabel()
    private let chevronView = UIImageView()
    private let historyButton = UIButton(type: .system)
    private let addButton = UIButton(type: .system)
    private let menuButton = UIButton(type: .system)

    private var onToggleCollapse: (() -> Void)?
    private var onOpenHistory: (() -> Void)?
    private var onQuickCreate: (() -> Void)?

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)

        statusDot.layer.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let statusHolder = UIView()
        statusHolder.translatesAutoresizingMaskIntoConstraints = false
        statusHolder.addSubview(statusDot)
        statusHolder.addSubview(spinner)
        NSLayoutConstraint.activate([
            statusHolder.widthAnchor.constraint(equalToConstant: 12),
            statusHolder.heightAnchor.constraint(equalToConstant: 12),
            statusDot.centerXAnchor.constraint(equalTo: statusHolder.centerXAnchor),
            statusDot.centerYAnchor.constraint(equalTo: statusHolder.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: statusHolder.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: statusHolder.centerYAnchor),
        ])

        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        chevronView.contentMode = .scaleAspectFit
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let leftStack = UIStackView(arrangedSubviews: [statusHolder, titleLabel, countLabel, chevronView])
        leftStack.axis = .horizontal
        leftStack.alignment = .center
        leftStack.spacing = 6
        leftStack.isUserInteractionEnabled = false
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        toggleButton.addSubview(leftStack)
        toggleButton.addAction(UIAction { [weak self] _ in
            self?.onToggleCollapse?()
        }, for: .touchUpInside)
        toggleButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        NSLayoutConstraint.activate([
            leftStack.topAnchor.constraint(equalTo: toggleButton.topAnchor, constant: 4),
            leftStack.bottomAnchor.constraint(equalTo: toggleButton.bottomAnchor, constant: -4),
            leftStack.leadingAnchor.constraint(equalTo: toggleButton.leadingAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: toggleButton.trailingAnchor),
        ])

        var histConfig = UIButton.Configuration.plain()
        histConfig.image = UIImage(systemName: "clock.arrow.circlepath", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        histConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6)
        historyButton.configuration = histConfig
        historyButton.addAction(UIAction { [weak self] _ in
            self?.onOpenHistory?()
        }, for: .touchUpInside)
        historyButton.setContentHuggingPriority(.required, for: .horizontal)
        historyButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        var addConfig = UIButton.Configuration.plain()
        addConfig.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold))
        addConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6)
        addButton.configuration = addConfig
        addButton.addAction(UIAction { [weak self] _ in
            self?.onQuickCreate?()
        }, for: .touchUpInside)
        addButton.setContentHuggingPriority(.required, for: .horizontal)
        addButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        var menuConfig = UIButton.Configuration.plain()
        menuConfig.image = UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        menuConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 4)
        menuButton.configuration = menuConfig
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.accessibilityLabel = L10n.string(.iosDeviceActionsAccessibility)
        menuButton.setContentHuggingPriority(.required, for: .horizontal)
        menuButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let root = UIStackView(arrangedSubviews: [toggleButton, historyButton, addButton, menuButton])
        root.axis = .horizontal
        root.alignment = .center
        root.spacing = 2
        root.setCustomSpacing(8, after: toggleButton)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onToggleCollapse = nil
        onOpenHistory = nil
        onQuickCreate = nil
        menuButton.menu = nil
        spinner.stopAnimating()
    }

    func configure(
        section: HomeDirectorySection,
        isSearching: Bool,
        showInlineHistory: Bool,
        menu: UIMenu,
        onToggleCollapse: @escaping () -> Void,
        onOpenHistory: @escaping () -> Void,
        onQuickCreate: @escaping () -> Void
    ) {
        self.onToggleCollapse = onToggleCollapse
        self.onOpenHistory = onOpenHistory
        self.onQuickCreate = onQuickCreate

        let chevronConfig = UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        chevronView.image = UIImage(systemName: section.isCollapsed ? "chevron.right" : "chevron.down", withConfiguration: chevronConfig)
        chevronView.isHidden = isSearching
        toggleButton.isEnabled = !isSearching

        titleLabel.text = section.connection.localizedDisplayLabel

        phase = section.phase
        applyAppearance(AppAppearanceManager.shared.resolvedTheme(for: traitCollection))

        if section.phase == .failed {
            countLabel.text = L10n.string(.iosHostOfflineShort)
            countLabel.isHidden = false
        } else if section.totalSessionCount > 0 {
            countLabel.text = "\(section.totalSessionCount)"
            countLabel.isHidden = false
        } else {
            countLabel.isHidden = true
        }

        historyButton.isHidden = !showInlineHistory
        historyButton.accessibilityLabel = L10n.string(.iosHistoryOnHostAccessibility, section.connection.localizedDisplayLabel)

        addButton.isHidden = section.phase == .failed
        addButton.accessibilityLabel = L10n.string(.iosNewTerminalOnHostFormat, section.connection.localizedDisplayLabel)

        menuButton.menu = menu

        let toggleActionLabel = L10n.string(section.isCollapsed ? .sidebarExpandMachine : .sidebarCollapseMachine)
        toggleButton.accessibilityLabel = "\(section.connection.localizedDisplayLabel), \(section.totalSessionCount), \(toggleActionLabel)"
    }

    private var phase: WorkspaceHostSnapshot.Phase = .idle

    func applyAppearance(_ theme: TerminalTheme) {
        chevronView.tintColor = theme.secondaryForegroundColor
        titleLabel.textColor = phase == .failed ? theme.secondaryForegroundColor : theme.foreground.platformColor
        countLabel.textColor = theme.secondaryForegroundColor
        historyButton.tintColor = theme.secondaryForegroundColor
        addButton.tintColor = theme.controlTint
        menuButton.tintColor = theme.secondaryForegroundColor
        switch phase {
        case .online:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.positiveColor
        case .connecting:
            statusDot.isHidden = true
            spinner.startAnimating()
        case .failed:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.destructiveColor
        case .idle:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.secondaryForegroundColor
        }
    }
}

private final class CollapsedDeviceCardCell: UITableViewCell {
    static let reuseID = "CollapsedDeviceCardCell"

    private let statusDot = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let chevronView = UIImageView()
    private var currentPhase: WorkspaceHostSnapshot.Phase = .idle

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        statusDot.layer.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let statusHolder = UIView()
        statusHolder.translatesAutoresizingMaskIntoConstraints = false
        statusHolder.addSubview(statusDot)
        statusHolder.addSubview(spinner)
        NSLayoutConstraint.activate([
            statusHolder.widthAnchor.constraint(equalToConstant: 12),
            statusHolder.heightAnchor.constraint(equalToConstant: 12),
            statusDot.centerXAnchor.constraint(equalTo: statusHolder.centerXAnchor),
            statusDot.centerYAnchor.constraint(equalTo: statusHolder.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: statusHolder.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: statusHolder.centerYAnchor),
        ])

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        summaryLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        summaryLabel.setContentHuggingPriority(.required, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        chevronView.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )
        chevronView.contentMode = .scaleAspectFit
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = UIStackView(arrangedSubviews: [statusHolder, titleLabel, summaryLabel, chevronView])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 13),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -13),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
        ])

        automaticallyUpdatesBackgroundConfiguration = false
        selectionStyle = .default

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: CollapsedDeviceCardCell, _) in
            cell.applyAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let surface = theme.surfaceBackground.platformColor
        var bg = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
        if state.isHighlighted || state.isSelected {
            bg.backgroundColor = surface.blended(
                with: theme.foreground.platformColor,
                alpha: theme.isDark ? 0.14 : 0.10
            )
        } else {
            bg.backgroundColor = surface
        }
        backgroundConfiguration = bg
    }

    func configure(section: HomeDirectorySection) {
        currentPhase = section.phase
        titleLabel.text = section.connection.localizedDisplayLabel

        if section.phase == .failed {
            summaryLabel.text = L10n.string(.iosHostPhaseFailed)
        } else if section.phase == .connecting {
            summaryLabel.text = L10n.string(.iosHostPhaseConnecting)
        } else if section.totalSessionCount == 0 {
            summaryLabel.text = L10n.string(.iosHostNoSessionsRowTitle)
        } else {
            summaryLabel.text = L10n.string(.iosCollapsedSummary, section.totalSessionCount, section.runningSessionCount)
        }

        accessibilityLabel = "\(section.connection.localizedDisplayLabel), \(summaryLabel.text ?? ""), \(L10n.string(.sidebarExpandMachine))"
        applyAppearance()
    }

    func applyAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        setNeedsUpdateConfiguration()

        titleLabel.textColor = currentPhase == .failed ? theme.secondaryForegroundColor : theme.foreground.platformColor
        summaryLabel.textColor = currentPhase == .failed ? theme.destructiveColor : theme.secondaryForegroundColor
        chevronView.tintColor = theme.secondaryForegroundColor.withAlphaComponent(0.65)

        switch currentPhase {
        case .online:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.positiveColor
        case .connecting:
            statusDot.isHidden = true
            spinner.startAnimating()
        case .failed:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = theme.destructiveColor
        case .idle:
            spinner.stopAnimating()
            statusDot.isHidden = false
            statusDot.backgroundColor = .tertiaryLabel
        }
    }
}

// MARK: - Device Status Cell (Inline Action Pill)

private final class DeviceStatusCell: UITableViewCell {
    static let reuseID = "DeviceStatusCell"

    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var onAction: (() -> Void)?
    private var mode: Mode = .connecting

    private enum Mode {
        case connecting
        case failed
        case empty
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.numberOfLines = 2
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2

        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.addAction(UIAction { [weak self] _ in
            self?.onAction?()
        }, for: .touchUpInside)

        spinner.hidesWhenStopped = true

        let root = UIStackView(arrangedSubviews: [iconView, textStack, spinner, actionButton])
        root.axis = .horizontal
        root.alignment = .center
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            actionButton.heightAnchor.constraint(equalToConstant: 28),
        ])

        automaticallyUpdatesBackgroundConfiguration = false

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let surface = theme.surfaceBackground.platformColor
        var bg = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
        if mode != .connecting && (state.isHighlighted || state.isSelected) {
            bg.backgroundColor = surface.blended(
                with: theme.foreground.platformColor,
                alpha: theme.isDark ? 0.14 : 0.10
            )
        } else {
            bg.backgroundColor = surface
        }
        backgroundConfiguration = bg
    }

    func configureConnecting() {
        mode = .connecting
        onAction = nil
        iconView.isHidden = true
        titleLabel.text = L10n.string(.iosHostPhaseConnecting)
        subtitleLabel.isHidden = true
        actionButton.isHidden = true
        spinner.startAnimating()
        selectionStyle = .none
        applyAppearance()
    }

    func configureFailed(message: String?, onRetry: @escaping () -> Void) {
        mode = .failed
        onAction = onRetry
        iconView.isHidden = false
        iconView.image = UIImage(
            systemName: "wifi.slash",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        )
        titleLabel.text = L10n.string(.sidebarConnectionFailed)
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        subtitleLabel.text = trimmed.isEmpty ? L10n.string(.iosHostFailedRowAction) : trimmed
        subtitleLabel.isHidden = false
        spinner.stopAnimating()
        actionButton.isHidden = false
        selectionStyle = .default
        applyAppearance()
    }

    func configureEmpty(onCreate: @escaping () -> Void) {
        mode = .empty
        onAction = onCreate
        iconView.isHidden = false
        iconView.image = UIImage(
            systemName: "terminal",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        )
        titleLabel.text = L10n.string(.iosHostNoSessionsRowTitle)
        subtitleLabel.text = L10n.string(.iosHostNoSessionsRowAction)
        subtitleLabel.isHidden = false
        spinner.stopAnimating()
        actionButton.isHidden = false
        selectionStyle = .default
        applyAppearance()
    }

    func applyAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        setNeedsUpdateConfiguration()

        let accent = theme.controlTint
        switch mode {
        case .connecting:
            titleLabel.textColor = theme.secondaryForegroundColor
        case .failed:
            iconView.tintColor = theme.destructiveColor
            titleLabel.textColor = theme.foreground.platformColor
            subtitleLabel.textColor = theme.secondaryForegroundColor
            applyActionPillStyle(title: L10n.string(.commonRetry), accent: accent, theme: theme)
        case .empty:
            iconView.tintColor = theme.secondaryForegroundColor
            titleLabel.textColor = theme.foreground.platformColor
            subtitleLabel.textColor = theme.secondaryForegroundColor
            applyActionPillStyle(title: L10n.string(.menuNewTerminal), accent: accent, theme: theme)
        }
    }

    private func applyActionPillStyle(title: String, accent: UIColor, theme: TerminalTheme) {
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = accent.withAlphaComponent(theme.isDark ? 0.18 : 0.12)
        config.baseForegroundColor = accent
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 11, bottom: 4, trailing: 11)
        var attr = AttributedString(title)
        attr.font = .systemFont(ofSize: 12, weight: .semibold)
        config.attributedTitle = attr
        actionButton.configuration = config
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: 0)
    }
}

// MARK: - Redesigned Session List Cell

private final class SessionListCell: UITableViewCell {
    static let reuseID = "SessionListCell"

    private let recentAccentBar = UIView()
    private let iconContainer = UIView()
    private let iconImageView = UIImageView()
    private let statusDot = UIView()
    private let titleLabel = UILabel()
    private var activityState: ProgramState?
    private let statePill = CapsulePillLabel()
    private let activityLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let metaRow = UIStackView()
    private let branchBadge = GitBranchPillView()
    private let agentLabel = UILabel()
    private let tokenBadge = TokenUsagePillView()

    private var currentAgent: TerminalAgentIdentity?
    private var currentState: String = ""
    private var isSplitSelectionRow = false

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        accessoryType = .none
        automaticallyUpdatesBackgroundConfiguration = false
        selectionStyle = .default

        recentAccentBar.layer.cornerRadius = 1.5
        recentAccentBar.layer.cornerCurve = .continuous
        recentAccentBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(recentAccentBar)

        iconContainer.layer.cornerRadius = 9
        iconContainer.layer.cornerCurve = .continuous
        iconContainer.translatesAutoresizingMaskIntoConstraints = false

        iconImageView.contentMode = .scaleAspectFit
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconImageView)

        statusDot.layer.cornerRadius = 5
        statusDot.layer.borderWidth = 2
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        let iconWrapper = UIView()
        iconWrapper.translatesAutoresizingMaskIntoConstraints = false
        iconWrapper.addSubview(iconContainer)
        iconWrapper.addSubview(statusDot)

        NSLayoutConstraint.activate([
            iconWrapper.widthAnchor.constraint(equalToConstant: 36),
            iconWrapper.heightAnchor.constraint(equalToConstant: 36),

            iconContainer.widthAnchor.constraint(equalToConstant: 34),
            iconContainer.heightAnchor.constraint(equalToConstant: 34),
            iconContainer.leadingAnchor.constraint(equalTo: iconWrapper.leadingAnchor),
            iconContainer.centerYAnchor.constraint(equalTo: iconWrapper.centerYAnchor),

            iconImageView.widthAnchor.constraint(equalToConstant: 19),
            iconImageView.heightAnchor.constraint(equalToConstant: 19),
            iconImageView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),

            statusDot.widthAnchor.constraint(equalToConstant: 10),
            statusDot.heightAnchor.constraint(equalToConstant: 10),
            statusDot.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 2),
            statusDot.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor, constant: 2),
        ])

        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(
            for: .systemFont(ofSize: 15, weight: .semibold)
        )
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statePill.setContentHuggingPriority(.required, for: .horizontal)
        statePill.setContentCompressionResistancePriority(.required, for: .horizontal)

        activityLabel.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .monospacedSystemFont(ofSize: 11, weight: .medium)
        )
        activityLabel.adjustsFontForContentSizeCategory = true
        activityLabel.textAlignment = .right
        activityLabel.setContentHuggingPriority(.required, for: .horizontal)
        activityLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let topSpacer = UIView()
        topSpacer.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        topSpacer.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)

        let topRow = UIStackView(arrangedSubviews: [titleLabel, statePill, topSpacer, activityLabel])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 6

        subtitleLabel.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .monospacedSystemFont(ofSize: 12, weight: .regular)
        )
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.numberOfLines = 1

        branchBadge.setContentHuggingPriority(.required, for: .horizontal)
        branchBadge.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        agentLabel.font = .systemFont(ofSize: 11, weight: .medium)
        agentLabel.lineBreakMode = .byTruncatingTail
        agentLabel.numberOfLines = 1
        agentLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        agentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tokenBadge.setContentHuggingPriority(.required, for: .horizontal)
        tokenBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        let metaSpacer = UIView()
        metaSpacer.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        metaSpacer.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)

        metaRow.axis = .horizontal
        metaRow.alignment = .center
        metaRow.spacing = 6
        metaRow.addArrangedSubview(branchBadge)
        metaRow.addArrangedSubview(agentLabel)
        metaRow.addArrangedSubview(metaSpacer)
        metaRow.addArrangedSubview(tokenBadge)

        let textStack = UIStackView(arrangedSubviews: [topRow, subtitleLabel, metaRow])
        textStack.axis = .vertical
        textStack.spacing = 2.5
        textStack.setCustomSpacing(4.5, after: subtitleLabel)

        let rootRow = UIStackView(arrangedSubviews: [iconWrapper, textStack])
        rootRow.axis = .horizontal
        rootRow.alignment = .center
        rootRow.spacing = 11
        rootRow.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(rootRow)

        NSLayoutConstraint.activate([
            recentAccentBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            recentAccentBar.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            recentAccentBar.heightAnchor.constraint(equalToConstant: 32),
            recentAccentBar.widthAnchor.constraint(equalToConstant: 3),

            rootRow.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10.5),
            rootRow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10.5),
            rootRow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            rootRow.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
        ])

        separatorInset = UIEdgeInsets(top: 0, left: 61, bottom: 0, right: 0)

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (cell: SessionListCell, _) in
            cell.applyAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let isDark = theme.isDark
        let surfaceColor = theme.surfaceBackground.platformColor
        let accent = theme.controlTint

        var bg = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
        if state.isHighlighted || state.isSelected {
            bg.backgroundColor = surfaceColor.blended(
                with: theme.foreground.platformColor,
                alpha: isDark ? 0.14 : 0.10
            )
        } else if isSplitSelectionRow {
            bg.backgroundColor = surfaceColor.blended(with: accent, alpha: isDark ? 0.16 : 0.10)
        } else {
            bg.backgroundColor = surfaceColor
        }
        backgroundConfiguration = bg
        statusDot.layer.borderColor = (bg.backgroundColor ?? surfaceColor).cgColor
    }

    func configure(
        session: RemoteSession,
        title: String,
        subtitle: String,
        workspaceName: String?,
        gitBranch: String?,
        agent: TerminalAgentIdentity?,
        tokenUsage: RemoteSessionTokenUsage?,
        lastOutputAt: String?,
        isRecent: Bool,
        program: ProgramActivity?,
        isSplitSelection: Bool
    ) {
        currentAgent = agent
        currentState = session.state.lowercased()
        isSplitSelectionRow = isSplitSelection

        titleLabel.text = title
        subtitleLabel.text = subtitle

        let activityTime = SessionActivityFormatter.relativeTime(lastOutputAt)
        if let activityTime {
            activityLabel.text = activityTime
            activityLabel.isHidden = false
        } else {
            activityLabel.isHidden = true
        }

        activityState = nil
        if currentState == "running", let program, program.state != .idle, program.acknowledged != true {
            activityState = program.state
        }
        let showStatePill = currentState != "running" || activityState != nil
        statePill.isHidden = !showStatePill
        if showStatePill {
            statePill.text = activityState?.label ?? L10n.sessionStateLabel(session.state)
        }

        if let gitBranch {
            branchBadge.configure(branch: gitBranch)
            branchBadge.isHidden = false
        } else {
            branchBadge.isHidden = true
        }

        let identityParts = [agent?.displayName, workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }
            .filter { !$0.isEmpty && $0 != title }
        let identityText = identityParts.reduce(into: [String]()) { parts, value in
            if !parts.contains(value) {
                parts.append(value)
            }
        }.joined(separator: " · ")
        if !identityText.isEmpty {
            agentLabel.text = identityText
            agentLabel.isHidden = false
        } else {
            agentLabel.isHidden = true
        }

        let tokenText = TokenUsageFormatter.compactSessionWithContext(tokenUsage)
            ?? TokenUsageFormatter.compactSessionBadge(tokenUsage)
        if let tokenText {
            tokenBadge.configure(text: tokenText)
            tokenBadge.isHidden = false
        } else {
            tokenBadge.isHidden = true
        }

        metaRow.isHidden = gitBranch == nil && agentLabel.isHidden && tokenBadge.isHidden
        recentAccentBar.isHidden = !isRecent

        applyAppearance()
    }

    func applyAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let isDark = theme.isDark
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3.0
        let accent = theme.controlTint

        setNeedsUpdateConfiguration()

        recentAccentBar.backgroundColor = accent
        titleLabel.textColor = theme.foreground.platformColor
        subtitleLabel.textColor = theme.secondaryForegroundColor
        agentLabel.textColor = theme.secondaryForegroundColor.withAlphaComponent(0.75)
        activityLabel.textColor = theme.secondaryForegroundColor.withAlphaComponent(0.72)

        iconContainer.backgroundColor = theme.foreground.platformColor.withAlphaComponent(isDark ? 0.08 : 0.06)

        if let agent = currentAgent,
           let rendered = TerminalAgentIconImage.image(for: agent, isDark: isDark, size: 19, scale: scale) {
            iconImageView.image = rendered
            iconImageView.tintColor = nil
        } else {
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: 14.5, weight: .medium)
            iconImageView.image = UIImage(systemName: "terminal", withConfiguration: symbolConfig)
            iconImageView.tintColor = theme.secondaryForegroundColor
        }

        let greenTint = theme.ansi.count > 2 ? theme.ansi[2].platformColor : UIColor.systemGreen
        let yellowTint = theme.ansi.count > 3 ? theme.ansi[3].platformColor : UIColor.systemOrange
        let redTint = theme.ansi.count > 1 ? theme.ansi[1].platformColor : UIColor.systemRed

        switch currentState {
        case "running":
            let tint: UIColor = switch activityState {
            case .blocked: yellowTint
            case .error: redTint
            case .working: theme.infoColor
            default: greenTint
            }
            statusDot.backgroundColor = tint
            statePill.applyStyle(foreground: tint, background: tint.withAlphaComponent(isDark ? 0.18 : 0.12))
        case "starting", "dormant":
            statusDot.backgroundColor = yellowTint
            statePill.applyStyle(
                foreground: yellowTint,
                background: yellowTint.withAlphaComponent(isDark ? 0.18 : 0.12)
            )
        case "lost":
            statusDot.backgroundColor = redTint
            statePill.applyStyle(
                foreground: redTint,
                background: redTint.withAlphaComponent(isDark ? 0.20 : 0.12)
            )
        default:
            statusDot.backgroundColor = .tertiaryLabel
            statePill.applyStyle(
                foreground: theme.secondaryForegroundColor,
                background: .tertiarySystemFill
            )
        }

        branchBadge.applyAppearance(theme: theme)
        tokenBadge.applyAppearance(theme: theme)
    }
}

private extension UIColor {
    func blended(with overlay: UIColor, alpha: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              overlay.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else {
            return self
        }
        let t = max(0, min(1, alpha))
        return UIColor(
            red: r1 * (1 - t) + r2 * t,
            green: g1 * (1 - t) + g2 * t,
            blue: b1 * (1 - t) + b2 * t,
            alpha: a1
        )
    }
}

private final class CapsulePillLabel: UILabel {
    private let insets = UIEdgeInsets(top: 1.5, left: 6, bottom: 1.5, right: 6)

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .systemFont(ofSize: 10.5, weight: .semibold)
        )
        adjustsFontForContentSizeCategory = true
        textAlignment = .center
        layer.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let base = super.intrinsicContentSize
        return CGSize(
            width: base.width + insets.left + insets.right,
            height: base.height + insets.top + insets.bottom
        )
    }

    func applyStyle(foreground: UIColor, background: UIColor) {
        textColor = foreground
        backgroundColor = background
    }
}

private final class GitBranchPillView: UIView {
    private let iconView = UIImageView()
    private let branchLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.masksToBounds = true

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        iconView.image = UIImage(systemName: "arrow.triangle.branch", withConfiguration: symbolConfig)
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        branchLabel.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .monospacedSystemFont(ofSize: 10.5, weight: .medium)
        )
        branchLabel.adjustsFontForContentSizeCategory = true
        branchLabel.lineBreakMode = .byTruncatingTail
        branchLabel.numberOfLines = 1

        let stack = UIStackView(arrangedSubviews: [iconView, branchLabel])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6.5),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6.5),
            branchLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 128),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    func configure(branch: String) {
        branchLabel.text = branch
        accessibilityLabel = branch
    }

    func applyAppearance(theme: TerminalTheme) {
        let tint = theme.infoColor
        iconView.tintColor = tint
        branchLabel.textColor = tint
        backgroundColor = tint.withAlphaComponent(theme.isDark ? 0.16 : 0.10)
    }
}

private final class TokenUsagePillView: UIView {
    private let usageLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        layer.masksToBounds = true

        usageLabel.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .monospacedSystemFont(ofSize: 10.5, weight: .medium)
        )
        usageLabel.adjustsFontForContentSizeCategory = true
        usageLabel.lineBreakMode = .byClipping
        usageLabel.numberOfLines = 1
        usageLabel.setContentHuggingPriority(.required, for: .horizontal)
        usageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        usageLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(usageLabel)

        NSLayoutConstraint.activate([
            usageLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            usageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            usageLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            usageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String) {
        usageLabel.text = text
        accessibilityLabel = text
    }

    func applyAppearance(theme: TerminalTheme) {
        usageLabel.textColor = theme.secondaryForegroundColor
        backgroundColor = theme.foreground.platformColor.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
    }
}
