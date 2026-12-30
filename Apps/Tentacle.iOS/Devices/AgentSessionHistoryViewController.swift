import UIKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

/// Cross-agent catalog of on-disk session transcripts, including sessions whose
/// tmux terminal is no longer running.
final class AgentSessionHistoryViewController: UIViewController, UISearchResultsUpdating, UISearchBarDelegate {
    private let connection: HostConnection
    private let client: HostClient
    private let onCreated: (RemoteSession) -> Void
    private let onOpenSession: (String) -> Void

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let searchController = UISearchController(searchResultsController: nil)
    private let refreshControl = UIRefreshControl()

    private var items: [RemoteAgentSession] = []
    private var total = 0
    private var hasMore = false
    private var nextOffset = 0
    private var loading = false
    private var loadError: String?
    private var searchTask: Task<Void, Never>?
    private var query = ""
    private var deepTruncated = false
    private var deepSearch: Bool { searchController.searchBar.selectedScopeButtonIndex == 1 }
    private let catalogCache = AgentSessionCatalogCache.shared
    private var usingCachedCatalog = false

    init(
        connection: HostConnection,
        onCreated: @escaping (RemoteSession) -> Void = { _ in },
        onOpenSession: @escaping (String) -> Void = { _ in }
    ) {
        self.connection = connection
        self.client = HostClient(connection: connection)
        self.onCreated = onCreated
        self.onOpenSession = onOpenSession
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        searchTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.agentHistoryTitle)
        view.backgroundColor = .systemGroupedBackground
        isModalInPresentation = true

        navigationItem.largeTitleDisplayMode = .never
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(close)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in
                Task { await self?.load(reset: true, refresh: true) }
            }
        )
        navigationItem.rightBarButtonItem?.accessibilityLabel = L10n.string(.agentHistoryRefresh)

        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = L10n.string(.agentHistorySearch)
        searchController.searchBar.scopeButtonTitles = [
            L10n.string(.agentHistoryScopeSessions),
            L10n.string(.agentHistoryScopeMessages),
        ]
        searchController.searchBar.selectedScopeButtonIndex = 0
        searchController.scopeBarActivation = .onTextEntry
        searchController.searchBar.delegate = self
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = true
        definesPresentationContext = true

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 120
        tableView.sectionHeaderTopPadding = 0
        tableView.tableHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: CGFloat.leastNonzeroMagnitude))
        tableView.isDirectionalLockEnabled = true
        tableView.alwaysBounceHorizontal = false
        tableView.alwaysBounceVertical = true
        tableView.showsHorizontalScrollIndicator = false
        tableView.register(AgentSessionCatalogCell.self, forCellReuseIdentifier: AgentSessionCatalogCell.reuseID)
        tableView.refreshControl = refreshControl
        refreshControl.addTarget(self, action: #selector(pulledToRefresh), for: .valueChanged)
        view.addSubview(tableView)

        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyTheme()
        }
        applyTheme()

        Task { await load(reset: true) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.navigationBar.prefersLargeTitles = false
        view.applyTentacleSoftScrollEdges()
        applyTheme()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutOfflineHeaderIfNeeded()
    }

    private func applyTheme() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.background.platformColor
        view.backgroundColor = canvas
        tableView.backgroundColor = canvas
        tableView.separatorColor = theme.borderColor
        refreshControl.tintColor = theme.accent.platformColor
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        updateOfflinePrompt()
        tableView.reloadData()
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    @objc private func pulledToRefresh() {
        Task { await load(reset: true, refresh: true) }
    }

    @objc func updateSearchResults(for searchController: UISearchController) {
        let next = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard next != query else { return }
        query = next
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.load(reset: true)
        }
    }

    func searchBar(_ searchBar: UISearchBar, selectedScopeButtonIndexDidChange selectedScope: Int) {
        Task { await load(reset: true) }
    }

    private func load(reset: Bool, refresh: Bool = false) async {
        if loading { return }
        loading = true
        loadError = nil
        updateContentUnavailable()
        if refresh {
            refreshControl.beginRefreshing()
        }
        defer {
            loading = false
            if refreshControl.isRefreshing {
                refreshControl.endRefreshing()
            }
            updateContentUnavailable()
        }
        if reset, items.isEmpty, query.isEmpty,
           let cached = catalogCache.load(connection: connection) {
            items = cached.items
            total = cached.items.count
            usingCachedCatalog = true
            updateOfflinePrompt()
            updateContentUnavailable()
            tableView.reloadData()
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
            updateOfflinePrompt()
            updateDeepSearchFooter()
            updateContentUnavailable()
            tableView.reloadData()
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
                updateOfflinePrompt()
                updateDeepSearchFooter()
                updateContentUnavailable()
                tableView.reloadData()
            } else {
                loadError = error.localizedDescription
                updateContentUnavailable()
                if !items.isEmpty {
                    presentError(error)
                }
            }
        }
    }

    private func updateContentUnavailable() {
        guard items.isEmpty else {
            contentUnavailableConfiguration = nil
            return
        }
        if loading {
            var configuration = UIContentUnavailableConfiguration.loading()
            configuration.text = L10n.string(.agentHistoryLoading)
            contentUnavailableConfiguration = configuration
            return
        }
        let isSearching = !query.isEmpty
        var configuration = isSearching
            ? UIContentUnavailableConfiguration.search()
            : UIContentUnavailableConfiguration.empty()
        if !isSearching {
            configuration.image = UIImage(systemName: "clock.arrow.circlepath")
        }
        configuration.text = loadError ?? (isSearching
            ? L10n.string(.agentHistoryNoResults)
            : L10n.string(.agentHistoryEmpty))
        contentUnavailableConfiguration = configuration
    }

    private func filterCached(_ items: [RemoteAgentSession], query: String) -> [RemoteAgentSession] {
        guard !query.isEmpty else { return items }
        let needle = query.lowercased()
        return items.filter { item in
            [item.agent, item.title, item.preview ?? "", item.cwd, item.branch ?? "", item.model ?? "", item.sessionKey ?? ""]
                .contains { $0.lowercased().contains(needle) }
        }
    }

    private func updateOfflinePrompt() {
        navigationItem.prompt = nil
        guard usingCachedCatalog else {
            if tableView.tableHeaderView?.tag == 1001 || tableView.tableHeaderView == nil {
                tableView.tableHeaderView = UIView(
                    frame: CGRect(x: 0, y: 0, width: 0, height: CGFloat.leastNonzeroMagnitude)
                )
            }
            return
        }
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let container = UIView()
        container.tag = 1001
        let label = UILabel()
        label.text = L10n.string(.agentHistoryOffline)
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = theme.secondaryForegroundColor
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        tableView.tableHeaderView = container
        layoutOfflineHeaderIfNeeded()
    }

    private func layoutOfflineHeaderIfNeeded() {
        guard let header = tableView.tableHeaderView, header.tag == 1001 else { return }
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let size = header.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        if abs(header.frame.width - width) > 0.5 || abs(header.frame.height - size.height) > 0.5 {
            header.frame = CGRect(x: 0, y: 0, width: width, height: size.height)
            tableView.tableHeaderView = header
        }
    }

    private func resume(_ item: RemoteAgentSession) {
        guard let command = item.resumeCommand, !command.isEmpty else {
            presentNotice(L10n.string(.agentHistoryNoResume))
            return
        }
        if let activeID = item.activeSessionId {
            presentResumeConflict(item, activeID: activeID, command: command)
            return
        }
        createResume(item, command: command)
    }

    private func presentResumeConflict(_ item: RemoteAgentSession, activeID: String, command: String) {
        let alert = UIAlertController(
            title: L10n.string(.agentHistoryActiveTitle),
            message: L10n.string(.agentHistoryActiveMessage, item.activeSessionTitle ?? item.title),
            preferredStyle: .actionSheet
        )
        alert.addAction(UIAlertAction(title: L10n.string(.agentHistoryOpenSession), style: .default) { [weak self] _ in
            self?.onOpenSession(activeID)
        })
        alert.addAction(UIAlertAction(title: L10n.string(.agentHistoryStopResume), style: .destructive) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.client.close(activeID)
                    try? await Task.sleep(for: .milliseconds(250))
                    self.createResume(item, command: command)
                } catch {
                    self.presentError(error)
                }
            }
        })
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.popoverPresentationController?.sourceView = view
        present(alert, animated: true)
    }

    private func createResume(_ item: RemoteAgentSession, command: String) {
        Task {
            do {
                let session = try await client.create(
                    title: "\(item.agent) · \(String(item.title.prefix(120)))",
                    cwd: item.cwd,
                    script: command
                )
                onCreated(session)
                presentNotice(L10n.string(.agentHistoryResumed))
            } catch {
                presentError(error)
            }
        }
    }

    private func open(_ item: RemoteAgentSession) {
        let controller = AgentSessionTranscriptViewController(client: client, item: item)
        navigationController?.pushViewController(controller, animated: true)
    }

    private func presentNotice(_ text: String) {
        let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
        present(alert, animated: true)
    }

    private func presentError(_ error: Error) {
        presentNotice(error.localizedDescription)
    }

    private func updateDeepSearchFooter() {
        guard deepTruncated else {
            tableView.tableFooterView = nil
            return
        }
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 44))
        label.text = L10n.string(.agentHistoryDeepTruncated)
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        tableView.tableFooterView = label
    }
}

extension AgentSessionHistoryViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        8
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        UIView()
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        items.count + (hasMore ? 1 : 0)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.row >= items.count {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var configuration = cell.defaultContentConfiguration()
            configuration.text = loading ? L10n.string(.terminalHistoryLoadingEarlier) : L10n.string(.agentHistoryLoadMore)
            configuration.textProperties.alignment = .center
            cell.contentConfiguration = configuration
            return cell
        }
        let item = items[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: AgentSessionCatalogCell.reuseID, for: indexPath) as! AgentSessionCatalogCell
        cell.configure(item: item, theme: AppAppearanceManager.shared.resolvedTheme(for: traitCollection))
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.row < items.count {
            open(items[indexPath.row])
        } else {
            Task { await load(reset: false) }
        }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard indexPath.row < items.count, items[indexPath.row].resumeCommand?.isEmpty == false else { return nil }
        let item = items[indexPath.row]
        let action = UIContextualAction(style: .normal, title: L10n.string(.agentHistoryResume)) { [weak self] _, _, done in
            self?.resume(item)
            done(true)
        }
        action.backgroundColor = .systemBlue
        return UISwipeActionsConfiguration(actions: [action])
    }

    func tableView(
        _ tableView: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard indexPath.row < items.count else { return nil }
        let item = items[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var actions = [
                UIAction(
                    title: L10n.string(.agentHistoryOpen),
                    image: UIImage(systemName: "doc.text.magnifyingglass")
                ) { _ in self.open(item) },
            ]
            if item.resumeCommand?.isEmpty == false {
                actions.append(
                    UIAction(
                        title: L10n.string(.agentHistoryResume),
                        image: UIImage(systemName: "play.circle")
                    ) { _ in self.resume(item) }
                )
            }
            return UIMenu(children: actions)
        }
    }
}

private final class AgentSessionCatalogCell: UITableViewCell {
    static let reuseID = "AgentSessionCatalogCell"
    private let agentLabel = UILabel()
    private let titleLabel = UILabel()
    private let previewLabel = UILabel()
    private let metadataLabel = UILabel()
    private let dateLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .default
        accessoryType = .disclosureIndicator

        agentLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        agentLabel.setContentHuggingPriority(.required, for: .horizontal)
        agentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 2
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.font = .preferredFont(forTextStyle: .subheadline)
        previewLabel.textColor = .secondaryLabel
        previewLabel.numberOfLines = 2
        metadataLabel.font = .preferredFont(forTextStyle: .caption1)
        metadataLabel.textColor = .tertiaryLabel
        metadataLabel.numberOfLines = 1
        metadataLabel.lineBreakMode = .byTruncatingMiddle
        dateLabel.font = .preferredFont(forTextStyle: .caption1)
        dateLabel.textColor = .tertiaryLabel
        dateLabel.setContentHuggingPriority(.required, for: .horizontal)
        dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let top = UIStackView(arrangedSubviews: [agentLabel, titleLabel, dateLabel])
        top.axis = .horizontal
        top.spacing = 8
        top.alignment = .firstBaseline

        let stack = UIStackView(arrangedSubviews: [top, previewLabel, metadataLabel])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: RemoteAgentSession, theme: TerminalTheme) {
        agentLabel.text = " \(item.agent.uppercased()) "
        agentLabel.textColor = theme.accent.platformColor
        agentLabel.backgroundColor = theme.accent.platformColor.withAlphaComponent(0.14)
        agentLabel.layer.cornerRadius = 5
        agentLabel.layer.masksToBounds = true
        titleLabel.text = item.title
        titleLabel.textColor = theme.foreground.platformColor
        previewLabel.text = item.match ?? item.preview
        previewLabel.isHidden = (item.match ?? item.preview)?.isEmpty != false
        previewLabel.textColor = theme.secondaryForegroundColor
        var meta = [item.cwd, L10n.string(.agentHistoryMessages, item.messageCount)]
        if let branch = item.branch, !branch.isEmpty { meta.insert(branch, at: 1) }
        if let activeState = item.activeSessionState {
            meta.insert(L10n.sessionStateLabel(activeState), at: 0)
        }
        metadataLabel.text = meta.joined(separator: " · ")
        metadataLabel.textColor = theme.secondaryForegroundColor
        dateLabel.text = formattedRelativeDate(item.updatedAt)
        dateLabel.textColor = theme.secondaryForegroundColor

        var background = UIBackgroundConfiguration.listGroupedCell()
        background.backgroundColor = theme.surfaceBackground.platformColor
        backgroundConfiguration = background
        contentView.backgroundColor = .clear
        accessibilityHint = L10n.string(.agentHistoryOpenSession)
    }
}

private func formattedRelativeDate(_ raw: String) -> String {
    guard let date = ISO8601DateFormatter().date(from: raw) else { return raw }
    var style = Date.RelativeFormatStyle(presentation: .named)
    style.locale = Locale(identifier: L10n.currentLanguage.rawValue)
    return date.formatted(style)
}

private final class AgentSessionTranscriptViewController: UIViewController {
    private let client: HostClient
    private let item: RemoteAgentSession
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var rows: [SessionHistoryRow] = []
    private var hasMore = false
    private var nextBefore: Int?
    private var loading = false
    private var truncated = false
    private var loadTask: Task<Void, Never>?
    private let promptRail = UIStackView()
    private var promptRowIndices: [Int] = []

    init(client: HostClient, item: RemoteAgentSession) {
        self.client = client
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = item.title
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 120
        tableView.register(AgentHistoryMessageCell.self, forCellReuseIdentifier: AgentHistoryMessageCell.reuseID)
        tableView.register(AgentHistoryToolCell.self, forCellReuseIdentifier: AgentHistoryToolCell.reuseID)
        view.addSubview(tableView)
        promptRail.axis = .vertical
        promptRail.spacing = 6
        promptRail.alignment = .center
        promptRail.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(promptRail)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            promptRail.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -2),
            promptRail.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            promptRail.widthAnchor.constraint(equalToConstant: 18),
        ])

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyTheme()
        }
        applyTheme()
        loadTask = Task { await load(before: nil) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
        applyTheme()
    }

    private func applyTheme() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.background.platformColor
        view.backgroundColor = canvas
        tableView.backgroundColor = canvas
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
    }

    deinit {
        loadTask?.cancel()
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
            tableView.reloadData()
            rebuildPromptRail()
        } catch {
            let alert = UIAlertController(title: nil, message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
            present(alert, animated: true)
        }
    }

    private func rebuildPromptRail() {
        promptRail.arrangedSubviews.forEach {
            promptRail.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        promptRowIndices = rows.enumerated().compactMap { index, row in
            row.kind == .message
                && row.role.lowercased() == "user"
                && !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? index
                : nil
        }
        guard promptRowIndices.count > 1 else {
            promptRail.isHidden = true
            return
        }
        promptRail.isHidden = false
        let maximum = 24
        let sampled: [Int]
        if promptRowIndices.count <= maximum {
            sampled = promptRowIndices
        } else {
            sampled = (0..<maximum).map {
                promptRowIndices[$0 * (promptRowIndices.count - 1) / (maximum - 1)]
            }
        }
        for rowIndex in sampled {
            let button = UIButton(type: .custom)
            button.tag = rowIndex
            button.backgroundColor = .systemBlue.withAlphaComponent(0.65)
            button.layer.cornerRadius = 3
            button.widthAnchor.constraint(equalToConstant: 6).isActive = true
            button.heightAnchor.constraint(equalToConstant: 6).isActive = true
            button.accessibilityLabel = L10n.string(.agentHistoryJumpToMessageAccessibility)
            button.addAction(UIAction { [weak self] _ in
                guard let self, rowIndex < self.rows.count else { return }
                self.tableView.scrollToRow(at: IndexPath(row: rowIndex, section: 0), at: .middle, animated: true)
            }, for: .touchUpInside)
            promptRail.addArrangedSubview(button)
        }
    }

    private var pendingLayoutUpdate = false

    private func scheduleTableLayoutUpdate() {
        guard !pendingLayoutUpdate else { return }
        pendingLayoutUpdate = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingLayoutUpdate = false
            guard self.view.window != nil else { return }
            UIView.performWithoutAnimation {
                self.tableView.performBatchUpdates(nil)
            }
        }
    }

    private func presentMermaid(_ code: String) {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let controller = MermaidFullscreenViewController(
            code: code,
            theme: theme,
            title: TranscriptHighlighter.mermaidSummary(for: code)
        )
        let nav = UINavigationController(rootViewController: controller)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }
}

extension AgentSessionTranscriptViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count + (hasMore ? 1 : 0) + (truncated ? 1 : 0)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.row >= rows.count {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var configuration = cell.defaultContentConfiguration()
            if indexPath.row == rows.count && hasMore {
                configuration.text = L10n.string(.terminalHistoryLoadEarlier)
                configuration.textProperties.alignment = .center
                configuration.textProperties.color = .systemBlue
            } else {
                configuration.text = L10n.string(.terminalHistoryTruncatedNote)
                configuration.textProperties.color = .secondaryLabel
            }
            cell.contentConfiguration = configuration
            return cell
        }
        let row = rows[indexPath.row]
        if row.kind == .message {
            let cell = tableView.dequeueReusableCell(withIdentifier: AgentHistoryMessageCell.reuseID, for: indexPath) as! AgentHistoryMessageCell
            cell.configure(
                row: row,
                theme: AppAppearanceManager.shared.resolvedTheme(for: traitCollection),
                onMermaid: { [weak self] code in
                    self?.presentMermaid(code)
                },
                onLayoutNeeded: { [weak self] in
                    self?.scheduleTableLayoutUpdate()
                }
            )
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: AgentHistoryToolCell.reuseID, for: indexPath) as! AgentHistoryToolCell
        cell.configure(row: row)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.row == rows.count, hasMore else { return }
        Task { await load(before: nextBefore) }
    }
}

private final class AgentHistoryMessageCell: UITableViewCell {
    static let reuseID = "AgentHistoryMessageCell"
    private let roleLabel = UILabel()
    private let bodyStack = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        roleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        roleLabel.textColor = .secondaryLabel
        bodyStack.axis = .vertical
        bodyStack.spacing = 8
        let stack = UIStackView(arrangedSubviews: [roleLabel, bodyStack])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        row: SessionHistoryRow,
        theme: TerminalTheme,
        onMermaid: @escaping (String) -> Void,
        onLayoutNeeded: @escaping () -> Void
    ) {
        roleLabel.text = L10n.localizedHistoryRole(row.role)
        bodyStack.arrangedSubviews.forEach {
            bodyStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let richView = TranscriptRichBlocksUIView(
            text: row.text,
            theme: theme,
            onExpandMermaid: onMermaid,
            onLayoutNeeded: onLayoutNeeded
        )
        bodyStack.addArrangedSubview(richView)
    }
}

private final class AgentHistoryToolCell: UITableViewCell {
    static let reuseID = "AgentHistoryToolCell"
    private let bodyLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        bodyLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        bodyLabel.textColor = .secondaryLabel
        bodyLabel.numberOfLines = 0
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bodyLabel)
        NSLayoutConstraint.activate([
            bodyLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            bodyLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            bodyLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            bodyLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(row: SessionHistoryRow) {
        guard let tool = row.tool else {
            bodyLabel.text = nil
            return
        }
        var parts = ["▸ \(tool.name)\(tool.summary.isEmpty ? "" : " · \(tool.summary)")"]
        if let detail = tool.detail, !detail.isEmpty { parts.append(historySnippet(detail)) }
        if let output = tool.output, !output.isEmpty { parts.append(historySnippet(output)) }
        if let diff = tool.diff, !diff.isEmpty { parts.append(historySnippet(diff)) }
        bodyLabel.text = parts.joined(separator: "\n")
    }

    private func historySnippet(_ text: String, max: Int = 4000) -> String {
        guard text.count > max else { return text }
        return String(text.prefix(max)) + "\n…"
    }
}
