import UIKit
import TerminalUI

/// Compact, actionable connection status card shown above the terminal canvas.
final class TerminalConnectionBannerView: UIView {
    enum Action: Equatable {
        case retry
        case stopReconnecting
        case newTerminal
        case close
    }

    struct Content: Equatable {
        enum Emphasis: Equatable {
            case normal
            case warning
            case destructive
        }

        let title: String
        let detail: String?
        let symbolName: String?
        let emphasis: Emphasis
        let action: Action?
        let actionTitle: String?
    }

    var onAction: ((Action) -> Void)?

    private let cardView = UIView()
    private let iconContainer = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let symbolView = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private var content: Content?
    private var theme: TerminalTheme?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cardView.layer.shadowPath = UIBezierPath(
            roundedRect: cardView.bounds,
            cornerRadius: cardView.layer.cornerRadius
        ).cgPath
    }

    func apply(_ content: Content) {
        self.content = content
        cardView.accessibilityIdentifier = "terminal-connection-banner"

        titleLabel.text = content.title
        detailLabel.text = content.detail
        detailLabel.isHidden = content.detail?.isEmpty != false
        detailLabel.accessibilityLabel = content.detail

        symbolView.image = content.symbolName.flatMap {
            UIImage(
                systemName: $0,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            )
        }
        symbolView.isHidden = content.symbolName == nil
        spinner.isHidden = content.symbolName != nil
        if content.symbolName == nil {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }

        actionButton.isHidden = content.action == nil
        actionButton.accessibilityLabel = content.actionTitle
        updateActionAppearance()
        applyEmphasis()
    }

    func applyTheme(_ theme: TerminalTheme) {
        self.theme = theme
        cardView.backgroundColor = theme.surfaceBackground.platformColor.withAlphaComponent(theme.isDark ? 0.97 : 0.99)
        cardView.layer.borderColor = theme.borderColor.cgColor
        cardView.layer.shadowColor = UIColor.black.cgColor
        cardView.layer.shadowOpacity = theme.isDark ? 0.32 : 0.12
        detailLabel.textColor = theme.secondaryForegroundColor
        applyEmphasis()
        updateActionAppearance()
    }

    private func configure() {
        backgroundColor = .clear
        isAccessibilityElement = false

        cardView.layer.cornerRadius = 12
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.75
        cardView.layer.shadowRadius = 8
        cardView.layer.shadowOffset = CGSize(width: 0, height: 3)
        cardView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardView)

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        symbolView.contentMode = .scaleAspectFit
        symbolView.isHidden = true
        symbolView.translatesAutoresizingMaskIntoConstraints = false

        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(spinner)
        iconContainer.addSubview(symbolView)

        titleLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: 13, weight: .semibold)
        )
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .systemFont(ofSize: 11.5, weight: .regular)
        )
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.numberOfLines = 2
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.isHidden = true

        actionButton.configuration = .plain()
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.addAction(UIAction { [weak self] _ in
            guard let self, let action = self.content?.action else { return }
            self.onAction?(action)
        }, for: .touchUpInside)

        let textStack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        textStack.axis = .vertical
        textStack.alignment = .fill
        textStack.spacing = 2

        let row = UIStackView(arrangedSubviews: [iconContainer, textStack, actionButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(row)

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6),
            cardView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 12),
            cardView.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            row.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 9),
            row.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -9),

            iconContainer.widthAnchor.constraint(equalToConstant: 20),
            iconContainer.heightAnchor.constraint(equalToConstant: 20),
            spinner.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            symbolView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            symbolView.widthAnchor.constraint(equalToConstant: 18),
            symbolView.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    private func applyEmphasis() {
        guard let theme else { return }
        let iconColor: UIColor
        switch content?.emphasis ?? .normal {
        case .normal:
            iconColor = theme.secondaryForegroundColor
        case .warning:
            iconColor = theme.warningColor
        case .destructive:
            iconColor = theme.destructiveColor
        }
        spinner.color = iconColor
        symbolView.tintColor = iconColor
        titleLabel.textColor = content?.emphasis == .destructive
            ? theme.destructiveColor
            : theme.foreground.platformColor
    }

    private func updateActionAppearance() {
        guard let theme, let content, let actionTitle = content.actionTitle else { return }
        let tintColor: UIColor
        switch content.action {
        case .some(.stopReconnecting), .some(.close):
            tintColor = theme.secondaryForegroundColor
        default:
            tintColor = theme.accent.platformColor
        }

        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = tintColor
        configuration.background.backgroundColor = tintColor.withAlphaComponent(0.12)
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
        var attributedTitle = AttributedString(actionTitle)
        attributedTitle.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: 12.5, weight: .semibold)
        )
        configuration.attributedTitle = attributedTitle
        actionButton.configuration = configuration
    }
}
