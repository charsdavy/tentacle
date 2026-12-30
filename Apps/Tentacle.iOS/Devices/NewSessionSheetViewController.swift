import UIKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

/// Compact native sheet for creating a new remote terminal session without cramped alert text fields.
final class NewSessionSheetViewController: UIViewController {
    private let model: WorkspaceModel
    private let onCreated: (HostConnection, RemoteSession) -> Void

    private var targetHostID: String?
    private var lastAutoFilledCwd: String?

    private let hintLabel = UILabel()
    private var fieldTitleLabels: [UILabel] = []
    private let hostPickerButton = UIButton(type: .system)
    private let titleField = UITextField()
    private let cwdField = UITextField()
    private let scriptField = UITextField()
    private let errorLabel = UILabel()
    private let createButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var busy = false

    private var targetConnection: HostConnection? {
        if let targetHostID, let match = model.connections.first(where: { $0.id == targetHostID }) {
            return match
        }
        return model.selectedConnection ?? model.connections.first
    }

    private var targetWorkspace: RemoteWorkspace? {
        guard let connection = targetConnection, connection.id == model.selectedHostID else { return nil }
        return model.selectedWorkspace
    }

    init(
        model: WorkspaceModel,
        initialHostID: String? = nil,
        onCreated: @escaping (HostConnection, RemoteSession) -> Void
    ) {
        self.model = model
        self.targetHostID = initialHostID ?? model.selectedHostID ?? model.connections.first?.id
        self.onCreated = onCreated
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.menuNewTerminal)

        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))

        let scroll = UIScrollView()
        scroll.keyboardDismissMode = .interactive
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),

            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
        ])

        hintLabel.font = .preferredFont(forTextStyle: .footnote)
        hintLabel.adjustsFontForContentSizeCategory = true
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 0
        stack.addArrangedSubview(hintLabel)

        if model.connections.count > 1 {
            addHostPicker(to: stack)
        }

        addField(titleField, label: L10n.string(.iosNewSessionTitleLabel), placeholder: L10n.string(.workspaceDefaultTabName), to: stack)
        addField(cwdField, label: L10n.string(.iosNewSessionCwdLabel), placeholder: "~", to: stack)
        addField(scriptField, label: L10n.string(.iosNewSessionScriptLabel), placeholder: L10n.string(.iosNewSessionScriptPlaceholder), to: stack)
        scriptField.returnKeyType = .go
        scriptField.addTarget(self, action: #selector(submit), for: .editingDidEndOnExit)

        applyTargetHostUI(initial: true)

        var buttonConfig = UIButton.Configuration.filled()
        buttonConfig.title = L10n.string(.iosNewSessionCreateButton)
        buttonConfig.titleLineBreakMode = .byWordWrapping
        buttonConfig.titleAlignment = .center
        buttonConfig.image = UIImage(systemName: "terminal")
        buttonConfig.imagePadding = 8
        buttonConfig.cornerStyle = .large
        createButton.configuration = buttonConfig
        createButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        createButton.addTarget(self, action: #selector(submit), for: .touchUpInside)
        stack.addArrangedSubview(createButton)

        errorLabel.font = .preferredFont(forTextStyle: .callout)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.numberOfLines = 0
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(errorLabel)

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
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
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
        let border = theme.borderColor.cgColor

        view.backgroundColor = canvas
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        hintLabel.textColor = theme.secondaryForegroundColor
        errorLabel.textColor = theme.destructiveColor
        for label in fieldTitleLabels {
            label.textColor = ink
        }
        if var config = hostPickerButton.configuration {
            config.baseBackgroundColor = surface
            config.baseForegroundColor = ink
            hostPickerButton.configuration = config
        }
        hostPickerButton.layer.borderColor = border
        for field in [titleField, cwdField, scriptField] {
            field.backgroundColor = surface
            field.textColor = ink
            field.tintColor = theme.accent.platformColor
            field.layer.borderColor = border
        }
    }

    private func addHostPicker(to stack: UIStackView) {
        let titleLabel = UILabel()
        titleLabel.text = L10n.string(.iosNewSessionHostLabel)
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        fieldTitleLabels.append(titleLabel)

        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "desktopcomputer")
        config.imagePadding = 8
        config.indicator = .popup
        config.titleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        hostPickerButton.configuration = config
        hostPickerButton.contentHorizontalAlignment = .fill
        hostPickerButton.showsMenuAsPrimaryAction = true
        hostPickerButton.layer.cornerRadius = 12
        hostPickerButton.layer.cornerCurve = .continuous
        hostPickerButton.layer.borderWidth = 0.5
        hostPickerButton.clipsToBounds = true
        hostPickerButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        hostPickerButton.accessibilityLabel = L10n.string(.iosNewSessionHostLabel)

        let group = UIStackView(arrangedSubviews: [titleLabel, hostPickerButton])
        group.axis = .vertical
        group.spacing = 6
        stack.addArrangedSubview(group)
    }

    private func applyTargetHostUI(initial: Bool) {
        let connection = targetConnection
        let targetHostLabel = connection?.localizedDisplayLabel ?? L10n.string(.hostTargetMac)
        hintLabel.text = L10n.string(.iosNewSessionHint, targetHostLabel)

        let workspaceCwd = targetWorkspace?.cwd ?? ""
        cwdField.placeholder = workspaceCwd.isEmpty ? "~" : workspaceCwd
        if initial || cwdField.text == lastAutoFilledCwd {
            cwdField.text = workspaceCwd.isEmpty ? nil : workspaceCwd
            lastAutoFilledCwd = cwdField.text
        }

        guard model.connections.count > 1 else { return }
        var config = hostPickerButton.configuration ?? .filled()
        config.title = targetHostLabel
        hostPickerButton.configuration = config

        let actions = model.connections.map { candidate in
            let phase = model.hosts[candidate.id]?.phase
            let subtitle: String
            switch phase {
            case .online: subtitle = L10n.string(.iosHostPhaseOnline)
            case .connecting: subtitle = L10n.string(.iosHostPhaseConnecting)
            case .failed: subtitle = L10n.string(.iosHostPhaseFailed)
            default: subtitle = L10n.string(.iosHostPhaseSaved)
            }
            return UIAction(
                title: candidate.localizedDisplayLabel,
                subtitle: subtitle,
                image: UIImage(systemName: "desktopcomputer"),
                state: candidate.id == connection?.id ? .on : .off
            ) { [weak self] _ in
                self?.targetHostID = candidate.id
                self?.applyTargetHostUI(initial: false)
            }
        }
        hostPickerButton.menu = UIMenu(title: L10n.string(.iosNewSessionHostLabel), children: actions)
    }

    private func addField(_ field: UITextField, label: String, placeholder: String, to stack: UIStackView) {
        let titleLabel = UILabel()
        titleLabel.text = label
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        fieldTitleLabels.append(titleLabel)

        field.placeholder = placeholder
        field.accessibilityLabel = label
        field.borderStyle = .none
        field.layer.cornerRadius = 12
        field.layer.cornerCurve = .continuous
        field.layer.borderWidth = 0.5
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 1))
        field.leftViewMode = .always
        field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.rightViewMode = .unlessEditing
        field.clearButtonMode = .whileEditing
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true

        let group = UIStackView(arrangedSubviews: [titleLabel, field])
        group.axis = .vertical
        group.spacing = 6
        stack.addArrangedSubview(group)
    }

    @objc private func cancel() {
        dismiss(animated: true)
    }

    @objc private func submit() {
        guard !busy, let connection = targetConnection else { return }
        busy = true
        createButton.isEnabled = false
        hostPickerButton.isEnabled = false
        spinner.startAnimating()
        errorLabel.text = nil
        view.endEditing(true)

        let titleValue = (titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cwdValue = (cwdField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let scriptValue = (scriptField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target: WorkspaceCreationTarget
        if connection.id == model.selectedHostID {
            target = WorkspaceCreationTarget(
                hostID: connection.id,
                workspaceID: model.selectedWorkspaceID,
                tabID: model.selectedTabID
            )
        } else {
            target = WorkspaceCreationTarget(hostID: connection.id, workspaceID: nil, tabID: nil)
        }

        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.create(
                title: titleValue.isEmpty ? L10n.string(.workspaceDefaultTabName) : titleValue,
                cwd: cwdValue,
                script: scriptValue,
                target: target
            )
            self.busy = false
            self.createButton.isEnabled = true
            self.hostPickerButton.isEnabled = true
            self.spinner.stopAnimating()
            if let result {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.dismiss(animated: true) {
                    self.onCreated(connection, result)
                }
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                self.errorLabel.text = self.model.error
                    ?? self.model.hosts[connection.id]?.error
                    ?? L10n.string(.iosNewSessionCreateFailed)
                self.model.error = nil
            }
        }
    }
}
