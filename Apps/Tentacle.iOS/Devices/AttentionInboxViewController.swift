import UIKit
import Observation
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

@MainActor
final class AttentionInboxViewController: UITableViewController {
    private let connections: [HostConnection]
    private let relayStore: SessionRelayStore
    private let onOpenSession: (HostConnection, String) -> Void
    private var sections: [ActivitySection] = []
    private var byHost = false
    private var entries: [(hostID: String, item: AttentionItem)] = []

    init(
        connections: [HostConnection],
        relayStore: SessionRelayStore,
        onOpenSession: @escaping (HostConnection, String) -> Void
    ) {
        self.connections = connections
        self.relayStore = relayStore
        self.onOpenSession = onOpenSession
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.activityTitle)
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "line.3.horizontal.decrease"),
            menu: UIMenu(children: [false, true].map { host in
                UIAction(title: L10n.string(host ? .activityByHost : .activityByPriority)) { [weak self] _ in
                    self?.byHost = host
                    self?.reloadFromStore()
                }
            }))
        observeStore()
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(closeSheet)
        )
        let rc = UIRefreshControl()
        rc.addTarget(self, action: #selector(handlePullRefresh), for: .valueChanged)
        refreshControl = rc
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "AttentionCell")
        for conn in connections {
            relayStore.connect(to: conn)
        }
        applyAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyAppearance()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(applyAppearance),
            name: AppAppearanceManager.didChangeNotification, object: nil)
        Task { await refreshAll() }
    }

    private var theme: TerminalTheme {
        AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
    }

    @objc private func applyAppearance() {
        let theme = self.theme
        tableView.backgroundColor = theme.sidebarBackground.platformColor
        tableView.separatorColor = theme.borderColor
        tableView.tintColor = theme.controlTint
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem, backgroundColor: theme.sidebarBackground.platformColor, theme: theme
        )
        reloadFromStore()
    }

    @objc private func closeSheet() {
        dismiss(animated: true)
    }

    @objc private func handlePullRefresh() {
        Task {
            await refreshAll()
            refreshControl?.endRefreshing()
        }
    }

    private func refreshAll() async {
        for conn in connections {
            await relayStore.refresh(connection: conn)
        }
        reloadFromStore()
    }

    private func observeStore() {
        withObservationTracking { _ = relayStore.states } onChange: { [weak self] in
            Task { @MainActor in
                self?.reloadFromStore()
                self?.observeStore()
            }
        }
    }

    private func reloadFromStore() {
        sections = relayStore.activitySections(connections, byHost: byHost)
        entries = relayStore.allOpenAttentionEntries().filter { entry in connections.contains { $0.id == entry.hostID } }
        if entries.isEmpty && sections.isEmpty {
            let label = UILabel()
            label.text = L10n.string(.multiAgentAttentionEmpty)
            label.textColor = theme.secondaryForegroundColor
            label.textAlignment = .center
            label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: .callout)
            tableView.backgroundView = label
        } else {
            tableView.backgroundView = nil
        }
        tableView.reloadData()
    }

    // An empty inbox section would still contribute grouped-table spacing.
    private var firstActivitySection: Int { entries.isEmpty ? 0 : 1 }

    private func activitySection(at index: Int) -> ActivitySection? {
        guard index >= firstActivitySection else { return nil }
        return sections[index - firstActivitySection]
    }

    override func numberOfSections(in tableView: UITableView) -> Int { firstActivitySection + sections.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        activitySection(at: section)?.title ?? L10n.string(.multiAgentAttentionInbox)
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        guard section == 0, !traitCollection.preferredContentSizeCategory.isAccessibilityCategory else {
            return UITableView.automaticDimension
        }
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        return ceil(font.lineHeight) + 16
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        activitySection(at: section)?.entries.count ?? entries.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "AttentionCell", for: indexPath)
        let theme = self.theme
        var background = UIBackgroundConfiguration.listGroupedCell()
        background.backgroundColor = theme.surfaceBackground.platformColor
        cell.backgroundConfiguration = background
        var config = cell.defaultContentConfiguration()
        config.textProperties.color = theme.foreground.platformColor
        config.secondaryTextProperties.color = theme.secondaryForegroundColor
        cell.accessoryType = .disclosureIndicator
        cell.accessibilityValue = nil
        if let row = activitySection(at: indexPath.section)?.entries[indexPath.row] {
            config.text = row.tab.title
            if row.tab.program?.acknowledged == false { config.textProperties.font = .preferredFont(forTextStyle: .headline) }
            config.secondaryText = row.detail
            config.secondaryTextProperties.numberOfLines = 2
            config.image = UIImage(systemName: row.tab.programState.symbol)
            config.imageProperties.tintColor = switch row.tab.programState {
            case .error: theme.destructiveColor
            case .blocked: theme.warningColor
            case .working: theme.infoColor
            default: theme.controlTint
            }
            cell.contentConfiguration = config

            cell.accessibilityValue = row.tab.programState.label
            return cell
        }
        let entry = entries[indexPath.row]
        config.text = entry.item.title
        var subParts: [String] = []
        if let title = entry.item.sessionTitle, !title.isEmpty { subParts.append(title) }
        if let body = entry.item.body, !body.isEmpty { subParts.append(body) }
        config.secondaryText = subParts.joined(separator: " — ")
        config.secondaryTextProperties.numberOfLines = 3
        config.image = UIImage(systemName: iconName(for: entry.item.kind))
        config.imageProperties.tintColor = tintColor(for: entry.item.kind, theme: theme)
        cell.contentConfiguration = config
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if let row = activitySection(at: indexPath.section)?.entries[indexPath.row] {
            guard let host = connections.first(where: { $0.id == row.hostID }) else { return }
            dismiss(animated: true) { [onOpenSession] in onOpenSession(host, row.tab.id) }
            return
        }
        let entry = entries[indexPath.row]
        presentActionSheet(hostID: entry.hostID, item: entry.item)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
        guard let row = activitySection(at: path.section)?.entries[path.row] else { return nil }
        let router = TerminalNotificationRouter.shared
        let label = L10n.string(router.muted(row.hostID, row.tab.id) ? .activityUnmute : .activityMuted)
        return UISwipeActionsConfiguration(actions: [UIContextualAction(style: .normal, title: label) { _, _, done in
            router.toggleMute(row.hostID, row.tab.id)
            done(true)
        }])
    }

    private func presentActionSheet(hostID: String, item: AttentionItem) {
        guard let conn = connections.first(where: { $0.id == hostID }) else { return }
        let sheet = UIAlertController(title: item.title, message: item.body, preferredStyle: .actionSheet)

        if let options = item.options, !options.isEmpty {
            for option in options {
                let title = option.recommended == true ? "★ \(option.label)" : option.label
                sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                    self?.respond(conn: conn, item: item, action: "respond", optionID: option.id, text: nil)
                })
            }
        }

        if item.kind == "approval" {
            sheet.addAction(UIAlertAction(title: L10n.string(.multiAgentAttentionApprove), style: .default) { [weak self] _ in
                self?.respond(conn: conn, item: item, action: "approve", optionID: nil, text: nil)
            })
            sheet.addAction(UIAlertAction(title: L10n.string(.multiAgentAttentionReject), style: .destructive) { [weak self] _ in
                self?.respond(conn: conn, item: item, action: "reject", optionID: nil, text: nil)
            })
        }

        sheet.addAction(UIAlertAction(title: L10n.string(.multiAgentAttentionSendReply), style: .default) { [weak self] _ in
            self?.presentReplyPrompt(conn: conn, item: item)
        })

        if let sessionID = item.sessionId, !sessionID.isEmpty {
            sheet.addAction(UIAlertAction(title: item.sessionTitle ?? sessionID, style: .default) { [weak self] _ in
                self?.dismiss(animated: true) {
                    self?.onOpenSession(conn, sessionID)
                }
            })
        }

        sheet.addAction(UIAlertAction(title: L10n.string(.multiAgentAttentionDismiss), style: .destructive) { [weak self] _ in
            self?.respond(conn: conn, item: item, action: "dismiss", optionID: nil, text: nil)
        })
        sheet.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func presentReplyPrompt(conn: HostConnection, item: AttentionItem) {
        let alert = UIAlertController(title: item.title, message: L10n.string(.multiAgentAttentionReplyPlaceholder), preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = L10n.string(.multiAgentAttentionReplyPlaceholder)
        }
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.string(.multiAgentAttentionSendReply), style: .default) { [weak self] _ in
            let text = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return }
            self?.respond(conn: conn, item: item, action: "respond", optionID: nil, text: text)
        })
        present(alert, animated: true)
    }

    private func respond(conn: HostConnection, item: AttentionItem, action: String, optionID: String?, text: String?) {
        Task {
            do {
                _ = try await relayStore.respondAttention(
                    connection: conn, id: item.id,
                    payload: RespondAttentionPayload(action: action, selectedOption: optionID, responseText: text)
                )
            } catch {
                await relayStore.refresh(connection: conn)
                if relayStore.openAttentionItems(for: conn.id).contains(where: { $0.id == item.id }) {
                    let alert = UIAlertController(title: nil, message: error.localizedDescription, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
                    present(alert, animated: true)
                }
            }
            reloadFromStore()
        }
    }

    private func iconName(for kind: String) -> String {
        switch kind {
        case "question": "questionmark.circle.fill"
        case "approval": "checkmark.shield.fill"
        case "review_ready", "completed": "checkmark.seal.fill"
        case "budget": "dollarsign.circle.fill"
        case "stall", "error": "exclamationmark.triangle.fill"
        default: "bell.fill"
        }
    }

    private func tintColor(for kind: String, theme: TerminalTheme) -> UIColor {
        switch kind {
        case "error", "budget", "stall": theme.destructiveColor
        case "completed", "review_ready": theme.positiveColor
        default: theme.warningColor
        }
    }
}
