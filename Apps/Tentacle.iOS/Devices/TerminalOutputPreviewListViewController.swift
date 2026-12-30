import UIKit
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

/// Lists every web link and file candidate currently visible in the terminal
/// buffer, verifies file candidates against the host, and previews on tap.
final class TerminalOutputPreviewListViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private struct Section {
        let title: String
        let candidates: [TerminalPreviewCandidate]
    }

    private let surface: TerminalSurface
    private let model: TerminalModel
    private let cwd: String
    private let supportsFilePreview: Bool
    private let supportsLocalhostProxy: Bool
    private let supportsURLFetch: Bool

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let emptyLabel = UILabel()
    private var allCandidates: [TerminalPreviewCandidate] = []
    private var metadata: [String: RemoteFileMetadata] = [:]
    private var sections: [Section] = []
    private var resolveTask: Task<Void, Never>?
    private var isResolving = false
    private var resolveFailed = false
    private var pendingLayoutUpdate = false

    init(
        surface: TerminalSurface,
        model: TerminalModel,
        cwd: String,
        supportsFilePreview: Bool,
        supportsLocalhostProxy: Bool,
        supportsURLFetch: Bool
    ) {
        self.surface = surface
        self.model = model
        self.cwd = cwd
        self.supportsFilePreview = supportsFilePreview
        self.supportsLocalhostProxy = supportsLocalhostProxy
        self.supportsURLFetch = supportsURLFetch
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.previewOutputTitle)

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(close)
        )
        let refresh = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.reloadList() }
        )
        refresh.accessibilityLabel = L10n.string(.commonRefresh)
        navigationItem.rightBarButtonItem = refresh

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])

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
        reloadList()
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
        tableView.backgroundColor = canvas
        emptyLabel.textColor = theme.secondaryForegroundColor
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        tableView.reloadData()
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    private func reloadList() {
        resolveTask?.cancel()
        metadata = [:]
        isResolving = false
        resolveFailed = false

        let data = surface.terminal.getBufferAsData(kind: .active, encoding: .utf8)
        let activeText = String(decoding: data, as: UTF8.self)
        isResolving = true
        rebuildSections()

        let cwd = self.cwd
        let supportsFilePreview = self.supportsFilePreview
        let model = self.model
        resolveTask = Task { @MainActor [weak self] in
            let initialCandidates = await Task.detached(priority: .userInitiated) {
                TerminalOutputScanner.scan(activeText, cwd: cwd)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.allCandidates = initialCandidates
            self.rebuildSections()

            // Also scan unwrapped host history (`capture-pane -J`) off the main thread
            // so wrapped URLs/paths and earlier session output are discovered smoothly.
            if let historyText = try? await model.history(),
               !historyText.isEmpty,
               !Task.isCancelled {
                let combined = historyText + "\n" + activeText
                let combinedCandidates = await Task.detached(priority: .userInitiated) {
                    TerminalOutputScanner.scan(combined, cwd: cwd)
                }.value
                guard !Task.isCancelled else { return }
                self.allCandidates = combinedCandidates
                self.rebuildSections()
            }

            guard supportsFilePreview else {
                self.isResolving = false
                self.rebuildSections()
                return
            }
            let paths = Array(self.allCandidates.compactMap(\.hostPath))
            guard !paths.isEmpty else {
                self.isResolving = false
                self.rebuildSections()
                return
            }

            do {
                let resolved = try await model.resolveFiles(paths: paths)
                guard !Task.isCancelled else { return }
                var map: [String: RemoteFileMetadata] = [:]
                for item in resolved {
                    map[item.path] = item
                }
                self.metadata = map
                self.isResolving = false
                self.resolveFailed = false
                self.rebuildSections()
            } catch {
                guard !Task.isCancelled else { return }
                self.isResolving = false
                self.resolveFailed = true
                self.rebuildSections()
            }
        }
    }

    private func rebuildSections() {
        var mermaid: [TerminalPreviewCandidate] = []
        var web: [TerminalPreviewCandidate] = []
        var images: [TerminalPreviewCandidate] = []
        var files: [TerminalPreviewCandidate] = []

        for candidate in allCandidates {
            if candidate.isMermaid {
                mermaid.append(candidate)
                continue
            }
            if candidate.isWeb {
                web.append(candidate)
                continue
            }
            guard let path = candidate.hostPath, supportsFilePreview else { continue }

            if isResolving || resolveFailed {
                if candidate.isLikelyImage {
                    images.append(candidate)
                } else {
                    files.append(candidate)
                }
                continue
            }

            guard let item = metadata[path], item.exists else { continue }
            switch item.kind {
            case "image":
                images.append(candidate)
            case "file":
                files.append(candidate)
            default:
                break
            }
        }

        var result: [Section] = []
        if !mermaid.isEmpty {
            result.append(Section(title: L10n.string(.previewOutputMermaidSection), candidates: mermaid))
        }
        if !web.isEmpty {
            result.append(Section(title: L10n.string(.previewOutputWebSection), candidates: web))
        }
        if !images.isEmpty {
            result.append(Section(title: L10n.string(.previewOutputImagesSection), candidates: images))
        }
        if !files.isEmpty {
            result.append(Section(title: L10n.string(.previewOutputFilesSection), candidates: files))
        }
        sections = result
        tableView.reloadData()
        updateEmptyState()
    }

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

    private func updateEmptyState() {
        guard sections.isEmpty else {
            emptyLabel.isHidden = true
            return
        }
        emptyLabel.isHidden = false
        if !supportsFilePreview, allCandidates.contains(where: { $0.hostPath != nil }) {
            emptyLabel.text = L10n.string(.previewOutputOldHost)
        } else if resolveFailed, allCandidates.contains(where: { $0.hostPath != nil }) {
            emptyLabel.text = L10n.string(.previewOutputResolveFailed)
        } else {
            emptyLabel.text = L10n.string(.previewOutputEmpty)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            resolveTask?.cancel()
        }
    }

    // MARK: - UITableViewDataSource

    func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].title
    }

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == sections.count - 1 else { return nil }
        if isResolving {
            return L10n.string(.previewOutputLoading)
        }
        if resolveFailed {
            return L10n.string(.previewOutputResolveFailed)
        }
        return nil
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].candidates.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let candidate = candidate(at: indexPath)
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)

        if let code = candidate.mermaidCode {
            let cell = tableView.dequeueReusableCell(withIdentifier: TerminalMermaidPreviewCell.reuseID) as? TerminalMermaidPreviewCell
                ?? TerminalMermaidPreviewCell(style: .default, reuseIdentifier: TerminalMermaidPreviewCell.reuseID)
            var bg = UIBackgroundConfiguration.listGroupedCell()
            bg.backgroundColor = theme.surfaceBackground.platformColor
            cell.backgroundConfiguration = bg
            cell.configure(
                code: code,
                theme: theme,
                onExpand: { [weak self] expandedCode in
                    guard let self else { return }
                    let request = TerminalPreviewRequest(
                        rawLink: expandedCode,
                        target: .mermaid(code: expandedCode),
                        cwd: self.cwd,
                        isExplicit: false
                    )
                    TerminalPreviewPresenter.present(
                        request,
                        from: self,
                        model: self.model,
                        supportsFilePreview: self.supportsFilePreview,
                        supportsLocalhostProxy: self.supportsLocalhostProxy,
                        supportsURLFetch: self.supportsURLFetch
                    )
                },
                onLayoutNeeded: { [weak self] in
                    self?.scheduleTableLayoutUpdate()
                }
            )
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: "PreviewCandidateCell") as? TerminalPreviewCell
            ?? TerminalPreviewCell(style: .subtitle, reuseIdentifier: "PreviewCandidateCell")

        var bg = UIBackgroundConfiguration.listGroupedCell()
        bg.backgroundColor = theme.surfaceBackground.platformColor
        cell.backgroundConfiguration = bg

        cell.textLabel?.text = candidate.displayName
        cell.textLabel?.textColor = theme.foreground.platformColor
        cell.textLabel?.numberOfLines = 1
        cell.textLabel?.lineBreakMode = .byTruncatingMiddle

        let occurrences = candidate.occurrences > 1
            ? L10n.string(.previewOutputOccurrences, Int64(candidate.occurrences))
            : nil
        cell.detailTextLabel?.text = [candidate.detail, occurrences]
            .compactMap { $0 }
            .joined(separator: " · ")
        cell.detailTextLabel?.textColor = theme.secondaryForegroundColor
        cell.detailTextLabel?.numberOfLines = 1
        cell.detailTextLabel?.lineBreakMode = .byTruncatingMiddle

        let symbol: String
        if candidate.isWeb {
            symbol = "globe"
            cell.imageView?.tintColor = theme.infoColor
        } else if isImageCandidate(candidate) {
            symbol = "photo"
            cell.imageView?.tintColor = theme.cyanColor
        } else if let path = candidate.hostPath, TerminalPreviewSupport.isMermaidFile(fileName: path) {
            symbol = "point.3.connected.trianglepath.dotted"
            cell.imageView?.tintColor = theme.accent.platformColor
        } else {
            symbol = "doc"
            cell.imageView?.tintColor = theme.secondaryForegroundColor
        }
        cell.imageView?.image = UIImage(systemName: symbol)?.withRenderingMode(.alwaysTemplate)
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let candidate = candidate(at: indexPath)
        let request = TerminalPreviewRequest(
            rawLink: candidate.detail,
            target: candidate.target,
            cwd: cwd,
            isExplicit: false
        )
        TerminalPreviewPresenter.present(
            request,
            from: self,
            model: model,
            supportsFilePreview: supportsFilePreview,
            supportsLocalhostProxy: supportsLocalhostProxy,
            supportsURLFetch: supportsURLFetch
        )
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let candidate = candidate(at: indexPath)
        let title: String
        let value: String
        if let code = candidate.mermaidCode {
            title = L10n.string(.transcriptCopySource)
            value = code
        } else {
            title = candidate.isWeb ? L10n.string(.previewCopyLink) : L10n.string(.previewCopyPath)
            value = candidate.isWeb ? candidate.detail : (candidate.hostPath ?? candidate.detail)
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                UIAction(title: title, image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = value
                },
            ])
        }
    }

    private func candidate(at indexPath: IndexPath) -> TerminalPreviewCandidate {
        sections[indexPath.section].candidates[indexPath.row]
    }

    private func isImageCandidate(_ candidate: TerminalPreviewCandidate) -> Bool {
        if let path = candidate.hostPath, metadata[path]?.kind == "image" {
            return true
        }
        return candidate.isLikelyImage
    }
}

private final class TerminalPreviewCell: UITableViewCell {}

private final class TerminalMermaidPreviewCell: UITableViewCell {
    static let reuseID = "TerminalMermaidPreviewCell"
    private var card: MermaidInlineCardUIView?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        code: String,
        theme: TerminalTheme,
        onExpand: @escaping (String) -> Void,
        onLayoutNeeded: @escaping () -> Void
    ) {
        card?.removeFromSuperview()
        let card = MermaidInlineCardUIView(
            code: code,
            theme: theme,
            onExpand: onExpand,
            onHeightChanged: onLayoutNeeded
        )
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
        ])
        self.card = card
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card?.removeFromSuperview()
        card = nil
    }
}
