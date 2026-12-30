import AppKit
import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

@MainActor
enum MacAppIconManager {
    static func apply(_ choice: AppIconChoice) {
        if choice == .classic {
            NSApp.applicationIconImage = nil
        } else if let image = NSImage(named: choice.macOSDockAssetName) {
            NSApp.applicationIconImage = image
        }
    }
}

/// No view identity changes: changing preferences must never detach a terminal.
struct AppPreferences: ViewModifier {
    var transparentTitlebar = false
    @AppStorage("app.appearance") private var appearance = "system"
    @AppStorage(LocalizationStore.storageKey) private var language = AppLanguage.defaultLanguage.rawValue
    @AppStorage(AppIconChoice.storageKey) private var appIconRaw = AppIconChoice.classic.rawValue
    private var colorScheme: ColorScheme? {
        switch appearance { case "light": .light; case "dark": .dark; default: nil }
    }
    func body(content: Content) -> some View {
        AppThemedContent(transparentTitlebar: transparentTitlebar) {
            content
        }
        .environment(\.locale, Locale(identifier: language))
        .preferredColorScheme(colorScheme)
        .onChange(of: appearance, initial: true) { _, value in
            NSApp.appearance = value == "dark" ? NSAppearance(named: .darkAqua) : value == "light" ? NSAppearance(named: .aqua) : nil
        }
        .onChange(of: language, initial: true) { _, value in
            L10n.setLanguage(value)
            // App-scoped; standard AppKit menu localization is loaded on launch.
            UserDefaults.standard.set([value], forKey: "AppleLanguages")
        }
        .onChange(of: appIconRaw, initial: true) { _, value in
            MacAppIconManager.apply(AppIconChoice.resolve(value))
        }
    }
}

private struct AppThemedContent<Content: View>: View {
    let transparentTitlebar: Bool
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("app.appearance") private var appearance = "system"
    @AppStorage(LightTerminalThemePreset.storageKey) private var lightThemeRaw = LightTerminalThemePreset.standard.rawValue
    @AppStorage(DarkTerminalThemePreset.storageKey) private var darkThemeRaw = DarkTerminalThemePreset.standard.rawValue

    private var isDark: Bool {
        switch appearance {
        case "dark": return true
        case "light": return false
        default: return colorScheme == .dark
        }
    }

    @AppStorage("terminal.theme.revision") private var paletteRevision = 0

    private var activeTheme: TerminalTheme {
        _ = paletteRevision
        return TerminalTheme.resolved(
            isDark: isDark,
            lightPreset: LightTerminalThemePreset.resolve(lightThemeRaw),
            darkPreset: DarkTerminalThemePreset.resolve(darkThemeRaw)
        )
    }

    var body: some View {
        content
            .environment(\.terminalTheme, activeTheme)
            .tint(WorkspaceChrome.focus(for: activeTheme))
            .groupBoxStyle(ThemedGroupBoxStyle(theme: activeTheme))
            .background {
                ThemedWindowBackgroundBridge(
                    backgroundColor: activeTheme.background.platformColor,
                    transparentTitlebar: transparentTitlebar
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .background {
                WindowScrollbarAppearanceBridge()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct ThemedGroupBoxStyle: GroupBoxStyle {
    let theme: TerminalTheme

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            configuration.label
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WorkspaceChrome.foreground(for: theme).opacity(0.90))
            configuration.content
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    WorkspaceChrome.surface(for: theme),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(WorkspaceChrome.border(for: theme), lineWidth: 0.75)
                }
        }
    }
}

struct ThemedCanvasBackground: ViewModifier {
    @Environment(\.terminalTheme) private var terminalTheme

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(WorkspaceChrome.canvas(for: terminalTheme).ignoresSafeArea())
    }
}

struct ThemedGroupedForm: ViewModifier {
    @Environment(\.terminalTheme) private var terminalTheme

    func body(content: Content) -> some View {
        content
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(WorkspaceChrome.canvas(for: terminalTheme).ignoresSafeArea())
    }
}

extension View {
    func themedCanvasBackground() -> some View {
        modifier(ThemedCanvasBackground())
    }

    func themedGroupedForm() -> some View {
        modifier(ThemedGroupedForm())
    }
}

private struct ThemedWindowBackgroundBridge: NSViewRepresentable {
    let backgroundColor: NSColor
    let transparentTitlebar: Bool

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.windowBackgroundColor = backgroundColor
        view.transparentTitlebar = transparentTitlebar
        return view
    }

    func updateNSView(_ view: BridgeView, context: Context) {
        view.windowBackgroundColor = backgroundColor
        view.transparentTitlebar = transparentTitlebar
        view.apply()
    }

    final class BridgeView: NSView {
        var windowBackgroundColor: NSColor = .windowBackgroundColor
        var transparentTitlebar = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            DispatchQueue.main.async { [weak self] in
                self?.apply()
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            apply()
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let window else { return }
            if window.backgroundColor != windowBackgroundColor {
                window.backgroundColor = windowBackgroundColor
            }
            if transparentTitlebar && !window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = true
            }
        }
    }
}

struct AppSettingsView: View {
    private static let contentWidth: CGFloat = 680

    let settingsContext: WorkspaceSettingsContext
    @Environment(\.openWindow) private var openWindow
    @State private var pairing = false
    private enum SettingsTab: Hashable {
        case general, workspace, terminal, connect, about

        var contentHeight: CGFloat {
            switch self {
            case .general: 472
            case .workspace: 620
            case .terminal: 560
            case .connect: 590
            case .about: 484
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var selectedTab: SettingsTab = .general
    @State private var editingPalette = false
    @AppStorage("terminal.theme.revision") private var paletteRevision = 0
    @State private var previewDarkOverride: Bool?
    @AppStorage("app.appearance") private var appearance = "system"
    @AppStorage(LocalizationStore.storageKey) private var language = AppLanguage.defaultLanguage.rawValue
    @AppStorage(AppIconChoice.storageKey) private var appIconRaw = AppIconChoice.classic.rawValue
    @AppStorage("workspace.compactSidebar") private var compactSidebar = false
    @AppStorage("terminal.fontSize") private var fontSize = 13.0
    @AppStorage(LightTerminalThemePreset.storageKey) private var lightThemeRaw = LightTerminalThemePreset.standard.rawValue
    @AppStorage(DarkTerminalThemePreset.storageKey) private var darkThemeRaw = DarkTerminalThemePreset.standard.rawValue
    @AppStorage("workspace.promptNewTab") private var promptNewTab = true
    @AppStorage("workspace.promptNewWorkspace") private var promptNewWorkspace = false
    @AppStorage(TerminalModel.autoResumeKey("claude")) private var resumeClaude = false
    @AppStorage(TerminalModel.autoResumeKey("codex")) private var resumeCodex = false
    @AppStorage(TerminalModel.autoResumeKey("agy")) private var resumeAgy = false
    @AppStorage(LocalSessionQuitPolicy.storageKey) private var quitPolicyRaw = LocalSessionQuitPolicy.keepAlive.rawValue

    private var selectedQuitPolicy: LocalSessionQuitPolicy {
        LocalSessionQuitPolicy.resolve(quitPolicyRaw)
    }

    private var selectedAppIcon: AppIconChoice {
        AppIconChoice.resolve(appIconRaw)
    }

    private var selectedLightTheme: LightTerminalThemePreset {
        LightTerminalThemePreset.resolve(lightThemeRaw)
    }

    private var selectedDarkTheme: DarkTerminalThemePreset {
        DarkTerminalThemePreset.resolve(darkThemeRaw)
    }

    private var previewIsDark: Bool {
        previewDarkOverride ?? terminalTheme.isDark
    }

    private var previewTheme: TerminalTheme {
        _ = paletteRevision
        return TerminalTheme.resolved(
            isDark: previewIsDark,
            lightPreset: selectedLightTheme,
            darkPreset: selectedDarkTheme
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(L10n.string(.settingsTabGeneral), systemImage: "gearshape", value: SettingsTab.general) {
                Form {
                    Section(L10n.string(.settingsGeneralAppearanceSection)) {
                        Picker(L10n.string(.settingsGeneralAppearanceMode), selection: $appearance) {
                            Text(L10n.string(.settingsGeneralAppearanceSystem)).tag("system")
                            Text(L10n.string(.settingsGeneralAppearanceLight)).tag("light")
                            Text(L10n.string(.settingsGeneralAppearanceDark)).tag("dark")
                        }.pickerStyle(.segmented)

                        AppIconPickerGroup(
                            selected: selectedAppIcon,
                            onSelect: { choice in
                                appIconRaw = choice.rawValue
                                MacAppIconManager.apply(choice)
                            }
                        )
                    }
                    Section(L10n.string(.settingsGeneralLanguageSection)) {
                        Picker(L10n.string(.settingsGeneralLanguageApp), selection: $language) {
                            ForEach(AppLanguage.allCases, id: \.rawValue) { option in
                                Text(verbatim: option.nativeDisplayName).tag(option.rawValue)
                            }
                        }
                        Text(L10n.string(.settingsGeneralLanguageHint))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .themedGroupedForm()
                .scrollIndicators(.never, axes: .vertical)
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: Self.contentWidth, height: SettingsTab.general.contentHeight)
            }
            Tab(L10n.string(.settingsTabWorkspace), systemImage: "rectangle.3.group", value: SettingsTab.workspace) {
                Form {
                    Section(L10n.string(.settingsWorkspaceSidebarSection)) { Toggle(L10n.string(.settingsWorkspaceCompactSidebar), isOn: $compactSidebar) }
                    Section(L10n.string(.settingsWorkspaceNewSection)) {
                        Toggle(L10n.string(.settingsWorkspacePromptNewTab), isOn: $promptNewTab)
                        Toggle(L10n.string(.settingsWorkspacePromptNewWorkspace), isOn: $promptNewWorkspace)
                    }
                    Section(L10n.string(.settingsWorkspaceQuitSection)) {
                        Picker(
                            L10n.string(.settingsWorkspaceQuitPolicy),
                            selection: Binding(
                                get: { selectedQuitPolicy },
                                set: { quitPolicyRaw = $0.rawValue }
                            )
                        ) {
                            ForEach(LocalSessionQuitPolicy.allCases) { policy in
                                Text(L10n.string(policy.titleKey)).tag(policy)
                            }
                        }
                        Text(L10n.string(selectedQuitPolicy.detailKey))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(L10n.string(.settingsWorkspaceQuitSharingNote))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Section(L10n.string(.autoResumeLocal)) {
                        Toggle("Claude Code", isOn: $resumeClaude)
                        Toggle("Codex", isOn: $resumeCodex)
                        Toggle("Antigravity", isOn: $resumeAgy)
                    }
                    RelaySettingsSection(settingsContext: settingsContext)
                }
                .themedGroupedForm()
                .scrollIndicators(.automatic, axes: .vertical)
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: Self.contentWidth, height: SettingsTab.workspace.contentHeight)
            }
            Tab(L10n.string(.settingsTabTerminal), systemImage: "terminal", value: SettingsTab.terminal) {
                Form {
                    Section(L10n.string(.settingsTerminalPaletteSection)) {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Picker("", selection: Binding(get: { previewIsDark }, set: { previewDarkOverride = $0 })) {
                                    Text(L10n.string(.settingsTerminalPaletteLight)).tag(false)
                                    Text(L10n.string(.settingsTerminalPaletteDark)).tag(true)
                                }.pickerStyle(.segmented).labelsHidden()
                                Button(L10n.string(.paletteEdit)) { editingPalette = true }
                            }
                            .sheet(isPresented: $editingPalette) {
                                PaletteEditor(theme: previewTheme) { value in
                                    UserDefaults.standard.set(value, forKey: TerminalTheme.customKey(previewIsDark))
                                    if previewIsDark { darkThemeRaw = DarkTerminalThemePreset.custom.rawValue }
                                    else { lightThemeRaw = LightTerminalThemePreset.custom.rawValue }
                                    paletteRevision &+= 1
                                }
                            }
                            if !previewIsDark {
                                TerminalPalettePickerGroup(
                                    title: L10n.string(.settingsTerminalPaletteLight),
                                    subtitle: selectedLightTheme.detailLocalizationKey == .settingsTerminalPaletteLight
                                        ? selectedLightTheme.localizedTitle : selectedLightTheme.localizedDetail,
                                    presets: LightTerminalThemePreset.allCases,
                                    selected: selectedLightTheme,
                                    themeProvider: { TerminalTheme.light(preset: $0) },
                                    titleProvider: { $0.localizedTitle },
                                    onSelect: { preset in
                                        lightThemeRaw = preset.rawValue
                                        previewDarkOverride = false
                                    }
                                )
                            } else {
                                TerminalPalettePickerGroup(
                                    title: L10n.string(.settingsTerminalPaletteDark),
                                    subtitle: selectedDarkTheme.detailLocalizationKey == .settingsTerminalPaletteDark
                                        ? selectedDarkTheme.localizedTitle : selectedDarkTheme.localizedDetail,
                                    presets: DarkTerminalThemePreset.allCases,
                                    selected: selectedDarkTheme,
                                    themeProvider: { TerminalTheme.dark(preset: $0) },
                                    titleProvider: { $0.localizedTitle },
                                    onSelect: { preset in
                                        darkThemeRaw = preset.rawValue
                                        previewDarkOverride = true
                                    }
                                )
                            }
                            TerminalThemePreviewCard(
                                theme: previewTheme,
                                fontSize: fontSize,
                                badgeTitle: previewIsDark ? selectedDarkTheme.localizedTitle : selectedLightTheme.localizedTitle
                            )
                        }
                        .padding(.vertical, 4)
                    }
                    Section(L10n.string(.settingsTerminalTextSection)) {
                        HStack {
                            Slider(value: $fontSize, in: 10...24, step: 1) { Text(L10n.string(.settingsTerminalFontSize)) }
                            Text(L10n.string(.settingsTerminalFontSizePt, Int64(fontSize))).monospacedDigit().frame(width: 48)
                        }
                        HStack {
                            Button(L10n.string(.settingsTerminalResetFontSize)) { fontSize = 13 }
                            Spacer()
                            Text(L10n.string(.settingsTerminalAppearanceHint))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .themedGroupedForm()
                .scrollIndicators(.never, axes: .vertical)
                .frame(width: Self.contentWidth, height: SettingsTab.terminal.contentHeight)
                .onChange(of: colorScheme) { _, _ in
                    previewDarkOverride = nil
                }
            }
            Tab(L10n.string(.settingsTabConnect), systemImage: "network", value: SettingsTab.connect) {
                HostConnectionsView(
                    model: settingsContext.model,
                    onPair: { pairing = true },
                    embedded: true,
                    onOpenHost: { hostID in
                        if !settingsContext.focusWorkspace(hostID: hostID) {
                            openWindow(id: "workspace")
                            NSApp.activate()
                        }
                    }
                )
                    .scrollIndicators(.never, axes: .vertical)
                    .frame(width: Self.contentWidth, height: SettingsTab.connect.contentHeight)
            }
            Tab(L10n.string(.settingsTabAbout), systemImage: "info.circle", value: SettingsTab.about) {
                VStack(spacing: 0) {
                    Form {
                        Section(L10n.string(.settingsAboutShortcutsSection)) {
                            LabeledContent(L10n.string(.menuNewTerminal), value: CommandRegistry.shared.binding(.newTerminal)?.label ?? "—")
                            LabeledContent(L10n.string(.menuNewTab), value: CommandRegistry.shared.binding(.newTab)?.label ?? "—")
                            LabeledContent(L10n.string(.menuNewWindow), value: "⇧⌘N")
                            LabeledContent(L10n.string(.commonSettings), value: "⌘,")
                        }
                        Section {
                            LabeledContent(L10n.string(.settingsAboutIOSApp)) {
                                Link(destination: AppMetadata.appStoreURL) {
                                    HStack(spacing: 4) {
                                        Text(verbatim: "App Store")
                                        Image(systemName: "arrow.up.right")
                                            .font(.caption.weight(.medium))
                                    }
                                }
                                .foregroundStyle(WorkspaceChrome.focus(for: terminalTheme))
                                .help(L10n.string(.settingsAboutIOSAppDetail))
                                .accessibilityIdentifier("about-ios-app-link")
                            }
                            LabeledContent(L10n.string(.settingsAboutTelegram)) {
                                Link(destination: AppMetadata.telegramURL) {
                                    HStack(spacing: 4) {
                                        Text(verbatim: AppMetadata.telegramHandle)
                                        Image(systemName: "arrow.up.right")
                                            .font(.caption.weight(.medium))
                                    }
                                }
                                .foregroundStyle(WorkspaceChrome.focus(for: terminalTheme))
                                .help(L10n.string(.settingsAboutTelegramDetail))
                            }
                        } header: {
                            Text(verbatim: "Tentacle")
                        }
                    }
                    .themedGroupedForm()
                    .scrollIndicators(.never, axes: .vertical)
                    .scrollBounceBehavior(.basedOnSize)

                    Text(L10n.string(.settingsAboutVersionFooterFormat, AppMetadata.currentBundleVersion()))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                        .accessibilityIdentifier("app-version-footer")
                }
                .themedCanvasBackground()
                .frame(width: Self.contentWidth, height: SettingsTab.about.contentHeight)
            }
        }
        .scrollIndicators(.never, axes: .vertical)
        .themedCanvasBackground()
        .toolbarBackground(WorkspaceChrome.canvas(for: terminalTheme), for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .frame(width: Self.contentWidth, height: selectedTab.contentHeight)
            .sheet(isPresented: $pairing) {
                DirectConnectionView(model: settingsContext.model).modifier(AppPreferences())
            }
            .onAppear { selectedTab = .general }
    }
}

struct HostLabelText: View {
    let connection: HostConnection?
    var body: some View {
        if let connection {
            Text(connection.localizedDisplayLabel)
        } else {
            Text(L10n.string(.hostChooseMac))
        }
    }
}

private struct TerminalPalettePickerGroup<Preset: Identifiable & Equatable>: View {
    let title: String
    let subtitle: String
    let presets: [Preset]
    let selected: Preset
    let themeProvider: (Preset) -> TerminalTheme
    let titleProvider: (Preset) -> String
    let onSelect: (Preset) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 5)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(presets) { preset in
                    let theme = themeProvider(preset)
                    let isSelected = preset == selected
                    TerminalPaletteCard(
                        title: titleProvider(preset),
                        theme: theme,
                        isSelected: isSelected,
                        action: { onSelect(preset) }
                    )
                }
            }
        }
    }
}

private struct TerminalPaletteCard: View {
    @Environment(\.terminalTheme) private var activeTheme
    @State private var hovered = false
    let title: String
    let theme: TerminalTheme
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Capsule()
                                .fill(theme.ansi[2].swiftUIColor)
                                .frame(width: 14, height: 3)
                            Capsule()
                                .fill(theme.foreground.swiftUIColor.opacity(0.85))
                                .frame(width: 28, height: 3)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 4) {
                            Capsule()
                                .fill(theme.ansi[4].swiftUIColor)
                                .frame(width: 18, height: 3)
                            Capsule()
                                .fill(theme.ansi[3].swiftUIColor)
                                .frame(width: 16, height: 3)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 3) {
                            ForEach(Array(theme.previewSwatches.enumerated()), id: \.offset) { _, swatch in
                                Circle()
                                    .fill(swatch.swiftUIColor)
                                    .frame(width: 6, height: 6)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 2)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.background.swiftUIColor)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isSelected
                                    ? theme.accent.swiftUIColor
                                    : activeTheme.foreground.swiftUIColor.opacity(hovered ? 0.28 : 0.14),
                                lineWidth: isSelected ? 2 : 0.8
                            )
                    }

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.background.swiftUIColor, theme.accent.swiftUIColor)
                            .offset(x: -5, y: 5)
                    }
                }

                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(
                        isSelected
                            ? WorkspaceChrome.foreground(for: activeTheme)
                            : WorkspaceChrome.foreground(for: activeTheme).opacity(0.68)
                    )
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct TerminalThemePreviewCard: View {
    let theme: TerminalTheme
    let fontSize: Double
    let badgeTitle: String

    private var clampedPreviewSize: CGFloat {
        CGFloat(min(15, max(10.5, fontSize)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("~/tentacle")
                    .foregroundStyle(theme.ansi[4].swiftUIColor)
                Text("git:(main)")
                    .foregroundStyle(theme.ansi[2].swiftUIColor)
                Text("$ swift test")
                    .foregroundStyle(theme.foreground.swiftUIColor)
                Spacer()
                Text(badgeTitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(theme.foreground.swiftUIColor.opacity(0.72))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.foreground.swiftUIColor.opacity(0.08), in: Capsule())
            }
            HStack(spacing: 6) {
                Text("✓")
                    .foregroundStyle(theme.ansi[2].swiftUIColor)
                Text("All tests passed")
                    .foregroundStyle(theme.foreground.swiftUIColor)
                Text("(0.42s)")
                    .foregroundStyle(theme.ansi[8].swiftUIColor)
                Text("·")
                    .foregroundStyle(theme.ansi[8].swiftUIColor)
                Text("0 warnings")
                    .foregroundStyle(theme.ansi[3].swiftUIColor)
                RoundedRectangle(cornerRadius: 1)
                    .fill(theme.caret.swiftUIColor)
                    .frame(width: 6, height: clampedPreviewSize * 1.15)
            }
        }
        .font(.system(size: clampedPreviewSize, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.foreground.swiftUIColor.opacity(0.14), lineWidth: 0.75)
        }
    }
}

private struct RelaySettingsSection: View {
    let settingsContext: WorkspaceSettingsContext

    @State private var settings = RelaySettings()
    @State private var hooks: [AgentHookStatus] = []
    @State private var loading = false
    @State private var busyAgent: String?
    @State private var errorMessage: String?

    private var targetConnection: HostConnection? {
        settingsContext.model.selectedConnection ?? settingsContext.model.connections.first(where: \.isLocal)
    }

    var body: some View {
        Section(L10n.string(.relaySettingsTitle)) {
            Picker(L10n.string(.relaySettingsTitle), selection: Binding(
                get: { settings.policy },
                set: { newPolicy in
                    var updated = settings
                    updated.policy = newPolicy
                    settings = updated
                    saveSettings(updated)
                }
            )) {
                Text(L10n.string(.relayPolicyAuto)).tag(RelayPolicy.workspaceAuto)
                Text(L10n.string(.relayPolicyConfirm)).tag(RelayPolicy.workspaceConfirm)
                Text(L10n.string(.relayPolicyOff)).tag(RelayPolicy.off)
            }
            .disabled(targetConnection == nil || loading)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .task(id: targetConnection?.id) {
            await loadRelayState()
        }

        if !hooks.isEmpty {
            Section(L10n.string(.relayHooksTitle)) {
                ForEach(hooks.filter(\.supportsHook)) { hook in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TerminalAgent(rawIdentifier: hook.agent)?.displayName ?? hook.agent.capitalized)
                                .font(.body)
                            Text(L10n.string(hook.globalInstalled ? .relayHooksInstalled : .relayHooksNotInstalled))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.string(hook.globalInstalled ? .relayHooksUninstall : .relayHooksInstall)) {
                            toggleHook(agent: hook.agent, install: !hook.globalInstalled)
                        }
                        .controlSize(.small)
                        .disabled(busyAgent != nil)
                    }
                }
            }
        }
    }

    private func loadRelayState() async {
        guard let connection = targetConnection else { return }
        loading = true
        defer { loading = false }
        let client = HostClient(connection: connection)
        do {
            async let fetchedSettings = client.relaySettings()
            async let fetchedHooks = client.relayHooksStatus()
            settings = try await fetchedSettings
            hooks = try await fetchedHooks
            errorMessage = nil
        } catch {
            // Older hosts without sessionRelay capability keep default display silently.
        }
    }

    private func saveSettings(_ next: RelaySettings) {
        guard let connection = targetConnection else { return }
        Task {
            do {
                settings = try await HostClient(connection: connection).updateRelaySettings(next)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func toggleHook(agent: String, install: Bool) {
        guard let connection = targetConnection else { return }
        busyAgent = agent
        Task {
            defer { busyAgent = nil }
            do {
                hooks = try await HostClient(connection: connection).installRelayHook(agent: agent, install: install)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct AppIconPickerGroup: View {
    @Environment(\.terminalTheme) private var activeTheme
    let selected: AppIconChoice
    let onSelect: (AppIconChoice) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 5)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.string(.settingsGeneralIconTitle))
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(selected.localizedDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(AppIconChoice.allCases) { choice in
                    AppIconOptionCard(
                        choice: choice,
                        isSelected: choice == selected,
                        action: { onSelect(choice) }
                    )
                }
            }

            Text(L10n.string(.settingsGeneralIconMacOSHint))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct AppIconOptionCard: View {
    @Environment(\.terminalTheme) private var activeTheme
    @State private var hovered = false
    let choice: AppIconChoice
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Image(choice.previewAssetName)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(width: 50, height: 50)
                        .shadow(color: .black.opacity(activeTheme.isDark ? 0.42 : 0.16), radius: 5, y: 2)
                        .padding(.top, 2)

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(activeTheme.accent.swiftUIColor, activeTheme.background.swiftUIColor)
                            .offset(x: 6, y: -2)
                    }
                }

                Text(choice.localizedTitle)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? activeTheme.foreground.swiftUIColor : activeTheme.foreground.swiftUIColor.opacity(0.82))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            .background(
                isSelected
                    ? activeTheme.accent.swiftUIColor.opacity(activeTheme.isDark ? 0.16 : 0.10)
                    : activeTheme.foreground.swiftUIColor.opacity(hovered ? 0.06 : 0.03),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? activeTheme.accent.swiftUIColor
                            : activeTheme.foreground.swiftUIColor.opacity(hovered ? 0.24 : 0.12),
                        lineWidth: isSelected ? 1.8 : 0.8
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(choice.localizedDetail)
        .accessibilityLabel(choice.localizedTitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("app-icon-option-\(choice.rawValue)")
    }
}
