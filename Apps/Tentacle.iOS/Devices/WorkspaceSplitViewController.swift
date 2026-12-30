import UIKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

/// Lightweight LRU pool keeping up to 4 active iOS terminal connections and Metal
/// surfaces warm across quick session switches, avoiding full reconnect + snapshot reload.
@MainActor
final class MobileTerminalSessionPool {
    struct Entry {
        let model: TerminalModel
        let surface: TerminalSurface
    }

    private let maxEntries = 4
    private var entries: [HomeSessionKey: Entry] = [:]
    private var order: [HomeSessionKey] = []
    private var activeKey: HomeSessionKey?
    private var visible = Set<HomeSessionKey>()

    func reserve(hostID: String, sessions: [String], focused: String) {
        visible = Set(sessions.map { HomeSessionKey(hostID: hostID, sessionID: $0) })
        let focus = HomeSessionKey(hostID: hostID, sessionID: focused)
        if let previous = activeKey, previous != focus {
            entries[previous]?.model.isFocused = false
        }
        activeKey = focus
        if UIApplication.shared.applicationState != .background { entries[focus]?.model.isFocused = true }
    }
    private nonisolated(unsafe) var memoryObserver: NSObjectProtocol?

    init() {
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evictInactive()
            }
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
    }

    func checkout(
        connection: HostConnection,
        session: RemoteSession,
        workspace: WorkspaceModel?,
        autoFocusKeyboard: Bool,
        inPane: Bool = false
    ) -> Entry {
        let key = HomeSessionKey(hostID: connection.id, sessionID: session.id)
        if !inPane { reserve(hostID: connection.id, sessions: [session.id], focused: session.id) }

        if let existing = entries[key] {
            order.removeAll { $0 == key }
            order.append(key)
            existing.model.isFocused = key == activeKey
            return existing
        }

        let model = TerminalModel(
            connection: connection,
            sessionID: session.id,
            automaticallyAcquireInput: autoFocusKeyboard,
            supportsTerminalReplies: workspace?.supportsTerminalReplies(for: connection.id)
        )
        model.isFocused = key == activeKey
        model.rememberDesktopSize(cols: session.cols, rows: session.rows)
        let surface = TerminalSurface(model: model)
        let entry = Entry(model: model, surface: surface)
        entries[key] = entry
        order.append(key)
        trimOverflow()
        return entry
    }

    func evict(hostID: String, sessionID: String) {
        let key = HomeSessionKey(hostID: hostID, sessionID: sessionID)
        visible.remove(key)
        if activeKey == key { activeKey = nil }
        order.removeAll { $0 == key }
        if let removed = entries.removeValue(forKey: key) {
            removed.model.disconnect()
            removed.surface.close()
        }
    }

    func evictHost(_ id: String) {
        for key in order where key.hostID == id {
            evict(hostID: id, sessionID: key.sessionID)
        }
    }

    func evictInactive() {
        for key in order where !visible.contains(key) || entries[key]?.surface.window == nil {
            evict(hostID: key.hostID, sessionID: key.sessionID)
        }
    }

    private func trimOverflow() {
        while order.count > maxEntries {
            guard let oldest = order.first(where: { !visible.contains($0) }) else { break }
            order.removeAll { $0 == oldest }
            if let removed = entries.removeValue(forKey: oldest) {
                removed.model.disconnect()
                removed.surface.close()
            }
        }
    }
}

/// Adaptive iPhone single-stack / iPad two-column workspace container (inspired by T3 Code's AdaptiveWorkspaceLayout).
final class WorkspaceSplitViewController: UISplitViewController, UISplitViewControllerDelegate {
    let model = WorkspaceModel()
    private let sessionPool = MobileTerminalSessionPool()
    private let paneStore = WorkspacePaneLayoutStore()
    private var detail: UIViewController? {
        if isCollapsed { return primaryNavigation.topViewController }
        return (viewController(for: .secondary) as? UINavigationController)?.topViewController
    }
    private lazy var directoryController = DeviceDirectoryViewController(model: model)
    private lazy var primaryNavigation = UINavigationController(rootViewController: directoryController)
    private lazy var emptyDetailController = EmptyTerminalDetailViewController()

    init() {
        super.init(style: .doubleColumn)
        delegate = self
        preferredDisplayMode = .oneBesideSecondary
        preferredSplitBehavior = .tile
        minimumPrimaryColumnWidth = 300
        maximumPrimaryColumnWidth = 380

        model.onConnectionInvalidated = { [weak self] id in
            self?.invalidateTerminals(hostID: id)
        }
        model.activityStore.onWorkspaceRefreshNeeded = { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await model.refreshHost(id, background: true)
                reconcileDetail(hostID: id)
            }
        }
        directoryController.onOpenSession = { [weak self] connection, session, autoFocusKeyboard in
            self?.showTerminal(connection: connection, session: session, autoFocusKeyboard: autoFocusKeyboard)
        }

        setViewController(primaryNavigation, for: .primary)
        setViewController(UINavigationController(rootViewController: emptyDetailController), for: .secondary)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Register at the split root so the first hardware command works even
    // when UIKit starts with focus in the sidebar.
    override var keyCommands: [UIKeyCommand]? {
        guard detail is PadWorkbenchController else { return super.keyCommands }
        let commands = CommandRegistry.shared.keyCommands([.previousTerminal, .nextTerminal, .toggleZoomPane, .palette, .compose, .search, .history], selector: #selector(paneCommand(_:)))
        return commands + (super.keyCommands ?? [])
    }

    @objc private func paneCommand(_ command: UIKeyCommand) {
        guard let name = command.propertyList as? String, let action = WorkbenchCommand(rawValue: name) else { return }
        (detail as? PadWorkbenchController)?.handleCommand(action)
    }

    func showScope(hostID: String, workspace: RemoteWorkspace?) {
        primaryNavigation.popToRootViewController(animated: false)
        directoryController.showScope(hostID: hostID, workspace: workspace)
        if !isCollapsed { show(.primary) }
    }

    fileprivate func revealFocusedPane() {
        if !isCollapsed { directoryController.refreshSidebarSelection() }
    }

    func continueSession(hostID: String, sessionID: String) {
        primaryNavigation.popToRootViewController(animated: false)
        directoryController.continueSession(hostID: hostID, sessionID: sessionID)
    }

    var activeDetailSession: HomeSessionKey? {
        if let pad = detail as? PadWorkbenchController { return pad.activeKey }
        guard let terminal = detail as? RemoteTerminalViewController else { return nil }
        return HomeSessionKey(hostID: terminal.connection.id, sessionID: terminal.remoteSession.id)
    }

    private func invalidateTerminals(hostID: String) {
        sessionPool.evictHost(hostID)
        if isCollapsed, activeDetailSession?.hostID == hostID, let current = detail {
            current.presentedViewController?.dismiss(animated: false)
            primaryNavigation.popToRootViewController(animated: false)
        }
        if activeDetailSession?.hostID == hostID {
            viewController(for: .secondary)?.presentedViewController?.dismiss(animated: false)
            setViewController(UINavigationController(rootViewController: emptyDetailController), for: .secondary)
        }
    }

    private func reconcileDetail(hostID: String) {
        guard let key = activeDetailSession, key.hostID == hostID,
              let host = model.hosts[hostID], host.phase == .online,
              let connection = model.connections.first(where: { $0.id == hostID }) else { return }
        guard let session = host.sessions.first(where: { $0.id == key.sessionID }) else {
            sessionPool.evict(hostID: hostID, sessionID: key.sessionID)
            if let pad = detail as? PadWorkbenchController,
               let other = host.sessions.first(where: { pad.tree.sessions.contains($0.id) }) {
                model.focus(hostID: hostID, sessionID: other.id)
                showTerminal(connection: connection, session: other)
            } else if isCollapsed {
                primaryNavigation.popToRootViewController(animated: false)
            } else {
                setViewController(UINavigationController(rootViewController: emptyDetailController), for: .secondary)
            }
            return
        }
        guard traitCollection.userInterfaceIdiom == .pad, model.selectedHostID == hostID,
              let nodes = model.remotePaneNodes else { return }
        let updated = PaneLayout.decodeNodes(nodes)?.visibleSplit(focused: session.id, live: Set(model.scopedPaneIDs))
        let pad = detail as? PadWorkbenchController
        guard updated != pad?.tree else { return }
        let keyboard = pad?.hasTerminalFocus ?? (detail as? RemoteTerminalViewController)?.hasTerminalFocus ?? false
        showTerminal(connection: connection, session: session, autoFocusKeyboard: keyboard)
    }

    private func showTerminal(connection: HostConnection, session: RemoteSession, autoFocusKeyboard: Bool = false,
                              restoringRemote: Bool = true) {
        guard model.connections.contains(where: {
            $0.id == connection.id && $0.token == connection.token && $0.certificateSHA256 == connection.certificateSHA256
        }) else { return }
        if traitCollection.userInterfaceIdiom == .pad {
            let scope = model.paneScope
            let key = WorkspacePaneLayoutStore.splitKey(hostID: connection.id, workspaceID: scope)
            let live = model.scopedPaneIDs
            if restoringRemote, let nodes = model.remotePaneNodes, model.selectedHostID == connection.id {
                paneStore.saveSplitTree(PaneLayout.decodeNodes(nodes)?.retaining(Set(live)), key: key)
            }
            if let tree = paneStore.restoredSplitTree(key: key, liveSessions: live), tree.sessions.contains(session.id) {
                if let pad = detail as? PadWorkbenchController, pad.connection.id == connection.id, pad.scope == scope {
                    pad.display(tree, focused: session.id, keyboard: autoFocusKeyboard)
                } else {
                    let pad = PadWorkbenchController(connection: connection, scope: scope, tree: tree,
                                                     focused: session.id, owner: self, keyboard: autoFocusKeyboard)
                    presentDetail(pad)
                }
                return
            }
        }
        let terminal = makeTerminal(connection, session, keyboard: autoFocusKeyboard, inPane: false)
        if traitCollection.userInterfaceIdiom == .pad {
            terminal.paneMenu = splitButton(connection: connection, focused: session.id, tree: .pane(session.id))
        }
        presentDetail(terminal)
    }

    fileprivate func makeTerminal(_ connection: HostConnection, _ session: RemoteSession,
                                  keyboard autoFocusKeyboard: Bool, inPane: Bool) -> RemoteTerminalViewController {
        let pooled = sessionPool.checkout(
            connection: connection,
            session: session,
            workspace: model,
            autoFocusKeyboard: autoFocusKeyboard,
            inPane: inPane
        )
        return RemoteTerminalViewController(
            connection: connection,
            session: session,
            workspace: model,
            pooledModel: pooled.model,
            pooledSurface: pooled.surface,
            autoFocusKeyboard: autoFocusKeyboard,
            onSwitchSession: { [weak self] next, focus in
                self?.showTerminal(connection: connection, session: next, autoFocusKeyboard: focus)
            },
            onClosePooled: { [weak self] hostID, sessionID in
                self?.sessionPool.evict(hostID: hostID, sessionID: sessionID)
            }
        )
    }

    fileprivate func reserve(_ connection: HostConnection, _ ids: [String], focused: String) {
        sessionPool.reserve(hostID: connection.id, sessions: ids, focused: focused)
    }

    fileprivate func changeLayout(_ layout: PaneLayout, connection: HostConnection, focus: String) {
        guard model.selectedHostID == connection.id,
              let session = model.sessions.first(where: { $0.id == focus }),
              Set(layout.sessions).isSubset(of: model.scopedPaneIDs) else { return }
        let scope = model.paneScope
        let key = WorkspacePaneLayoutStore.splitKey(hostID: connection.id, workspaceID: scope)
        let split = layout.sessions.count > 1 ? layout : nil
        paneStore.saveSplitTree(split, key: key)
        model.focus(hostID: connection.id, sessionID: focus)
        showTerminal(connection: connection, session: session, restoringRemote: false)
        Task { [weak self] in
            guard let self else { return }
            await model.savePaneLayout(split, hostID: connection.id, scope: scope)
            reconcileDetail(hostID: connection.id)
        }
    }

    fileprivate func splitButton(connection: HostConnection, focused: String, tree: PaneLayout) -> UIBarButtonItem {
        let menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] complete in
            guard let self, model.selectedHostID == connection.id else { complete([]); return }
            var items: [UIMenuElement] = []
            if tree.sessions.count < 4 {
                let candidates = model.orderedSessions(for: connection.id).filter {
                    model.scopedPaneIDs.contains($0.id) && !tree.sessions.contains($0.id)
                }
                for axis in [PaneSplitAxis.horizontal, .vertical] {
                    let create = UIAction(title: L10n.string(.menuNewTerminal), image: UIImage(systemName: "plus")) { [weak self] _ in
                        guard let self, let source = model.sessions.first(where: { $0.id == focused }) else { return }
                        let target = model.creationTarget(hostID: connection.id, beside: focused)
                        Task { [weak self] in
                            guard let self else { return }
                            let created = await model.create(title: L10n.string(.workspaceDefaultTabName),
                                                             cwd: source.cwd, preset: .terminal, target: target)
                            guard activeDetailSession == HomeSessionKey(hostID: connection.id, sessionID: focused) else { return }
                            guard let created else {
                                let alert = UIAlertController(title: L10n.string(.iosNewSessionCreateFailed),
                                                              message: model.error, preferredStyle: .alert)
                                alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
                                detail?.present(alert, animated: true)
                                return
                            }
                            changeLayout(tree.inserting(created.id, nextTo: focused, axis: axis),
                                         connection: connection, focus: created.id)
                        }
                    }
                    let actions = [create] + candidates.map { session in
                        UIAction(title: session.title, subtitle: (session.cwd as NSString).lastPathComponent, image: UIImage(systemName: "terminal")) { [weak self] _ in
                            self?.changeLayout(tree.inserting(session.id, nextTo: focused, axis: axis),
                                               connection: connection, focus: session.id)
                        }
                    }
                    items.append(UIMenu(title: L10n.string(axis == .horizontal ? .multiAgentSplitHorizontal : .multiAgentSplitVertical),
                                        image: UIImage(systemName: axis == .horizontal ? "rectangle.split.2x1" : "rectangle.split.1x2"),
                                        children: actions))
                }
            }
            if tree.sessions.count > 1 {
                items.append(UIAction(title: L10n.string(.paneRotate), image: UIImage(systemName: "rotate.right")) { [weak self] _ in
                    self?.changeLayout(tree.rotatingParent(of: focused), connection: connection, focus: focused)
                })
                items.append(UIAction(title: L10n.string(.paneBalance), image: UIImage(systemName: "equal")) { [weak self] _ in
                    self?.changeLayout(tree.balanced, connection: connection, focus: focused)
                })
                if let remaining = tree.retaining(Set(tree.sessions).subtracting([focused])), let first = remaining.sessions.first {
                    items.append(UIAction(title: L10n.string(.multiAgentSplitClose), image: UIImage(systemName: "rectangle.badge.minus")) { [weak self] _ in
                        self?.changeLayout(remaining, connection: connection, focus: first)
                    })
                }
            }
            complete(items)
        }])
        let item = UIBarButtonItem(image: UIImage(systemName: "rectangle.split.2x1"), menu: menu)
        item.accessibilityLabel = L10n.string(.workspaceLayoutDisplay)
        item.accessibilityIdentifier = "pad-split"
        return item
    }

    private func presentDetail(_ terminal: UIViewController) {
        defer {
            if traitCollection.userInterfaceIdiom == .pad { UIMenuSystem.main.setNeedsRebuild() }
        }
        if isCollapsed {
            if primaryNavigation.topViewController is RemoteTerminalViewController || primaryNavigation.topViewController is PadWorkbenchController {
                var stack = primaryNavigation.viewControllers
                stack.removeLast()
                stack.append(terminal)
                primaryNavigation.setViewControllers(stack, animated: false)
            } else {
                primaryNavigation.pushViewController(terminal, animated: true)
            }
        } else {
            let detailNav = UINavigationController(rootViewController: terminal)
            setViewController(detailNav, for: .secondary)
            show(.secondary)
            directoryController.refreshSidebarSelection()
        }
    }

    func splitViewController(
        _ svc: UISplitViewController,
        topColumnForCollapsingToProposedTopColumn proposedTopColumn: UISplitViewController.Column
    ) -> UISplitViewController.Column {
        // Keep the session list as root when collapsing on iPhone unless a terminal is actively open.
        if let secondaryNav = viewController(for: .secondary) as? UINavigationController,
           secondaryNav.topViewController is RemoteTerminalViewController || secondaryNav.topViewController is PadWorkbenchController {
            return .secondary
        }
        return .primary
    }
}

/// Only the visible leaves own UIKit children. Zoom and compact reflow are local.
private final class PadWorkbenchController: UIViewController {
    let connection: HostConnection
    let scope: String
    private(set) var tree: PaneLayout
    private var focused: String
    private weak var owner: WorkspaceSplitViewController?
    private var zoomed = false
    private weak var currentHandoff: RemoteTerminalViewController?
    private var wantsKeyboard: Bool
    private final class Canvas: UIView {
        var didResize: (() -> Void)?
        private var previousSize: CGSize = .zero
        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != previousSize else { return }
            previousSize = bounds.size
            didResize?()
        }
    }
    private let canvas = Canvas()
    var hasTerminalFocus: Bool { panes[focused]?.hasTerminalFocus == true }
    private var panes: [String: RemoteTerminalViewController] = [:]
    private var headers: [String: UIButton] = [:]
    private var paneTheme: TerminalTheme?
    private var toolbarTarget: String?
    var activeKey: HomeSessionKey { .init(hostID: connection.id, sessionID: focused) }

    init(connection: HostConnection, scope: String, tree: PaneLayout, focused: String,
         owner: WorkspaceSplitViewController, keyboard: Bool) {
        self.connection = connection
        self.scope = scope
        self.tree = tree
        self.focused = focused
        self.owner = owner
        wantsKeyboard = keyboard
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyPaneAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyPaneAppearance()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(applyPaneAppearance),
            name: AppAppearanceManager.didChangeNotification, object: nil)
        canvas.didResize = { [weak self] in self?.layoutPanes() }
        canvas.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(canvas)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor)
        ])
        navigationItem.largeTitleDisplayMode = .never
    }

    @objc private func applyPaneAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        guard paneTheme != theme else { return }
        paneTheme = theme
        view.backgroundColor = theme.sidebarBackground.platformColor
        view.tintColor = theme.controlTint
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem, backgroundColor: theme.sidebarBackground.platformColor, theme: theme
        )
        // Redraw even when focus and geometry remain unchanged.
        for (id, header) in headers {
            configure(header, title: header.configuration?.title ?? "", active: id == focused, theme: theme)
        }
        view.setNeedsLayout()
    }

    private func configure(_ header: UIButton, title: String, active: Bool, theme: TerminalTheme) {
        // UIKit's selected .tinted() forces white ink on light accents.
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = active ? theme.labelOnAccent : theme.foreground.platformColor
        config.background.backgroundColor = active ? theme.controlTint : theme.surfaceBackground.platformColor
        config.image = UIImage(systemName: active ? "terminal.fill" : "terminal")
        config.imagePadding = 8
        config.title = title
        config.titleLineBreakMode = .byTruncatingTail
        config.cornerStyle = .medium
        header.configuration = config
        header.accessibilityTraits = active ? [.button, .selected] : .button
    }

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !hasTerminalFocus { becomeFirstResponder() }
    }

    func display(_ layout: PaneLayout, focused id: String, keyboard: Bool) {
        if tree != layout {
            toolbarTarget = nil
            zoomed = false
        }
        tree = layout
        focus(id, keyboard: keyboard)
    }

    private func focus(_ id: String, keyboard: Bool) {
        guard let owner, tree.sessions.contains(id) else { return }
        if id != focused {
            panes[focused]?.blurPane()
            focused = id
        }
        wantsKeyboard = keyboard
        owner.model.focus(hostID: connection.id, sessionID: id)
        owner.model.activityStore.acknowledge(hostID: connection.id, sessionID: id)
        owner.revealFocusedPane()
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPanes()
    }

    private func layoutPanes() {
        guard let owner, canvas.bounds.width > 0, canvas.bounds.height > 0 else { return }
        var available = canvas.bounds
        let keyboardTop = view.keyboardLayoutGuide.layoutFrame.minY - canvas.frame.minY
        if keyboardTop > 0 { available.size.height = min(available.height, keyboardTop) }
        let presentation = tree.tabletPresentation(in: available, focused: focused, zoomed: zoomed)
        let ids = presentation.sessions
        for id in Array(panes.keys) where !ids.contains(id) {
            guard let old = panes.removeValue(forKey: id) else { continue }
            old.blurPane()
            old.willMove(toParent: nil)
            old.view.removeFromSuperview()
            old.removeFromParent()
            headers.removeValue(forKey: id)?.removeFromSuperview()
            if toolbarTarget == id { toolbarTarget = nil }
        }
        owner.reserve(connection, ids, focused: focused)
        for placement in presentation.geometry(in: available, gap: 6).panes {
            let id = placement.id
            guard let session = owner.model.hosts[connection.id]?.sessions.first(where: { $0.id == id }) else { continue }
            if panes[id] == nil {
                let child = owner.makeTerminal(connection, session, keyboard: false, inPane: true)
                child.onPaneFocus = { [weak self] in
                    guard let self, focused != id else { return }
                    focus(id, keyboard: panes[focused]?.hasTerminalFocus == true)
                }
                panes[id] = child
                let header = UIButton(type: .system)
                header.contentHorizontalAlignment = .leading
                header.accessibilityIdentifier = "pane-" + id
                header.addAction(UIAction { [weak self] _ in
                    guard let self else { return }
                    focus(id, keyboard: panes[focused]?.hasTerminalFocus == true)
                }, for: .touchUpInside)
                headers[id] = header
                canvas.addSubview(header)
                addChild(child)
                child.view.clipsToBounds = true
                canvas.addSubview(child.view)
                child.didMove(toParent: self)
            }
            guard let child = panes[id], let header = headers[id] else { continue }
            let active = id == focused
            let needsUpdate = header.configuration?.title != session.title || header.accessibilityTraits.contains(.selected) != active
            if let paneTheme, needsUpdate {
                configure(header, title: session.title, active: active, theme: paneTheme)
            }
            let rect = placement.rect.integral
            let frames = rect.divided(atDistance: 40, from: .minYEdge)
            header.frame = frames.slice
            child.view.frame = frames.remainder
            child.view.layer.borderWidth = active ? 1.5 : 0
            child.view.layer.borderColor = view.tintColor.cgColor
        }
        guard let current = panes[focused] else { return }
        if toolbarTarget != focused {
            toolbarTarget = focused
            let zoom = UIBarButtonItem(image: UIImage(systemName: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"),
                                       primaryAction: UIAction { [weak self] _ in self?.toggleZoom() })
            zoom.accessibilityLabel = L10n.string(.multiAgentSplitZoom)
            let keyboard = UIBarButtonItem(image: UIImage(systemName: "keyboard"), primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                focus(focused, keyboard: true)
            })
            keyboard.accessibilityLabel = L10n.string(.terminalShowKeyboard)
            let split = owner.splitButton(connection: connection, focused: focused, tree: self.tree)
            navigationItem.rightBarButtonItems = [split, zoom, keyboard] + (current.navigationItem.rightBarButtonItems ?? []).prefix(1)
            navigationItem.rightBarButtonItems?.forEach { $0.tintColor = view.tintColor }
            title = connection.displayLabel
        }
        if wantsKeyboard || current !== currentHandoff {
            current.focusPane(keyboard: wantsKeyboard)
            currentHandoff = current
            wantsKeyboard = false
        }
    }

    @objc private func toggleZoom() {
        zoomed.toggle()
        toolbarTarget = nil
        view.setNeedsLayout()
    }

    func handleCommand(_ action: WorkbenchCommand) {
        if action == .toggleZoomPane { toggleZoom(); return }
        if action != .nextTerminal && action != .previousTerminal {
            panes[focused]?.executeCommand(action)
            return
        }
        guard let next = tree.neighbor(of: focused, offset: action == .nextTerminal ? 1 : -1) else { return }
        focus(next, keyboard: panes[focused]?.hasTerminalFocus == true)
    }
}

private final class EmptyTerminalDetailViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        applyCanvasAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyCanvasAppearance()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appearanceChanged(_:)),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languageChanged(_:)),
            name: LocalizationStore.didChangeNotification,
            object: nil
        )

    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appearanceChanged(_ note: Notification) {
        applyCanvasAppearance()
    }

    @objc private func languageChanged(_ note: Notification) {
        applyCanvasAppearance()
    }

    private func applyCanvasAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.background.platformColor
        view.backgroundColor = canvas
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem, backgroundColor: canvas, theme: theme
        )
        var config = UIContentUnavailableConfiguration.empty()
        config.image = UIImage(systemName: "terminal")
        config.imageProperties.tintColor = theme.controlTint
        config.text = L10n.string(.iosSplitEmptyTitle)
        config.textProperties.color = theme.foreground.platformColor
        config.secondaryText = L10n.string(.iosSplitEmptyMessage)
        config.secondaryTextProperties.color = theme.secondaryForegroundColor
        contentUnavailableConfiguration = config
    }
}
