import Foundation
import SwiftUI
import TentacleKit

#if os(macOS)
import AppKit

public struct MermaidDiagramPayload: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let code: String

    public init(id: UUID = UUID(), title: String? = nil, code: String) {
        self.id = id
        self.title = title ?? L10n.string(.transcriptMermaid)
        self.code = code
    }
}

public struct MermaidWebViewRepresentable: NSViewRepresentable {
    public let code: String
    public let dark: Bool
    public let isInline: Bool
    public var onContentHeightChange: ((CGFloat) -> Void)?

    public init(
        code: String,
        dark: Bool,
        isInline: Bool = false,
        onContentHeightChange: ((CGFloat) -> Void)? = nil
    ) {
        self.code = code
        self.dark = dark
        self.isInline = isInline
        self.onContentHeightChange = onContentHeightChange
    }

    public func makeNSView(context: Context) -> MermaidWebView {
        let view = MermaidWebView(code: code, dark: dark, isInline: isInline)
        view.onContentHeightChange = onContentHeightChange
        return view
    }

    public func updateNSView(_ nsView: MermaidWebView, context: Context) {
        nsView.onContentHeightChange = onContentHeightChange
        nsView.setCode(code, dark: dark)
    }
}

/// Inline Mermaid diagram card that renders the SVG directly while keeping
/// source toggle, copy source, and full-screen expansion one click away.
public struct MermaidInlineCardView: View {
    public let code: String
    public let theme: TerminalTheme
    public let onExpand: (String) -> Void

    @State private var contentHeight: CGFloat = 180
    @State private var showSource = false
    @State private var copied = false

    public init(
        code: String,
        theme: TerminalTheme,
        onExpand: @escaping (String) -> Void
    ) {
        self.code = code
        self.theme = theme
        self.onExpand = onExpand
    }

    private var primaryInk: Color { theme.foreground.swiftUIColor }
    private var cardBackground: Color { theme.background.swiftUIColor.opacity(theme.isDark ? 0.78 : 0.88) }
    private var borderColor: Color { primaryInk.opacity(theme.isDark ? 0.14 : 0.12) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.accent.swiftUIColor)
                Text(L10n.string(.transcriptMermaid))
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(primaryInk.opacity(0.65))
                let summary = TranscriptHighlighter.mermaidSummary(for: code)
                if summary != "Mermaid" {
                    Text("· \(summary)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(primaryInk.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                Button {
                    showSource.toggle()
                } label: {
                    Label(
                        showSource ? L10n.string(.transcriptViewRendered) : L10n.string(.transcriptViewSource),
                        systemImage: showSource ? "eye" : "chevron.left.forwardslash.chevron.right"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(primaryInk.opacity(0.70))

                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(
                        copied ? L10n.string(.terminalDiffCopied) : L10n.string(.transcriptCopySource),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? theme.accent.swiftUIColor : primaryInk.opacity(0.70))

                Button {
                    onExpand(code)
                } label: {
                    Label(
                        L10n.string(.transcriptExpandDiagram),
                        systemImage: "arrow.up.left.and.arrow.down.right"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent.swiftUIColor)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Rectangle()
                .fill(borderColor)
                .frame(height: 0.5)

            if showSource {
                ScrollView(.horizontal) {
                    Text(code)
                        .font(.caption.monospaced())
                        .foregroundStyle(primaryInk.opacity(0.85))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
            } else {
                MermaidWebViewRepresentable(
                    code: code,
                    dark: theme.isDark,
                    isInline: true
                ) { height in
                    contentHeight = max(100, min(height, 560))
                }
                .frame(height: contentHeight)
                .frame(maxWidth: .infinity)
            }
        }
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 0.75)
        }
    }
}

/// Full-screen / sheet viewer for Mermaid diagrams with source toggle and copy.
public struct MermaidFullscreenSheetView: View {
    public let title: String
    public let code: String
    public let onClose: () -> Void

    @Environment(\.terminalTheme) private var theme
    @State private var showSource = false
    @State private var copied = false

    public init(
        title: String? = nil,
        code: String,
        onClose: @escaping () -> Void
    ) {
        self.title = title ?? L10n.string(.transcriptMermaid)
        self.code = code
        self.onClose = onClose
    }

    private var primaryInk: Color { theme.foreground.swiftUIColor }
    private var borderColor: Color { primaryInk.opacity(theme.isDark ? 0.14 : 0.12) }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(theme.accent.swiftUIColor)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(primaryInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 12)
                Picker("", selection: $showSource) {
                    Text(L10n.string(.transcriptViewRendered)).tag(false)
                    Text(L10n.string(.transcriptViewSource)).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)

                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(
                        copied ? L10n.string(.terminalDiffCopied) : L10n.string(.transcriptCopySource),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                }
                .help(L10n.string(.transcriptCopySource))

                Button(L10n.string(.commonClose), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Rectangle()
                .fill(borderColor)
                .frame(height: 0.5)

            if showSource {
                ScrollView([.horizontal, .vertical]) {
                    Text(code)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(primaryInk)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            } else {
                MermaidWebViewRepresentable(code: code, dark: theme.isDark, isInline: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(theme.background.swiftUIColor.ignoresSafeArea())
        .frame(minWidth: 700, minHeight: 520)
    }
}

/// Shared rich renderer for Markdown, syntax-highlighted code blocks, and
/// inline Mermaid diagrams (used in session history and `.md` file previews).
public struct TranscriptRichContentView: View {
    public let text: String
    public let theme: TerminalTheme
    public let onExpandMermaid: (String) -> Void

    public init(
        text: String,
        theme: TerminalTheme,
        onExpandMermaid: @escaping (String) -> Void
    ) {
        self.text = text
        self.theme = theme
        self.onExpandMermaid = onExpandMermaid
    }

    private var primaryInk: Color { theme.foreground.swiftUIColor }
    private var borderColor: Color { primaryInk.opacity(theme.isDark ? 0.14 : 0.12) }

    public var body: some View {
        let blocks = TranscriptHighlighter.blocks(from: text)
        VStack(alignment: .leading, spacing: 10) {
            if blocks.isEmpty {
                Text(text)
                    .font(.system(.callout))
                    .foregroundStyle(primaryInk)
                    .textSelection(.enabled)
            } else {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    blockView(block)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: TranscriptBlock) -> some View {
        switch block {
        case .markdown(let markdown):
            let elements = TranscriptHighlighter.markdownElements(from: markdown)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(elements.enumerated()), id: \.offset) { _, element in
                    markdownElementView(element)
                }
            }
        case .code(let language, let code):
            MacHighlightedCodeBlockView(language: language, code: code, theme: theme)
        case .mermaid(let code):
            MermaidInlineCardView(code: code, theme: theme, onExpand: onExpandMermaid)
        }
    }

    @ViewBuilder
    private func markdownElementView(_ element: MarkdownElement) -> some View {
        switch element {
        case .heading(let level, let content):
            Text(TranscriptHighlighter.markdownAttributed(content))
                .font(headingFont(level))
                .foregroundStyle(primaryInk)
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 4 : 2)
        case .paragraph(let content):
            Text(TranscriptHighlighter.markdownAttributed(content))
                .font(.system(.callout))
                .foregroundStyle(primaryInk)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .bulletItem(let indent, let content):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•")
                    .font(.system(.callout, weight: .semibold))
                    .foregroundStyle(theme.accent.swiftUIColor)
                Text(TranscriptHighlighter.markdownAttributed(content))
                    .font(.system(.callout))
                    .foregroundStyle(primaryInk)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * 14)
        case .orderedItem(let indent, let number, let content):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(number)
                    .font(.system(.callout, design: .monospaced).weight(.medium))
                    .foregroundStyle(primaryInk.opacity(0.65))
                Text(TranscriptHighlighter.markdownAttributed(content))
                    .font(.system(.callout))
                    .foregroundStyle(primaryInk)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * 14)
        case .blockquote(let content):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(theme.accent.swiftUIColor.opacity(0.65))
                    .frame(width: 3)
                Text(TranscriptHighlighter.markdownAttributed(content))
                    .font(.system(.callout))
                    .foregroundStyle(primaryInk.opacity(0.82))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.background.swiftUIColor.opacity(theme.isDark ? 0.45 : 0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case .horizontalRule:
            Rectangle()
                .fill(borderColor)
                .frame(height: 1)
                .padding(.vertical, 4)
        case .table(let headers, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                            Text(TranscriptHighlighter.markdownAttributed(header))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(primaryInk)
                                .textSelection(.enabled)
                        }
                    }
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(0..<headers.count, id: \.self) { column in
                                let cell = column < row.count ? row[column] : ""
                                Text(TranscriptHighlighter.markdownAttributed(cell))
                                    .font(.caption)
                                    .foregroundStyle(primaryInk.opacity(0.88))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(8)
            }
            .background(theme.background.swiftUIColor.opacity(theme.isDark ? 0.55 : 0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.5)
            }
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.bold)
        case 2: return .title3.weight(.semibold)
        case 3: return .headline.weight(.semibold)
        default: return .subheadline.weight(.semibold)
        }
    }
}

private struct MacHighlightedCodeBlockView: View {
    let language: String?
    let code: String
    let theme: TerminalTheme
    @State private var copied = false

    private var primaryInk: Color { theme.foreground.swiftUIColor }
    private var borderColor: Color { primaryInk.opacity(theme.isDark ? 0.14 : 0.12) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(language?.isEmpty == false ? language!.lowercased() : L10n.string(.previewCodeDefaultLanguage))
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(primaryInk.opacity(0.55))
                Spacer()
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(
                        copied ? L10n.string(.terminalDiffCopied) : L10n.string(.commonCopy),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent.swiftUIColor)
            }
            ScrollView(.horizontal) {
                Text(highlighted(code, language: language))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(theme.background.swiftUIColor.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 0.5)
        }
    }

    private func highlighted(_ code: String, language: String?) -> AttributedString {
        var result = AttributedString()
        for run in TranscriptHighlighter.highlight(code, language: language) {
            var part = AttributedString(run.text)
            part.foregroundColor = color(for: run.kind)
            result.append(part)
        }
        return result
    }

    private func color(for kind: TranscriptHighlighter.Kind) -> Color {
        switch kind {
        case .keyword: theme.ansi.count > 4 ? theme.ansi[4].swiftUIColor : theme.accent.swiftUIColor
        case .string: theme.ansi.count > 2 ? theme.ansi[2].swiftUIColor : theme.foreground.swiftUIColor
        case .comment: primaryInk.opacity(0.50)
        case .number: theme.ansi.count > 3 ? theme.ansi[3].swiftUIColor : theme.foreground.swiftUIColor
        case .plain: theme.foreground.swiftUIColor
        }
    }
}

#elseif os(iOS)
import UIKit

/// Inline Mermaid diagram card for UIKit that embeds `MermaidWebView` directly
/// with auto-sizing height, source toggle, copy source, and full-screen expand.
public final class MermaidInlineCardUIView: UIView {
    private let code: String
    private let theme: TerminalTheme
    private let onExpand: (String) -> Void
    private let onHeightChanged: (() -> Void)?

    private let webView: MermaidWebView
    private var webViewHeightConstraint: NSLayoutConstraint?
    private let sourceScrollView = UIScrollView()
    private let sourceLabel = UILabel()
    private let toggleSourceButton = UIButton(type: .system)
    private let copyButton = UIButton(type: .system)
    private var showingSource = false

    public init(
        code: String,
        theme: TerminalTheme,
        onExpand: @escaping (String) -> Void,
        onHeightChanged: (() -> Void)? = nil
    ) {
        self.code = code
        self.theme = theme
        self.onExpand = onExpand
        self.onHeightChanged = onHeightChanged
        self.webView = MermaidWebView(code: code, dark: theme.isDark, isInline: true)
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup() {
        let fg = theme.foreground.platformColor
        let secondary = fg.withAlphaComponent(0.60)
        let border = fg.withAlphaComponent(theme.isDark ? 0.16 : 0.14)

        backgroundColor = theme.background.platformColor.withAlphaComponent(theme.isDark ? 0.72 : 0.88)
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = border.cgColor
        clipsToBounds = true

        let icon = UIImageView(image: UIImage(systemName: "point.3.connected.trianglepath.dotted"))
        icon.tintColor = theme.accent.platformColor
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
        ])

        let titleLabel = UILabel()
        titleLabel.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = secondary
        let summary = TranscriptHighlighter.mermaidSummary(for: code)
        titleLabel.text = summary == "Mermaid"
            ? L10n.string(.transcriptMermaid)
            : "\(L10n.string(.transcriptMermaid)) · \(summary)"
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)

        var toggleConfig = UIButton.Configuration.plain()
        toggleConfig.image = UIImage(systemName: "chevron.left.forwardslash.chevron.right", withConfiguration: symbolConfig)
        toggleConfig.baseForegroundColor = secondary
        toggleConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        toggleSourceButton.configuration = toggleConfig
        toggleSourceButton.accessibilityLabel = L10n.string(.transcriptViewSource)
        toggleSourceButton.addAction(UIAction { [weak self] _ in
            self?.toggleSource()
        }, for: .touchUpInside)

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.image = UIImage(systemName: "doc.on.doc", withConfiguration: symbolConfig)
        copyConfig.baseForegroundColor = secondary
        copyConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        copyButton.configuration = copyConfig
        copyButton.accessibilityLabel = L10n.string(.transcriptCopySource)
        copyButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIPasteboard.general.string = self.code
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }, for: .touchUpInside)

        var expandConfig = UIButton.Configuration.plain()
        expandConfig.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: symbolConfig)
        expandConfig.baseForegroundColor = theme.accent.platformColor
        expandConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        let expandButton = UIButton(configuration: expandConfig, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.onExpand(self.code)
        })
        expandButton.accessibilityLabel = L10n.string(.transcriptExpandDiagram)

        let header = UIStackView(arrangedSubviews: [icon, titleLabel, UIView(), toggleSourceButton, copyButton, expandButton])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 4
        header.isLayoutMarginsRelativeArrangement = true
        header.layoutMargins = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 6)

        let divider = UIView()
        divider.backgroundColor = border
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        webView.translatesAutoresizingMaskIntoConstraints = false
        let heightConstraint = webView.heightAnchor.constraint(equalToConstant: 180)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true
        webViewHeightConstraint = heightConstraint

        webView.onContentHeightChange = { [weak self] height in
            guard let self else { return }
            let clamped = max(100, min(height, 480))
            guard abs((self.webViewHeightConstraint?.constant ?? 0) - clamped) > 2 else { return }
            self.webViewHeightConstraint?.constant = clamped
            self.invalidateIntrinsicContentSize()
            self.onHeightChanged?()
        }

        sourceScrollView.translatesAutoresizingMaskIntoConstraints = false
        sourceScrollView.isHidden = true
        sourceScrollView.showsHorizontalScrollIndicator = true
        sourceLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        sourceLabel.textColor = fg.withAlphaComponent(0.85)
        sourceLabel.numberOfLines = 0
        sourceLabel.text = code
        sourceLabel.translatesAutoresizingMaskIntoConstraints = false
        sourceScrollView.addSubview(sourceLabel)
        NSLayoutConstraint.activate([
            sourceLabel.topAnchor.constraint(equalTo: sourceScrollView.contentLayoutGuide.topAnchor, constant: 10),
            sourceLabel.leadingAnchor.constraint(equalTo: sourceScrollView.contentLayoutGuide.leadingAnchor, constant: 10),
            sourceLabel.trailingAnchor.constraint(equalTo: sourceScrollView.contentLayoutGuide.trailingAnchor, constant: -10),
            sourceLabel.bottomAnchor.constraint(equalTo: sourceScrollView.contentLayoutGuide.bottomAnchor, constant: -10),
            sourceScrollView.heightAnchor.constraint(equalTo: sourceLabel.heightAnchor, constant: 20).withPriority(.defaultHigh),
        ])

        let stack = UIStackView(arrangedSubviews: [header, divider, webView, sourceScrollView])
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func toggleSource() {
        showingSource.toggle()
        webView.isHidden = showingSource
        sourceScrollView.isHidden = !showingSource
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        toggleSourceButton.configuration?.image = UIImage(
            systemName: showingSource ? "eye" : "chevron.left.forwardslash.chevron.right",
            withConfiguration: symbolConfig
        )
        toggleSourceButton.accessibilityLabel = showingSource
            ? L10n.string(.transcriptViewRendered)
            : L10n.string(.transcriptViewSource)
        onHeightChanged?()
    }
}

/// Full-screen Mermaid viewer for iOS with Rendered/Source toggle, copy source,
/// and pinch-to-zoom support.
public final class MermaidFullscreenViewController: UIViewController {
    private let code: String
    private let theme: TerminalTheme
    private let customTitle: String?

    private let modeControl = UISegmentedControl(items: [
        L10n.string(.transcriptViewRendered),
        L10n.string(.transcriptViewSource),
    ])
    private var webView: MermaidWebView?
    private let sourceTextView = UITextView()

    public init(code: String, theme: TerminalTheme, title: String? = nil) {
        self.code = code
        self.theme = theme
        self.customTitle = title
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = customTitle ?? L10n.string(.transcriptMermaid)
        view.backgroundColor = theme.background.platformColor

        modeControl.selectedSegmentIndex = 0
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        navigationItem.titleView = modeControl

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(close)
        )
        let copyItem = UIBarButtonItem(
            image: UIImage(systemName: "doc.on.doc"),
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                UIPasteboard.general.string = self.code
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        )
        copyItem.accessibilityLabel = L10n.string(.transcriptCopySource)
        navigationItem.rightBarButtonItem = copyItem

        let webView = MermaidWebView(code: code, dark: theme.isDark, isInline: false)
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        self.webView = webView

        sourceTextView.translatesAutoresizingMaskIntoConstraints = false
        sourceTextView.isEditable = false
        sourceTextView.isSelectable = true
        sourceTextView.backgroundColor = .clear
        sourceTextView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        sourceTextView.textColor = theme.foreground.platformColor
        sourceTextView.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        sourceTextView.text = code
        sourceTextView.isHidden = true
        view.addSubview(sourceTextView)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            sourceTextView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            sourceTextView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sourceTextView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            sourceTextView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    @objc private func modeChanged() {
        let showSource = modeControl.selectedSegmentIndex == 1
        webView?.isHidden = showSource
        sourceTextView.isHidden = !showSource
    }

    @objc private func close() {
        dismiss(animated: true)
    }
}

/// Shared UIKit rich content stack rendering Markdown elements, syntax-highlighted
/// code blocks, and inline Mermaid diagrams.
public final class TranscriptRichBlocksUIView: UIView {
    private let stack = UIStackView()

    public init(
        text: String,
        theme: TerminalTheme,
        onExpandMermaid: @escaping (String) -> Void,
        onLayoutNeeded: (() -> Void)? = nil
    ) {
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        configure(text: text, theme: theme, onExpandMermaid: onExpandMermaid, onLayoutNeeded: onLayoutNeeded)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func configure(
        text: String,
        theme: TerminalTheme,
        onExpandMermaid: @escaping (String) -> Void,
        onLayoutNeeded: (() -> Void)? = nil
    ) {
        for subview in stack.arrangedSubviews {
            stack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let blocks = TranscriptHighlighter.blocks(from: text)
        if blocks.isEmpty {
            stack.addArrangedSubview(makeMarkdownLabel(text, font: .preferredFont(forTextStyle: .callout), theme: theme))
            return
        }

        for block in blocks {
            switch block {
            case .markdown(let markdown):
                let elements = TranscriptHighlighter.markdownElements(from: markdown)
                for element in elements {
                    stack.addArrangedSubview(makeElementView(element, theme: theme))
                }
            case .code(let language, let code):
                stack.addArrangedSubview(makeCodeBlock(language: language, code: code, theme: theme))
            case .mermaid(let code):
                stack.addArrangedSubview(MermaidInlineCardUIView(
                    code: code,
                    theme: theme,
                    onExpand: onExpandMermaid,
                    onHeightChanged: onLayoutNeeded
                ))
            }
        }
    }

    private func makeElementView(_ element: MarkdownElement, theme: TerminalTheme) -> UIView {
        let fg = theme.foreground.platformColor
        switch element {
        case .heading(let level, let content):
            let size: CGFloat = level == 1 ? 20 : (level == 2 ? 17.5 : (level == 3 ? 15.5 : 14.5))
            let font = UIFont.systemFont(ofSize: size, weight: level <= 2 ? .bold : .semibold)
            return makeMarkdownLabel(content, font: font, theme: theme)
        case .paragraph(let content):
            return makeMarkdownLabel(content, font: .preferredFont(forTextStyle: .callout), theme: theme)
        case .bulletItem(let indent, let content):
            let bullet = UILabel()
            bullet.text = "•"
            bullet.font = .systemFont(ofSize: 15, weight: .semibold)
            bullet.textColor = theme.accent.platformColor
            bullet.setContentHuggingPriority(.required, for: .horizontal)
            let body = makeMarkdownLabel(content, font: .preferredFont(forTextStyle: .callout), theme: theme)
            let row = UIStackView(arrangedSubviews: [bullet, body])
            row.axis = .horizontal
            row.alignment = .top
            row.spacing = 6
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = UIEdgeInsets(top: 0, left: CGFloat(indent) * 14, bottom: 0, right: 0)
            return row
        case .orderedItem(let indent, let number, let content):
            let marker = UILabel()
            marker.text = number
            marker.font = .monospacedSystemFont(ofSize: 13.5, weight: .medium)
            marker.textColor = fg.withAlphaComponent(0.65)
            marker.setContentHuggingPriority(.required, for: .horizontal)
            let body = makeMarkdownLabel(content, font: .preferredFont(forTextStyle: .callout), theme: theme)
            let row = UIStackView(arrangedSubviews: [marker, body])
            row.axis = .horizontal
            row.alignment = .top
            row.spacing = 6
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = UIEdgeInsets(top: 0, left: CGFloat(indent) * 14, bottom: 0, right: 0)
            return row
        case .blockquote(let content):
            let container = UIView()
            container.backgroundColor = theme.background.platformColor.withAlphaComponent(theme.isDark ? 0.45 : 0.6)
            container.layer.cornerRadius = 6
            let stripe = UIView()
            stripe.backgroundColor = theme.accent.platformColor.withAlphaComponent(0.65)
            stripe.layer.cornerRadius = 1.5
            stripe.translatesAutoresizingMaskIntoConstraints = false
            let body = makeMarkdownLabel(content, font: .preferredFont(forTextStyle: .callout), theme: theme, alpha: 0.85)
            body.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(stripe)
            container.addSubview(body)
            NSLayoutConstraint.activate([
                stripe.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
                stripe.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
                stripe.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
                stripe.widthAnchor.constraint(equalToConstant: 3),
                body.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
                body.leadingAnchor.constraint(equalTo: stripe.trailingAnchor, constant: 8),
                body.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                body.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            ])
            return container
        case .horizontalRule:
            let line = UIView()
            line.backgroundColor = fg.withAlphaComponent(theme.isDark ? 0.16 : 0.14)
            line.translatesAutoresizingMaskIntoConstraints = false
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
            return line
        case .table(let headers, let rows):
            return makeTableView(headers: headers, rows: rows, theme: theme)
        }
    }

    private func makeTableView(headers: [String], rows: [[String]], theme: TerminalTheme) -> UIView {
        let fg = theme.foreground.platformColor
        let border = fg.withAlphaComponent(theme.isDark ? 0.16 : 0.14)
        let scroll = UIScrollView()
        scroll.backgroundColor = theme.background.platformColor.withAlphaComponent(theme.isDark ? 0.55 : 0.72)
        scroll.layer.cornerRadius = 8
        scroll.layer.borderWidth = 0.5
        scroll.layer.borderColor = border.cgColor

        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 6
        grid.translatesAutoresizingMaskIntoConstraints = false

        func makeRow(_ cells: [String], bold: Bool) -> UIStackView {
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.spacing = 12
            rowStack.distribution = .fillEqually
            for index in 0..<headers.count {
                let text = index < cells.count ? cells[index] : ""
                let label = makeMarkdownLabel(
                    text,
                    font: bold ? .systemFont(ofSize: 12, weight: .semibold) : .systemFont(ofSize: 12),
                    theme: theme
                )
                label.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
                rowStack.addArrangedSubview(label)
            }
            return rowStack
        }

        grid.addArrangedSubview(makeRow(headers, bold: true))
        let sep = UIView()
        sep.backgroundColor = border
        sep.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        grid.addArrangedSubview(sep)
        for row in rows {
            grid.addArrangedSubview(makeRow(row, bold: false))
        }

        scroll.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 8),
            grid.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            grid.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            grid.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -8),
            scroll.heightAnchor.constraint(equalTo: grid.heightAnchor, constant: 16).withPriority(.defaultHigh),
        ])
        return scroll
    }

    private func makeMarkdownLabel(_ text: String, font: UIFont, theme: TerminalTheme, alpha: CGFloat = 1.0) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.attributedText = styledMarkdown(text, baseFont: font, theme: theme, alpha: alpha)
        return label
    }

    /// Converts Foundation's inline Markdown `AttributedString` to `NSAttributedString`
    /// while preserving bold, italic, and inline-code font traits instead of overwriting
    /// them with a single flat font.
    private func styledMarkdown(_ text: String, baseFont: UIFont, theme: TerminalTheme, alpha: CGFloat) -> NSAttributedString {
        let parsed = TranscriptHighlighter.markdownAttributed(text)
        let result = NSMutableAttributedString()
        let baseColor = theme.foreground.platformColor.withAlphaComponent(alpha)
        let codeBG = theme.foreground.platformColor.withAlphaComponent(theme.isDark ? 0.12 : 0.08)

        for run in parsed.runs {
            let chunk = String(parsed[run.range].characters)
            var attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: baseColor,
            ]
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                attrs[.font] = UIFont.monospacedSystemFont(ofSize: max(11, baseFont.pointSize - 1.5), weight: .regular)
                attrs[.backgroundColor] = codeBG
            } else {
                var traits = baseFont.fontDescriptor.symbolicTraits
                if intent.contains(.stronglyEmphasized) {
                    traits.insert(.traitBold)
                }
                if intent.contains(.emphasized) {
                    traits.insert(.traitItalic)
                }
                if let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                    attrs[.font] = UIFont(descriptor: descriptor, size: baseFont.pointSize)
                } else {
                    attrs[.font] = baseFont
                }
            }
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if run.link != nil {
                attrs[.foregroundColor] = theme.accent.platformColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            result.append(NSAttributedString(string: chunk, attributes: attrs))
        }
        return result
    }

    private func makeCodeBlock(language: String?, code: String, theme: TerminalTheme) -> UIView {
        let fg = theme.foreground.platformColor
        let secondary = fg.withAlphaComponent(0.60)
        let border = fg.withAlphaComponent(theme.isDark ? 0.16 : 0.14)

        let container = UIView()
        container.backgroundColor = theme.background.platformColor.withAlphaComponent(theme.isDark ? 0.65 : 0.80)
        container.layer.cornerRadius = 8
        container.layer.cornerCurve = .continuous
        container.layer.borderWidth = 0.5
        container.layer.borderColor = border.cgColor

        let languageLabel = UILabel()
        languageLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        languageLabel.textColor = secondary
        languageLabel.text = language?.isEmpty == false ? language!.lowercased() : L10n.string(.previewCodeDefaultLanguage)

        let copyButton = UIButton(type: .system)
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        copyButton.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: symbolConfig), for: .normal)
        copyButton.tintColor = secondary
        copyButton.accessibilityLabel = L10n.string(.commonCopy)
        copyButton.addAction(UIAction { _ in
            UIPasteboard.general.string = code
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }, for: .touchUpInside)

        let header = UIStackView(arrangedSubviews: [languageLabel, UIView(), copyButton])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 8

        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let codeLabel = UILabel()
        codeLabel.numberOfLines = 0
        codeLabel.attributedText = highlightedCode(code, language: language, theme: theme)
        codeLabel.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(codeLabel)
        NSLayoutConstraint.activate([
            codeLabel.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            codeLabel.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            codeLabel.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            codeLabel.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            scrollView.heightAnchor.constraint(equalTo: codeLabel.heightAnchor).withPriority(.defaultHigh),
        ])

        let stack = UIStackView(arrangedSubviews: [header, scrollView])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])
        return container
    }

    private func highlightedCode(_ code: String, language: String?, theme: TerminalTheme) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        for run in TranscriptHighlighter.highlight(code, language: language) {
            result.append(NSAttributedString(
                string: run.text,
                attributes: [
                    .font: font,
                    .foregroundColor: color(for: run.kind, theme: theme),
                ]
            ))
        }
        return result
    }

    private func color(for kind: TranscriptHighlighter.Kind, theme: TerminalTheme) -> UIColor {
        switch kind {
        case .keyword: theme.ansi.count > 4 ? theme.ansi[4].platformColor : theme.accent.platformColor
        case .string: theme.ansi.count > 2 ? theme.ansi[2].platformColor : theme.foreground.platformColor
        case .comment: theme.foreground.platformColor.withAlphaComponent(0.50)
        case .number: theme.ansi.count > 3 ? theme.ansi[3].platformColor : theme.foreground.platformColor
        case .plain: theme.foreground.platformColor
        }
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
#endif
