import UIKit
import SafariServices
import Observation
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

final class ConnectionsViewController: UITableViewController, @MainActor SFSafariViewControllerDelegate {
    private enum Section: Equatable {
        case tailscaleDevices
        case savedHosts
        case tailscaleAccount
        case directAddress
        case appearance
        case language
        case about
    }

    private enum AppearanceRow: Int, CaseIterable {
        case mode
        case appIcon
        case lightPalette
        case darkPalette
    }

    private enum AboutRow: Int, CaseIterable {
        case telegram
        case rateOnAppStore
    }

    private let model: WorkspaceModel
    private let onConnected: () -> Void
    private let tailscale = EmbeddedTailscaleManager.shared
    private let tailscaleSwitch = UISwitch()
    private let versionFooterView = UIView()
    private let versionLabel = UILabel()
    private var saved: [HostConnection] = []
    private var tailscalePeers: [TailscalePeerDevice] = []
    private var messages: [String: String] = [:]
    private var operation: Task<Void, Never>?
    private var refreshOperation: Task<Void, Never>?
    private var generation = UUID()
    private var refreshGeneration = UUID()
    private var busyKey: String?
    private var observing = false
    private var visible = false
    private var wasTailscaleRunning = false
    private var autoOpenTailscaleLogin = false

    private var otherSavedHosts: [HostConnection] {
        guard tailscale.isRunning else { return saved }
        return saved.filter { conn in
            !tailscalePeers.contains { $0.matches(connection: conn) }
        }
    }

    private var sections: [Section] {
        if tailscale.isRunning {
            var list: [Section] = [.tailscaleDevices]
            if !otherSavedHosts.isEmpty { list.append(.savedHosts) }
            list.append(.tailscaleAccount)
            list.append(.directAddress)
            list.append(.appearance)
            list.append(.language)
            list.append(.about)
            return list
        } else {
            var list: [Section] = []
            if !saved.isEmpty { list.append(.savedHosts) }
            list.append(.tailscaleAccount)
            list.append(.directAddress)
            list.append(.appearance)
            list.append(.language)
            list.append(.about)
            return list
        }
    }

    init(model: WorkspaceModel, onConnected: @escaping () -> Void) {
        self.model = model
        self.onConnected = onConnected
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.commonSettings)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "connection")
        tableView.register(AppearanceMenuCell.self, forCellReuseIdentifier: AppearanceMenuCell.reuseID)
        tableView.register(AppIconMenuCell.self, forCellReuseIdentifier: AppIconMenuCell.reuseID)
        tableView.register(PaletteMenuCell.self, forCellReuseIdentifier: PaletteMenuCell.reuseID)
        tableView.register(LanguageMenuCell.self, forCellReuseIdentifier: LanguageMenuCell.reuseID)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 70
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "plus"), primaryAction: UIAction { [weak self] _ in self?.address() })
        navigationItem.rightBarButtonItem?.accessibilityLabel = L10n.string(.connectByAddressTitle)
        tailscaleSwitch.addTarget(self, action: #selector(tailscaleToggled(_:)), for: .valueChanged)
        configureVersionFooter()
        NotificationCenter.default.addObserver(self, selector: #selector(background(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foreground(_:)), name: UIScene.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(networkPathChanged(_:)), name: NetworkPathMonitor.pathDidChangeNotification, object: NetworkPathMonitor.shared)
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged(_:)), name: AppAppearanceManager.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged(_:)), name: LocalizationStore.didChangeNotification, object: nil)
        applyThemeAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateVersionFooterLayout()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
        AppAppearanceManager.shared.syncAppIconFromSystem()
        visible = true
        observing = false
        observe()
        refresh()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        visible = false
        cancelWork()
    }
    deinit {
        operation?.cancel()
        refreshOperation?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
    @objc private func background(_ notification: Notification) {
        guard notification.object as? UIScene === view.window?.windowScene else { return }
        cancelWork()
    }
    @objc private func foreground(_ notification: Notification) {
        guard visible, notification.object as? UIScene === view.window?.windowScene else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.tailscale.handleForegroundResume()
            self.refresh()
        }
    }
    @objc private func networkPathChanged(_ notification: Notification) {
        guard visible else { return }
        let isOnline = notification.userInfo?[NetworkPathMonitor.isOnlineUserInfoKey] as? Bool ?? false
        let requiresRecovery = notification.userInfo?[NetworkPathMonitor.requiresRecoveryUserInfoKey] as? Bool ?? false
        guard isOnline, requiresRecovery else { return }
        refresh()
    }
    @objc private func appearanceChanged(_ notification: Notification) {
        applyThemeAppearance()
        syncVisibleAppearanceCell()
    }
    @objc private func languageChanged(_ notification: Notification) {
        title = L10n.string(.commonSettings)
        navigationItem.rightBarButtonItem?.accessibilityLabel = L10n.string(.connectByAddressTitle)
        versionLabel.text = L10n.string(.settingsAboutVersionFooterFormat, AppMetadata.currentBundleVersion())
        reload()
    }
    private func applyThemeAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(isDark: traitCollection.userInterfaceStyle == .dark)
        let sidebarColor = theme.sidebarBackground.platformColor
        view.backgroundColor = sidebarColor
        tableView.backgroundColor = sidebarColor

        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: sidebarColor,
            theme: theme
        )

        for cell in tableView.visibleCells {
            var bg = UIBackgroundConfiguration.listGroupedCell()
            bg.backgroundColor = theme.surfaceBackground.platformColor
            cell.backgroundConfiguration = bg
        }
    }
    private func syncVisibleAppearanceCell() {
        let manager = AppAppearanceManager.shared
        for cell in tableView.visibleCells {
            if let appearanceCell = cell as? AppearanceMenuCell {
                appearanceCell.syncSelection(manager.appearance)
            } else if let iconCell = cell as? AppIconMenuCell {
                iconCell.syncSelection(manager.appIcon, traits: traitCollection)
            } else if let paletteCell = cell as? PaletteMenuCell {
                paletteCell.syncCurrentSelection()
            }
        }
    }
    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.tailscale.refreshPeers()
            self.refresh()
        }
    }
    private func cancelWork() {
        generation = UUID()
        refreshGeneration = UUID()
        operation?.cancel(); operation = nil
        refreshOperation?.cancel(); refreshOperation = nil
        if let busyKey { messages[busyKey] = L10n.string(.iosConnPausedTapContinue) }
        busyKey = nil
        refreshControl?.endRefreshing()
        reload()
    }
    private func observe() {
        guard !observing else { return }
        observing = true
        withObservationTracking {
            _ = model.connections
            _ = model.hosts
            _ = tailscale.enabled
            _ = tailscale.state
            _ = tailscale.busy
            _ = tailscale.peers
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observing = false
                let nowRunning = self.tailscale.isRunning
                let becameRunning = nowRunning && !self.wasTailscaleRunning
                self.wasTailscaleRunning = nowRunning
                if nowRunning || !self.tailscale.enabled {
                    self.autoOpenTailscaleLogin = false
                }
                if self.visible {
                    self.reload()
                    if becameRunning { self.refresh() }
                    self.presentTailscaleLoginIfPending()
                    self.observe()
                }
            }
        }
    }
    private func reload() {
        saved = model.connections
        tailscalePeers = tailscale.peers
        if isViewLoaded {
            tableView.reloadData()
            if view.window != nil {
                tableView.layoutIfNeeded()
                updateVersionFooterLayout()
            }
        }
    }
    @objc private func refresh() {
        refreshOperation?.cancel()
        let ticket = UUID()
        refreshGeneration = ticket
        reload()
        refreshOperation = Task { [weak self] in
            guard let self else { return }
            await self.tailscale.refreshPeers()
            await self.model.refreshAllHosts()
            guard self.refreshGeneration == ticket else { return }
            self.refreshControl?.endRefreshing()
            self.reload()
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .tailscaleDevices:
            return max(1, tailscalePeers.count)
        case .savedHosts:
            return otherSavedHosts.count
        case .tailscaleAccount:
            return (tailscale.loginURL != nil || tailscale.isRunning) ? 2 : 1
        case .directAddress:
            return 1
        case .appearance:
            return AppearanceRow.allCases.count
        case .language:
            return 1
        case .about:
            return AboutRow.allCases.count
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .tailscaleDevices: return L10n.string(.tailscaleDevicesSection)
        case .savedHosts: return L10n.string(.iosConnSectionSaved)
        case .tailscaleAccount: return L10n.string(.clientTailscaleSection)
        case .directAddress: return L10n.string(.connectByAddressTitle)
        case .appearance: return L10n.string(.settingsGeneralAppearanceSection)
        case .language: return L10n.string(.settingsGeneralLanguageSection)
        case .about: return L10n.string(.settingsTabAbout)
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .tailscaleDevices: return L10n.string(.tailscaleDevicesFooter)
        case .savedHosts: return L10n.string(otherSavedHosts.isEmpty ? .iosConnFooterSavedEmpty : .iosConnFooterSavedNonEmpty)
        case .tailscaleAccount: return L10n.string(.clientTailscaleFooter)
        case .directAddress: return L10n.string(.directNetworkGuide)
        case .appearance: return L10n.string(.settingsTerminalAppearanceHint)
        case .language: return L10n.string(.settingsGeneralLanguageHint)
        case .about: return nil
        }
    }

    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        let theme = AppAppearanceManager.shared.resolvedTheme(isDark: traitCollection.userInterfaceStyle == .dark)
        var bg = UIBackgroundConfiguration.listGroupedCell()
        bg.backgroundColor = theme.surfaceBackground.platformColor
        cell.backgroundConfiguration = bg
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if sections[indexPath.section] == .language {
            let cell = tableView.dequeueReusableCell(withIdentifier: LanguageMenuCell.reuseID, for: indexPath) as! LanguageMenuCell
            cell.configure(selected: L10n.currentLanguage) { selected in
                L10n.selectLanguage(selected)
            }
            return cell
        }
        if sections[indexPath.section] == .appearance {
            let row = AppearanceRow(rawValue: indexPath.row) ?? .mode
            switch row {
            case .mode:
                let cell = tableView.dequeueReusableCell(withIdentifier: AppearanceMenuCell.reuseID, for: indexPath) as! AppearanceMenuCell
                cell.configure(selected: AppAppearanceManager.shared.appearance) { selected in
                    AppAppearanceManager.shared.set(selected)
                }
                return cell
            case .appIcon:
                let cell = tableView.dequeueReusableCell(withIdentifier: AppIconMenuCell.reuseID, for: indexPath) as! AppIconMenuCell
                cell.configure(selected: AppAppearanceManager.shared.appIcon, traits: traitCollection) { [weak self] selected in
                    AppAppearanceManager.shared.setAppIcon(selected) { error in
                        guard let error, let self else { return }
                        let alert = UIAlertController(
                            title: L10n.string(.settingsGeneralIconSwitchFailed),
                            message: error.localizedDescription,
                            preferredStyle: .alert
                        )
                        alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
                        self.present(alert, animated: true)
                    }
                }
                return cell
            case .lightPalette:
                let cell = tableView.dequeueReusableCell(withIdentifier: PaletteMenuCell.reuseID, for: indexPath) as! PaletteMenuCell
                cell.configureLight(selected: AppAppearanceManager.shared.lightTheme) { preset in
                    AppAppearanceManager.shared.setLightTheme(preset)
                }
                return cell
            case .darkPalette:
                let cell = tableView.dequeueReusableCell(withIdentifier: PaletteMenuCell.reuseID, for: indexPath) as! PaletteMenuCell
                cell.configureDark(selected: AppAppearanceManager.shared.darkTheme) { preset in
                    AppAppearanceManager.shared.setDarkTheme(preset)
                }
                return cell
            }
        }

        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let cell = tableView.dequeueReusableCell(withIdentifier: "connection", for: indexPath)
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.textProperties.color = theme.foreground.platformColor
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = theme.secondaryForegroundColor
        cell.accessoryView = nil
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        var itemBusyKey: String?

        switch sections[indexPath.section] {
        case .tailscaleDevices:
            if tailscalePeers.isEmpty {
                content.text = L10n.string(.tailscaleDevicesEmpty)
                content.textProperties.color = .secondaryLabel
                content.textProperties.font = .preferredFont(forTextStyle: .callout)
                content.image = Self.hostStatusImage(systemName: "desktopcomputer", tint: .tertiaryLabel)
                cell.accessoryType = .none
                cell.selectionStyle = .none
            } else {
                let peer = tailscalePeers[indexPath.row]
                let key = "peer:\(peer.id)"
                itemBusyKey = key
                let existing = model.existingConnection(for: peer)
                let hostState = existing.flatMap { model.hosts[$0.id] }

                let tint: UIColor = peer.online ? theme.positiveColor : .tertiaryLabel
                content.text = existing?.localizedDisplayLabel ?? peer.displayName
                content.image = Self.hostStatusImage(systemName: "desktopcomputer", tint: tint)

                if let message = messages[key] {
                    content.secondaryText = message
                    if message != L10n.string(.connectStatusConnecting) && message != L10n.string(.tailscaleDeviceConnecting) {
                        content.secondaryTextProperties.color = theme.destructiveColor
                    }
                } else if let existing, existing.id == model.selectedHostID, hostState?.phase == .online {
                    content.secondaryText = L10n.string(.sidebarStatusConnected)
                } else if peer.online {
                    if let ip = peer.ipv4, !ip.isEmpty {
                        content.secondaryText = L10n.string(.tailscaleDeviceOnlineIPDetail, ip)
                    } else {
                        content.secondaryText = L10n.string(.tailscaleDeviceOnlineDetail)
                    }
                } else {
                    if let ip = peer.ipv4, !ip.isEmpty {
                        content.secondaryText = L10n.string(.tailscaleDeviceOfflineIPDetail, ip)
                    } else {
                        content.secondaryText = L10n.string(.tailscaleDeviceOfflineDetail)
                    }
                }

                if let existing, existing.id == model.selectedHostID && hostState?.phase == .online {
                    cell.accessoryType = .checkmark
                } else {
                    cell.accessoryType = peer.online ? .disclosureIndicator : .none
                }
            }

        case .savedHosts:
            let host = otherSavedHosts[indexPath.row]
            let key = "host:\(host.id)"
            itemBusyKey = key
            let state = model.hosts[host.id]
            let dotColor: UIColor
            let status: String
            switch state?.phase {
            case .online:
                dotColor = theme.positiveColor
                status = L10n.string(.sidebarStatusConnected)
            case .connecting:
                dotColor = theme.warningColor
                status = L10n.string(.iosHostPhaseConnecting)
            case .failed:
                dotColor = theme.destructiveColor
                status = L10n.string(.iosConnSavedFailedDetail, state?.error ?? "")
            default:
                dotColor = .tertiaryLabel
                status = L10n.string(.iosConnSavedIdleDetail)
            }
            content.text = host.localizedDisplayLabel
            content.image = Self.hostStatusImage(systemName: "desktopcomputer", tint: dotColor)
            content.secondaryText = messages[key] ?? status
            if state?.phase == .failed { content.secondaryTextProperties.color = theme.destructiveColor }
            if host.id == model.selectedHostID && state?.phase == .online {
                cell.accessoryType = .checkmark
            }

        case .tailscaleAccount:
            if indexPath.row == 0 {
                let tint: UIColor
                switch tailscale.state {
                case .running: tint = theme.positiveColor
                case .needsLogin, .starting: tint = theme.warningColor
                case .failed: tint = theme.destructiveColor
                case .disabled: tint = .tertiaryLabel
                }
                content.text = L10n.string(.clientTailscaleToggle)
                if let account = tailscale.accountLoginName, tailscale.isRunning {
                    content.secondaryText = "\(account) · \(tailscale.statusText)"
                } else {
                    content.secondaryText = tailscale.statusText
                }
                if case .failed = tailscale.state { content.secondaryTextProperties.color = theme.destructiveColor }
                content.image = Self.hostStatusImage(systemName: "network", tint: tint)
                cell.accessoryType = .none
                cell.selectionStyle = tailscale.loginURL != nil ? .default : .none
                if tailscaleSwitch.isOn != tailscale.enabled {
                    tailscaleSwitch.setOn(tailscale.enabled, animated: false)
                }
                tailscaleSwitch.isEnabled = !tailscale.busy && EmbeddedTailscaleManager.isAvailable
                cell.accessoryView = tailscaleSwitch
            } else if tailscale.loginURL != nil {
                content.text = L10n.string(.clientTailscaleSignIn)
                content.textProperties.color = theme.accent.platformColor
                content.image = UIImage(systemName: "safari")
                cell.accessoryType = .disclosureIndicator
            } else {
                content.text = L10n.string(.clientTailscaleSignOut)
                content.textProperties.color = theme.destructiveColor
                content.image = Self.hostStatusImage(systemName: "rectangle.portrait.and.arrow.right", tint: theme.destructiveColor)
                cell.accessoryType = .none
            }

        case .directAddress:
            content.text = L10n.string(.iosConnDirectRowTitle)
            content.image = UIImage(systemName: "qrcode.viewfinder")
            content.secondaryText = L10n.string(.iosConnDirectRowDetail)

        case .appearance, .language:
            break

        case .about:
            switch AboutRow(rawValue: indexPath.row) {
            case .telegram:
                content.text = L10n.string(.settingsAboutTelegram)
                content.secondaryText = AppMetadata.telegramHandle
                content.image = UIImage(systemName: "paperplane")
                cell.accessoryType = .disclosureIndicator
            case .rateOnAppStore:
                content.text = L10n.string(.settingsAboutRateAppStore)
                content.secondaryText = L10n.string(.settingsAboutRateAppStoreDetail)
                content.image = UIImage(systemName: "star")
                cell.accessoryType = .disclosureIndicator
            case nil:
                break
            }
        }

        if let itemBusyKey, itemBusyKey == busyKey {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section] {
        case .tailscaleDevices:
            guard !tailscalePeers.isEmpty else { return }
            let peer = tailscalePeers[indexPath.row]
            let key = "peer:\(peer.id)"
            if busyKey != key { connectPeer(peer) }
        case .savedHosts:
            let connection = otherSavedHosts[indexPath.row]
            let key = "host:\(connection.id)"
            if busyKey != key { connect(connection) }
        case .tailscaleAccount:
            if indexPath.row == 0 {
                if let url = tailscale.loginURL {
                    let safari = SFSafariViewController(url: url)
                    safari.overrideUserInterfaceStyle = AppAppearanceManager.shared.appearance.userInterfaceStyle
                    safari.delegate = self
                    present(safari, animated: true)
                }
                return
            }
            if let url = tailscale.loginURL {
                let safari = SFSafariViewController(url: url)
                safari.overrideUserInterfaceStyle = AppAppearanceManager.shared.appearance.userInterfaceStyle
                safari.delegate = self
                present(safari, animated: true)
            } else if tailscale.isRunning {
                confirmTailscaleSignOut()
            }
        case .directAddress:
            address()
        case .appearance, .language:
            break
        case .about:
            switch AboutRow(rawValue: indexPath.row) {
            case .telegram:
                openExternalURL(AppMetadata.telegramURL)
            case .rateOnAppStore:
                openExternalURL(AppMetadata.appStoreReviewURL)
            case nil:
                break
            }
        }
    }

    private func configureVersionFooter() {
        versionFooterView.backgroundColor = .clear
        versionFooterView.frame = CGRect(x: 0, y: 0, width: max(320, view.bounds.width), height: 48)

        versionLabel.text = L10n.string(.settingsAboutVersionFooterFormat, AppMetadata.currentBundleVersion())
        versionLabel.font = .preferredFont(forTextStyle: .footnote)
        versionLabel.adjustsFontForContentSizeCategory = true
        versionLabel.textColor = .secondaryLabel
        versionLabel.textAlignment = .center
        versionLabel.numberOfLines = 0
        versionLabel.accessibilityIdentifier = "app-version-footer"
        versionLabel.translatesAutoresizingMaskIntoConstraints = false

        versionFooterView.addSubview(versionLabel)
        NSLayoutConstraint.activate([
            versionLabel.leadingAnchor.constraint(equalTo: versionFooterView.leadingAnchor, constant: 20),
            versionLabel.trailingAnchor.constraint(equalTo: versionFooterView.trailingAnchor, constant: -20),
            versionLabel.topAnchor.constraint(greaterThanOrEqualTo: versionFooterView.topAnchor, constant: 16),
            versionLabel.bottomAnchor.constraint(equalTo: versionFooterView.bottomAnchor, constant: -16),
        ])

        tableView.tableFooterView = versionFooterView
    }

    private func updateVersionFooterLayout() {
        guard tableView.tableFooterView === versionFooterView else { return }
        let width = tableView.bounds.width
        let height = tableView.bounds.height
        guard width > 0, height > 0 else { return }

        let labelWidth = max(0, width - 40)
        let labelHeight = ceil(
            versionLabel.sizeThatFits(CGSize(width: labelWidth, height: .greatestFiniteMagnitude)).height
        )
        let minHeight = max(48, labelHeight + 32)
        let currentFooterHeight = versionFooterView.frame.height
        let contentHeightWithoutFooter = max(0, tableView.contentSize.height - currentFooterHeight)
        let visibleHeight = max(0, height - tableView.safeAreaInsets.top - tableView.safeAreaInsets.bottom)
        let targetHeight = max(minHeight, floor(visibleHeight - contentHeightWithoutFooter))

        if abs(versionFooterView.frame.width - width) > 0.5 || abs(currentFooterHeight - targetHeight) > 0.5 {
            versionFooterView.frame = CGRect(x: 0, y: 0, width: width, height: targetHeight)
            tableView.tableFooterView = versionFooterView
        }
    }

    private func openExternalURL(_ url: URL) {
        if let scene = view.window?.windowScene {
            scene.open(url, options: nil, completionHandler: nil)
        } else {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    @objc private func tailscaleToggled(_ sender: UISwitch) {
        let shouldEnable = sender.isOn
        autoOpenTailscaleLogin = shouldEnable
        Task { [weak self] in
            guard let self else { return }
            await self.tailscale.setEnabled(shouldEnable)
            self.reload()
            self.presentTailscaleLoginIfPending()
        }
    }
    private func presentTailscaleLoginIfPending() {
        guard autoOpenTailscaleLogin, visible, presentedViewController == nil,
              let url = tailscale.loginURL else { return }
        autoOpenTailscaleLogin = false
        let safari = SFSafariViewController(url: url)
        safari.overrideUserInterfaceStyle = AppAppearanceManager.shared.appearance.userInterfaceStyle
        safari.delegate = self
        present(safari, animated: true)
    }
    private func confirmTailscaleSignOut() {
        let alert = UIAlertController(
            title: L10n.string(.clientTailscaleSignOut),
            message: L10n.string(.hostTailscaleSignOutConfirmTitle),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.string(.hostTailscaleSignOutConfirmAction), style: .destructive) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.tailscale.signOut()
                self.reload()
            }
        })
        present(alert, animated: true)
    }
    private func begin(_ key: String) -> UUID {
        operation?.cancel()
        if let previous = busyKey { messages[previous] = L10n.string(.iosConnPausedTapContinue) }
        let ticket = UUID()
        generation = ticket
        busyKey = key
        messages[key] = L10n.string(.connectStatusConnecting)
        reload()
        return ticket
    }

    private func connectPeer(_ peer: TailscalePeerDevice) {
        let key = "peer:\(peer.id)"
        let ticket = begin(key)
        operation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == ticket { self.busyKey = nil; self.reload() } }
            do {
                _ = try await self.model.connectTailscalePeer(peer)
                try Task.checkCancellation()
                guard self.generation == ticket else { return }
                self.messages[key] = nil
                self.onConnected()
            } catch {
                if !Task.isCancelled, self.generation == ticket {
                    self.messages[key] = L10n.string(.iosConnFailedTapRetry, error.localizedDescription)
                }
            }
        }
    }

    private func connect(_ connection: HostConnection) {
        let key = "host:\(connection.id)"
        let ticket = begin(key)
        operation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == ticket { self.busyKey = nil; self.reload() } }
            do {
                try await self.model.pair(connection: connection)
                try Task.checkCancellation()
                guard self.generation == ticket else { return }
                self.messages[key] = nil
                self.onConnected()
            } catch {
                if !Task.isCancelled, self.generation == ticket {
                    self.messages[key] = L10n.string(.iosConnFailedTapRetry, error.localizedDescription)
                }
            }
        }
    }

    private func address() {
        navigationController?.pushViewController(ConnectionFormViewController(model: model, onSuccess: onConnected), animated: true)
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        switch sections[indexPath.section] {
        case .tailscaleDevices:
            guard !tailscalePeers.isEmpty else { return nil }
            let peer = tailscalePeers[indexPath.row]
            let existing = model.existingConnection(for: peer)
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                var actions: [UIMenuElement] = [
                    UIAction(title: L10n.string(.commonConnect), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                        self?.connectPeer(peer)
                    },
                ]
                if let existing {
                    actions.append(
                        UIAction(title: L10n.string(.iosConnRemoveLocalConnection), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                            self?.forget(existing)
                        }
                    )
                }
                return UIMenu(children: actions)
            }
        case .savedHosts:
            let connection = otherSavedHosts[indexPath.row]
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [
                    UIAction(title: L10n.string(.menuReconnect), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in self?.connect(connection) },
                    UIAction(title: L10n.string(.iosConnRemoveLocalConnection), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.forget(connection) },
                ])
            }
        default:
            return nil
        }
    }

    private static func hostStatusImage(systemName: String, tint: UIColor) -> UIImage? {
        let baseConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        let colorConfig = UIImage.SymbolConfiguration(hierarchicalColor: tint)
        return UIImage(systemName: systemName, withConfiguration: baseConfig.applying(colorConfig))
    }

    private func forget(_ connection: HostConnection) {
        let alert = UIAlertController(
            title: L10n.string(.iosConnForgetTitle),
            message: L10n.string(.iosConnForgetMessage),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.string(.commonRemove), style: .destructive) { [weak self] _ in
            guard let self else { return }
            self.cancelWork()
            self.model.error = nil
            self.model.forget(connection.id)
            self.messages["host:\(connection.id)"] = self.model.error
            self.model.error = nil
            self.reload()
        })
        present(alert, animated: true)
    }
}

private final class AppearanceMenuCell: UITableViewCell {
    static let reuseID = "AppearanceMenuCell"

    private let listContentView: UIListContentView
    private let menuButton = TrailingPopupButton(type: .system)
    private var selectedAppearance: AppAppearance = .system
    private var onSelect: ((AppAppearance) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        var initialConfig = UIListContentConfiguration.cell()
        initialConfig.text = L10n.string(.settingsGeneralAppearanceMode)
        self.listContentView = UIListContentView(configuration: initialConfig)
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        selectionStyle = .none

        listContentView.isUserInteractionEnabled = false
        listContentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(listContentView)

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.baseForegroundColor = .secondaryLabel
        buttonConfig.indicator = .popup
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .body)
            return outgoing
        }
        menuButton.configuration = buttonConfig
        menuButton.contentHorizontalAlignment = .trailing
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.changesSelectionAsPrimaryAction = false
        menuButton.accessibilityLabel = L10n.string(.settingsGeneralAppearanceMode)
        menuButton.accessibilityIdentifier = "appearance-menu-button"
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(menuButton)

        NSLayoutConstraint.activate([
            listContentView.topAnchor.constraint(equalTo: contentView.topAnchor),
            listContentView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            listContentView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            listContentView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            menuButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            menuButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            menuButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(selected: AppAppearance, onSelect: @escaping (AppAppearance) -> Void) {
        self.onSelect = onSelect
        syncSelection(selected)
    }

    func syncSelection(_ selected: AppAppearance) {
        selectedAppearance = selected

        var content = defaultContentConfiguration()
        content.text = L10n.string(.settingsGeneralAppearanceMode)
        content.image = UIImage(systemName: selected.symbolName)
        listContentView.configuration = content

        var buttonConfig = menuButton.configuration ?? .plain()
        buttonConfig.title = selected.localizedTitle
        menuButton.configuration = buttonConfig
        menuButton.accessibilityValue = selected.localizedTitle

        menuButton.menu = UIMenu(
            children: AppAppearance.allCases.map { option in
                UIAction(
                    title: option.localizedTitle,
                    image: UIImage(systemName: option.symbolName),
                    state: option == selected ? .on : .off
                ) { [weak self] _ in
                    self?.onSelect?(option)
                }
            }
        )
    }
}

private final class PaletteMenuCell: UITableViewCell {
    static let reuseID = "PaletteMenuCell"

    private enum Mode {
        case light
        case dark
    }

    private let listContentView: UIListContentView
    private let menuButton = TrailingPopupButton(type: .system)
    private var mode: Mode = .light
    private var onSelectLight: ((LightTerminalThemePreset) -> Void)?
    private var onSelectDark: ((DarkTerminalThemePreset) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        var initialConfig = UIListContentConfiguration.cell()
        initialConfig.text = L10n.string(.settingsTerminalPaletteLight)
        self.listContentView = UIListContentView(configuration: initialConfig)
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        selectionStyle = .none

        listContentView.isUserInteractionEnabled = false
        listContentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(listContentView)

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.baseForegroundColor = .secondaryLabel
        buttonConfig.indicator = .popup
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .body)
            return outgoing
        }
        menuButton.configuration = buttonConfig
        menuButton.contentHorizontalAlignment = .trailing
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.changesSelectionAsPrimaryAction = false
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(menuButton)

        NSLayoutConstraint.activate([
            listContentView.topAnchor.constraint(equalTo: contentView.topAnchor),
            listContentView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            listContentView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            listContentView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            menuButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            menuButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            menuButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configureLight(selected: LightTerminalThemePreset, onSelect: @escaping (LightTerminalThemePreset) -> Void) {
        mode = .light
        onSelectLight = onSelect
        onSelectDark = nil
        applyLight(selected)
    }

    func configureDark(selected: DarkTerminalThemePreset, onSelect: @escaping (DarkTerminalThemePreset) -> Void) {
        mode = .dark
        onSelectDark = onSelect
        onSelectLight = nil
        applyDark(selected)
    }

    func syncCurrentSelection() {
        switch mode {
        case .light:
            applyLight(AppAppearanceManager.shared.lightTheme)
        case .dark:
            applyDark(AppAppearanceManager.shared.darkTheme)
        }
    }

    private func applyLight(_ selected: LightTerminalThemePreset) {
        let title = L10n.string(.settingsTerminalPaletteLight)
        let theme = TerminalTheme.light(preset: selected)
        var content = defaultContentConfiguration()
        content.text = title
        content.image = AppAppearanceManager.paletteSwatchImage(for: theme)
        listContentView.configuration = content

        var buttonConfig = menuButton.configuration ?? .plain()
        buttonConfig.title = selected.localizedTitle
        menuButton.configuration = buttonConfig
        menuButton.accessibilityLabel = title
        menuButton.accessibilityValue = selected.localizedTitle
        menuButton.accessibilityIdentifier = "light-palette-menu-button"

        menuButton.menu = UIMenu(
            title: title,
            children: LightTerminalThemePreset.allCases.map { preset in
                UIAction(
                    title: preset.localizedTitle,
                    subtitle: preset.localizedDetail,
                    image: AppAppearanceManager.paletteSwatchImage(for: TerminalTheme.light(preset: preset)),
                    state: preset == selected ? .on : .off
                ) { [weak self] _ in
                    self?.onSelectLight?(preset)
                }
            }
        )
    }

    private func applyDark(_ selected: DarkTerminalThemePreset) {
        let title = L10n.string(.settingsTerminalPaletteDark)
        let theme = TerminalTheme.dark(preset: selected)
        var content = defaultContentConfiguration()
        content.text = title
        content.image = AppAppearanceManager.paletteSwatchImage(for: theme)
        listContentView.configuration = content

        var buttonConfig = menuButton.configuration ?? .plain()
        buttonConfig.title = selected.localizedTitle
        menuButton.configuration = buttonConfig
        menuButton.accessibilityLabel = title
        menuButton.accessibilityValue = selected.localizedTitle
        menuButton.accessibilityIdentifier = "dark-palette-menu-button"

        menuButton.menu = UIMenu(
            title: title,
            children: DarkTerminalThemePreset.allCases.map { preset in
                UIAction(
                    title: preset.localizedTitle,
                    subtitle: preset.localizedDetail,
                    image: AppAppearanceManager.paletteSwatchImage(for: TerminalTheme.dark(preset: preset)),
                    state: preset == selected ? .on : .off
                ) { [weak self] _ in
                    self?.onSelectDark?(preset)
                }
            }
        )
    }
}

private final class AppIconMenuCell: UITableViewCell {
    static let reuseID = "AppIconMenuCell"

    private let listContentView: UIListContentView
    private let menuButton = TrailingPopupButton(type: .system)
    private var selectedIcon: AppIconChoice = .classic
    private var onSelect: ((AppIconChoice) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        var initialConfig = UIListContentConfiguration.cell()
        initialConfig.text = L10n.string(.settingsGeneralIconTitle)
        self.listContentView = UIListContentView(configuration: initialConfig)
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        selectionStyle = .none

        listContentView.isUserInteractionEnabled = false
        listContentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(listContentView)

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.baseForegroundColor = .secondaryLabel
        buttonConfig.indicator = .popup
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .body)
            return outgoing
        }
        menuButton.configuration = buttonConfig
        menuButton.contentHorizontalAlignment = .trailing
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.changesSelectionAsPrimaryAction = false
        menuButton.accessibilityLabel = L10n.string(.settingsGeneralIconTitle)
        menuButton.accessibilityIdentifier = "app-icon-menu-button"
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(menuButton)

        NSLayoutConstraint.activate([
            listContentView.topAnchor.constraint(equalTo: contentView.topAnchor),
            listContentView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            listContentView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            listContentView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            menuButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            menuButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            menuButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(selected: AppIconChoice, traits: UITraitCollection, onSelect: @escaping (AppIconChoice) -> Void) {
        self.onSelect = onSelect
        syncSelection(selected, traits: traits)
    }

    func syncSelection(_ selected: AppIconChoice, traits: UITraitCollection) {
        selectedIcon = selected
        let title = L10n.string(.settingsGeneralIconTitle)

        var content = defaultContentConfiguration()
        content.text = title
        content.image = AppAppearanceManager.appIconPreviewImage(for: selected, traits: traits, size: CGSize(width: 24, height: 24))
            ?? UIImage(systemName: "app.dashed")
        listContentView.configuration = content

        var buttonConfig = menuButton.configuration ?? .plain()
        buttonConfig.title = selected.localizedTitle
        menuButton.configuration = buttonConfig
        menuButton.accessibilityLabel = title
        menuButton.accessibilityValue = selected.localizedTitle

        menuButton.menu = UIMenu(
            title: title,
            children: AppIconChoice.allCases.map { option in
                UIAction(
                    title: option.localizedTitle,
                    subtitle: option.localizedDetail,
                    image: AppAppearanceManager.appIconPreviewImage(for: option, traits: traits, size: CGSize(width: 26, height: 26)),
                    state: option == selected ? .on : .off
                ) { [weak self] _ in
                    self?.onSelect?(option)
                }
            }
        )
    }
}

private final class LanguageMenuCell: UITableViewCell {
    static let reuseID = "LanguageMenuCell"

    private let listContentView: UIListContentView
    private let menuButton = TrailingPopupButton(type: .system)
    private var selectedLanguage: AppLanguage = L10n.currentLanguage
    private var onSelect: ((AppLanguage) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        var initialConfig = UIListContentConfiguration.cell()
        initialConfig.text = L10n.string(.settingsGeneralLanguageApp)
        self.listContentView = UIListContentView(configuration: initialConfig)
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        selectionStyle = .none

        listContentView.isUserInteractionEnabled = false
        listContentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(listContentView)

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.baseForegroundColor = .secondaryLabel
        buttonConfig.indicator = .popup
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .body)
            return outgoing
        }
        menuButton.configuration = buttonConfig
        menuButton.contentHorizontalAlignment = .trailing
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.changesSelectionAsPrimaryAction = false
        menuButton.accessibilityLabel = L10n.string(.settingsGeneralLanguageApp)
        menuButton.accessibilityIdentifier = "language-menu-button"
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(menuButton)

        NSLayoutConstraint.activate([
            listContentView.topAnchor.constraint(equalTo: contentView.topAnchor),
            listContentView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            listContentView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            listContentView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            menuButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            menuButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            menuButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(selected: AppLanguage, onSelect: @escaping (AppLanguage) -> Void) {
        self.onSelect = onSelect
        syncSelection(selected)
    }

    func syncSelection(_ selected: AppLanguage) {
        selectedLanguage = selected
        let title = L10n.string(.settingsGeneralLanguageApp)

        var content = defaultContentConfiguration()
        content.text = title
        content.image = UIImage(systemName: "globe")
        listContentView.configuration = content

        var buttonConfig = menuButton.configuration ?? .plain()
        buttonConfig.title = selected.nativeDisplayName
        menuButton.configuration = buttonConfig
        menuButton.accessibilityLabel = title
        menuButton.accessibilityValue = selected.nativeDisplayName

        menuButton.menu = UIMenu(
            title: title,
            children: AppLanguage.allCases.map { option in
                UIAction(
                    title: option.nativeDisplayName,
                    state: option == selected ? .on : .off
                ) { [weak self] _ in
                    self?.onSelect?(option)
                }
            }
        )
    }
}

private final class TrailingPopupButton: UIButton {
    override func menuAttachmentPoint(for configuration: UIContextMenuConfiguration) -> CGPoint {
        CGPoint(x: bounds.maxX - 24, y: bounds.midY)
    }
}
