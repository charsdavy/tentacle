import UIKit
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

/// Full session history sheet combining structured conversation history with
/// full unwrapped raw terminal history. Structured history is flattened into
/// message/tool rows so neither a long transcript nor a tool-heavy turn forces
/// the UI to build one enormous card.
final class TerminalSessionHistoryViewController: UIViewController {
    // Match herdr's full-history read budget. The host still caps total bytes,
    // but a 100-turn page needlessly hides older messages in ordinary sessions.
    private static let pageSize = SessionTranscriptLoader.defaultPageSize

    private let model: TerminalModel
    private var loadTask: Task<Void, Never>?
    private var loadOlderTask: Task<Void, Never>?
    private var loadedRows: [SessionHistoryRow] = []
    private var transcriptTruncated = false
    private var hasMoreTurns = false
    private var nextBefore: Int?
    private var isLoadingOlder = false
    private var loadOlderFailed = false
    private var alternateScreen = false
    private var rawHistoryText: String?
    private var rawHistorySynthesized = false

    private let segmentedHeader = UIView()
    private let segmentedControl = UISegmentedControl(items: [
        L10n.string(.terminalHistoryTabTranscript),
        L10n.string(.terminalHistoryTabRaw),
    ])
    private var segmentedHeaderHeightConstraint: NSLayoutConstraint?

    private let transcriptStatusStack = UIStackView()
    private let statusSpinner = UIActivityIndicatorView(style: .medium)
    private let transcriptTableView = UITableView(frame: .zero, style: .plain)

    private let rawContainer = UIView()
    private var rawSelectionController: TerminalOutputSelectionViewController?

    private let loadingStack = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let emptyLabel = UILabel()
    private var jumpBottomButton: UIBarButtonItem?

    init(model: TerminalModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.terminalFullHistory)

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(closeSheet)
        )

        let jumpButton = UIBarButtonItem(
            image: UIImage(systemName: "arrow.down.to.line"),
            primaryAction: UIAction { [weak self] _ in self?.scrollToLatest() }
        )
        jumpButton.accessibilityLabel = L10n.string(.terminalHistoryJumpBottom)
        jumpButton.isEnabled = false
        jumpBottomButton = jumpButton

        let refreshButton = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.loadHistory() }
        )
        refreshButton.accessibilityLabel = L10n.string(.commonRefresh)
        navigationItem.rightBarButtonItems = [refreshButton, jumpButton]

        segmentedControl.selectedSegmentIndex = 0
        segmentedControl.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)

        configureViews()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        applyThemeAppearance()
        loadHistory()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appearanceChanged() {
        applyThemeAppearance()
    }

    private func applyThemeAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.sidebarBackground.platformColor
        view.backgroundColor = canvas
        segmentedHeader.backgroundColor = canvas
        emptyLabel.textColor = theme.secondaryForegroundColor
        transcriptTableView.backgroundColor = canvas
        statusSpinner.color = theme.secondaryForegroundColor
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        transcriptTableView.reloadData()
        refreshStatus()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            loadTask?.cancel()
            loadOlderTask?.cancel()
        }
    }

    private func configureViews() {
        segmentedHeader.translatesAutoresizingMaskIntoConstraints = false
        segmentedHeader.clipsToBounds = true
        segmentedHeader.isHidden = true
        segmentedControl.translatesAutoresizingMaskIntoConstraints = false
        segmentedHeader.addSubview(segmentedControl)
        view.addSubview(segmentedHeader)

        transcriptStatusStack.axis = .vertical
        transcriptStatusStack.spacing = 8
        transcriptStatusStack.isLayoutMarginsRelativeArrangement = true
        transcriptStatusStack.layoutMargins = UIEdgeInsets(top: 10, left: 16, bottom: 8, right: 16)
        transcriptStatusStack.translatesAutoresizingMaskIntoConstraints = false
        transcriptStatusStack.isHidden = true
        view.addSubview(transcriptStatusStack)

        transcriptTableView.translatesAutoresizingMaskIntoConstraints = false
        transcriptTableView.backgroundColor = .clear
        transcriptTableView.separatorStyle = .none
        transcriptTableView.rowHeight = UITableView.automaticDimension
        transcriptTableView.estimatedRowHeight = 120
        transcriptTableView.keyboardDismissMode = .interactive
        transcriptTableView.dataSource = self
        transcriptTableView.delegate = self
        transcriptTableView.register(TranscriptMessageCell.self, forCellReuseIdentifier: TranscriptMessageCell.reuseID)
        transcriptTableView.register(TranscriptToolCell.self, forCellReuseIdentifier: TranscriptToolCell.reuseID)
        transcriptTableView.isHidden = true
        view.addSubview(transcriptTableView)

        rawContainer.translatesAutoresizingMaskIntoConstraints = false
        rawContainer.isHidden = true
        view.addSubview(rawContainer)

        spinner.startAnimating()
        loadingStack.axis = .vertical
        loadingStack.alignment = .center
        loadingStack.spacing = 10
        loadingStack.addArrangedSubview(spinner)
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingStack)

        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.text = L10n.string(.terminalHistoryEmpty)
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        let headerHeight = segmentedHeader.heightAnchor.constraint(equalToConstant: 0)
        segmentedHeaderHeightConstraint = headerHeight

        NSLayoutConstraint.activate([
            segmentedHeader.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            segmentedHeader.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            segmentedHeader.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerHeight,

            segmentedControl.leadingAnchor.constraint(equalTo: segmentedHeader.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            segmentedControl.trailingAnchor.constraint(equalTo: segmentedHeader.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            segmentedControl.centerYAnchor.constraint(equalTo: segmentedHeader.centerYAnchor),

            transcriptStatusStack.topAnchor.constraint(equalTo: segmentedHeader.bottomAnchor),
            transcriptStatusStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcriptStatusStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            transcriptTableView.topAnchor.constraint(equalTo: transcriptStatusStack.bottomAnchor),
            transcriptTableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcriptTableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            transcriptTableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            rawContainer.topAnchor.constraint(equalTo: segmentedHeader.bottomAnchor),
            rawContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rawContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rawContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            loadingStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
        ])
    }

    private func loadHistory() {
        loadTask?.cancel()
        loadOlderTask?.cancel()
        loadedRows = []
        transcriptTruncated = false
        hasMoreTurns = false
        nextBefore = nil
        isLoadingOlder = false
        loadOlderFailed = false
        alternateScreen = false
        rawHistoryText = nil
        rawHistorySynthesized = false
        clearRawController()
        transcriptTableView.isHidden = true
        rawContainer.isHidden = true
        transcriptStatusStack.isHidden = true
        emptyLabel.isHidden = true
        loadingStack.isHidden = false
        spinner.startAnimating()
        jumpBottomButton?.isEnabled = false

        let model = self.model
        loadTask = Task { @MainActor [weak self] in
            let loaded: RemoteSessionTranscript
            var autoLoadFailed = false
            do {
                let (first, result) = try await SessionTranscriptLoader.load(
                    pageSize: Self.pageSize
                ) { turns, before in
                    try await model.sessionTranscript(turns: turns, before: before)
                }
                autoLoadFailed = result.olderError != nil
                loaded = RemoteSessionTranscript(
                    source: first.source,
                    agent: first.agent,
                    turns: result.turns,
                    terminalHistory: first.terminalHistory,
                    terminalHistorySynthesized: first.terminalHistorySynthesized,
                    truncated: result.truncated,
                    terminalHistoryTruncated: first.terminalHistoryTruncated,
                    hasMore: result.hasMore,
                    nextBefore: result.nextBefore,
                    totalTurns: first.totalTurns,
                    alternateScreen: first.alternateScreen
                )
            } catch {
                guard !Task.isCancelled else { return }
                do {
                    let raw = try await model.history()
                    loaded = RemoteSessionTranscript(
                        source: "terminal",
                        agent: nil,
                        turns: [],
                        terminalHistory: raw,
                        truncated: false
                    )
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.spinner.stopAnimating()
                    self.loadingStack.isHidden = true
                    self.emptyLabel.text = error.localizedDescription
                    self.emptyLabel.isHidden = false
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.apply(loaded)
            if autoLoadFailed {
                self.loadOlderFailed = true
                self.refreshStatus()
            }
        }
    }

    private func apply(_ loaded: RemoteSessionTranscript) {
        loadedRows = SessionHistoryRowBuilder.rows(for: loaded.turns)
        transcriptTruncated = loaded.truncated
        hasMoreTurns = loaded.hasMore ?? false
        nextBefore = loaded.nextBefore
        alternateScreen = loaded.alternateScreen ?? false
        rawHistorySynthesized = loaded.terminalHistorySynthesized == true
        let rawBanner = rawHistorySynthesized
            ? L10n.string(.terminalHistorySynthesizedBanner) + "\n\n"
            : (loaded.terminalHistoryTruncated == true ? L10n.string(.terminalHistoryTruncatedBanner) : "")
        rawHistoryText = rawBanner + loaded.terminalHistory
        isLoadingOlder = false
        loadOlderFailed = false
        spinner.stopAnimating()
        loadingStack.isHidden = true

        let hasRows = !loadedRows.isEmpty
        let hasRaw = !loaded.terminalHistory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if !hasRows && !hasRaw {
            segmentedHeader.isHidden = true
            segmentedHeaderHeightConstraint?.constant = 0
            emptyLabel.text = L10n.string(.terminalHistoryEmpty)
            emptyLabel.isHidden = false
            return
        }

        emptyLabel.isHidden = true
        jumpBottomButton?.isEnabled = hasRows

        if hasRows {
            segmentedHeader.isHidden = false
            segmentedHeaderHeightConstraint?.constant = 48
            segmentedControl.selectedSegmentIndex = 0
            transcriptTableView.reloadData()
        } else {
            segmentedHeader.isHidden = true
            segmentedHeaderHeightConstraint?.constant = 0
            segmentedControl.selectedSegmentIndex = 1
        }

        updateVisibleTab(scrollToBottom: true)
    }

    private func refreshStatus() {
        transcriptStatusStack.arrangedSubviews.forEach { view in
            transcriptStatusStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        statusSpinner.stopAnimating()

        guard segmentedControl.selectedSegmentIndex == 0, !loadedRows.isEmpty else {
            transcriptStatusStack.isHidden = true
            return
        }

        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        if rawHistorySynthesized {
            transcriptStatusStack.addArrangedSubview(makeNoticeLabel(L10n.string(.terminalHistorySynthesizedNote), theme: theme))
        } else if alternateScreen {
            transcriptStatusStack.addArrangedSubview(makeNoticeLabel(L10n.string(.terminalHistoryAlternateLimited), theme: theme))
        }
        if transcriptTruncated {
            transcriptStatusStack.addArrangedSubview(makeNoticeLabel(L10n.string(.terminalHistoryTruncatedNote), theme: theme))
        }

        if isLoadingOlder {
            let row = UIStackView(arrangedSubviews: [statusSpinner, makeStatusLabel(L10n.string(.terminalHistoryLoadingEarlier), theme: theme)])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 8
            statusSpinner.startAnimating()
            transcriptStatusStack.addArrangedSubview(row)
        } else if loadOlderFailed {
            transcriptStatusStack.addArrangedSubview(makeNoticeLabel(L10n.string(.terminalHistoryLoadEarlierFailed), theme: theme))
            transcriptStatusStack.addArrangedSubview(makeLoadEarlierButton(theme: theme))
        } else if hasMoreTurns {
            transcriptStatusStack.addArrangedSubview(makeLoadEarlierButton(theme: theme))
        }

        transcriptStatusStack.isHidden = transcriptStatusStack.arrangedSubviews.isEmpty
    }

    private func makeNoticeLabel(_ text: String, theme: TerminalTheme) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = theme.secondaryForegroundColor
        label.numberOfLines = 0
        return label
    }

    private func makeStatusLabel(_ text: String, theme: TerminalTheme) -> UILabel {
        let label = makeNoticeLabel(text, theme: theme)
        label.font = .preferredFont(forTextStyle: .subheadline)
        return label
    }

    private func makeLoadEarlierButton(theme: TerminalTheme) -> UIButton {
        let button = UIButton(type: .system)
        var configuration = UIButton.Configuration.plain()
        configuration.title = L10n.string(.terminalHistoryLoadEarlier)
        configuration.baseForegroundColor = theme.accent.platformColor
        configuration.image = UIImage(systemName: "arrow.up.to.line")
        configuration.imagePadding = 6
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        button.configuration = configuration
        button.contentHorizontalAlignment = .leading
        button.addAction(UIAction { [weak self] _ in self?.loadOlderPages() }, for: .touchUpInside)
        return button
    }

    private func loadOlderPages() {
        guard hasMoreTurns, !isLoadingOlder, let before = nextBefore else { return }
        isLoadingOlder = true
        loadOlderFailed = false
        refreshStatus()

        let model = self.model
        loadOlderTask?.cancel()
        loadOlderTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await model.sessionTranscript(turns: Self.pageSize, before: before)
                guard !Task.isCancelled else { return }
                let addedRows = SessionHistoryRowBuilder.rows(for: page.turns)
                let oldHeight = self.transcriptTableView.contentSize.height
                self.loadedRows = addedRows + self.loadedRows
                self.hasMoreTurns = page.hasMore ?? false
                self.nextBefore = page.nextBefore
                self.transcriptTruncated = self.transcriptTruncated || page.truncated

                if !addedRows.isEmpty {
                    self.transcriptTableView.performBatchUpdates {
                        self.transcriptTableView.insertRows(
                            at: (0..<addedRows.count).map { IndexPath(row: $0, section: 0) },
                            with: .none
                        )
                    } completion: { _ in
                        let newHeight = self.transcriptTableView.contentSize.height
                        self.transcriptTableView.contentOffset.y += max(0, newHeight - oldHeight)
                    }
                } else {
                    self.hasMoreTurns = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoadingOlder = false
                self.loadOlderFailed = true
                self.refreshStatus()
                return
            }
            guard !Task.isCancelled else { return }
            self.isLoadingOlder = false
            self.loadOlderFailed = false
            self.refreshStatus()
        }
    }

    private func clearRawController() {
        if let existing = rawSelectionController {
            existing.willMove(toParent: nil)
            existing.view.removeFromSuperview()
            existing.removeFromParent()
            rawSelectionController = nil
        }
    }

    private func installRawController(text: String) {
        clearRawController()
        let child = TerminalOutputSelectionViewController(
            title: L10n.string(.terminalHistoryTabRaw),
            text: text,
            embedded: true
        )
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        rawContainer.addSubview(child.view)
        NSLayoutConstraint.activate([
            child.view.topAnchor.constraint(equalTo: rawContainer.topAnchor),
            child.view.leadingAnchor.constraint(equalTo: rawContainer.leadingAnchor),
            child.view.trailingAnchor.constraint(equalTo: rawContainer.trailingAnchor),
            child.view.bottomAnchor.constraint(equalTo: rawContainer.bottomAnchor),
        ])
        child.didMove(toParent: self)
        rawSelectionController = child
    }

    private func updateVisibleTab(scrollToBottom: Bool) {
        let showTranscript = !loadedRows.isEmpty && segmentedControl.selectedSegmentIndex == 0
        transcriptTableView.isHidden = !showTranscript
        rawContainer.isHidden = showTranscript
        if !showTranscript {
            installRawControllerIfNeeded()
        }
        refreshStatus()
        if scrollToBottom {
            DispatchQueue.main.async { [weak self] in
                self?.scrollToLatest(animated: false)
            }
        }
    }

    private func installRawControllerIfNeeded() {
        guard rawSelectionController == nil, let rawHistoryText else { return }
        installRawController(text: rawHistoryText)
    }

    @objc private func segmentChanged() {
        updateVisibleTab(scrollToBottom: false)
    }

    private func scrollToLatest(animated: Bool = true) {
        if !transcriptTableView.isHidden, !loadedRows.isEmpty {
            transcriptTableView.layoutIfNeeded()
            let last = IndexPath(row: loadedRows.count - 1, section: 0)
            transcriptTableView.scrollToRow(at: last, at: .bottom, animated: animated)
        } else {
            installRawControllerIfNeeded()
            rawSelectionController?.scrollToBottom(animated: animated)
        }
    }

    @objc private func closeSheet() {
        loadTask?.cancel()
        loadOlderTask?.cancel()
        dismiss(animated: true)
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

    private var pendingLayoutUpdate = false

    private func scheduleTableLayoutUpdate() {
        guard !pendingLayoutUpdate else { return }
        pendingLayoutUpdate = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingLayoutUpdate = false
            guard self.view.window != nil, !self.transcriptTableView.isHidden else { return }
            UIView.performWithoutAnimation {
                self.transcriptTableView.performBatchUpdates(nil)
            }
        }
    }
}

extension TerminalSessionHistoryViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        loadedRows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = loadedRows[indexPath.row]
        switch row.kind {
        case .message:
            let cell = tableView.dequeueReusableCell(
                withIdentifier: TranscriptMessageCell.reuseID,
                for: indexPath
            ) as! TranscriptMessageCell
            let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
            cell.configure(
                row: row,
                theme: theme,
                onExpandMermaid: { [weak self] code in
                    self?.presentMermaid(code)
                },
                onLayoutNeeded: { [weak self] in
                    self?.scheduleTableLayoutUpdate()
                }
            )
            return cell
        case .tool:
            let cell = tableView.dequeueReusableCell(
                withIdentifier: TranscriptToolCell.reuseID,
                for: indexPath
            ) as! TranscriptToolCell
            cell.configure(row: row)
            return cell
        }
    }
}

private enum TranscriptCellStyle {
    static func makeCodeView(_ text: String) -> UITextView {
        let view = UITextView()
        view.text = text
        view.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = false
        view.textContainerInset = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        view.layer.cornerRadius = 8
        view.layer.borderWidth = 0.5
        return view
    }

    static func makeTruncationLabel() -> UILabel {
        let label = UILabel()
        label.text = L10n.string(.terminalHistoryOutputTruncated)
        label.font = .preferredFont(forTextStyle: .caption2)
        label.numberOfLines = 0
        return label
    }

    nonisolated(unsafe) private static let isoFractionalParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let isoStandardParser = ISO8601DateFormatter()
    nonisolated(unsafe) private static let displayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func formatTimestamp(_ iso: String?) -> String? {
        guard let iso, !iso.isEmpty else { return nil }
        let date = isoFractionalParser.date(from: iso) ?? isoStandardParser.date(from: iso)
        guard let date else { return nil }
        return displayTimeFormatter.string(from: date)
    }
}

private final class TranscriptMessageCell: UITableViewCell {
    static let reuseID = "TranscriptMessageCell"
    private var card: TranscriptMessageCardView?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        row: SessionHistoryRow,
        theme: TerminalTheme,
        onExpandMermaid: @escaping (String) -> Void,
        onLayoutNeeded: @escaping () -> Void
    ) {
        card?.removeFromSuperview()
        let card = TranscriptMessageCardView(
            row: row,
            theme: theme,
            onExpandMermaid: onExpandMermaid,
            onLayoutNeeded: onLayoutNeeded
        )
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
        ])
        self.card = card
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card?.removeFromSuperview()
        card = nil
    }
}

private final class TranscriptToolCell: UITableViewCell {
    static let reuseID = "TranscriptToolCell"
    private var card: TranscriptToolCardView?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(row: SessionHistoryRow) {
        guard let tool = row.tool else { return }
        card?.removeFromSuperview()
        let card = TranscriptToolCardView(tool: tool)
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
        self.card = card
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card?.removeFromSuperview()
        card = nil
    }
}

private final class TranscriptMessageCardView: UIView {
    private let isUser: Bool
    private let roleBadge = UILabel()
    private let timeLabel = UILabel()

    init(
        row: SessionHistoryRow,
        theme: TerminalTheme,
        onExpandMermaid: @escaping (String) -> Void,
        onLayoutNeeded: @escaping () -> Void
    ) {
        self.isUser = row.role.lowercased() == "user"
        super.init(frame: .zero)

        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        clipsToBounds = true

        roleBadge.font = .systemFont(ofSize: 11.5, weight: .semibold)
        roleBadge.text = isUser
            ? "  \(L10n.string(.terminalHistoryRoleUser))  "
            : "  \(L10n.string(.terminalHistoryRoleAssistant))  "
        roleBadge.layer.cornerRadius = 6
        roleBadge.layer.masksToBounds = true
        roleBadge.setContentHuggingPriority(.required, for: .horizontal)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.text = TranscriptCellStyle.formatTimestamp(row.timestamp)
        timeLabel.isHidden = timeLabel.text == nil

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.image = UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium))
        copyConfig.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4)
        let copyText = row.text
        let copyButton = UIButton(configuration: copyConfig, primaryAction: UIAction { _ in
            UIPasteboard.general.string = copyText
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        })
        copyButton.isHidden = row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let headerRow = UIStackView(arrangedSubviews: [roleBadge, timeLabel, UIView(), copyButton])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 8

        let bodyStack = UIStackView(arrangedSubviews: [headerRow])
        bodyStack.axis = .vertical
        bodyStack.spacing = 8
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        let trimmedText = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            let richView = TranscriptRichBlocksUIView(
                text: trimmedText,
                theme: theme,
                onExpandMermaid: onExpandMermaid,
                onLayoutNeeded: onLayoutNeeded
            )
            bodyStack.addArrangedSubview(richView)
        }

        addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            bodyStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bodyStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bodyStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ theme: TerminalTheme) {
        let accent = theme.accent.platformColor
        backgroundColor = isUser
            ? accent.withAlphaComponent(theme.isDark ? 0.14 : 0.09)
            : theme.surfaceBackground.platformColor
        layer.borderColor = (isUser ? accent.withAlphaComponent(0.32) : theme.borderColor).cgColor
        roleBadge.textColor = isUser ? theme.background.platformColor : theme.foreground.platformColor
        roleBadge.backgroundColor = isUser ? accent : theme.foreground.platformColor.withAlphaComponent(theme.isDark ? 0.12 : 0.08)
        timeLabel.textColor = theme.secondaryForegroundColor
    }
}

private final class TranscriptToolCardView: UIView {
    private let toolLabel = UILabel()
    private var textViews: [UITextView] = []
    private var outputButtons: [UIButton] = []
    private var truncationLabels: [UILabel] = []
    private var diffContainers: [HorizontalDiffCodeView] = []

    init(tool: RemoteTranscriptToolCall) {
        super.init(frame: .zero)

        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        clipsToBounds = true

        toolLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        toolLabel.numberOfLines = 2
        let summaryPart = tool.summary.isEmpty ? "" : " · \(tool.summary)"
        toolLabel.text = "▸ \(tool.name)\(summaryPart)"

        let bodyStack = UIStackView(arrangedSubviews: [toolLabel])
        bodyStack.axis = .vertical
        bodyStack.spacing = 8
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        if let detail = tool.detail, !detail.isEmpty {
            let detailView = TranscriptCellStyle.makeCodeView(detail)
            detailView.heightAnchor.constraint(equalToConstant: 96).isActive = true
            textViews.append(detailView)
            bodyStack.addArrangedSubview(detailView)
            if tool.detailTruncated == true {
                let label = TranscriptCellStyle.makeTruncationLabel()
                truncationLabels.append(label)
                bodyStack.addArrangedSubview(label)
            }
        }

        if let output = tool.output, !output.isEmpty {
            let outputView = TranscriptCellStyle.makeCodeView("")
            outputView.isHidden = true
            let heightConstraint = outputView.heightAnchor.constraint(equalToConstant: 0)
            heightConstraint.isActive = true
            textViews.append(outputView)

            var buttonConfiguration = UIButton.Configuration.plain()
            buttonConfiguration.title = L10n.string(.terminalHistoryShowOutput)
            buttonConfiguration.image = UIImage(systemName: "chevron.right")
            buttonConfiguration.imagePadding = 4
            buttonConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
            let outputButton = UIButton(configuration: buttonConfiguration)
            outputButton.contentHorizontalAlignment = .leading
            outputButton.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
            let outputText = output
            outputButton.addAction(UIAction { [weak outputButton, weak outputView, weak heightConstraint] _ in
                guard let outputView, let heightConstraint else { return }
                if outputView.text.isEmpty {
                    outputView.text = outputText
                }
                outputView.isHidden.toggle()
                heightConstraint.constant = outputView.isHidden ? 0 : 220
                outputButton?.configuration?.title = outputView.isHidden
                    ? L10n.string(.terminalHistoryShowOutput)
                    : L10n.string(.terminalHistoryHideOutput)
            }, for: .touchUpInside)
            outputButtons.append(outputButton)

            let truncationLabel = TranscriptCellStyle.makeTruncationLabel()
            truncationLabel.isHidden = true
            if tool.outputTruncated == true {
                truncationLabels.append(truncationLabel)
                outputButton.addAction(UIAction { [weak truncationLabel] _ in
                    truncationLabel?.isHidden.toggle()
                }, for: .touchUpInside)
            }

            bodyStack.addArrangedSubview(outputButton)
            bodyStack.addArrangedSubview(outputView)
            bodyStack.addArrangedSubview(truncationLabel)
        }

        if let diff = tool.diff, !diff.isEmpty {
            let diffContainer = HorizontalDiffCodeView(unifiedDiff: diff, maxVisibleHeight: 260)
            diffContainer.layer.cornerRadius = 8
            diffContainer.layer.borderWidth = 0.5
            diffContainers.append(diffContainer)
            bodyStack.addArrangedSubview(diffContainer)
        }

        addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            bodyStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bodyStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bodyStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])

        applyTheme(AppAppearanceManager.shared.resolvedTheme(for: traitCollection))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ theme: TerminalTheme) {
        backgroundColor = theme.surfaceBackground.platformColor
        layer.borderColor = theme.borderColor.cgColor
        toolLabel.textColor = theme.secondaryForegroundColor
        for textView in textViews {
            textView.textColor = theme.foreground.platformColor
            textView.layer.borderColor = theme.borderColor.cgColor
            textView.backgroundColor = theme.background.platformColor.withAlphaComponent(theme.isDark ? 0.35 : 0.6)
        }
        for button in outputButtons {
            button.tintColor = theme.accent.platformColor
        }
        for label in truncationLabels {
            label.textColor = theme.secondaryForegroundColor
        }
        for container in diffContainers {
            container.layer.borderColor = theme.borderColor.cgColor
            container.refreshTheme()
        }
    }
}
