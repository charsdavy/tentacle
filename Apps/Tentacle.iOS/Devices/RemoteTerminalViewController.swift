import UIKit
import SwiftUI
import Observation
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

final class RemoteTerminalViewController: UIViewController {
    let connection: HostConnection
    let remoteSession: RemoteSession
    private let workspace: WorkspaceModel?
    private let onSwitchSession: ((RemoteSession, Bool) -> Void)?
    private var pendingAutoFocusKeyboard: Bool
    private var focusRetryTask: Task<Void, Never>?

    private var appliedTheme: TerminalTheme?
    private var searchQuery = ""
    private var isKeyboardVisible = false
    var onPaneFocus: (() -> Void)?
    var paneMenu: UIBarButtonItem?

    func focusPane(keyboard: Bool) {
        model.isFocused = true
        surface.isInputAllowed = model.isConnected
        userActivity?.becomeCurrent()
        if keyboard {
            pendingAutoFocusKeyboard = true
            requestTerminalFocus()
        }
    }

    func blurPane() {
        pendingAutoFocusKeyboard = false
        focusRetryTask?.cancel()
        _ = surface.terminal.resignFirstResponder()
        model.isFocused = false
        surface.isInputAllowed = false
        userActivity?.resignCurrent()
    }

    var hasTerminalFocus: Bool { surface.terminal.isFirstResponder }
    private var scrollState = TerminalScrollToBottomState()
    private var mouseReportingEnabled = false
    private var pinchBaseFontSize: Double = TerminalFontPreferences.defaultSize
    private var fontSize: Double = TerminalFontPreferences.current()

    private let model: TerminalModel
    private let surface: TerminalSurface
    private let isPooled: Bool
    private let onClosePooled: ((String, String) -> Void)?
    private var accessoryToolbar: TerminalInputAccessoryView?
    private var disconnectedAt: Date?

    // Title view
    private let titleAgentIconView = UIImageView()
    private let titleLabel = UILabel()
    private let navBranchLabel = UILabel()
    private let tokenSeparatorLabel = UILabel()
    private let navTokenLabel = UILabel()
    private let subtitleSeparatorLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let statusDot = UIView()
    private let topChromeStack = UIStackView()
    private let resumeButton = UIButton(type: .system)
    private let shellButton = UIButton(type: .system)
    private lazy var resumeBar = UIStackView(arrangedSubviews: [resumeButton, shellButton])
    private let connectionBanner = TerminalConnectionBannerView()
    private var bannerRevealTask: Task<Void, Never>?
    private var lastBannerState: TerminalConnectionBannerState = .hidden
    private var hasEverConnected = false
    private var hasAnnouncedReconnecting = false

    // Inline search bar
    private let searchBarContainer = UIView()
    private let searchField = UITextField()
    private let searchStatusLabel = UILabel()
    private var searchBarHeightConstraint: NSLayoutConstraint?

    // Floating bottom controls
    private var terminalBottom: NSLayoutConstraint?
    private let floatingKeyboardButton = UIButton(type: .system)
    private let floatingScrollBottomButton = UIButton(type: .system)
    private let scrollBottomUnreadDot = UIView()
    private var scrollBottomAboveKeyboardButtonConstraint: NSLayoutConstraint?
    private var scrollBottomAboveKeyboardGuideConstraint: NSLayoutConstraint?

    // Menu bar buttons
    private var optionsBarButton: UIBarButtonItem?
    private var diffBarButton: UIBarButtonItem?
    private let relayBannerContainer = UIView()
    private var searchButtons: [UIButton] = []
    private let relayBannerLabel = UILabel()
    private let relayBannerActionButton = UIButton(type: .system)
    private let relayBannerInspectButton = UIButton(type: .system)
    private var activeRelayHandoff: HandoffPacket?
    private let relayStore: SessionRelayStore
    private var relayPollTask: Task<Void, Never>?

    private struct OptionsMenuSignature: Equatable {
        let fontSize: Double
        let statusKind: TerminalStatus
        let preferMobileFit: Bool
        let isHorizontallyScrollable: Bool
        let isDark: Bool
        let appearance: AppAppearance
        let lightTheme: LightTerminalThemePreset
        let darkTheme: DarkTerminalThemePreset
        let sessionSignature: [String]
    }
    private var lastAppliedTitle: String?
    private var lastAppliedSubtitle: String?
    private var lastAppliedAgent: TerminalAgentIdentity?
    private var lastAppliedBranch: String?
    private var lastAppliedTokenText: String?
    private var lastMenuSignature: OptionsMenuSignature?
    private var backgroundGraceTask: Task<Void, Never>?
    private var foregroundResumeTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private static let backgroundGraceDuration: Duration = .seconds(15)

    init(
        connection: HostConnection,
        session: RemoteSession,
        workspace: WorkspaceModel? = nil,
        pooledModel: TerminalModel? = nil,
        pooledSurface: TerminalSurface? = nil,
        autoFocusKeyboard: Bool = false,
        onSwitchSession: ((RemoteSession, Bool) -> Void)? = nil,
        onClosePooled: ((String, String) -> Void)? = nil
    ) {
        self.relayStore = workspace?.activityStore ?? SessionRelayStore()
        self.workspace = workspace
        self.connection = connection
        self.remoteSession = session
        self.pendingAutoFocusKeyboard = autoFocusKeyboard
        self.onSwitchSession = onSwitchSession
        self.onClosePooled = onClosePooled
        if let pooledModel, let pooledSurface {
            self.model = pooledModel
            self.surface = pooledSurface
            self.isPooled = true
        } else {
            let created = TerminalModel(
                connection: connection,
                sessionID: session.id,
                automaticallyAcquireInput: autoFocusKeyboard,
                supportsTerminalReplies: workspace?.supportsTerminalReplies(for: connection.id)
            )
            created.rememberDesktopSize(cols: session.cols, rows: session.rows)
            self.model = created
            self.surface = TerminalSurface(model: created)
            self.isPooled = false
        }
        self.model.onMetadataChanged = { [weak workspace, hostID = connection.id, sessionID = session.id] cwd, gitBranch, agent in
            workspace?.updateSessionMetadata(
                hostID: hostID,
                sessionID: sessionID,
                cwd: cwd,
                gitBranch: gitBranch,
                agent: agent
            )
        }
        self.model.onTokenUsageChanged = { [weak workspace, hostID = connection.id, sessionID = session.id] tokenUsage in
            workspace?.updateSessionTokenUsage(
                hostID: hostID,
                sessionID: sessionID,
                tokenUsage: tokenUsage
            )
        }
        super.init(nibName: nil, bundle: nil)
        model.sessionLabel = remoteSession.title
        self.model.onInputRejected = { [weak self] message in
            guard let self, self.presentedViewController == nil else { return }
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
            self.present(alert, animated: true)
        }
        self.model.onSessionAlert = { [weak self] kind, title, body in
            guard let self else { return }
            let appActive = UIApplication.shared.applicationState == .active
            let visible = self.viewIfLoaded?.window != nil
            guard !appActive || !visible else { return }
            TerminalNotificationRouter.shared.postTerminalAlert(
                hostID: self.connection.id,
                sessionID: self.remoteSession.id,
                sessionTitle: self.resolvedTitle(for: self.currentLiveSession()),
                kind: kind,
                title: title,
                body: body
            )
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        backgroundGraceTask?.cancel()
        foregroundResumeTask?.cancel()
        bannerRevealTask?.cancel()
        focusRetryTask?.cancel()
        relayPollTask?.cancel()
        if backgroundTaskID != .invalid {
            let taskID = backgroundTaskID
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        configureNavigationBar()
        configureTopChrome()
        configureSearchBar()
        configureTerminalSurface()
        configureFloatingControls()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyTerminalAppearance()
        }
        resumeBar.translatesAutoresizingMaskIntoConstraints = false
        resumeBar.spacing = 6
        resumeBar.isHidden = true
        resumeButton.configuration = .filled()
        shellButton.configuration = .gray()
        applyTerminalAppearance()
        shellButton.setTitle(L10n.string(.workspaceOpenShell), for: .normal)
        resumeButton.addAction(UIAction { [weak self] _ in
            self?.onPaneFocus?()
            self?.model.resolveResume(continueAgent: true)
        }, for: .touchUpInside)
        shellButton.addAction(UIAction { [weak self] _ in
            self?.onPaneFocus?()
            self?.model.resolveResume(continueAgent: false)
        }, for: .touchUpInside)
        resumeBar.isLayoutMarginsRelativeArrangement = true
        resumeBar.directionalLayoutMargins = .init(top: 4, leading: 12, bottom: 0, trailing: 12)
        resumeBar.distribution = .fillProportionally
        topChromeStack.addArrangedSubview(resumeBar)
        observeStatus()
        configureHandoff()
        observeLifecycleAndKeyboard()
        refreshOptionsMenu()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if floatingKeyboardButton.bounds.width > 0 {
            floatingKeyboardButton.layer.shadowPath = UIBezierPath(ovalIn: floatingKeyboardButton.bounds).cgPath
        }
        if floatingScrollBottomButton.bounds.width > 0 {
            floatingScrollBottomButton.layer.shadowPath = UIBezierPath(ovalIn: floatingScrollBottomButton.bounds).cgPath
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        view.layoutIfNeeded()
        surface.layoutIfNeeded()
        surface.terminal.layoutIfNeeded()
        model.ensureConnected()
        if pendingAutoFocusKeyboard {
            requestTerminalFocus()
        }
        if model.isFocused { userActivity?.becomeCurrent() }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["TENTACLE_UI_TEST_AUTO_TAKEOVER"] == "1" || env["TENTACLE_UI_TEST_SHOW_KEYBOARD"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                self.model.prepareForInput()
                _ = self.surface.terminal.becomeFirstResponder()
            }
        }
        if env["TENTACLE_UI_TEST_SCROLL_UP"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self else { return }
                self.surface.scrollToTop()
                self.applyScrollState(self.surface.scrollState, animated: false)
            }
        }
        if let command = env["TENTACLE_UI_TEST_SEND_COMMAND"], !command.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.model.input(Data((command + "\r").utf8))
            }
        }
        if env["TENTACLE_UI_TEST_OPEN_DIFF"] == "1" {
            let scrollX = CGFloat(Double(env["TENTACLE_UI_TEST_DIFF_SCROLL_X"] ?? "") ?? 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.presentedViewController == nil else { return }
                let diffVC = TerminalDiffViewerViewController(
                    model: self.model,
                    initialHorizontalScrollOffset: scrollX
                )
                TerminalPreviewPresenter.presentSheet(diffVC, from: self)
            }
        } else if env["TENTACLE_UI_TEST_OPEN_HISTORY"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.openFullHistory()
            }
        } else if env["TENTACLE_UI_TEST_OPEN_LINKS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.presentOutputPreviewList()
            }
        } else if let previewPath = env["TENTACLE_UI_TEST_PREVIEW_FILE"], !previewPath.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                guard let self, self.presentedViewController == nil else { return }
                let vc = TerminalHostFilePreviewViewController(model: self.model, path: previewPath)
                TerminalPreviewPresenter.presentSheet(vc, from: self)
            }
        }
        #endif
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Keep the live terminal connection intact when presenting sheets (e.g. output selection or full history).
        guard surface.superview === view else { return }
        if presentedViewController == nil {
            cancelBackgroundGrace()
            foregroundResumeTask?.cancel()
            foregroundResumeTask = nil
            if isPooled && !model.statusKind.isLost {
                // Keep pooled sessions warm in background cadence across quick tab switches.
                model.isFocused = false
            } else {
                model.disconnect()
            }
            userActivity?.resignCurrent()
        }
        if isBeingDismissed || isMovingFromParent {
            if isPooled {
                if model.statusKind.isLost {
                    onClosePooled?(connection.id, remoteSession.id)
                } else {
                    surface.removeFromSuperview()
                }
            } else {
                surface.close()
            }
        }
    }

    // MARK: - Setup

    private func configureNavigationBar() {
        navigationItem.largeTitleDisplayMode = .never

        // Compact two-line title view
        titleAgentIconView.contentMode = .scaleAspectFit
        titleAgentIconView.isHidden = true
        titleAgentIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            titleAgentIconView.widthAnchor.constraint(equalToConstant: 15),
            titleAgentIconView.heightAnchor.constraint(equalToConstant: 15),
        ])

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textAlignment = .center
        titleLabel.text = resolvedTitle(for: remoteSession)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleRow = UIStackView(arrangedSubviews: [titleAgentIconView, titleLabel])
        titleRow.axis = .horizontal
        titleRow.alignment = .center
        titleRow.spacing = 5

        statusDot.layer.cornerRadius = 3.5
        statusDot.isAccessibilityElement = false
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
        ])

        navBranchLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        navBranchLabel.lineBreakMode = .byTruncatingTail
        navBranchLabel.isHidden = true
        navBranchLabel.setContentHuggingPriority(.required, for: .horizontal)
        navBranchLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        tokenSeparatorLabel.text = "·"
        tokenSeparatorLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        tokenSeparatorLabel.textColor = .tertiaryLabel
        tokenSeparatorLabel.isHidden = true
        tokenSeparatorLabel.setContentHuggingPriority(.required, for: .horizontal)
        tokenSeparatorLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        navTokenLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        navTokenLabel.lineBreakMode = .byClipping
        navTokenLabel.isHidden = true
        navTokenLabel.setContentHuggingPriority(.required, for: .horizontal)
        navTokenLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        subtitleSeparatorLabel.text = "·"
        subtitleSeparatorLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleSeparatorLabel.textColor = .tertiaryLabel
        subtitleSeparatorLabel.isHidden = true
        subtitleSeparatorLabel.setContentHuggingPriority(.required, for: .horizontal)
        subtitleSeparatorLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subtitleRow = UIStackView(arrangedSubviews: [statusDot, navBranchLabel, tokenSeparatorLabel, navTokenLabel, subtitleSeparatorLabel, subtitleLabel])
        subtitleRow.axis = .horizontal
        subtitleRow.alignment = .center
        subtitleRow.spacing = 4
        // Keep the working directory readable even on long feature branches.
        let branchLimit = navBranchLabel.widthAnchor.constraint(lessThanOrEqualTo: subtitleRow.widthAnchor, multiplier: 0.42)
        branchLimit.priority = .init(999)
        branchLimit.isActive = true

        let titleStack = UIStackView(arrangedSubviews: [titleRow, subtitleRow])
        titleStack.axis = .vertical
        titleStack.alignment = .center
        titleStack.spacing = 1
        titleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleStack.isUserInteractionEnabled = true
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(switchSwipe(_:)))
            swipe.direction = direction
            swipe.delegate = self
            titleStack.addGestureRecognizer(swipe)
        }
        navigationItem.titleView = titleStack

        let optionsButton = UIBarButtonItem(
            image: UIImage(systemName: "terminal"),
            menu: buildOptionsMenu()
        )
        optionsButton.accessibilityLabel = L10n.string(.terminalOptionsAccessibility)
        optionsBarButton = optionsButton

        let diffButton = UIBarButtonItem(
            image: UIImage(systemName: "plus.forwardslash.minus"),
            primaryAction: UIAction { [weak self] _ in self?.presentDiffViewer() }
        )
        diffButton.accessibilityLabel = L10n.string(.terminalDiffButton)
        diffBarButton = diffButton

        navigationItem.rightBarButtonItems = [optionsButton, diffButton, paneMenu].compactMap { $0 }
    }

    private func configureTopChrome() {
        topChromeStack.axis = .vertical
        topChromeStack.alignment = .fill
        topChromeStack.spacing = 0
        topChromeStack.translatesAutoresizingMaskIntoConstraints = false

        connectionBanner.isHidden = true
        connectionBanner.onAction = { [weak self] action in
            self?.handleConnectionBannerAction(action)
        }
        topChromeStack.addArrangedSubview(connectionBanner)
        configureRelayBanner()
        topChromeStack.addArrangedSubview(relayBannerContainer)

        view.addSubview(topChromeStack)
        NSLayoutConstraint.activate([
            topChromeStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topChromeStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topChromeStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private func configureSearchBar() {
        searchBarContainer.backgroundColor = .secondarySystemBackground
        searchBarContainer.clipsToBounds = true
        searchBarContainer.isHidden = true
        searchBarContainer.translatesAutoresizingMaskIntoConstraints = false
        topChromeStack.addArrangedSubview(searchBarContainer)

        searchField.placeholder = L10n.string(.terminalSearchPlaceholder)
        searchField.textColor = .label
        searchField.tintColor = .tintColor
        searchField.font = .systemFont(ofSize: 14)
        searchField.autocorrectionType = .no
        searchField.autocapitalizationType = .none
        searchField.returnKeyType = .search
        searchField.clearButtonMode = .whileEditing
        searchField.backgroundColor = .tertiarySystemFill
        searchField.layer.cornerRadius = 10
        searchField.layer.cornerCurve = .continuous
        searchField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        searchField.leftViewMode = .always
        searchField.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
        searchField.rightViewMode = .unlessEditing
        searchField.addTarget(self, action: #selector(searchTextChanged), for: .editingChanged)
        searchField.addTarget(self, action: #selector(searchNext), for: .editingDidEndOnExit)
        searchField.translatesAutoresizingMaskIntoConstraints = false

        searchStatusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        searchStatusLabel.textColor = .secondaryLabel
        searchStatusLabel.setContentHuggingPriority(.required, for: .horizontal)
        searchStatusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let prevButton = makeSearchIconButton("chevron.up", accessibility: L10n.string(.workspacePreviousMatch)) { [weak self] in self?.searchPrevious() }
        let nextButton = makeSearchIconButton("chevron.down", accessibility: L10n.string(.workspaceNextMatch)) { [weak self] in self?.searchNext() }
        let closeButton = makeSearchIconButton("xmark", accessibility: L10n.string(.terminalSearchClose)) { [weak self] in self?.hideSearchBar() }

        searchButtons = [prevButton, nextButton, closeButton]
        let row = UIStackView(arrangedSubviews: [searchField, searchStatusLabel] + searchButtons)
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        searchBarContainer.addSubview(row)

        let heightConstraint = searchBarContainer.heightAnchor.constraint(equalToConstant: 0)
        searchBarHeightConstraint = heightConstraint
        let fieldHeight = searchField.heightAnchor.constraint(equalToConstant: 34)
        fieldHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            heightConstraint,

            row.leadingAnchor.constraint(equalTo: searchBarContainer.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: searchBarContainer.safeAreaLayoutGuide.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: searchBarContainer.centerYAnchor),
            fieldHeight,
        ])
    }

    private func makeSearchIconButton(_ symbol: String, accessibility: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = accessibility
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 34).isActive = true
        let h = button.heightAnchor.constraint(equalToConstant: 34)
        h.priority = .defaultHigh
        h.isActive = true
        return button
    }

    private func configureTerminalSurface() {
        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.isInputAllowed = model.isConnected && model.isFocused
        surface.onScrollStateChanged = { [weak self] state in
            self?.applyScrollState(state)
        }
        surface.onPreviewRequest = { [weak self] request in
            guard let self else { return }
            _ = self.surface.terminal.resignFirstResponder()
            TerminalPreviewPresenter.present(
                request,
                from: self,
                model: self.model,
                supportsFilePreview: self.hostSupportsFilePreview,
                supportsLocalhostProxy: self.hostSupportsLocalhostProxy,
                supportsURLFetch: self.hostSupportsURLFetch
            )
        }
        applyTerminalFont()

        let accessory = TerminalInputAccessoryView(
            terminalView: surface.terminal,
            onSendData: { [weak self] data in
                guard let self else { return }
                if self.surface.isScrolledUp {
                    self.surface.scrollToBottom()
                }
                self.model.input(data)
            },
            attachmentMenu: surface.attachmentMenu(self),
            onPaste: { [weak self] in self?.pasteFromClipboard() },
            onDismissKeyboard: { [weak self] in _ = self?.surface.terminal.resignFirstResponder() }
        )
        accessoryToolbar = accessory
        surface.terminal.inputAccessoryView = accessory

        // The surface can outlive its controller through the session pool.
        for recognizer in surface.gestureRecognizers ?? [] where recognizer.name == "terminal.controller" {
            surface.removeGestureRecognizer(recognizer)
        }
        let tapToFocus = UITapGestureRecognizer(target: self, action: #selector(handleTerminalTap(_:)))
        tapToFocus.cancelsTouchesInView = false
        tapToFocus.name = "terminal.controller"
        tapToFocus.delegate = self
        surface.addGestureRecognizer(tapToFocus)

        let pinchZoom = UIPinchGestureRecognizer(target: self, action: #selector(handlePinchZoom(_:)))
        pinchZoom.name = "terminal.controller"
        pinchZoom.delegate = self
        surface.addGestureRecognizer(pinchZoom)

        view.addSubview(surface)
        let bottom = surface.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -4)
        terminalBottom = bottom
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            surface.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            surface.topAnchor.constraint(equalTo: topChromeStack.bottomAnchor, constant: 8),
            bottom,
        ])
    }

    private func applyTerminalAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        // Changing light/dark mode triggers both trait and preference notifications.
        guard appliedTheme != theme else { return }
        appliedTheme = theme
        let isDark = theme.isDark
        let canvasColor = theme.background.platformColor
        surface.backgroundColor = canvasColor
        view.backgroundColor = canvasColor
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem, backgroundColor: canvasColor, theme: theme
        )
        surface.applyTheme(theme, notifyHost: true)
        connectionBanner.applyTheme(theme)
        let accent = theme.controlTint
        let ink = theme.foreground.platformColor
        titleLabel.textColor = ink
        subtitleLabel.textColor = theme.secondaryForegroundColor
        tokenSeparatorLabel.textColor = theme.secondaryForegroundColor
        subtitleSeparatorLabel.textColor = theme.secondaryForegroundColor
        relayBannerContainer.backgroundColor = theme.sidebarBackground.platformColor
        relayBannerContainer.tintColor = accent
        relayBannerLabel.textColor = ink
        resumeButton.configuration?.baseBackgroundColor = accent
        resumeButton.configuration?.baseForegroundColor = theme.labelOnAccent
        shellButton.configuration?.baseBackgroundColor = theme.surfaceBackground.platformColor
        shellButton.configuration?.baseForegroundColor = ink
        searchButtons.forEach { $0.configuration?.baseForegroundColor = accent }
        statusDot.backgroundColor = dotColor(for: lastBannerState, theme: theme)
        searchBarContainer.backgroundColor = theme.sidebarBackground.platformColor
        searchField.backgroundColor = theme.surfaceBackground.platformColor
        searchField.textColor = theme.foreground.platformColor
        searchField.tintColor = accent
        searchField.keyboardAppearance = theme.isDark ? .dark : .light
        searchField.attributedPlaceholder = NSAttributedString(
            string: L10n.string(.terminalSearchPlaceholder),
            attributes: [.foregroundColor: theme.secondaryForegroundColor]
        )
        searchStatusLabel.textColor = theme.secondaryForegroundColor

        let surfaceFill = theme.surfaceBackground.platformColor.withAlphaComponent(0.95)
        let strokeColor = theme.borderColor
        for button in [floatingKeyboardButton, floatingScrollBottomButton] {
            if var config = button.configuration {
                config.baseForegroundColor = accent
                config.background.visualEffect = nil
                config.background.backgroundColor = surfaceFill
                config.background.strokeColor = strokeColor
                config.background.strokeWidth = 0.75
                button.configuration = config
            }
        }
        let shadowOpacity: Float = isDark ? 0.35 : 0.14
        floatingKeyboardButton.layer.shadowOpacity = shadowOpacity
        floatingScrollBottomButton.layer.shadowOpacity = shadowOpacity
        scrollBottomUnreadDot.backgroundColor = accent
        scrollBottomUnreadDot.layer.borderColor = canvasColor.cgColor
        applyNavigationMetadataAppearance(theme: theme)
        refreshOptionsMenuIfNeeded()
    }

    private func dotColor(for state: TerminalConnectionBannerState, theme: TerminalTheme) -> UIColor {
        switch state {
        case .hidden: theme.positiveColor
        case .connecting, .reconnecting, .sessionEnded: theme.warningColor
        case .failed: theme.destructiveColor
        case .disconnected, .processExited: theme.secondaryForegroundColor
        }
    }

    private func applyNavigationMetadataAppearance(theme: TerminalTheme? = nil) {
        let activeTheme = theme ?? AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let isDark = activeTheme.isDark
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3.0
        navBranchLabel.textColor = activeTheme.infoColor
        navTokenLabel.textColor = activeTheme.positiveColor
        if let agent = lastAppliedAgent,
           let icon = TerminalAgentIconImage.image(for: agent, isDark: isDark, size: 15, scale: scale) {
            titleAgentIconView.image = icon
            titleAgentIconView.isHidden = false
        } else {
            titleAgentIconView.image = nil
            titleAgentIconView.isHidden = true
        }
    }

    private func configureFloatingControls() {
        // 1. Floating circular glass keyboard button (shown when connected & keyboard hidden)
        var kbConfig = UIButton.Configuration.plain()
        kbConfig.cornerStyle = .capsule
        kbConfig.image = UIImage(systemName: "keyboard", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        kbConfig.baseForegroundColor = .label
        kbConfig.background.visualEffect = UIBlurEffect(style: .systemChromeMaterial)
        kbConfig.background.strokeColor = .separator
        kbConfig.background.strokeWidth = 0.5
        floatingKeyboardButton.configuration = kbConfig
        floatingKeyboardButton.accessibilityLabel = L10n.string(.terminalShowKeyboard)
        floatingKeyboardButton.layer.shadowColor = UIColor.black.cgColor
        floatingKeyboardButton.layer.shadowOpacity = 0.14
        floatingKeyboardButton.layer.shadowRadius = 10
        floatingKeyboardButton.layer.shadowOffset = CGSize(width: 0, height: 4)
        floatingKeyboardButton.translatesAutoresizingMaskIntoConstraints = false
        floatingKeyboardButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self.model.prepareForInput()
            _ = self.surface.terminal.becomeFirstResponder()
        }, for: .touchUpInside)
        view.addSubview(floatingKeyboardButton)

        // 2. Floating icon-only circular scroll-to-bottom button (bottom-right, avoids blocking left-aligned text)
        var scrollBottomConfig = UIButton.Configuration.plain()
        scrollBottomConfig.cornerStyle = .capsule
        scrollBottomConfig.image = UIImage(
            systemName: "arrow.down.to.line",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        )
        scrollBottomConfig.baseForegroundColor = .label
        scrollBottomConfig.background.visualEffect = UIBlurEffect(style: .systemChromeMaterial)
        scrollBottomConfig.background.strokeColor = .separator
        scrollBottomConfig.background.strokeWidth = 0.5
        floatingScrollBottomButton.configuration = scrollBottomConfig
        floatingScrollBottomButton.accessibilityLabel = L10n.string(.terminalScrollToBottomAccessibility)
        floatingScrollBottomButton.accessibilityIdentifier = "terminal-scroll-to-bottom"
        floatingScrollBottomButton.layer.shadowColor = UIColor.black.cgColor
        floatingScrollBottomButton.layer.shadowOpacity = 0.14
        floatingScrollBottomButton.layer.shadowRadius = 10
        floatingScrollBottomButton.layer.shadowOffset = CGSize(width: 0, height: 4)
        floatingScrollBottomButton.isHidden = true
        floatingScrollBottomButton.alpha = 0
        floatingScrollBottomButton.translatesAutoresizingMaskIntoConstraints = false
        floatingScrollBottomButton.addAction(UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.surface.scrollToBottom()
        }, for: .touchUpInside)
        view.addSubview(floatingScrollBottomButton)

        scrollBottomUnreadDot.backgroundColor = .tintColor
        scrollBottomUnreadDot.layer.cornerRadius = 4.5
        scrollBottomUnreadDot.layer.borderWidth = 1.5
        scrollBottomUnreadDot.isUserInteractionEnabled = false
        scrollBottomUnreadDot.isHidden = true
        scrollBottomUnreadDot.alpha = 0
        scrollBottomUnreadDot.translatesAutoresizingMaskIntoConstraints = false
        floatingScrollBottomButton.addSubview(scrollBottomUnreadDot)

        let aboveKbButton = floatingScrollBottomButton.bottomAnchor.constraint(equalTo: floatingKeyboardButton.topAnchor, constant: -12)
        let aboveKbGuide = floatingScrollBottomButton.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12)
        scrollBottomAboveKeyboardButtonConstraint = aboveKbButton
        scrollBottomAboveKeyboardGuideConstraint = aboveKbGuide

        NSLayoutConstraint.activate([
            floatingKeyboardButton.widthAnchor.constraint(equalToConstant: 48),
            floatingKeyboardButton.heightAnchor.constraint(equalToConstant: 48),
            floatingKeyboardButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            floatingKeyboardButton.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -6),

            floatingScrollBottomButton.widthAnchor.constraint(equalToConstant: 44),
            floatingScrollBottomButton.heightAnchor.constraint(equalToConstant: 44),
            floatingScrollBottomButton.centerXAnchor.constraint(equalTo: floatingKeyboardButton.centerXAnchor),
            aboveKbButton,

            scrollBottomUnreadDot.widthAnchor.constraint(equalToConstant: 9),
            scrollBottomUnreadDot.heightAnchor.constraint(equalToConstant: 9),
            scrollBottomUnreadDot.topAnchor.constraint(equalTo: floatingScrollBottomButton.topAnchor, constant: 1),
            scrollBottomUnreadDot.trailingAnchor.constraint(equalTo: floatingScrollBottomButton.trailingAnchor, constant: -1),
        ])

        updateFloatingControlsVisibility()
        applyScrollState(surface.scrollState, animated: false)
    }

    private func configureHandoff() {
        let activity = NSUserActivity(activityType: "com.tentacle.session")
        activity.title = resolvedTitle(for: remoteSession)
        activity.isEligibleForHandoff = true
        activity.userInfo = ["hostId": connection.hostId, "sessionId": remoteSession.id, "version": 1]
        userActivity = activity
    }

    private func observeLifecycleAndKeyboard() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(background(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(foreground(_:)), name: UIScene.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardDidHide), name: UIResponder.keyboardDidHideNotification, object: nil)
        center.addObserver(self, selector: #selector(appearanceDidChange(_:)), name: AppAppearanceManager.didChangeNotification, object: nil)
    }

    @objc private func appearanceDidChange(_ note: Notification) {
        applyTerminalAppearance()
    }

    private var restoreFocusOnForeground = false

    @objc private func background(_ note: Notification) {
        guard note.object as? UIScene === viewIfLoaded?.window?.windowScene else { return }
        foregroundResumeTask?.cancel()
        foregroundResumeTask = nil
        restoreFocusOnForeground = model.isFocused
        model.isFocused = false
        beginBackgroundGrace()
    }

    @objc private func foreground(_ note: Notification) {
        guard note.object as? UIScene === viewIfLoaded?.window?.windowScene else { return }
        cancelBackgroundGrace()
        foregroundResumeTask?.cancel()
        if restoreFocusOnForeground { model.isFocused = true }
        restoreFocusOnForeground = false
        let isTailscaleTarget = HostEndpoints.isTailscaleAddress(connection.baseURL)
        foregroundResumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if isTailscaleTarget && EmbeddedTailscaleManager.shared.enabled {
                await EmbeddedTailscaleManager.shared.handleForegroundResume()
            }
            guard !Task.isCancelled, self.viewIfLoaded?.window != nil else { return }
            await self.model.verifyOrReconnect()
            guard !Task.isCancelled, self.viewIfLoaded?.window != nil else { return }
            self.model.reclaimViewport()
        }
    }

    private func beginBackgroundGrace() {
        cancelBackgroundGrace()
        guard model.isConnected || model.statusKind == .connecting else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "TentacleTerminalGrace") { [weak self] in
            Task { @MainActor [weak self] in
                self?.expireBackgroundGrace()
            }
        }
        backgroundGraceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.backgroundGraceDuration)
            } catch {
                return
            }
            self?.expireBackgroundGrace()
        }
    }

    private func expireBackgroundGrace() {
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil
        model.disconnect()
        endBackgroundTaskIfNeeded()
    }

    private func cancelBackgroundGrace() {
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil
        endBackgroundTaskIfNeeded()
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    @objc private func keyboardWillShow() {
        isKeyboardVisible = true
        model.setSoftKeyboardVisible(true)
        updateFloatingControlsVisibility()
    }

    @objc private func keyboardWillHide() {
        isKeyboardVisible = false
        updateFloatingControlsVisibility()
    }

    @objc private func keyboardDidHide() {
        isKeyboardVisible = false
        model.setSoftKeyboardVisible(false)
        updateFloatingControlsVisibility()
    }

    // MARK: - State Observation

    private func resolvedTitle(for session: RemoteSession) -> String {
        let workspaces = workspace?.hosts[connection.id]?.document.workspaces
            ?? workspace?.document.workspaces
            ?? []
        let preferred = workspace?.selectedHostID == connection.id ? workspace?.selectedWorkspace : nil
        return TerminalTabTitle.resolve(session: session, workspaces: workspaces, preferredWorkspace: preferred)
    }

    private func currentLiveSession() -> RemoteSession {
        if let cached = workspace?.hosts[connection.id]?.sessions.first(where: { $0.id == remoteSession.id }) {
            let cwd = model.currentDirectory.isEmpty ? cached.cwd : model.currentDirectory
            let usage = model.isConnected ? (model.tokenUsage ?? cached.tokenUsage) : (cached.tokenUsage ?? model.tokenUsage)
            if cwd == cached.cwd && usage == cached.tokenUsage {
                return cached
            }
            return RemoteSession(
                id: cached.id,
                title: cached.title,
                cwd: cwd,
                gitBranch: cached.gitBranch,
                agent: cached.agent,
                tokenUsage: usage,
                state: cached.state,
                createdAt: cached.createdAt,
                exitCode: cached.exitCode,
                cols: cached.cols,
                rows: cached.rows,
                lastOutputAt: cached.lastOutputAt,
                preview: cached.preview
            )
        }
        let cwd = model.currentDirectory.isEmpty ? remoteSession.cwd : model.currentDirectory
        let branch: String? = model.isConnected
            ? SidebarTerminalMetadata.normalizedBranch(model.gitBranch)
            : (model.gitBranch.isEmpty ? remoteSession.gitBranch : model.gitBranch)
        let agent: String? = model.isConnected
            ? TerminalAgent.normalized(model.activeAgent)
            : (model.activeAgent.isEmpty ? remoteSession.agent : model.activeAgent)
        let tokenUsage: RemoteSessionTokenUsage? = model.tokenUsage ?? remoteSession.tokenUsage
        return RemoteSession(
            id: remoteSession.id,
            title: remoteSession.title,
            cwd: cwd,
            gitBranch: branch,
            agent: agent,
            tokenUsage: tokenUsage,
            state: remoteSession.state,
            createdAt: remoteSession.createdAt,
            exitCode: remoteSession.exitCode,
            cols: remoteSession.cols,
            rows: remoteSession.rows,
            lastOutputAt: remoteSession.lastOutputAt,
            preview: remoteSession.preview
        )
    }

    private func observeStatus() {
        withObservationTracking {
            resumeBar.isHidden = !model.isConnected || model.resumeAgentName == nil
            if let name = model.resumeAgentName {
                resumeButton.setTitle(L10n.string(.agentHistoryResume) + " · " + name, for: .normal)
            }
            _ = model.statusKind
            _ = model.isWriter
            _ = model.currentDirectory
            _ = model.gitBranch
            _ = model.activeAgent
            _ = model.tokenUsage
            _ = model.isAlternateScreenActive
            _ = model.isMouseTrackingActive
            _ = model.historyRestored
            _ = workspace?.hosts[connection.id]?.sessions
            _ = workspace?.document
            _ = AppAppearanceManager.shared.appearance
            _ = AppAppearanceManager.shared.lightTheme
            _ = AppAppearanceManager.shared.darkTheme

            let liveSession = currentLiveSession()
            let nextTitle = resolvedTitle(for: liveSession)
            if lastAppliedTitle != nextTitle {
                lastAppliedTitle = nextTitle
                titleLabel.text = nextTitle
                title = nextTitle
                userActivity?.title = nextTitle
            }

            let nextAgent = TerminalAgentIdentity(rawIdentifier: liveSession.agent)
            if lastAppliedAgent != nextAgent {
                lastAppliedAgent = nextAgent
                applyNavigationMetadataAppearance()
            }

            if model.isConnected {
                hasEverConnected = true
                disconnectedAt = nil
            } else if hasEverConnected && disconnectedAt == nil {
                disconnectedAt = Date()
            }
            let elapsedSinceDisconnect = disconnectedAt.map { Date().timeIntervalSince($0) }
            let nextBannerState = TerminalConnectionBannerState.resolve(
                model.statusKind,
                hasEverConnected: hasEverConnected,
                elapsedSinceDisconnect: elapsedSinceDisconnect
            )
            if lastBannerState != nextBannerState {
                lastBannerState = nextBannerState
                scheduleConnectionBanner(nextBannerState)
            }

            let abbreviatedPath = SidebarTerminalMetadata.abbreviatingUserHome(liveSession.cwd)
            let contextLabel = abbreviatedPath.isEmpty ? connection.localizedDisplayLabel : abbreviatedPath
            let branch = model.isConnected ? SidebarTerminalMetadata.normalizedBranch(liveSession.gitBranch) : nil
            if lastAppliedBranch != branch {
                lastAppliedBranch = branch
                navBranchLabel.text = branch
            }
            let showBranch = branch != nil
            if navBranchLabel.isHidden == showBranch {
                navBranchLabel.isHidden = !showBranch
            }

            let tokenText: String? = {
                guard model.isConnected, let usage = liveSession.tokenUsage, usage.totalTokens > 0 else { return nil }
                let total = TokenUsageFormatter.compactCount(usage.totalTokens)
                if let pct = TokenUsageFormatter.contextPercent(usage) {
                    return "\(total) (\(pct)%)"
                }
                return total
            }()
            if lastAppliedTokenText != tokenText {
                lastAppliedTokenText = tokenText
                navTokenLabel.text = tokenText
            }
            let showToken = tokenText != nil
            if navTokenLabel.isHidden == showToken {
                navTokenLabel.isHidden = !showToken
            }
            let showTokenSeparator = showBranch && showToken
            if tokenSeparatorLabel.isHidden == showTokenSeparator {
                tokenSeparatorLabel.isHidden = !showTokenSeparator
            }

            let activeTheme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
            let nextSubtitle: String
            let nextDotColor = dotColor(for: nextBannerState, theme: activeTheme)
            switch nextBannerState {
            case .hidden:
                nextSubtitle = contextLabel
            case .connecting(let isRetry):
                nextSubtitle = isRetry
                    ? L10n.string(.terminalConnectionReconnecting)
                    : L10n.string(.iosStatusBannerConnecting)
            case .reconnecting:
                nextSubtitle = hasEverConnected
                    ? L10n.string(.terminalConnectionReconnecting)
                    : L10n.string(.terminalConnectionUnableToConnect)
            case .failed:
                nextSubtitle = L10n.string(.sidebarConnectionFailed)
            case .disconnected:
                nextSubtitle = L10n.string(.terminalStatusDisconnected)
            case .sessionEnded:
                nextSubtitle = L10n.string(.terminalConnectionSessionEnded)
            case .processExited(let code):
                nextSubtitle = L10n.string(.terminalStatusExited, Int64(code))
            }
            let showSeparator = (showBranch || showToken) && !nextSubtitle.isEmpty
            if subtitleSeparatorLabel.isHidden == showSeparator {
                subtitleSeparatorLabel.isHidden = !showSeparator
            }
            if lastAppliedSubtitle != nextSubtitle {
                lastAppliedSubtitle = nextSubtitle
                subtitleLabel.text = nextSubtitle
            }
            let nextAccessibilityLabel: String
            if case .hidden = nextBannerState {
                nextAccessibilityLabel = [L10n.string(.sidebarStatusConnected), nextSubtitle]
                    .filter { !$0.isEmpty }
                    .joined(separator: ", ")
            } else {
                nextAccessibilityLabel = nextSubtitle
            }
            if subtitleLabel.accessibilityLabel != nextAccessibilityLabel {
                subtitleLabel.accessibilityLabel = nextAccessibilityLabel
            }
            if statusDot.backgroundColor != nextDotColor {
                statusDot.backgroundColor = nextDotColor
            }

            surface.updateMobileViewport(
                remoteCols: model.remoteSize?.cols,
                desktopAttached: model.desktopAttached,
                preferMobileFit: model.preferMobileFit
            )
            updateMouseReportingForAlternateScreen()
            surface.isInputAllowed = model.isConnected && model.isFocused
            if model.isConnected && pendingAutoFocusKeyboard {
                requestTerminalFocus()
            }
            if !model.isConnected && surface.terminal.isFirstResponder {
                _ = surface.terminal.resignFirstResponder()
            }
            updateFloatingControlsVisibility()
            refreshOptionsMenuIfNeeded()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatus() }
        }
    }

    private func scheduleConnectionBanner(_ state: TerminalConnectionBannerState) {
        switch state {
        case .hidden, .disconnected, .failed, .sessionEnded, .processExited:
            hasAnnouncedReconnecting = false
        default:
            break
        }
        guard state.isVisible else {
            bannerRevealTask?.cancel()
            bannerRevealTask = nil
            setConnectionBannerVisible(false)
            return
        }

        if !connectionBanner.isHidden {
            let content = connectionBannerContent(for: state)
            connectionBanner.apply(content)
            announceConnectionState(state, content: content)
            return
        }

        bannerRevealTask?.cancel()
        bannerRevealTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(600))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.lastBannerState == state else { return }
            self.bannerRevealTask = nil
            let content = self.connectionBannerContent(for: state)
            self.connectionBanner.apply(content)
            self.setConnectionBannerVisible(true)
            self.announceConnectionState(state, content: content)
        }
    }

    private func setConnectionBannerVisible(_ visible: Bool) {
        guard connectionBanner.isHidden == visible else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled

        if visible {
            connectionBanner.alpha = reduceMotion ? 1 : 0
            connectionBanner.isHidden = false
            guard !reduceMotion else {
                topChromeStack.layoutIfNeeded()
                view.layoutIfNeeded()
                return
            }
            UIView.animate(
                withDuration: 0.2,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                self.connectionBanner.alpha = 1
                self.topChromeStack.layoutIfNeeded()
                self.view.layoutIfNeeded()
            }
        } else if reduceMotion {
            connectionBanner.alpha = 1
            connectionBanner.isHidden = true
            topChromeStack.layoutIfNeeded()
            view.layoutIfNeeded()
        } else {
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.curveEaseIn, .beginFromCurrentState]
            ) {
                self.connectionBanner.isHidden = true
                self.topChromeStack.layoutIfNeeded()
                self.view.layoutIfNeeded()
            } completion: { [weak self] _ in
                self?.connectionBanner.alpha = 1
            }
        }
    }

    private func connectionBannerContent(
        for state: TerminalConnectionBannerState
    ) -> TerminalConnectionBannerView.Content {
        switch state {
        case .hidden:
            return TerminalConnectionBannerView.Content(
                title: "",
                detail: nil,
                symbolName: nil,
                emphasis: .normal,
                action: nil,
                actionTitle: nil
            )
        case .connecting(let isRetry):
            let title = isRetry
                ? L10n.string(.terminalConnectionReconnecting)
                : L10n.string(.terminalConnectionConnecting, connection.localizedDisplayLabel)
            return TerminalConnectionBannerView.Content(
                title: title,
                detail: nil,
                symbolName: nil,
                emphasis: .normal,
                action: isRetry ? .stopReconnecting : nil,
                actionTitle: isRetry ? L10n.string(.terminalConnectionStopReconnecting) : nil
            )
        case .reconnecting(let detail):
            return TerminalConnectionBannerView.Content(
                title: hasEverConnected
                    ? L10n.string(.terminalConnectionInterrupted)
                    : L10n.string(.terminalConnectionUnableToConnect),
                detail: detail.isEmpty ? nil : detail,
                symbolName: nil,
                emphasis: .warning,
                action: .stopReconnecting,
                actionTitle: L10n.string(.terminalConnectionStopReconnecting)
            )
        case .failed(let detail):
            return TerminalConnectionBannerView.Content(
                title: L10n.string(.sidebarConnectionFailed),
                detail: detail.isEmpty ? L10n.string(.terminalStatusError) : detail,
                symbolName: "wifi.exclamationmark",
                emphasis: .destructive,
                action: .retry,
                actionTitle: L10n.string(.commonRetry)
            )
        case .disconnected:
            return TerminalConnectionBannerView.Content(
                title: L10n.string(.terminalStatusDisconnected),
                detail: L10n.string(.terminalConnectionDisconnectedDetail, connection.localizedDisplayLabel),
                symbolName: "wifi.slash",
                emphasis: .warning,
                action: .retry,
                actionTitle: L10n.string(.menuReconnect)
            )
        case .sessionEnded(let detail):
            let endedAction: (TerminalConnectionBannerView.Action, String) = workspace == nil
                ? (.close, L10n.string(.commonClose))
                : (.newTerminal, L10n.string(.menuNewTerminal))
            return TerminalConnectionBannerView.Content(
                title: L10n.string(.terminalConnectionSessionEnded),
                detail: detail.isEmpty ? L10n.string(.errorTerminalSessionGone) : detail,
                symbolName: "exclamationmark.triangle",
                emphasis: .warning,
                action: endedAction.0,
                actionTitle: endedAction.1
            )
        case .processExited(let code):
            let endedAction: (TerminalConnectionBannerView.Action, String) = workspace == nil
                ? (.close, L10n.string(.commonClose))
                : (.newTerminal, L10n.string(.menuNewTerminal))
            return TerminalConnectionBannerView.Content(
                title: L10n.string(.terminalStatusExited, Int64(code)),
                detail: L10n.string(.terminalConnectionExitedDetail),
                symbolName: "terminal",
                emphasis: .normal,
                action: endedAction.0,
                actionTitle: endedAction.1
            )
        }
    }

    private func announceConnectionState(
        _ state: TerminalConnectionBannerState,
        content: TerminalConnectionBannerView.Content
    ) {
        switch state {
        case .reconnecting:
            guard !hasAnnouncedReconnecting else { return }
            hasAnnouncedReconnecting = true
            postConnectionAnnouncement(content)
        case .failed, .sessionEnded, .processExited:
            postConnectionAnnouncement(content)
        default:
            break
        }
    }

    private func postConnectionAnnouncement(_ content: TerminalConnectionBannerView.Content) {
        let message = [content.title, content.detail]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ". ")
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func handleConnectionBannerAction(_ action: TerminalConnectionBannerView.Action) {
        switch action {
        case .retry:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.retryNow()
        case .stopReconnecting:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.stopReconnecting()
        case .newTerminal:
            createAndSwitchTerminal()
        case .close:
            closeTerminalScreen()
        }
    }

    private func closeTerminalScreen() {
        if let navigationController, navigationController.viewControllers.count > 1 {
            navigationController.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    /// Forward taps and wheel gestures only to live full-screen programs that request them.
    private func updateMouseReportingForAlternateScreen() {
        let shouldAutoReport = model.isAlternateScreenActive && model.isMouseTrackingActive && !model.historyRestored
        guard mouseReportingEnabled != shouldAutoReport else { return }
        mouseReportingEnabled = shouldAutoReport
        surface.terminal.allowMouseReporting = shouldAutoReport
    }

    private var switchTargets: [RemoteSession] {
        guard let host = workspace?.hosts[connection.id] else { return [] }
        return HomeDirectorySectionBuilder.switchTargets(
            current: remoteSession.id, sessions: host.sessions, document: host.document
        )
    }

    @objc private func switchSwipe(_ gesture: UISwipeGestureRecognizer) {
        step(gesture.direction == .left ? 1 : -1)
    }

    override var keyCommands: [UIKeyCommand]? {
        guard onPaneFocus == nil else { return nil }
        var actions: [WorkbenchCommand] = [.palette, .compose, .search, .history]
        if switchTargets.count > 1 { actions += [.previousTerminal, .nextTerminal] }
        return CommandRegistry.shared.keyCommands(actions, selector: #selector(switchShortcut(_:)))
    }

    @objc private func switchShortcut(_ command: UIKeyCommand) {
        guard let name = command.propertyList as? String, let action = WorkbenchCommand(rawValue: name) else { return }
        executeCommand(action)
    }

    func executeCommand(_ action: WorkbenchCommand) {
        guard presentedViewController == nil else { return }
        switch action {
        case .previousTerminal: step(-1)
        case .nextTerminal: step(1)
        case .compose: surface.compose()
        case .search: showSearchBar()
        case .history: openFullHistory()
        case .palette: showCommandPalette()
        default: break
        }
    }

    private func showCommandPalette() {
        let registry = CommandRegistry.shared
        var items: [MobileCommandPalette.Item] = []
        for action in registry.commands where action != .palette && action != .toggleZoomPane {
            if switchTargets.count < 2 && (action == .nextTerminal || action == .previousTerminal) { continue }
            items.append(.init("cmd/" + action.rawValue, action.title, registry.binding(action)?.label ?? "") { [weak self] in
                self?.executeCommand(action)
            })
        }
        let owner = splitViewController as? WorkspaceSplitViewController
        for host in workspace?.connections ?? [connection] {
            let snapshot = workspace?.hosts[host.id]
            if let owner {
                items.append(.init("host/" + host.id, host.localizedDisplayLabel, "") { [weak owner] in
                    owner?.showScope(hostID: host.id, workspace: nil)
                })
                for group in snapshot?.document.workspaces ?? [] {
                    items.append(.init("ws/" + host.id + "/" + group.id, group.name, host.localizedDisplayLabel) { [weak owner] in
                        owner?.showScope(hostID: host.id, workspace: group)
                    })
                }
            }
            let pending = Set(relayStore.state(for: host.id).tabs.filter(\.needsAttention).map(\.sessionId))
            for session in snapshot?.sessions ?? [] {
                let id = (pending.contains(session.id) ? "attention/" : "session/") + host.id + "/" + session.id
                items.append(.init(id, resolvedTitle(for: session), host.localizedDisplayLabel + " · " + session.cwd) { [weak self, weak owner] in
                    if host.id == self?.connection.id { self?.switchTo(session) }
                    else { owner?.continueSession(hostID: host.id, sessionID: session.id) }
                })
            }
        }
        let palette = MobileCommandPalette(items: items) { [weak self] action in
            self?.dismiss(animated: true, completion: action)
        }
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let sheet = UIHostingController(rootView: palette.environment(\.terminalTheme, theme))
        sheet.view.backgroundColor = theme.sidebarBackground.platformColor
        present(sheet, animated: true)
    }

    private func step(_ offset: Int) {
        let items = switchTargets
        guard items.count > 1, let index = items.firstIndex(where: { $0.id == remoteSession.id }) else { return }
        switchTo(items[(index + offset + items.count) % items.count], autoFocusKeyboard: isKeyboardVisible)
    }

    private func updateFloatingControlsVisibility() {
        if onPaneFocus != nil {
            floatingKeyboardButton.isHidden = true
            scrollBottomAboveKeyboardButtonConstraint?.isActive = false
            scrollBottomAboveKeyboardGuideConstraint?.isActive = true
            terminalBottom?.constant = -4
            return
        }
        let showKeyboardButton = model.isConnected && !isKeyboardVisible
        let hideKeyboardButton = !showKeyboardButton
        terminalBottom?.constant = showKeyboardButton ? -60 : -4
        if floatingKeyboardButton.isHidden != hideKeyboardButton {
            floatingKeyboardButton.isHidden = hideKeyboardButton
        }

        if scrollBottomAboveKeyboardButtonConstraint?.isActive != showKeyboardButton {
            scrollBottomAboveKeyboardButtonConstraint?.isActive = showKeyboardButton
        }
        if scrollBottomAboveKeyboardGuideConstraint?.isActive != !showKeyboardButton {
            scrollBottomAboveKeyboardGuideConstraint?.isActive = !showKeyboardButton
        }
    }

    private func applyScrollState(_ newState: TerminalScrollToBottomState, animated: Bool = true) {
        let previous = scrollState
        scrollState = newState
        let targetAlpha: CGFloat = newState.isDimmed ? 0.62 : 1.0
        let reduceMotion = UIAccessibility.isReduceMotionEnabled

        if newState.isVisible {
            let wasHidden = floatingScrollBottomButton.isHidden || !previous.isVisible
            if wasHidden {
                floatingScrollBottomButton.layer.removeAllAnimations()
                floatingScrollBottomButton.isHidden = false
                if animated {
                    floatingScrollBottomButton.alpha = 0
                    floatingScrollBottomButton.transform = reduceMotion
                        ? .identity
                        : CGAffineTransform(translationX: 0, y: 8).scaledBy(x: 0.86, y: 0.86)
                    if reduceMotion {
                        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                            self.floatingScrollBottomButton.alpha = targetAlpha
                        }
                    } else {
                        UIView.animate(
                            withDuration: 0.24,
                            delay: 0,
                            usingSpringWithDamping: 0.85,
                            initialSpringVelocity: 0.4,
                            options: [.allowUserInteraction]
                        ) {
                            self.floatingScrollBottomButton.alpha = targetAlpha
                            self.floatingScrollBottomButton.transform = .identity
                        }
                    }
                } else {
                    floatingScrollBottomButton.alpha = targetAlpha
                    floatingScrollBottomButton.transform = .identity
                }
            } else if previous.isDimmed != newState.isDimmed {
                if animated {
                    UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState]) {
                        self.floatingScrollBottomButton.alpha = targetAlpha
                    }
                } else {
                    floatingScrollBottomButton.alpha = targetAlpha
                }
            }
        } else if !floatingScrollBottomButton.isHidden {
            if animated {
                UIView.animate(
                    withDuration: 0.16,
                    delay: 0,
                    options: [.curveEaseIn, .beginFromCurrentState]
                ) {
                    self.floatingScrollBottomButton.alpha = 0
                    if !reduceMotion {
                        self.floatingScrollBottomButton.transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.88, y: 0.88)
                    }
                } completion: { [weak self] _ in
                    guard let self, !self.scrollState.isVisible else { return }
                    self.floatingScrollBottomButton.isHidden = true
                    self.floatingScrollBottomButton.transform = .identity
                }
            } else {
                floatingScrollBottomButton.alpha = 0
                floatingScrollBottomButton.transform = .identity
                floatingScrollBottomButton.isHidden = true
            }
        }

        let showUnreadDot = newState.isVisible && newState.hasUnreadOutput
        if showUnreadDot {
            if scrollBottomUnreadDot.isHidden {
                scrollBottomUnreadDot.isHidden = false
                if animated {
                    scrollBottomUnreadDot.alpha = 0
                    scrollBottomUnreadDot.transform = reduceMotion ? .identity : CGAffineTransform(scaleX: 0.5, y: 0.5)
                    UIView.animate(
                        withDuration: 0.2,
                        delay: 0,
                        usingSpringWithDamping: 0.72,
                        initialSpringVelocity: 0.5,
                        options: [.allowUserInteraction]
                    ) {
                        self.scrollBottomUnreadDot.alpha = 1
                        self.scrollBottomUnreadDot.transform = .identity
                    }
                } else {
                    scrollBottomUnreadDot.alpha = 1
                    scrollBottomUnreadDot.transform = .identity
                }
            }
        } else if !scrollBottomUnreadDot.isHidden {
            if animated {
                UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                    self.scrollBottomUnreadDot.alpha = 0
                } completion: { [weak self] _ in
                    guard let self, !(self.scrollState.isVisible && self.scrollState.hasUnreadOutput) else { return }
                    self.scrollBottomUnreadDot.isHidden = true
                }
            } else {
                scrollBottomUnreadDot.alpha = 0
                scrollBottomUnreadDot.isHidden = true
            }
        }
    }

    // MARK: - Options Menu

    private func currentMenuSignature() -> OptionsMenuSignature {
        let sessionSignature = (workspace?.hosts[connection.id]?.sessions ?? []).map {
            "\($0.id)|\($0.title)|\($0.state)|\($0.cwd)|\($0.gitBranch ?? "")|\($0.agent ?? "")"
        }
        return OptionsMenuSignature(
            fontSize: fontSize,
            statusKind: model.statusKind,
            preferMobileFit: model.preferMobileFit,
            isHorizontallyScrollable: surface.isHorizontallyScrollable,
            isDark: traitCollection.userInterfaceStyle == .dark,
            appearance: AppAppearanceManager.shared.appearance,
            lightTheme: AppAppearanceManager.shared.lightTheme,
            darkTheme: AppAppearanceManager.shared.darkTheme,
            sessionSignature: sessionSignature
        )
    }

    private func refreshOptionsMenuIfNeeded() {
        let signature = currentMenuSignature()
        guard lastMenuSignature != signature else { return }
        lastMenuSignature = signature
        optionsBarButton?.menu = buildOptionsMenu()
    }

    private func refreshOptionsMenu() {
        lastMenuSignature = currentMenuSignature()
        optionsBarButton?.menu = buildOptionsMenu()
    }

    private func buildOptionsMenu() -> UIMenu {
        // 1. Font size inline row (A- / A+)
        let canDecrease = fontSize > TerminalFontPreferences.minSize
        let canIncrease = fontSize < TerminalFontPreferences.maxSize
        let decreaseSize = UIAction(
            title: L10n.string(.terminalFontDecrease, Int64(max(TerminalFontPreferences.minSize, fontSize - TerminalFontPreferences.step))),
            image: UIImage(systemName: "textformat.size.smaller"),
            attributes: canDecrease ? [] : [.disabled]
        ) { [weak self] _ in
            self?.stepFontSize(-1)
        }
        let fitWidth = UIAction(
            title: L10n.string(.terminalFontFitWidth),
            image: UIImage(systemName: "arrow.left.and.right.text.vertical")
        ) { [weak self] _ in
            self?.fitFontSizeToWidth()
        }
        let increaseSize = UIAction(
            title: L10n.string(.terminalFontIncrease, Int64(min(TerminalFontPreferences.maxSize, fontSize + TerminalFontPreferences.step))),
            image: UIImage(systemName: "textformat.size.larger"),
            attributes: canIncrease ? [] : [.disabled]
        ) { [weak self] _ in
            self?.stepFontSize(1)
        }
        var fontActions: [UIAction] = [decreaseSize]
        if surface.isHorizontallyScrollable {
            fontActions.append(fitWidth)
        }
        fontActions.append(increaseSize)
        let fontMenu = UIMenu(title: L10n.string(.terminalFontMenuTitle, Int64(fontSize)), options: .displayInline, children: fontActions)

        // 2. Sessions switch & quick create
        var sessionElements: [UIMenuElement] = []
        if let workspace {
            let isDark = traitCollection.userInterfaceStyle == .dark
            let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3.0
            for session in workspace.hosts[connection.id]?.sessions ?? [] {
                let itemTitle = resolvedTitle(for: session)
                let stateLabel = session.state.lowercased() == "running" ? nil : L10n.sessionStateLabel(session.state)
                let branch = SidebarTerminalMetadata.normalizedBranch(session.gitBranch)
                let abbreviatedPath = SidebarTerminalMetadata.abbreviatingUserHome(session.cwd)
                let subtitle = [stateLabel, branch, abbreviatedPath.isEmpty ? nil : abbreviatedPath]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                let agentIcon = TerminalAgentIdentity(rawIdentifier: session.agent).flatMap {
                    TerminalAgentIconImage.image(for: $0, isDark: isDark, size: 18, scale: scale)
                }
                sessionElements.append(
                    UIAction(
                        title: itemTitle,
                        subtitle: subtitle.isEmpty ? nil : subtitle,
                        image: agentIcon ?? UIImage(systemName: "terminal"),
                        state: session.id == remoteSession.id ? .on : .off
                    ) { [weak self] _ in
                        self?.switchTo(session)
                    }
                )
            }
            sessionElements.append(buildNewTerminalMenu(isDark: isDark, scale: scale))
        }
        let sessionsMenu = UIMenu(
            title: L10n.string(.terminalSessionsMenuTitle),
            image: UIImage(systemName: "terminal"),
            options: sessionElements.count > 4 ? [] : .displayInline,
            children: sessionElements
        )

        // 3. Display & interaction preferences
        var displayElements: [UIMenuElement] = []
        displayElements.append(
            UIAction(
                title: L10n.string(.terminalMobileFitOption),
                image: UIImage(systemName: "iphone"),
                state: model.preferMobileFit ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                self.model.preferMobileFit.toggle()
                self.refreshOptionsMenu()
            }
        )
        let currentAppearance = AppAppearanceManager.shared.appearance
        let appearanceSubmenu = UIMenu(
            title: L10n.string(.settingsGeneralAppearanceSection),
            subtitle: currentAppearance.localizedTitle,
            image: UIImage(systemName: currentAppearance.symbolName),
            children: AppAppearance.allCases.map { mode in
                UIAction(
                    title: mode.localizedTitle,
                    image: UIImage(systemName: mode.symbolName),
                    state: currentAppearance == mode ? .on : .off
                ) { _ in
                    AppAppearanceManager.shared.set(mode)
                }
            }
        )
        displayElements.append(appearanceSubmenu)

        let isDarkMode = traitCollection.userInterfaceStyle == .dark
        let paletteSubmenu: UIMenu
        if isDarkMode {
            let currentDark = AppAppearanceManager.shared.darkTheme
            paletteSubmenu = UIMenu(
                title: L10n.string(.settingsTerminalPaletteDark),
                subtitle: currentDark.localizedTitle,
                image: AppAppearanceManager.paletteSwatchImage(for: TerminalTheme.dark(preset: currentDark)),
                children: DarkTerminalThemePreset.allCases.map { preset in
                    UIAction(
                        title: preset.localizedTitle,
                        subtitle: preset.localizedDetail,
                        image: AppAppearanceManager.paletteSwatchImage(for: TerminalTheme.dark(preset: preset)),
                        state: currentDark == preset ? .on : .off
                    ) { _ in
                        AppAppearanceManager.shared.setDarkTheme(preset)
                    }
                }
            )
        } else {
            let currentLight = AppAppearanceManager.shared.lightTheme
            paletteSubmenu = UIMenu(
                title: L10n.string(.settingsTerminalPaletteLight),
                subtitle: currentLight.localizedTitle,
                image: AppAppearanceManager.paletteSwatchImage(for: TerminalTheme.light(preset: currentLight)),
                children: LightTerminalThemePreset.allCases.map { preset in
                    UIAction(
                        title: preset.localizedTitle,
                        subtitle: preset.localizedDetail,
                        image: AppAppearanceManager.paletteSwatchImage(for: TerminalTheme.light(preset: preset)),
                        state: currentLight == preset ? .on : .off
                    ) { _ in
                        AppAppearanceManager.shared.setLightTheme(preset)
                    }
                }
            )
        }
        displayElements.append(paletteSubmenu)
        displayElements.append(UIAction(title: L10n.string(.paletteEdit), image: UIImage(systemName: "paintpalette")) { [weak self] _ in
            guard let self else { return }
            let manager = AppAppearanceManager.shared
            let editor = PaletteEditor(theme: manager.resolvedTheme(isDark: isDarkMode)) { value in
                UserDefaults.standard.set(value, forKey: TerminalTheme.customKey(isDarkMode))
                if isDarkMode { manager.setDarkTheme(.custom) }
                else { manager.setLightTheme(.custom) }
            }
            let sheet = UIHostingController(rootView: editor)
            sheet.modalPresentationStyle = .formSheet
            self.present(sheet, animated: true)
        })
        let displayMenu = UIMenu(title: L10n.string(.terminalInputDisplayMenuTitle), options: .displayInline, children: displayElements)

        // 4. Utilities (Relay, Diff, Links & files, History, Select output, Search, Reconnect)
        let relayAction = UIAction(title: L10n.string(.relayActionTitle), image: UIImage(systemName: "arrow.triangle.branch")) { [weak self] _ in
            self?.presentRelaySheet()
        }
        let diffAction = UIAction(title: L10n.string(.terminalDiffTitle), image: UIImage(systemName: "plus.forwardslash.minus")) { [weak self] _ in
            self?.presentDiffViewer()
        }
        let linksAction = UIAction(title: L10n.string(.previewMenuLinksFiles), image: UIImage(systemName: "list.bullet.rectangle")) { [weak self] _ in
            self?.presentOutputPreviewList()
        }
        let selectOutput = UIAction(title: L10n.string(.terminalSelectCopyOutput), image: UIImage(systemName: "text.viewfinder")) { [weak self] _ in
            self?.presentOutputSelectionSheet()
        }
        let searchAction = UIAction(title: L10n.string(.menuSearchTerminal), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
            self?.showSearchBar()
        }
        let historyAction = UIAction(title: L10n.string(.terminalFullHistory), image: UIImage(systemName: "clock.arrow.circlepath")) { [weak self] _ in
            self?.openFullHistory()
        }
        let reconnectAction = UIAction(title: L10n.string(.menuReconnect), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
            self?.model.connect()
        }
        let toolsMenu = UIMenu(title: L10n.string(.terminalToolsMenuTitle), options: .displayInline, children: [relayAction, diffAction, linksAction, historyAction, selectOutput, searchAction, reconnectAction])

        let palette = UIAction(title: L10n.string(.commandPalette), image: UIImage(systemName: "command")) { [weak self] _ in
            self?.showCommandPalette()
        }
        let compose = UIAction(title: L10n.string(.composeText), image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
            self?.surface.compose()
        }
        var children: [UIMenuElement] = [palette, compose, fontMenu]
        if !sessionElements.isEmpty { children.append(sessionsMenu) }
        children.append(displayMenu)
        children.append(toolsMenu)
        return UIMenu(title: model.isConnected ? "" : model.status, children: children)
    }

    private func buildNewTerminalMenu(isDark: Bool, scale: CGFloat) -> UIMenu {
        let shellAction = UIAction(
            title: L10n.string(.menuTerminal),
            image: UIImage(systemName: "terminal")
        ) { [weak self] _ in
            self?.createAndSwitchTerminal(preset: .terminal)
        }
        let agentActions: [UIAction] = NewTerminalPreset.agentPresets.compactMap { preset in
            guard let agent = preset.agent else { return nil }
            let icon = TerminalAgentIconImage.image(for: agent, isDark: isDark, size: 18, scale: scale)
            return UIAction(
                title: agent.displayName,
                subtitle: L10n.string(.workspaceNewTerminalFullAccessBadge),
                image: icon ?? UIImage(systemName: "terminal")
            ) { [weak self] _ in
                self?.createAndSwitchTerminal(preset: preset)
            }
        }
        let agentsMenu = UIMenu(
            title: L10n.string(.workspaceNewTerminalAgentsSection),
            options: .displayInline,
            children: agentActions
        )
        return UIMenu(
            title: L10n.string(.menuNewTerminal),
            image: UIImage(systemName: "plus"),
            children: [shellAction, agentsMenu]
        )
    }

    // MARK: - Actions

    private func applyTerminalFont() {
        surface.updateFont(.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular))
    }

    private func fitFontSizeToWidth() {
        let fitted = surface.fitFontSizeToWidth(currentFontSize: fontSize)
        guard fitted != fontSize else { return }
        fontSize = TerminalFontPreferences.set(fitted)
        applyTerminalFont()
        refreshOptionsMenu()
    }

    private func stepFontSize(_ delta: Int) {
        let next = TerminalFontPreferences.stepped(from: fontSize, delta: delta)
        guard next != fontSize else { return }
        fontSize = TerminalFontPreferences.set(next)
        applyTerminalFont()
        refreshOptionsMenu()
    }

    private func pasteFromClipboard() {
        if surface.isScrolledUp { surface.scrollToBottom() }
        surface.pasteClipboard()
    }

    private func presentOutputSelectionSheet() {
        _ = surface.terminal.resignFirstResponder()
        let data = surface.terminal.getBufferAsData(kind: .active, encoding: .utf8)
        let text = String(decoding: data, as: UTF8.self)
        let sheet = TerminalOutputSelectionViewController(title: L10n.string(.terminalSelectOutputTitle), text: text)
        let nav = UINavigationController(rootViewController: sheet)
        if let presentation = nav.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }

    private func showSearchBar() {
        searchBarContainer.isHidden = false
        searchBarHeightConstraint?.constant = 46
        UIView.animate(withDuration: 0.2) { self.view.layoutIfNeeded() }
        searchField.text = searchQuery
        searchField.becomeFirstResponder()
    }

    private func hideSearchBar() {
        searchField.resignFirstResponder()
        searchQuery = ""
        searchStatusLabel.text = nil
        _ = model.search?("", true)
        searchBarHeightConstraint?.constant = 0
        UIView.animate(withDuration: 0.2) {
            self.view.layoutIfNeeded()
        } completion: { _ in
            self.searchBarContainer.isHidden = true
        }
    }

    @objc private func searchTextChanged() {
        searchQuery = searchField.text ?? ""
        if searchQuery.isEmpty {
            searchStatusLabel.text = nil
            _ = model.search?("", true)
            return
        }
        let found = model.search?(searchQuery, true) ?? false
        searchStatusLabel.text = found ? nil : L10n.string(.terminalSearchNoMatch)
    }

    @objc private func searchNext() {
        guard !searchQuery.isEmpty else { return }
        let found = model.search?(searchQuery, true) ?? false
        searchStatusLabel.text = found ? nil : L10n.string(.terminalSearchNoMatch)
    }

    private func searchPrevious() {
        guard !searchQuery.isEmpty else { return }
        let found = model.search?(searchQuery, false) ?? false
        searchStatusLabel.text = found ? nil : L10n.string(.terminalSearchNoMatch)
    }

    private func presentDiffViewer() {
        _ = surface.terminal.resignFirstResponder()
        let controller = TerminalDiffViewerViewController(model: model)
        TerminalPreviewPresenter.presentSheet(controller, from: self)
    }

    private func configureRelayBanner() {
        relayBannerContainer.isHidden = true
        relayBannerContainer.backgroundColor = .secondarySystemBackground
        relayBannerContainer.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "arrow.triangle.branch"))
        icon.contentMode = .scaleAspectFit
        icon.setContentHuggingPriority(.required, for: .horizontal)

        relayBannerLabel.font = .preferredFont(forTextStyle: .caption1)
        relayBannerLabel.textColor = .label
        relayBannerLabel.numberOfLines = 1
        relayBannerLabel.lineBreakMode = .byTruncatingTail

        relayBannerActionButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        relayBannerActionButton.setContentHuggingPriority(.required, for: .horizontal)
        relayBannerActionButton.addAction(UIAction { [weak self] _ in
            self?.handleRelayBannerPrimaryAction()
        }, for: .primaryActionTriggered)

        relayBannerInspectButton.setTitle(L10n.string(.relayBannerInspect), for: .normal)
        relayBannerInspectButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        relayBannerInspectButton.setContentHuggingPriority(.required, for: .horizontal)
        relayBannerInspectButton.addAction(UIAction { [weak self] _ in
            self?.presentActiveRelayDetail()
        }, for: .primaryActionTriggered)

        let stack = UIStackView(arrangedSubviews: [icon, relayBannerLabel, relayBannerActionButton, relayBannerInspectButton])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        relayBannerContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: relayBannerContainer.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: relayBannerContainer.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: relayBannerContainer.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: relayBannerContainer.trailingAnchor, constant: -12),
        ])
        startRelayBannerPolling()
    }

    private func startRelayBannerPolling() {
        relayPollTask?.cancel()
        guard workspace?.supportsSessionRelay(for: connection.id) != false else {
            relayBannerContainer.isHidden = true
            return
        }
        relayStore.connect(to: connection)
        relayPollTask = Task { [weak self] in
            guard let self else { return }
            await self.relayStore.refresh(connection: self.connection)
            self.applyRelayBannerFromStore()
            while !Task.isCancelled {
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.relayStore.state(for: self.connection.id).handoffs
                        _ = self.relayStore.state(for: self.connection.id).attention
                        _ = self.relayStore.state(for: self.connection.id).runs
                    } onChange: {
                        continuation.resume()
                    }
                }
                if Task.isCancelled { break }
                self.applyRelayBannerFromStore()
            }
        }
    }

    private func applyRelayBannerFromStore() {
        if let openAtt = relayStore.openAttentionItems(for: connection.id).first(where: { $0.sessionId == remoteSession.id }) {
            activeRelayHandoff = nil
            relayBannerLabel.text = openAtt.title
            relayBannerActionButton.setTitle(L10n.string(.multiAgentAttentionInbox), for: .normal)
            relayBannerActionButton.isHidden = false
            relayBannerContainer.isHidden = false
            return
        }
        let active = relayStore.activeBannerHandoff(hostID: connection.id, sessionID: remoteSession.id)
        activeRelayHandoff = active
        guard let active else {
            relayBannerContainer.isHidden = true
            return
        }
        let isSourcePending = active.source.sessionId == remoteSession.id && active.parsedStatus == .pendingTrigger
        if isSourcePending {
            let targetName = active.target.title ?? active.target.preset ?? active.target.sessionId ?? L10n.string(.relayFallbackTargetTab)
            relayBannerLabel.text = L10n.string(.relayBannerWaitingFormat, targetName)
            relayBannerActionButton.setTitle(L10n.string(.relayBannerDeliverNow), for: .normal)
            relayBannerActionButton.isHidden = false
        } else {
            let fromName = active.source.tabName ?? active.source.agent ?? L10n.string(.relayFallbackSourceTab)
            relayBannerLabel.text = L10n.string(.relayBannerFromFormat, fromName, active.task.goal)
            if active.isDeferred || active.parsedStatus == .published {
                relayBannerActionButton.setTitle(L10n.string(.relayBannerDeliverNow), for: .normal)
                relayBannerActionButton.isHidden = false
            } else {
                relayBannerActionButton.setTitle(L10n.string(.relayBannerComplete), for: .normal)
                relayBannerActionButton.isHidden = false
            }
        }
        relayBannerContainer.isHidden = false
    }

    private func refreshRelayBannerState() async {
        await relayStore.refresh(connection: connection)
        applyRelayBannerFromStore()
    }

    private func handleRelayBannerPrimaryAction() {
        guard let active = activeRelayHandoff else {
            let vc = AttentionInboxViewController(connections: [connection], relayStore: relayStore) { [weak self] _, sid in
                guard let self,
                      let target = self.workspace?.hosts[self.connection.id]?.sessions.first(where: { $0.id == sid }) else { return }
                self.onSwitchSession?(target, false)
            }
            TerminalPreviewPresenter.presentSheet(UINavigationController(rootViewController: vc), from: self)
            return
        }
        Task {
            let client = HostClient(connection: connection)
            if active.parsedStatus == .pendingTrigger || active.isDeferred || active.parsedStatus == .published {
                _ = try? await client.deliverHandoff(id: active.id, payload: DeliverHandoffPayload(force: true))
            } else {
                _ = try? await client.updateHandoffStatus(id: active.id, action: "complete", sessionID: remoteSession.id)
            }
            await refreshRelayBannerState()
        }
    }

    private func presentActiveRelayDetail() {
        guard let active = activeRelayHandoff else { return }
        _ = surface.terminal.resignFirstResponder()
        let vc = RelayHandoffDetailViewController(connection: connection, handoff: active)
        TerminalPreviewPresenter.presentSheet(UINavigationController(rootViewController: vc), from: self)
    }

    private func presentRelaySheet() {
        _ = surface.terminal.resignFirstResponder()
        let siblings = workspace?.hosts[connection.id]?.sessions ?? [remoteSession]
        let vc = RelayHandoffViewController(
            connection: connection,
            sourceSession: remoteSession,
            siblingSessions: siblings
        ) { [weak self] packet in
            guard let self else { return }
            Task {
                await self.workspace?.refreshHost(self.connection.id)
                await self.refreshRelayBannerState()
                if let targetID = packet.target.sessionId,
                   packet.parsedStatus == .running,
                   let targetSession = self.workspace?.hosts[self.connection.id]?.sessions.first(where: { $0.id == targetID }) {
                    self.onSwitchSession?(targetSession, false)
                }
            }
        }
        TerminalPreviewPresenter.presentSheet(UINavigationController(rootViewController: vc), from: self)
    }

    private func openFullHistory() {
        _ = surface.terminal.resignFirstResponder()
        let controller = TerminalSessionHistoryViewController(model: model)
        TerminalPreviewPresenter.presentSheet(controller, from: self)
    }

    private var hostSupportsFilePreview: Bool {
        workspace?.supportsFilePreview(for: connection.id) ?? true
    }

    private var hostSupportsLocalhostProxy: Bool {
        workspace?.supportsLocalhostProxy(for: connection.id) ?? true
    }

    private var hostSupportsURLFetch: Bool {
        workspace?.supportsURLFetch(for: connection.id) ?? true
    }

    private func presentOutputPreviewList() {
        _ = surface.terminal.resignFirstResponder()
        let cwd = model.currentDirectory.isEmpty ? remoteSession.cwd : model.currentDirectory
        let controller = TerminalOutputPreviewListViewController(
            surface: surface,
            model: model,
            cwd: cwd,
            supportsFilePreview: hostSupportsFilePreview,
            supportsLocalhostProxy: hostSupportsLocalhostProxy,
            supportsURLFetch: hostSupportsURLFetch
        )
        TerminalPreviewPresenter.presentSheet(controller, from: self)
    }

    private func switchTo(_ session: RemoteSession, autoFocusKeyboard: Bool = false) {
        guard session.id != remoteSession.id else { return }
        workspace?.focus(hostID: connection.id, sessionID: session.id)
        relayStore.acknowledge(hostID: connection.id, sessionID: session.id)
        if let onSwitchSession {
            onSwitchSession(session, autoFocusKeyboard)
            return
        }
        guard let navigation = navigationController else { return }
        let controller = RemoteTerminalViewController(
            connection: connection,
            session: session,
            workspace: workspace,
            autoFocusKeyboard: autoFocusKeyboard,
            onSwitchSession: nil
        )
        var stack = navigation.viewControllers
        if !stack.isEmpty { stack.removeLast() }
        stack.append(controller)
        navigation.setViewControllers(stack, animated: false)
    }

    @objc private func handleTerminalTap(_ gesture: UITapGestureRecognizer) {
        onPaneFocus?()
        guard model.isConnected else { return }
        // In mouse-reporting TUI mode, SwiftTerm forwards taps to the app without
        // forcing the software keyboard open. Keep forwarding once the keyboard
        // is up, but let the first tap bring it up for terminal input.
        guard !(mouseReportingEnabled && isKeyboardVisible) else { return }
        let location = gesture.location(in: surface.terminal)
        if surface.terminal.linkRequest(at: location) != nil {
            return
        }
        model.prepareForInput()
        if !surface.terminal.isFirstResponder {
            if surface.terminal.becomeFirstResponder() {
                pendingAutoFocusKeyboard = false
            } else {
                pendingAutoFocusKeyboard = true
                requestTerminalFocus()
            }
        }
    }

    /// A newly created terminal can finish connecting before its view is in a
    /// window. Keep retrying briefly so the first keyboard interaction reaches
    /// an attached, input-enabled SwiftTerm view.
    private func requestTerminalFocus(attempt: Int = 0) {
        guard pendingAutoFocusKeyboard else { return }
        guard model.isConnected,
              view.window != nil,
              surface.window != nil,
              surface.isInputAllowed else {
            scheduleTerminalFocusRetry(attempt: attempt)
            return
        }
        model.prepareForInput()
        if surface.terminal.becomeFirstResponder() {
            pendingAutoFocusKeyboard = false
            focusRetryTask?.cancel()
            focusRetryTask = nil
            return
        }
        scheduleTerminalFocusRetry(attempt: attempt)
    }

    private func scheduleTerminalFocusRetry(attempt: Int) {
        guard attempt < 12 else { return }
        focusRetryTask?.cancel()
        focusRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            self?.requestTerminalFocus(attempt: attempt + 1)
        }
    }

    @objc private func handlePinchZoom(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchBaseFontSize = fontSize
        case .changed:
            let scaled = TerminalFontPreferences.clamp((pinchBaseFontSize * Double(gesture.scale)).rounded())
            if scaled != fontSize {
                fontSize = TerminalFontPreferences.set(scaled)
                applyTerminalFont()
                refreshOptionsMenu()
            }
        default:
            break
        }
    }

    private func createAndSwitchTerminal(preset: NewTerminalPreset = .terminal) {
        guard let workspace else { return }
        let target = workspace.creationTarget(hostID: connection.id, beside: remoteSession.id)
        let cwd = model.currentDirectory.isEmpty ? remoteSession.cwd : model.currentDirectory
        Task {
            if let created = await workspace.create(
                title: L10n.string(.workspaceDefaultTabName),
                cwd: cwd,
                preset: preset,
                target: target
            ),
               viewIfLoaded?.window != nil {
                switchTo(created, autoFocusKeyboard: true)
            }
        }
    }
}

extension RemoteTerminalViewController: UIGestureRecognizerDelegate {
    // A swipe on the session title should switch terminals before iOS 26's
    // full-width back gesture can pop the controller. Keep edge-back intact.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard #available(iOS 26.0, *),
              gestureRecognizer is UISwipeGestureRecognizer,
              gestureRecognizer.view === navigationItem.titleView,
              otherGestureRecognizer === navigationController?.interactiveContentPopGestureRecognizer
        else { return false }
        return switchTargets.count > 1
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer is UIPinchGestureRecognizer {
            return !(otherGestureRecognizer is UIPanGestureRecognizer)
        }
        if gestureRecognizer is UITapGestureRecognizer {
            return otherGestureRecognizer is UITapGestureRecognizer
        }
        return false
    }
}
