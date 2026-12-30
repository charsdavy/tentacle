import UIKit
import TentacleKit
import TerminalUI

/// Sheet for selecting a line range of terminal output to copy or share (inspired by T3 Code's TerminalContextSheet).
final class TerminalOutputSelectionViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let contentNSString: NSString
    private let lineRanges: [NSRange]
    private let embedded: Bool
    private var selectionStart: Int
    private var selectionEnd: Int
    private var anchorLine: Int?
    private var didAutoScrollToBottom = false

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let footer = UIView()
    private let footerDivider = UIView()
    private let copyButton = UIButton(type: .system)
    private let hintLabel = UILabel()

    init(title: String, text: String, embedded: Bool = false) {
        let trimmed = text.replacingOccurrences(of: #"\n+$"#, with: "", options: .regularExpression)
        let content = trimmed as NSString
        let ranges = Self.lineRanges(in: content)
        self.contentNSString = content
        self.lineRanges = ranges
        self.embedded = embedded
        self.selectionStart = 0
        self.selectionEnd = max(0, ranges.count - 1)
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var lineCount: Int { lineRanges.count }

    private var selectedText: String {
        guard lineCount > 0 else { return "" }
        let start = max(0, min(selectionStart, lineCount - 1))
        let end = max(start, min(selectionEnd, lineCount - 1))
        let startRange = lineRanges[start]
        let endRange = lineRanges[end]
        let combined = NSRange(location: startRange.location, length: NSMaxRange(endRange) - startRange.location)
        return contentNSString.substring(with: combined)
    }

    private static func lineRanges(in text: NSString) -> [NSRange] {
        guard text.length > 0 else { return [] }
        var ranges: [NSRange] = []
        var location = 0
        while location < text.length {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            text.getLineStart(
                &lineStart,
                end: &lineEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: location, length: 0)
            )
            ranges.append(NSRange(location: lineStart, length: max(0, contentsEnd - lineStart)))
            guard lineEnd > location else { break }
            location = lineEnd
        }
        return ranges
    }

    private func lineText(at index: Int) -> String {
        guard index >= 0, index < lineRanges.count else { return "" }
        return contentNSString.substring(with: lineRanges[index])
    }

    private func lineHasContent(at index: Int) -> Bool {
        guard index >= 0, index < lineRanges.count else { return false }
        let range = lineRanges[index]
        guard range.length > 0 else { return false }
        return contentNSString.rangeOfCharacter(
            from: .whitespacesAndNewlines.inverted,
            options: [],
            range: range
        ).location != NSNotFound
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        if !embedded {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: L10n.string(.commonSelectAll),
                primaryAction: UIAction { [weak self] _ in
                    guard let self, self.lineCount > 0 else { return }
                    self.anchorLine = nil
                    self.selectionStart = 0
                    self.selectionEnd = self.lineCount - 1
                    self.tableView.reloadData()
                    self.updateActionState()
                }
            )
            let shareButton = UIBarButtonItem(
                image: UIImage(systemName: "square.and.arrow.up"),
                primaryAction: UIAction { [weak self] _ in self?.shareSelected() }
            )
            shareButton.accessibilityLabel = L10n.string(.commonShare)
            navigationItem.rightBarButtonItems = [
                UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(closeSheet)),
                shareButton,
            ]
        }

        hintLabel.text = L10n.string(lineCount == 0 ? .terminalSelectOutputEmpty : .terminalSelectOutputHint)
        hintLabel.font = .preferredFont(forTextStyle: .footnote)
        hintLabel.adjustsFontForContentSizeCategory = true
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 0
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(OutputLineCell.self, forCellReuseIdentifier: OutputLineCell.reuseID)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 32
        tableView.separatorStyle = .none
        tableView.translatesAutoresizingMaskIntoConstraints = false

        footer.translatesAutoresizingMaskIntoConstraints = false

        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(footerDivider)

        var buttonConfig = UIButton.Configuration.filled()
        buttonConfig.cornerStyle = .large
        buttonConfig.title = L10n.string(.terminalSelectOutputCopyButton)
        buttonConfig.titleLineBreakMode = .byTruncatingMiddle
        copyButton.configuration = buttonConfig
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.addTarget(self, action: #selector(copySelected), for: .touchUpInside)
        footer.addSubview(copyButton)

        view.addSubview(hintLabel)
        view.addSubview(tableView)
        view.addSubview(footer)

        NSLayoutConstraint.activate([
            hintLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            hintLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            hintLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),

            tableView.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 6),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: footer.topAnchor),

            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            footerDivider.topAnchor.constraint(equalTo: footer.topAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 0.5),

            copyButton.topAnchor.constraint(equalTo: footer.topAnchor, constant: 12),
            copyButton.leadingAnchor.constraint(equalTo: footer.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            copyButton.trailingAnchor.constraint(equalTo: footer.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            copyButton.bottomAnchor.constraint(equalTo: footer.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            copyButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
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
        updateActionState()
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
        hintLabel.textColor = theme.secondaryForegroundColor
        footer.backgroundColor = theme.surfaceBackground.platformColor
        footerDivider.backgroundColor = theme.borderColor
        if !embedded {
            AppAppearanceManager.shared.applyNavigationBarAppearance(
                to: navigationItem,
                backgroundColor: canvas,
                theme: theme
            )
        }
        tableView.reloadData()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !didAutoScrollToBottom, lineCount > 0, tableView.bounds.height > 0 {
            didAutoScrollToBottom = true
            scrollToBottom(animated: false)
        }
    }

    func scrollToBottom(animated: Bool = true) {
        guard lineCount > 0 else { return }
        let lastIndex = IndexPath(row: lineCount - 1, section: 0)
        tableView.scrollToRow(at: lastIndex, at: .bottom, animated: animated)
    }

    private func updateActionState() {
        let count = lineCount == 0 ? 0 : (selectionEnd - selectionStart + 1)
        let hasContent: Bool
        if lineCount == 0 {
            hasContent = false
        } else {
            let low = max(0, min(selectionStart, lineCount - 1))
            let high = max(low, min(selectionEnd, lineCount - 1))
            hasContent = (low...high).contains(where: lineHasContent)
        }
        copyButton.isEnabled = hasContent
        copyButton.configuration?.title = count > 0
            ? L10n.string(.terminalSelectOutputCopyRange, Int64(count), Int64(selectionStart + 1), Int64(selectionEnd + 1))
            : L10n.string(.terminalSelectOutputCopyButton)
    }

    @objc private func closeSheet() {
        dismiss(animated: true)
    }

    @objc private func copySelected() {
        let text = selectedText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss(animated: true)
    }

    private func shareSelected() {
        let text = selectedText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let activity = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        activity.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.last
        present(activity, animated: true)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        lineCount
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: OutputLineCell.reuseID, for: indexPath) as? OutputLineCell else {
            return UITableViewCell()
        }
        let lineNumber = indexPath.row + 1
        let selected = indexPath.row >= selectionStart && indexPath.row <= selectionEnd
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        cell.configure(lineNumber: lineNumber, text: lineText(at: indexPath.row), selected: selected, theme: theme)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        UISelectionFeedbackGenerator().selectionChanged()
        if let anchor = anchorLine {
            selectionStart = min(anchor, indexPath.row)
            selectionEnd = max(anchor, indexPath.row)
            anchorLine = nil
        } else {
            anchorLine = indexPath.row
            selectionStart = indexPath.row
            selectionEnd = indexPath.row
        }
        tableView.reloadData()
        updateActionState()
    }
}

private final class OutputLineCell: UITableViewCell {
    static let reuseID = "OutputLineCell"

    private let numberLabel = UILabel()
    private let contentLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        numberLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        numberLabel.textColor = .secondaryLabel
        numberLabel.textAlignment = .right
        numberLabel.setContentHuggingPriority(.required, for: .horizontal)
        numberLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        numberLabel.translatesAutoresizingMaskIntoConstraints = false
        numberLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true

        contentLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        contentLabel.textColor = .label
        contentLabel.numberOfLines = 0
        contentLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [numberLabel, contentLabel])
        stack.axis = .horizontal
        stack.alignment = .top
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(lineNumber: Int, text: String, selected: Bool, theme: TerminalTheme) {
        numberLabel.text = "\(lineNumber)"
        numberLabel.textColor = theme.secondaryForegroundColor
        contentLabel.text = text.isEmpty ? " " : text
        contentLabel.textColor = theme.foreground.platformColor
        var bg = UIBackgroundConfiguration.listGroupedCell()
        bg.backgroundColor = selected
            ? theme.accent.platformColor.withAlphaComponent(theme.isDark ? 0.20 : 0.14)
            : theme.surfaceBackground.platformColor
        backgroundConfiguration = bg
    }
}
