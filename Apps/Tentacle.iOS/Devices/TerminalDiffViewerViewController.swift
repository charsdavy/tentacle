import UIKit
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

// MARK: - Unified Diff Parser

struct ParsedDiffLine: Sendable {
    enum Kind: Sendable {
        case meta
        case hunk
        case addition
        case deletion
        case context
    }

    let kind: Kind
    let oldLine: Int?
    let newLine: Int?
    let text: String
}

enum UnifiedDiffParser {
    private static let hunkHeaderRegex = try? NSRegularExpression(pattern: #"^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@"#)

    static func parse(_ unifiedDiff: String) -> [ParsedDiffLine] {
        let rawLines = unifiedDiff
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var result: [ParsedDiffLine] = []
        result.reserveCapacity(rawLines.count)

        var oldNumber: Int?
        var newNumber: Int?
        var inHunk = false

        for (index, line) in rawLines.enumerated() {
            if index == rawLines.count - 1 && line.isEmpty {
                continue
            }
            if line.hasPrefix("diff --git") {
                inHunk = false
                oldNumber = nil
                newNumber = nil
                result.append(ParsedDiffLine(kind: .meta, oldLine: nil, newLine: nil, text: line))
            } else if line.hasPrefix("@@") {
                inHunk = true
                if let (oldStart, newStart) = parseHunkHeader(line) {
                    oldNumber = oldStart
                    newNumber = newStart
                }
                result.append(ParsedDiffLine(kind: .hunk, oldLine: nil, newLine: nil, text: line))
            } else if line.hasPrefix("\\ No newline") {
                result.append(ParsedDiffLine(kind: .meta, oldLine: nil, newLine: nil, text: line))
            } else if !inHunk, (line.hasPrefix("index ")
                || line.hasPrefix("--- ")
                || line.hasPrefix("+++ ")
                || line.hasPrefix("new file mode")
                || line.hasPrefix("deleted file mode")
                || line.hasPrefix("rename ")
                || line.hasPrefix("similarity ")
                || line.hasPrefix("Binary files ")) {
                result.append(ParsedDiffLine(kind: .meta, oldLine: nil, newLine: nil, text: line))
            } else if line.hasPrefix("+") {
                let currentNew = newNumber
                if let n = newNumber { newNumber = n + 1 }
                result.append(ParsedDiffLine(kind: .addition, oldLine: nil, newLine: currentNew, text: line))
            } else if line.hasPrefix("-") {
                let currentOld = oldNumber
                if let o = oldNumber { oldNumber = o + 1 }
                result.append(ParsedDiffLine(kind: .deletion, oldLine: currentOld, newLine: nil, text: line))
            } else {
                let currentOld = oldNumber
                let currentNew = newNumber
                if let o = oldNumber { oldNumber = o + 1 }
                if let n = newNumber { newNumber = n + 1 }
                result.append(ParsedDiffLine(kind: .context, oldLine: currentOld, newLine: currentNew, text: line))
            }
        }
        return result
    }

    private static func parseHunkHeader(_ line: String) -> (Int, Int)? {
        guard let regex = hunkHeaderRegex else {
            return nil
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, range: range),
              match.numberOfRanges >= 3,
              let oldRange = Range(match.range(at: 1), in: line),
              let newRange = Range(match.range(at: 2), in: line),
              let oldStart = Int(line[oldRange]),
              let newStart = Int(line[newRange]) else {
            return nil
        }
        return (oldStart, newStart)
    }
}

// MARK: - Independent Horizontal Scroll Diff Container (Plan B Core)

/// Renders unified diff lines inside an independent horizontal `UIScrollView`
/// so wide code/diff lines are never truncated while the outer iOS layout stays
/// strictly fitted to the phone screen width.
final class HorizontalDiffCodeView: UIView {
    let scrollView = UIScrollView()
    private let canvasView = DiffCanvasView()
    private var canvasMinWidthConstraint: NSLayoutConstraint?
    private var canvasHeightConstraint: NSLayoutConstraint?

    init(unifiedDiff: String, maxVisibleHeight: CGFloat? = nil) {
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = Self.surfaceBackgroundColor

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = maxVisibleHeight != nil
        scrollView.alwaysBounceHorizontal = true
        scrollView.alwaysBounceVertical = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        scrollView.accessibilityIdentifier = "diff-horizontal-scrollview"

        canvasView.translatesAutoresizingMaskIntoConstraints = false
        canvasView.backgroundColor = .clear
        scrollView.addSubview(canvasView)
        addSubview(scrollView)

        let widthConstraint = canvasView.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.widthAnchor)
        let minWidthConstraint = canvasView.widthAnchor.constraint(greaterThanOrEqualToConstant: 200)
        let heightConstraint = canvasView.heightAnchor.constraint(equalToConstant: 40)
        canvasMinWidthConstraint = minWidthConstraint
        canvasHeightConstraint = heightConstraint

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            canvasView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            canvasView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            canvasView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            canvasView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            widthConstraint,
            minWidthConstraint,
            heightConstraint,
        ])

        if let maxVisibleHeight {
            let preferredHeight = scrollView.heightAnchor.constraint(lessThanOrEqualToConstant: maxVisibleHeight)
            preferredHeight.isActive = true
            let exactHeight = scrollView.heightAnchor.constraint(equalTo: canvasView.heightAnchor)
            exactHeight.priority = .defaultHigh
            exactHeight.isActive = true
        } else {
            scrollView.heightAnchor.constraint(equalTo: canvasView.heightAnchor).isActive = true
        }

        configure(unifiedDiff: unifiedDiff)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.refreshTheme()
        }
        refreshTheme()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAppearanceChanged() {
        refreshTheme()
    }

    func refreshTheme() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        backgroundColor = theme.background.platformColor
        canvasView.updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(unifiedDiff: String) {
        let lines = UnifiedDiffParser.parse(unifiedDiff)
        canvasView.configure(lines: lines)
        let size = canvasView.measuredContentSize
        canvasMinWidthConstraint?.constant = max(200, size.width)
        canvasHeightConstraint?.constant = max(36, size.height)
        canvasView.invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func flashHorizontalIndicatorIfScrollable() {
        layoutIfNeeded()
        if scrollView.contentSize.width > scrollView.bounds.width + 2 {
            scrollView.flashScrollIndicators()
        }
    }

    func scrollHorizontally(to x: CGFloat, animated: Bool = false) {
        layoutIfNeeded()
        let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let clamped = max(0, min(x, maxX))
        scrollView.setContentOffset(CGPoint(x: clamped, y: scrollView.contentOffset.y), animated: animated)
    }

    var isHorizontallyScrollable: Bool {
        scrollView.contentSize.width > scrollView.bounds.width + 2
    }

    static func surfaceBackgroundColor(for traits: UITraitCollection) -> UIColor {
        AppAppearanceManager.shared.resolvedTheme(for: traits).background.platformColor
    }

    static let surfaceBackgroundColor = UIColor { @Sendable traits in
        TerminalTheme.resolved(isDark: traits.userInterfaceStyle == .dark).background.platformColor
    }
}

private final class TiledDiffLayer: CATiledLayer, @unchecked Sendable {
    struct Snapshot: Sendable {
        let lines: [ParsedDiffLine]
        let gutterWidth: CGFloat
        let lineHeight: CGFloat
        let verticalPadding: CGFloat
        let theme: TerminalTheme
    }

    private let lock = NSLock()
    private var snapshot = Snapshot(lines: [], gutterWidth: 62, lineHeight: 19, verticalPadding: 8, theme: .light)

    func update(_ next: Snapshot) {
        lock.lock()
        snapshot = next
        lock.unlock()
        setNeedsDisplay()
    }

    nonisolated override func draw(in ctx: CGContext) {
        lock.lock()
        let snap = snapshot
        lock.unlock()

        let rect = ctx.boundingBoxOfClipPath
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let codeFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let gutterFont = UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        let theme = snap.theme
        let isDark = theme.isDark
        let addBase = theme.ansi.count > 2 ? theme.ansi[2].platformColor : UIColor.systemGreen
        let delBase = theme.ansi.count > 1 ? theme.ansi[1].platformColor : UIColor.systemRed
        let hunkBase = theme.ansi.count > 4 ? theme.ansi[4].platformColor : theme.accent.platformColor
        let fgBase = theme.foreground.platformColor

        let addBg = addBase.withAlphaComponent(isDark ? 0.18 : 0.14)
        let delBg = delBase.withAlphaComponent(isDark ? 0.20 : 0.14)
        let hunkBg = hunkBase.withAlphaComponent(isDark ? 0.16 : 0.12)
        let metaBg = fgBase.withAlphaComponent(isDark ? 0.05 : 0.04)
        let gutterDivider = fgBase.withAlphaComponent(isDark ? 0.12 : 0.10)

        let addText = addBase
        let delText = delBase
        let hunkText = hunkBase
        let metaText = fgBase.withAlphaComponent(0.62)
        let normalText = fgBase
        let gutterText = fgBase.withAlphaComponent(0.50)

        let firstIndex = max(0, Int(floor((rect.minY - snap.verticalPadding) / snap.lineHeight)))
        let lastIndex = min(snap.lines.count - 1, Int(ceil((rect.maxY - snap.verticalPadding) / snap.lineHeight)))

        let gutterColWidth = (snap.gutterWidth - 8) / 2
        let gutterParagraph = NSMutableParagraphStyle()
        gutterParagraph.alignment = .right
        let gutterAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: gutterText,
            .paragraphStyle: gutterParagraph,
        ]
        let fullWidth = max(bounds.width, rect.maxX)

        if firstIndex <= lastIndex {
            for index in firstIndex...lastIndex {
                let item = snap.lines[index]
                let y = snap.verticalPadding + CGFloat(index) * snap.lineHeight
                let rowRect = CGRect(x: 0, y: y, width: fullWidth, height: snap.lineHeight)

                let bgColor: UIColor?
                let fgColor: UIColor
                switch item.kind {
                case .addition:
                    bgColor = addBg
                    fgColor = addText
                case .deletion:
                    bgColor = delBg
                    fgColor = delText
                case .hunk:
                    bgColor = hunkBg
                    fgColor = hunkText
                case .meta:
                    bgColor = metaBg
                    fgColor = metaText
                case .context:
                    bgColor = nil
                    fgColor = normalText
                }

                if let bgColor {
                    ctx.setFillColor(bgColor.cgColor)
                    ctx.fill(rowRect)
                }

                if let oldNum = item.oldLine {
                    let oldRect = CGRect(x: 2, y: y + 3, width: gutterColWidth - 2, height: snap.lineHeight - 4)
                    ("\(oldNum)" as NSString).draw(in: oldRect, withAttributes: gutterAttrs)
                }
                if let newNum = item.newLine {
                    let newRect = CGRect(x: 4 + gutterColWidth, y: y + 3, width: gutterColWidth - 2, height: snap.lineHeight - 4)
                    ("\(newNum)" as NSString).draw(in: newRect, withAttributes: gutterAttrs)
                }

                let textOrigin = CGPoint(x: snap.gutterWidth + 10, y: y + 2)
                let expanded = item.text.replacingOccurrences(of: "\t", with: "    ")
                let textAttrs: [NSAttributedString.Key: Any] = [
                    .font: codeFont,
                    .foregroundColor: fgColor,
                ]
                (expanded as NSString).draw(at: textOrigin, withAttributes: textAttrs)
            }
        }

        ctx.setFillColor(gutterDivider.cgColor)
        ctx.fill(CGRect(x: snap.gutterWidth, y: rect.minY, width: 0.5, height: rect.height))
    }
}

private final class DiffCanvasView: UIView {
    override class var layerClass: AnyClass { TiledDiffLayer.self }

    private var lines: [ParsedDiffLine] = []
    private let codeFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let lineHeight: CGFloat = 19
    private let verticalPadding: CGFloat = 8
    private let trailingPadding: CGFloat = 20
    private var gutterWidth: CGFloat = 62
    private(set) var measuredContentSize: CGSize = CGSize(width: 320, height: 40)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .redraw
        if let tiled = layer as? CATiledLayer {
            tiled.levelsOfDetail = 1
            tiled.levelsOfDetailBias = 1
            tiled.tileSize = CGSize(width: 512, height: 512)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(lines: [ParsedDiffLine]) {
        self.lines = lines
        let maxLineNum = lines.reduce(0) { acc, item in
            max(acc, item.oldLine ?? 0, item.newLine ?? 0)
        }
        let digits = max(2, String(max(1, maxLineNum)).count)
        let singleCol = CGFloat(digits) * 7.2 + 8
        gutterWidth = singleCol * 2 + 8

        let glyphAdvance = ("M" as NSString).size(withAttributes: [.font: codeFont]).width
        var maxScore = 0
        var widestCandidates: [String] = []
        for line in lines {
            var cols = 0
            for scalar in line.text.unicodeScalars {
                cols += scalar == "\t" ? 4 : (scalar.value > 0x2E7F ? 2 : 1)
            }
            if cols >= maxScore {
                if cols > maxScore {
                    maxScore = cols
                    widestCandidates.removeAll(keepingCapacity: true)
                }
                if widestCandidates.count < 4 {
                    widestCandidates.append(line.text)
                }
            }
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: codeFont]
        var widestText: CGFloat = max(200, CGFloat(maxScore) * glyphAdvance)
        for candidate in widestCandidates {
            let expanded = candidate.replacingOccurrences(of: "\t", with: "    ")
            widestText = max(widestText, (expanded as NSString).size(withAttributes: attrs).width)
        }
        let totalWidth = ceil(gutterWidth + 10 + widestText + trailingPadding)
        let totalHeight = ceil(CGFloat(max(1, lines.count)) * lineHeight + verticalPadding * 2)
        measuredContentSize = CGSize(width: totalWidth, height: totalHeight)
        invalidateIntrinsicContentSize()
        updateAppearance()
    }

    func updateAppearance() {
        (layer as? TiledDiffLayer)?.update(TiledDiffLayer.Snapshot(
            lines: lines,
            gutterWidth: gutterWidth,
            lineHeight: lineHeight,
            verticalPadding: verticalPadding,
            theme: AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        ))
    }

    override var intrinsicContentSize: CGSize {
        measuredContentSize
    }
}

// MARK: - Native Diff Viewer Sheet

/// Presents Git / Claude / Terminal unified diffs on iOS with strict outer
/// mobile-screen width fit and independent horizontally-scrollable code cards.
final class TerminalDiffViewerViewController: UIViewController {
    private let model: TerminalModel
    private let initialHorizontalScrollOffset: CGFloat
    private var loadTask: Task<Void, Never>?
    private var currentDiff: RemoteSessionDiff?
    private var cardViews: [DiffFileCardView] = []

    private let outerScrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let summaryCard = UIView()
    private let summarySourceBadge = UILabel()
    private let summaryCountsLabel = UILabel()
    private let summaryStatsLabel = UILabel()
    private let truncatedBannerLabel = UILabel()

    private let loadingStack = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let loadingLabel = UILabel()

    private let emptyStack = UIStackView()
    private let emptyLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let actionFooterDivider = UIView()
    private var yesButton: UIButton?
    private var noButton: UIButton?

    private let actionFooter = UIView()
    private var footerHeightConstraint: NSLayoutConstraint?
    private var copyAllBarButton: UIBarButtonItem?

    init(model: TerminalModel, initialHorizontalScrollOffset: CGFloat = 0) {
        self.model = model
        self.initialHorizontalScrollOffset = initialHorizontalScrollOffset
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.terminalDiffTitle)

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(closeSheet)
        )

        let refreshButton = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.loadDiff() }
        )
        refreshButton.accessibilityLabel = L10n.string(.commonRefresh)

        let copyAllButton = UIBarButtonItem(
            image: UIImage(systemName: "doc.on.doc"),
            primaryAction: UIAction { [weak self] _ in self?.copyAllDiffs() }
        )
        copyAllButton.accessibilityLabel = L10n.string(.terminalDiffCopyAll)
        copyAllButton.isEnabled = false
        copyAllBarButton = copyAllButton

        let commentButton = UIBarButtonItem(
            image: UIImage(systemName: "text.bubble"),
            primaryAction: UIAction { [weak self] _ in self?.presentInlineCommentSheet() }
        )
        commentButton.accessibilityLabel = L10n.string(.multiAgentDiffSendComments)

        navigationItem.rightBarButtonItems = [refreshButton, copyAllButton, commentButton]

        configureLayout()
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
        loadDiff()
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
        let surface = theme.surfaceBackground.platformColor
        let ink = theme.foreground.platformColor
        let border = theme.borderColor

        view.backgroundColor = canvas
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        summaryCard.backgroundColor = surface
        summaryCard.layer.borderColor = border.cgColor
        summarySourceBadge.textColor = theme.accent.platformColor
        summarySourceBadge.backgroundColor = theme.accent.platformColor.withAlphaComponent(theme.isDark ? 0.18 : 0.12)
        summaryCountsLabel.textColor = ink
        truncatedBannerLabel.textColor = theme.warningColor

        actionFooter.backgroundColor = surface
        actionFooterDivider.backgroundColor = border
        if var yesCfg = yesButton?.configuration {
            yesCfg.baseBackgroundColor = theme.positiveColor
            yesButton?.configuration = yesCfg
        }
        if var noCfg = noButton?.configuration {
            noCfg.baseForegroundColor = theme.destructiveColor
            noCfg.baseBackgroundColor = theme.destructiveColor
            noButton?.configuration = noCfg
        }

        loadingLabel.textColor = theme.secondaryForegroundColor
        emptyLabel.textColor = theme.secondaryForegroundColor
        for card in cardViews {
            card.applyTheme(theme)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            loadTask?.cancel()
        }
    }

    /// Scrolls the first horizontally-scrollable diff card (used by live UI verification).
    func scrollFirstDiffHorizontally(to x: CGFloat) {
        for card in cardViews where card.diffCodeView.isHorizontallyScrollable {
            card.diffCodeView.scrollHorizontally(to: x, animated: false)
            return
        }
    }

    private func configureLayout() {
        // Outer vertical scroll view — strictly fitted to screen width (NO outer horizontal scroll).
        outerScrollView.translatesAutoresizingMaskIntoConstraints = false
        outerScrollView.alwaysBounceVertical = true
        outerScrollView.showsHorizontalScrollIndicator = false
        outerScrollView.isHidden = true
        view.addSubview(outerScrollView)

        contentStack.axis = .vertical
        contentStack.spacing = 14
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        outerScrollView.addSubview(contentStack)

        configureSummaryCard()
        configureActionFooter()
        configureLoadingAndEmptyViews()

        let footerHeight = actionFooter.heightAnchor.constraint(equalToConstant: 0)
        footerHeightConstraint = footerHeight

        NSLayoutConstraint.activate([
            outerScrollView.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            outerScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            outerScrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            outerScrollView.bottomAnchor.constraint(equalTo: actionFooter.topAnchor),

            contentStack.topAnchor.constraint(equalTo: outerScrollView.contentLayoutGuide.topAnchor, constant: 12),
            contentStack.leadingAnchor.constraint(equalTo: outerScrollView.frameLayoutGuide.leadingAnchor, constant: 12),
            contentStack.trailingAnchor.constraint(equalTo: outerScrollView.frameLayoutGuide.trailingAnchor, constant: -12),
            contentStack.bottomAnchor.constraint(equalTo: outerScrollView.contentLayoutGuide.bottomAnchor, constant: -16),

            actionFooter.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            actionFooter.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            actionFooter.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            footerHeight,
        ])
    }

    private func configureSummaryCard() {
        summaryCard.backgroundColor = .secondarySystemGroupedBackground
        summaryCard.layer.cornerRadius = 12
        summaryCard.layer.cornerCurve = .continuous
        summaryCard.layer.borderWidth = 0.5
        summaryCard.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        summaryCard.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: UIView, _) in
            card.layer.borderColor = UIColor.separator.resolvedColor(with: card.traitCollection).cgColor
        }

        summarySourceBadge.font = .systemFont(ofSize: 11, weight: .semibold)
        summarySourceBadge.textColor = .tintColor
        summarySourceBadge.backgroundColor = UIColor.tintColor.withAlphaComponent(0.12)
        summarySourceBadge.layer.cornerRadius = 6
        summarySourceBadge.layer.masksToBounds = true
        summarySourceBadge.textAlignment = .center
        summarySourceBadge.setContentHuggingPriority(.required, for: .horizontal)

        summaryCountsLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        summaryCountsLabel.textColor = .label

        summaryStatsLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        summaryStatsLabel.setContentHuggingPriority(.required, for: .horizontal)

        let topRow = UIStackView(arrangedSubviews: [summarySourceBadge, summaryCountsLabel, UIView(), summaryStatsLabel])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 8

        truncatedBannerLabel.font = .preferredFont(forTextStyle: .caption1)
        truncatedBannerLabel.textColor = .systemOrange
        truncatedBannerLabel.numberOfLines = 0
        truncatedBannerLabel.text = L10n.string(.terminalDiffTruncated)
        truncatedBannerLabel.isHidden = true

        let cardStack = UIStackView(arrangedSubviews: [topRow, truncatedBannerLabel])
        cardStack.axis = .vertical
        cardStack.spacing = 6
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        summaryCard.addSubview(cardStack)
        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: summaryCard.topAnchor, constant: 12),
            cardStack.leadingAnchor.constraint(equalTo: summaryCard.leadingAnchor, constant: 14),
            cardStack.trailingAnchor.constraint(equalTo: summaryCard.trailingAnchor, constant: -14),
            cardStack.bottomAnchor.constraint(equalTo: summaryCard.bottomAnchor, constant: -12),
        ])
    }

    private func configureActionFooter() {
        actionFooter.clipsToBounds = true
        actionFooter.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(actionFooter)

        actionFooterDivider.translatesAutoresizingMaskIntoConstraints = false
        actionFooter.addSubview(actionFooterDivider)

        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        var yesConfig = UIButton.Configuration.filled()
        yesConfig.cornerStyle = .medium
        yesConfig.baseBackgroundColor = theme.positiveColor
        yesConfig.title = L10n.string(.terminalDiffSendYes)
        let yesButton = UIButton(configuration: yesConfig, primaryAction: UIAction { [weak self] _ in
            self?.sendQuickApproval("1\r")
        })
        self.yesButton = yesButton

        var noConfig = UIButton.Configuration.tinted()
        noConfig.cornerStyle = .medium
        noConfig.baseForegroundColor = theme.destructiveColor
        noConfig.baseBackgroundColor = theme.destructiveColor
        noConfig.title = L10n.string(.terminalDiffSendNo)
        let noButton = UIButton(configuration: noConfig, primaryAction: UIAction { [weak self] _ in
            self?.sendQuickApproval("\u{1b}")
        })
        self.noButton = noButton

        let buttonRow = UIStackView(arrangedSubviews: [noButton, yesButton])
        buttonRow.axis = .horizontal
        buttonRow.spacing = 10
        buttonRow.distribution = .fillEqually
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        actionFooter.addSubview(buttonRow)

        NSLayoutConstraint.activate([
            actionFooterDivider.topAnchor.constraint(equalTo: actionFooter.topAnchor),
            actionFooterDivider.leadingAnchor.constraint(equalTo: actionFooter.leadingAnchor),
            actionFooterDivider.trailingAnchor.constraint(equalTo: actionFooter.trailingAnchor),
            actionFooterDivider.heightAnchor.constraint(equalToConstant: 0.5),

            buttonRow.topAnchor.constraint(equalTo: actionFooter.topAnchor, constant: 10),
            buttonRow.leadingAnchor.constraint(equalTo: actionFooter.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            buttonRow.trailingAnchor.constraint(equalTo: actionFooter.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            buttonRow.heightAnchor.constraint(equalToConstant: 42),
        ])
    }

    private func configureLoadingAndEmptyViews() {
        spinner.startAnimating()
        loadingLabel.font = .preferredFont(forTextStyle: .body)
        loadingLabel.textColor = .secondaryLabel
        loadingLabel.text = L10n.string(.terminalDiffLoading)
        loadingStack.axis = .vertical
        loadingStack.alignment = .center
        loadingStack.spacing = 12
        loadingStack.addArrangedSubview(spinner)
        loadingStack.addArrangedSubview(loadingLabel)
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingStack)

        let emptyIcon = UIImageView(image: UIImage(systemName: "doc.text.magnifyingglass"))
        emptyIcon.tintColor = .secondaryLabel
        emptyIcon.contentMode = .scaleAspectFit
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyIcon.heightAnchor.constraint(equalToConstant: 36).isActive = true

        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.text = L10n.string(.terminalDiffEmpty)

        var retryConfig = UIButton.Configuration.bordered()
        retryConfig.title = L10n.string(.commonRefresh)
        retryButton.configuration = retryConfig
        retryButton.addAction(UIAction { [weak self] _ in self?.loadDiff() }, for: .touchUpInside)

        emptyStack.axis = .vertical
        emptyStack.alignment = .center
        emptyStack.spacing = 12
        emptyStack.addArrangedSubview(emptyIcon)
        emptyStack.addArrangedSubview(emptyLabel)
        emptyStack.addArrangedSubview(retryButton)
        emptyStack.isHidden = true
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyStack)

        NSLayoutConstraint.activate([
            loadingStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            emptyStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
        ])
    }

    private func loadDiff() {
        loadTask?.cancel()
        outerScrollView.isHidden = true
        emptyStack.isHidden = true
        loadingStack.isHidden = false
        spinner.startAnimating()
        setFooterVisible(false)

        let model = self.model
        loadTask = Task { @MainActor [weak self] in
            do {
                let diff = try await model.sessionDiff()
                guard let self, !Task.isCancelled else { return }
                self.render(diff)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.loadingStack.isHidden = true
                self.outerScrollView.isHidden = true
                self.emptyLabel.text = error.localizedDescription
                self.emptyStack.isHidden = false
                self.copyAllBarButton?.isEnabled = false
                self.setFooterVisible(false)
            }
        }
    }

    private func render(_ diff: RemoteSessionDiff) {
        currentDiff = diff
        spinner.stopAnimating()
        loadingStack.isHidden = true

        contentStack.arrangedSubviews.forEach { view in
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        cardViews.removeAll()

        guard !diff.files.isEmpty else {
            outerScrollView.isHidden = true
            emptyLabel.text = L10n.string(.terminalDiffEmpty)
            emptyStack.isHidden = false
            copyAllBarButton?.isEnabled = false
            setFooterVisible(false)
            return
        }

        emptyStack.isHidden = true
        outerScrollView.isHidden = false
        copyAllBarButton?.isEnabled = true

        summarySourceBadge.text = "  \(sourceLabel(for: diff.source))  "
        summaryCountsLabel.text = L10n.string(
            .terminalDiffSummaryFormat,
            Int64(diff.summary.files),
            Int64(diff.summary.additions),
            Int64(diff.summary.deletions)
        )
        summaryStatsLabel.isHidden = true
        truncatedBannerLabel.isHidden = !diff.truncated
        contentStack.addArrangedSubview(summaryCard)

        for file in diff.files {
            let card = DiffFileCardView(file: file) { [weak self] in
                self?.copySingleFile(file)
            }
            cardViews.append(card)
            contentStack.addArrangedSubview(card)
        }

        setFooterVisible(model.isConnected && diff.hasPendingApproval)

        let targetOffset = initialHorizontalScrollOffset
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.view.layoutIfNeeded()
            if targetOffset > 0 {
                self.scrollFirstDiffHorizontally(to: targetOffset)
            }
            self.cardViews.first?.diffCodeView.flashHorizontalIndicatorIfScrollable()
        }
    }

    private func setFooterVisible(_ visible: Bool) {
        let bottomInset = view.safeAreaInsets.bottom
        footerHeightConstraint?.constant = visible ? (62 + bottomInset) : 0
        actionFooter.isHidden = !visible
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if !actionFooter.isHidden {
            footerHeightConstraint?.constant = 62 + view.safeAreaInsets.bottom
        }
    }

    private func sourceLabel(for source: String) -> String {
        switch source.lowercased() {
        case "git":
            return L10n.string(.terminalDiffSourceGit)
        case "claude":
            return L10n.string(.terminalDiffSourceClaude)
        case "git+claude":
            return "\(L10n.string(.terminalDiffSourceGit)) + \(L10n.string(.terminalDiffSourceClaude))"
        default:
            return L10n.string(.terminalDiffSourceTerminal)
        }
    }

    static func formattedDiffStats(additions: Int, deletions: Int, theme: TerminalTheme? = nil) -> NSAttributedString {
        let positive = theme?.positiveColor ?? .systemGreen
        let destructive = theme?.destructiveColor ?? .systemRed
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(
            string: "+\(additions)",
            attributes: [.foregroundColor: positive]
        ))
        result.append(NSAttributedString(
            string: " ",
            attributes: [.foregroundColor: UIColor.secondaryLabel]
        ))
        result.append(NSAttributedString(
            string: "-\(deletions)",
            attributes: [.foregroundColor: destructive]
        ))
        return result
    }

    private func copySingleFile(_ file: RemoteDiffFile) {
        UIPasteboard.general.string = file.unifiedDiff
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showTransientBanner(L10n.string(.terminalDiffCopied))
    }

    private func copyAllDiffs() {
        guard let diff = currentDiff, !diff.files.isEmpty else { return }
        let combined = diff.files.map { file in
            "# \(file.path)\n\(file.unifiedDiff)"
        }.joined(separator: "\n\n")
        UIPasteboard.general.string = combined
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showTransientBanner(L10n.string(.terminalDiffCopied))
    }

    private func sendQuickApproval(_ sequence: String) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        model.input(Data(sequence.utf8))
        dismiss(animated: true)
    }

    private func showTransientBanner(_ text: String) {
        let original = navigationItem.prompt
        navigationItem.prompt = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            if self?.navigationItem.prompt == text {
                self?.navigationItem.prompt = original
            }
        }
    }

    @objc private func closeSheet() {
        loadTask?.cancel()
        dismiss(animated: true)
    }

    private func presentInlineCommentSheet() {
        guard let diff = currentDiff, !diff.files.isEmpty else { return }
        if diff.files.count == 1, let only = diff.files.first {
            promptDiffComment(for: only)
            return
        }
        let sheet = UIAlertController(title: L10n.string(.multiAgentDiffSendComments), message: nil, preferredStyle: .actionSheet)
        for file in diff.files.prefix(12) {
            sheet.addAction(UIAlertAction(title: file.path, style: .default) { [weak self] _ in
                self?.promptDiffComment(for: file)
            })
        }
        sheet.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func promptDiffComment(for file: RemoteDiffFile) {
        let alert = UIAlertController(title: file.path, message: L10n.string(.multiAgentDiffCommentPlaceholder), preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = L10n.string(.multiAgentDiffLinePlaceholder)
            tf.keyboardType = .numberPad
        }
        alert.addTextField { tf in
            tf.placeholder = L10n.string(.multiAgentDiffCommentPlaceholder)
        }
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.string(.multiAgentDiffSendComments), style: .default) { [weak self] _ in
            guard let self else { return }
            let lineNum = Int(alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            let body = alert.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !body.isEmpty else { return }
            let comment = DiffInlineComment(path: file.path, lineStart: lineNum, lineEnd: lineNum, body: body)
            Task {
                _ = try? await self.model.submitDiffComments(
                    DiffCommentsPayload(comments: [comment], force: true)
                )
            }
        })
        present(alert, animated: true)
    }
}

// MARK: - File Diff Card

private final class DiffFileCardView: UIView {
    let diffCodeView: HorizontalDiffCodeView
    private let fileStatus: String
    private let fileAdditions: Int
    private let fileDeletions: Int
    private let statusBadge = UILabel()
    private let pathLabel = UILabel()
    private let statsLabel = UILabel()
    private let headerContainer = UIView()
    private let divider = UIView()

    init(file: RemoteDiffFile, onCopy: @escaping () -> Void) {
        self.diffCodeView = HorizontalDiffCodeView(unifiedDiff: file.unifiedDiff)
        self.fileStatus = file.status.lowercased()
        self.fileAdditions = file.additions
        self.fileDeletions = file.deletions
        super.init(frame: .zero)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        clipsToBounds = true

        statusBadge.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        statusBadge.textAlignment = .center
        statusBadge.layer.cornerRadius = 5
        statusBadge.layer.masksToBounds = true
        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusBadge.widthAnchor.constraint(equalToConstant: 20),
            statusBadge.heightAnchor.constraint(equalToConstant: 20),
        ])
        switch fileStatus {
        case "added", "untracked":
            statusBadge.text = "A"
        case "deleted":
            statusBadge.text = "D"
        default:
            statusBadge.text = "M"
        }

        pathLabel.text = file.path
        pathLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        statsLabel.setContentHuggingPriority(.required, for: .horizontal)
        statsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.image = UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        copyConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        let copyButton = UIButton(configuration: copyConfig, primaryAction: UIAction { _ in onCopy() })
        copyButton.accessibilityLabel = L10n.string(.terminalDiffCopyFile)
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let header = UIStackView(arrangedSubviews: [statusBadge, pathLabel, statsLabel, copyButton])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false

        headerContainer.translatesAutoresizingMaskIntoConstraints = false
        headerContainer.addSubview(header)

        divider.translatesAutoresizingMaskIntoConstraints = false

        diffCodeView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(headerContainer)
        addSubview(divider)
        addSubview(diffCodeView)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -10),
            header.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -10),

            headerContainer.topAnchor.constraint(equalTo: topAnchor),
            headerContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerContainer.trailingAnchor.constraint(equalTo: trailingAnchor),

            divider.topAnchor.constraint(equalTo: headerContainer.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 0.5),

            diffCodeView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            diffCodeView.leadingAnchor.constraint(equalTo: leadingAnchor),
            diffCodeView.trailingAnchor.constraint(equalTo: trailingAnchor),
            diffCodeView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        applyTheme(AppAppearanceManager.shared.resolvedTheme(for: traitCollection))
    }

    func applyTheme(_ theme: TerminalTheme) {
        let surface = theme.surfaceBackground.platformColor
        backgroundColor = surface
        headerContainer.backgroundColor = surface
        layer.borderColor = theme.borderColor.cgColor
        divider.backgroundColor = theme.borderColor
        pathLabel.textColor = theme.foreground.platformColor
        statsLabel.attributedText = TerminalDiffViewerViewController.formattedDiffStats(
            additions: fileAdditions,
            deletions: fileDeletions,
            theme: theme
        )
        switch fileStatus {
        case "added", "untracked":
            statusBadge.textColor = theme.positiveColor
            statusBadge.backgroundColor = theme.positiveColor.withAlphaComponent(0.16)
        case "deleted":
            statusBadge.textColor = theme.destructiveColor
            statusBadge.backgroundColor = theme.destructiveColor.withAlphaComponent(0.16)
        default:
            statusBadge.textColor = theme.warningColor
            statusBadge.backgroundColor = theme.warningColor.withAlphaComponent(0.16)
        }
        diffCodeView.refreshTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
