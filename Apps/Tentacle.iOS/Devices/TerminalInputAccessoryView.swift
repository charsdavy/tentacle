import UIKit
import TentacleKit
import MultiPlatformKit
import SwiftTerm
import TerminalUI

/// Sleek keyboard accessory toolbar for iOS remote terminal input.
@MainActor
final class TerminalInputAccessoryView: UIInputView, UIInputViewAudioFeedback {
    private static let barHeight: CGFloat = 48

    private weak var terminalView: TerminalView?
    private let onSendData: (Data) -> Void
    private let attachmentMenu: UIMenu
    private let onPaste: () -> Void
    private let onDismissKeyboard: () -> Void

    private let contentBar = UIView()
    private let topBorder = UIView()
    private let divider = UIView()
    private let scrollView = UIScrollView()
    private let keysStack = UIStackView()
    private let pinnedStack = UIStackView()
    private var ctrlButton: UIButton?
    private var metaButton: UIButton?
    private var shiftButton: UIButton?
    private var stickyModifiers = TerminalStickyModifierState()
    private var allKeyButtons: [UIButton] = []

    private var repeatTask: Task<Void, Never>?
    private var toolbarPanStartOffset: CGFloat = 0
    private let toolbarPanDelegate = ToolbarPanGestureDelegate()

    var enableInputClicksWhenVisible: Bool { true }

    init(
        terminalView: TerminalView,
        onSendData: @escaping (Data) -> Void,
        attachmentMenu: UIMenu,
        onPaste: @escaping () -> Void,
        onDismissKeyboard: @escaping () -> Void
    ) {
        self.terminalView = terminalView
        self.onSendData = onSendData
        self.attachmentMenu = attachmentMenu
        self.onPaste = onPaste
        self.onDismissKeyboard = onDismissKeyboard
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: Self.barHeight), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth]
        configureUI()
        observeModifierResets()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        applyThemeAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        repeatTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.barHeight)
    }

    private func currentTheme() -> TerminalTheme {
        AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
    }

    @objc private func handleAppearanceChanged() {
        applyThemeAppearance()
    }

    private var appliedTheme: TerminalTheme?

    private func applyThemeAppearance() {
        let style = AppAppearanceManager.shared.appearance.userInterfaceStyle
        if overrideUserInterfaceStyle != style {
            overrideUserInterfaceStyle = style
        }
        let theme = currentTheme()
        guard appliedTheme != theme else { return }
        appliedTheme = theme
        backgroundColor = theme.sidebarBackground.platformColor
        contentBar.backgroundColor = theme.sidebarBackground.platformColor
        topBorder.backgroundColor = theme.borderColor
        divider.backgroundColor = theme.borderColor
        let tint = theme.controlTint
        tintColor = tint
        terminalView?.keyboardAppearance = theme.isDark ? .dark : .light

        let keyBg = theme.surfaceBackground.platformColor
        let keyFg = theme.foreground.platformColor
        for button in allKeyButtons where button !== ctrlButton && button !== metaButton && button !== shiftButton {
            if var config = button.configuration {
                config.baseBackgroundColor = keyBg
                config.baseForegroundColor = config.image == nil ? keyFg : tint
                button.configuration = config
            }
        }
        syncModifierButtons()
    }

    private func configureUI() {
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBorder)

        contentBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentBar)

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.isScrollEnabled = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentBar.addSubview(scrollView)
        let toolbarPan = UIPanGestureRecognizer(target: self, action: #selector(handleToolbarPan(_:)))
        toolbarPan.maximumNumberOfTouches = 1
        toolbarPan.cancelsTouchesInView = true
        toolbarPan.delegate = toolbarPanDelegate
        scrollView.addGestureRecognizer(toolbarPan)

        keysStack.axis = .horizontal
        keysStack.alignment = .center
        keysStack.spacing = 6
        keysStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(keysStack)

        divider.translatesAutoresizingMaskIntoConstraints = false
        contentBar.addSubview(divider)

        pinnedStack.axis = .horizontal
        pinnedStack.alignment = .center
        pinnedStack.spacing = 6
        pinnedStack.translatesAutoresizingMaskIntoConstraints = false
        contentBar.addSubview(pinnedStack)

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 0.5),

            contentBar.topAnchor.constraint(equalTo: topAnchor),
            contentBar.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            contentBar.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            contentBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentBar.heightAnchor.constraint(equalToConstant: Self.barHeight),

            scrollView.topAnchor.constraint(equalTo: contentBar.topAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: contentBar.bottomAnchor, constant: -4),
            scrollView.leadingAnchor.constraint(equalTo: contentBar.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: divider.leadingAnchor, constant: -6),

            keysStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            keysStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            keysStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            keysStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -4),
            keysStack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),

            divider.widthAnchor.constraint(equalToConstant: 0.5),
            divider.topAnchor.constraint(equalTo: contentBar.topAnchor, constant: 10),
            divider.bottomAnchor.constraint(equalTo: contentBar.bottomAnchor, constant: -10),
            divider.trailingAnchor.constraint(equalTo: pinnedStack.leadingAnchor, constant: -6),

            pinnedStack.topAnchor.constraint(equalTo: contentBar.topAnchor, constant: 4),
            pinnedStack.bottomAnchor.constraint(equalTo: contentBar.bottomAnchor, constant: -4),
            pinnedStack.trailingAnchor.constraint(equalTo: contentBar.trailingAnchor, constant: -8),
        ])

        buildKeys()
        buildPinnedActions()
    }

    @objc private func handleToolbarPan(_ gesture: UIPanGestureRecognizer) {
        let maxOffset = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        switch gesture.state {
        case .began:
            scrollView.layer.removeAllAnimations()
            toolbarPanStartOffset = scrollView.contentOffset.x
        case .changed:
            let offset = toolbarPanStartOffset - gesture.translation(in: scrollView).x
            scrollView.setContentOffset(
                CGPoint(x: min(max(0, offset), maxOffset), y: 0),
                animated: false
            )
        case .ended, .cancelled:
            let projected = scrollView.contentOffset.x - gesture.velocity(in: scrollView).x * 0.15
            let target = min(max(0, projected), maxOffset)
            UIView.animate(
                withDuration: 0.25,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseOut]
            ) {
                self.scrollView.contentOffset.x = target
            }
        default:
            break
        }
    }

    private func buildKeys() {
        addRepeatableArrowKey("↑", arrow: .up, accessibility: L10n.string(.keyArrowUp))
        addRepeatableArrowKey("↓", arrow: .down, accessibility: L10n.string(.keyArrowDown))
        addRepeatableArrowKey("←", arrow: .left, accessibility: L10n.string(.keyArrowLeft))
        addRepeatableArrowKey("→", arrow: .right, accessibility: L10n.string(.keyArrowRight))

        addDirectKey("ESC", data: Data([0x1B]), minWidth: 40, accessibility: L10n.string(.keyEscape))

        let ctrl = makeKeyButton(title: "CTRL", minWidth: 44, accessibility: L10n.string(.keyControl))
        ctrl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            self.stickyModifiers.tap(.control)
            self.applyStickyModifiersToTerminal()
        }, for: .touchUpInside)
        ctrlButton = ctrl
        keysStack.addArrangedSubview(ctrl)

        let meta = makeKeyButton(title: "ALT", minWidth: 40, accessibility: L10n.string(.keyAltMeta))
        meta.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            self.stickyModifiers.tap(.alt)
            self.applyStickyModifiersToTerminal()
        }, for: .touchUpInside)
        metaButton = meta
        keysStack.addArrangedSubview(meta)

        let shift = makeKeyButton(title: "SHIFT", minWidth: 48, accessibility: L10n.string(.keyShift))
        shift.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            self.stickyModifiers.tap(.shift)
            self.applyStickyModifiersToTerminal()
        }, for: .touchUpInside)
        shiftButton = shift
        keysStack.addArrangedSubview(shift)

        let tabBtn = makeKeyButton(title: "TAB", minWidth: 40, accessibility: L10n.string(.keyTab))
        tabBtn.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            let bytes = self.stickyModifiers.shift.isActive ? Data([0x1B, 0x5B, 0x5A]) : Data([0x09])
            self.stickyModifiers.consumeAfterKeyPress()
            self.applyStickyModifiersToTerminal()
            self.onSendData(bytes)
        }, for: .touchUpInside)
        keysStack.addArrangedSubview(tabBtn)

        addDirectKey("⇧TAB", data: Data([0x1B, 0x5B, 0x5A]), minWidth: 46, accessibility: L10n.string(.keyShiftTab))
        addDirectKey("^C", data: Data([0x03]), minWidth: 38, accessibility: L10n.string(.keyCtrlC))
        addDirectKey("y↵", data: Data("y\r".utf8), minWidth: 34, accessibility: L10n.string(.keyYesEnter))
        addDirectKey("n↵", data: Data("n\r".utf8), minWidth: 34, accessibility: L10n.string(.keyNoEnter))
        addDirectKey(L10n.string(.keyClearShort), data: Data([0x0C]), minWidth: 50, accessibility: L10n.string(.keyClear))
        addDirectKey("~", data: Data("~".utf8), minWidth: 34, accessibility: L10n.string(.keyTilde))
        addDirectKey("|", data: Data("|".utf8), minWidth: 34, accessibility: L10n.string(.keyPipe))
        addDirectKey("/", data: Data("/".utf8), minWidth: 34, accessibility: L10n.string(.keySlash))
        addDirectKey("-", data: Data("-".utf8), minWidth: 34, accessibility: L10n.string(.keyHyphen))
    }

    private func buildPinnedActions() {
        let add = makeIconButton(systemName: "plus", accessibility: L10n.string(.attachFiles))
        add.menu = attachmentMenu
        add.showsMenuAsPrimaryAction = true
        pinnedStack.addArrangedSubview(add)
        let paste = makeIconButton(systemName: "doc.on.clipboard", accessibility: L10n.string(.keyPaste))
        paste.addAction(UIAction { [weak self] _ in
            UIDevice.current.playInputClick()
            self?.clearModifiers()
            self?.onPaste()
        }, for: .touchUpInside)
        pinnedStack.addArrangedSubview(paste)

        let dismiss = makeIconButton(systemName: "keyboard.chevron.compact.down", accessibility: L10n.string(.terminalHideKeyboard))
        dismiss.addAction(UIAction { [weak self] _ in
            UIDevice.current.playInputClick()
            self?.onDismissKeyboard()
        }, for: .touchUpInside)
        pinnedStack.addArrangedSubview(dismiss)
    }

    private func addDirectKey(_ title: String, data: Data, minWidth: CGFloat, accessibility: String) {
        let button = makeKeyButton(title: title, minWidth: minWidth, accessibility: accessibility)
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            self.clearModifiers()
            self.onSendData(data)
        }, for: .touchUpInside)
        keysStack.addArrangedSubview(button)
    }

    private func addRepeatableArrowKey(_ title: String, arrow: TerminalInputEncoder.ArrowKey, accessibility: String) {
        let button = makeKeyButton(title: title, minWidth: 34, accessibility: accessibility)
        button.addAction(UIAction { [weak self] _ in
            self?.startArrowRepeat(arrow)
        }, for: .touchDown)
        let stop = UIAction { [weak self] _ in self?.stopArrowRepeat() }
        button.addAction(stop, for: .touchUpInside)
        button.addAction(stop, for: .touchUpOutside)
        button.addAction(stop, for: .touchCancel)
        keysStack.addArrangedSubview(button)
    }

    private func startArrowRepeat(_ arrow: TerminalInputEncoder.ArrowKey) {
        stopArrowRepeat()
        sendArrowOnce(arrow)
        repeatTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled {
                self?.sendArrowOnce(arrow)
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func stopArrowRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
    }

    private func sendArrowOnce(_ arrow: TerminalInputEncoder.ArrowKey) {
        UIDevice.current.playInputClick()
        let control = stickyModifiers.control.isActive || (terminalView?.controlModifier ?? false)
        let meta = stickyModifiers.alt.isActive || (terminalView?.metaModifier ?? false)
        stickyModifiers.consumeAfterKeyPress()
        applyStickyModifiersToTerminal()
        onSendData(TerminalInputEncoder.encodeArrow(arrow, control: control, meta: meta))
    }

    private func clearModifiers() {
        stickyModifiers.clearAll()
        applyStickyModifiersToTerminal()
    }

    private func applyStickyModifiersToTerminal() {
        terminalView?.controlModifier = stickyModifiers.control.isActive
        terminalView?.metaModifier = stickyModifiers.alt.isActive
        syncModifierButtons()
    }

    private func observeModifierResets() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleModifierReset),
            name: .terminalViewControlModifierReset,
            object: terminalView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleModifierReset),
            name: .terminalViewMetaModifierReset,
            object: terminalView
        )
    }

    @objc private func handleModifierReset() {
        stickyModifiers.syncExternalReset(
            controlActive: terminalView?.controlModifier ?? false,
            altActive: terminalView?.metaModifier ?? false
        )
        // Re-assert locked modifiers so SwiftTerm stays armed for consecutive chords.
        if stickyModifiers.control == .locked {
            terminalView?.controlModifier = true
        }
        if stickyModifiers.alt == .locked {
            terminalView?.metaModifier = true
        }
        syncModifierButtons()
    }

    func syncModifierButtons() {
        updateModifierStyle(ctrlButton, baseTitle: "CTRL", level: stickyModifiers.control)
        updateModifierStyle(metaButton, baseTitle: "ALT", level: stickyModifiers.alt)
        updateModifierStyle(shiftButton, baseTitle: "SHIFT", level: stickyModifiers.shift)
    }

    private func updateModifierStyle(_ button: UIButton?, baseTitle: String, level: TerminalStickyModifierLevel) {
        guard let button else { return }
        let theme = currentTheme()
        var config = button.configuration ?? UIButton.Configuration.filled()
        let active = level.isActive
        let displayTitle = level == .locked ? "\(baseTitle)●" : baseTitle
        var titleAttr = AttributedString(displayTitle)
        titleAttr.font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        config.attributedTitle = titleAttr
        config.baseBackgroundColor = active ? theme.controlTint : theme.surfaceBackground.platformColor
        config.baseForegroundColor = active ? theme.labelOnAccent : theme.foreground.platformColor
        config.background.strokeColor = level == .locked ? theme.foreground.platformColor : .clear
        config.background.strokeWidth = level == .locked ? 1.5 : 0
        button.configuration = config
        button.isSelected = active
    }

    private func makeKeyButton(title: String, minWidth: CGFloat, accessibility: String) -> UIButton {
        let theme = currentTheme()
        var config = UIButton.Configuration.filled()
        config.buttonSize = .mini
        config.baseBackgroundColor = theme.surfaceBackground.platformColor
        config.baseForegroundColor = theme.foreground.platformColor
        config.cornerStyle = .fixed
        config.background.cornerRadius = 9
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 7, bottom: 6, trailing: 7)
        config.titleLineBreakMode = .byClipping
        var titleAttr = AttributedString(title)
        titleAttr.font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        config.attributedTitle = titleAttr

        let button = UIButton(configuration: config)
        button.accessibilityLabel = accessibility
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        allKeyButtons.append(button)
        return button
    }

    private func makeIconButton(systemName: String, accessibility: String) -> UIButton {
        let theme = currentTheme()
        var config = UIButton.Configuration.filled()
        config.buttonSize = .mini
        config.baseBackgroundColor = theme.surfaceBackground.platformColor
        config.cornerStyle = .fixed
        config.background.cornerRadius = 9
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        config.baseForegroundColor = theme.controlTint
        config.image = UIImage(systemName: systemName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))

        let button = UIButton(configuration: config)
        button.accessibilityLabel = accessibility
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 38).isActive = true
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        allKeyButtons.append(button)
        return button
    }
}

@MainActor
private final class ToolbarPanGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard let view = pan.view else { return true }
        let velocity = pan.velocity(in: view)
        return abs(velocity.x) > abs(velocity.y)
    }
}
