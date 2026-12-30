import Foundation
import Observation

/// Supported application languages.
public enum AppLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case korean = "ko"
    case german = "de"
    case french = "fr"
    case spanish = "es"
    case brazilianPortuguese = "pt-BR"

    public static let defaultLanguage: AppLanguage = .english

    /// Endonym displayed in language pickers regardless of the active UI language.
    public var nativeDisplayName: String {
        switch self {
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .german: "Deutsch"
        case .french: "Français"
        case .spanish: "Español"
        case .brazilianPortuguese: "Português (Brasil)"
        }
    }

    /// Matches a BCP-47 or Apple locale identifier to a supported language, or `nil` if unsupported.
    public static func matched(_ identifier: String?) -> AppLanguage? {
        guard let identifier, !identifier.isEmpty else { return nil }
        let normalized = identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty else { return nil }
        if normalized.hasPrefix("en") { return .english }
        if normalized.hasPrefix("ja") { return .japanese }
        if normalized.hasPrefix("ko") { return .korean }
        if normalized.hasPrefix("de") { return .german }
        if normalized.hasPrefix("fr") { return .french }
        if normalized.hasPrefix("es") { return .spanish }
        if normalized.hasPrefix("pt") { return .brazilianPortuguese }
        if normalized.hasPrefix("zh") {
            if normalized.contains("hant")
                || normalized.hasPrefix("zh-tw")
                || normalized.hasPrefix("zh-hk")
                || normalized.hasPrefix("zh-mo") {
                return .traditionalChinese
            }
            return .simplifiedChinese
        }
        return nil
    }

    public static func resolve(_ identifier: String?) -> AppLanguage {
        matched(identifier) ?? defaultLanguage
    }

    public static func systemDefault() -> AppLanguage {
        for preferred in Locale.preferredLanguages {
            if let resolved = matched(preferred) {
                return resolved
            }
        }
        return defaultLanguage
    }
}

/// Observable, thread-safe store managing the active app language and `.lproj` bundles.
public final class LocalizationStore: Observable, @unchecked Sendable {
    public static let shared = LocalizationStore()
    public static let storageKey = "app.language"
    public static let didChangeNotification = Notification.Name("tentacle.localization.didChange")

    private let lock = NSLock()
    private let registrar = ObservationRegistrar()
    private var overrideLanguage: AppLanguage?
    private var cachedBundles: [AppLanguage: Bundle] = [:]

    private init() {
        if let saved = UserDefaults.standard.string(forKey: Self.storageKey) {
            overrideLanguage = AppLanguage.resolve(saved)
        }
    }

    public var language: AppLanguage {
        registrar.access(self, keyPath: \.language)
        lock.lock()
        defer { lock.unlock() }
        if let overrideLanguage { return overrideLanguage }
        #if os(macOS)
        return AppLanguage.defaultLanguage
        #else
        return AppLanguage.systemDefault()
        #endif
    }

    public func setLanguage(_ identifier: String?) {
        let resolved = identifier.map { AppLanguage.resolve($0) }
        var changed = false
        registrar.withMutation(of: self, keyPath: \.language) {
            lock.lock()
            changed = overrideLanguage != resolved
            overrideLanguage = resolved
            lock.unlock()
        }
        if changed {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Updates and persists the selected app language for both runtime lookups and next-launch system menus.
    public func selectLanguage(_ language: AppLanguage, defaults: UserDefaults = .standard) {
        defaults.set(language.rawValue, forKey: Self.storageKey)
        defaults.set([language.rawValue], forKey: "AppleLanguages")
        setLanguage(language.rawValue)
    }

    public func bundle(for language: AppLanguage) -> Bundle {
        lock.lock()
        if let cached = cachedBundles[language] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved: Bundle
        if let path = Bundle.module.path(forResource: language.rawValue, ofType: "lproj"),
           let lproj = Bundle(path: path) {
            resolved = lproj
        } else {
            resolved = Bundle.module
        }

        lock.lock()
        cachedBundles[language] = resolved
        lock.unlock()
        return resolved
    }
}

/// Type-safe localization keys backed by `.lproj/Localizable.strings` (`en`, `zh-Hans`, `zh-Hant`, `ja`, `ko`, `de`, `fr`, `es`, `pt-BR`).
public enum L10nKey: String, CaseIterable, Sendable {
    case directNetworkGuide = "direct.network_guide"
    case directWaitingApproval = "direct.waiting_approval"
    case errorRetiredRelayConnection = "error.direct.retired_relay"
    case errorPairingGenerateToken = "error.pairing.generate_token"
    case errorPairingRejected = "error.pairing.rejected"
    case errorPairingExpired = "error.pairing.expired"
    // MARK: - Common
    case commonOk = "common.ok"
    case commonCancel = "common.cancel"
    case commonSave = "common.save"
    case commonCreate = "common.create"
    case commonClose = "common.close"
    case commonDone = "common.done"
    case commonRemove = "common.remove"
    case commonRetry = "common.retry"
    case commonRefresh = "common.refresh"
    case commonOpen = "common.open"
    case commonConnect = "common.connect"
    case commonLater = "common.later"
    case commonApprove = "common.approve"
    case commonReject = "common.reject"
    case commonRevoke = "common.revoke"
    case commonClear = "common.clear"
    case commonSelectAll = "common.select_all"
    case commonRename = "common.rename"
    case commonName = "common.name"
    case activityTitle = "workbench.activityTitle"
    case activityBlocked = "workbench.activityBlocked"
    case activityWorking = "workbench.activityWorking"
    case activityError = "workbench.activityError"
    case activityDone = "workbench.activityDone"
    case activityIdle = "workbench.activityIdle"
    case activityByHost = "workbench.activityByHost"
    case activityByPriority = "workbench.activityByPriority"
    case activityMuted = "workbench.activityMuted"
    case activityUnmute = "workbench.activityUnmute"
    case commandPalette = "workbench.commandPalette"
    case commandSearch = "workbench.commandSearch"
    case paneNext = "workbench.paneNext"
    case panePrevious = "workbench.panePrevious"
    case paneSwap = "workbench.paneSwap"
    case paneRotate = "workbench.paneRotate"
    case paneJoin = "workbench.paneJoin"
    case paneBalance = "workbench.paneBalance"
    case commonTitle = "common.title"
    case commonSettings = "common.settings"
    case commonMoreActions = "common.more_actions"
    case commonAlertTitle = "common.alert.title"
    case commonConnectionNotice = "common.connection_notice"
    case commonEnd = "common.end"
    case commonShare = "common.share"
    case commonCopy = "common.copy"
    case commonCopied = "common.copied"
    // MARK: - Provider
    // MARK: - Host
    case hostLocalPrefix = "host.local_prefix"
    case hostChooseMac = "host.choose_mac"
    case hostChooseHost = "host.choose_host"
    case hostTargetMac = "host.target_mac"
    // MARK: - Menu
    case menuNewWindow = "menu.new_window"
    case menuNewTerminal = "menu.new_terminal"
    case menuNewTab = "menu.new_tab"
    case menuTerminal = "menu.terminal"
    case menuPreviousTerminal = "menu.previous_terminal"
    case menuNextTerminal = "menu.next_terminal"
    case menuSearchTerminal = "menu.search_terminal"
    case menuReconnect = "menu.reconnect"
    case menuHistory = "menu.history"
    case menuCloseTerminal = "menu.close_terminal"
    case menuWorkspace = "menu.workspace"
    case menuToggleCompactSidebar = "menu.toggle_compact_sidebar"
    case menuShowSidebar = "menu.show_sidebar"
    case menuTelegram = "menu.telegram"
    case menuQuitAndCloseTerminals = "menu.quit_and_close_terminals"
    case quitCloseAllConfirmTitle = "quit.close_all.confirm.title"
    case quitCloseAllConfirmMessage = "quit.close_all.confirm.message"
    case quitCloseAllConfirmAction = "quit.close_all.confirm.action"
    // MARK: - Settings
    case settingsTabGeneral = "settings.tab.general"
    case settingsTabWorkspace = "settings.tab.workspace"
    case settingsTabTerminal = "settings.tab.terminal"
    case settingsTabConnect = "settings.tab.connect"
    case settingsTabAbout = "settings.tab.about"
    case settingsGeneralAppearanceSection = "settings.general.appearance.section"
    case settingsGeneralAppearanceMode = "settings.general.appearance.mode"
    case settingsGeneralAppearanceSystem = "settings.general.appearance.system"
    case settingsGeneralAppearanceLight = "settings.general.appearance.light"
    case settingsGeneralAppearanceDark = "settings.general.appearance.dark"
    case settingsGeneralIconTitle = "settings.general.icon.title"
    case settingsGeneralIconTitanium = "settings.general.icon.titanium"
    case settingsGeneralIconTitaniumDetail = "settings.general.icon.titanium.detail"
    case settingsGeneralIconLiquidGlass = "settings.general.icon.liquid_glass"
    case settingsGeneralIconLiquidGlassDetail = "settings.general.icon.liquid_glass.detail"
    case settingsGeneralIconIndieCraft = "settings.general.icon.indie_craft"
    case settingsGeneralIconIndieCraftDetail = "settings.general.icon.indie_craft.detail"
    case settingsGeneralIconForestSignal = "settings.general.icon.forest_signal"
    case settingsGeneralIconForestSignalDetail = "settings.general.icon.forest_signal.detail"
    case settingsGeneralIconClassic = "settings.general.icon.classic"
    case settingsGeneralIconClassicDetail = "settings.general.icon.classic.detail"
    case settingsGeneralIconMacOSHint = "settings.general.icon.macos_hint"
    case settingsGeneralIconSwitchFailed = "settings.general.icon.switch_failed"
    case settingsGeneralLanguageSection = "settings.general.language.section"
    case settingsGeneralLanguageApp = "settings.general.language.app"
    case settingsGeneralLanguageHint = "settings.general.language.hint"
    case settingsWorkspaceSidebarSection = "settings.workspace.sidebar.section"
    case settingsWorkspaceCompactSidebar = "settings.workspace.sidebar.compact"
    case settingsWorkspaceNewSection = "settings.workspace.new.section"
    case settingsWorkspacePromptNewTab = "settings.workspace.new.prompt_tab"
    case settingsWorkspacePromptNewWorkspace = "settings.workspace.new.prompt_workspace"
    case settingsWorkspaceQuitSection = "settings.workspace.quit.section"
    case settingsWorkspaceQuitPolicy = "settings.workspace.quit.policy"
    case settingsWorkspaceQuitKeepAlive = "settings.workspace.quit.keep_alive"
    case settingsWorkspaceQuitKeepAliveDetail = "settings.workspace.quit.keep_alive.detail"
    case settingsWorkspaceQuitPreserveHistory = "settings.workspace.quit.preserve_history"
    case settingsWorkspaceQuitPreserveHistoryDetail = "settings.workspace.quit.preserve_history.detail"
    case settingsWorkspaceQuitCloseAll = "settings.workspace.quit.close_all"
    case settingsWorkspaceQuitCloseAllDetail = "settings.workspace.quit.close_all.detail"
    case settingsWorkspaceQuitSharingNote = "settings.workspace.quit.sharing_note"
    case settingsTerminalTextSection = "settings.terminal.text.section"
    case settingsTerminalFontSize = "settings.terminal.text.font_size"
    case settingsTerminalFontSizePt = "settings.terminal.text.font_size_pt"
    case settingsTerminalResetFontSize = "settings.terminal.text.reset_font_size"
    case settingsTerminalAppearanceHint = "settings.terminal.text.hint"
    case settingsTerminalPaletteSection = "settings.terminal.palette.section"
    case settingsTerminalPaletteLight = "settings.terminal.palette.light"
    case settingsTerminalPaletteDark = "settings.terminal.palette.dark"
    case settingsTerminalThemeLightDefault = "settings.terminal.theme.light.default"
    case settingsTerminalThemeLightDefaultDetail = "settings.terminal.theme.light.default.detail"
    case settingsTerminalThemeLightWarmPaper = "settings.terminal.theme.light.warm_paper"
    case settingsTerminalThemeLightWarmPaperDetail = "settings.terminal.theme.light.warm_paper.detail"
    case settingsTerminalThemeLightMatchaLeaf = "settings.terminal.theme.light.matcha_leaf"
    case settingsTerminalThemeLightMatchaLeafDetail = "settings.terminal.theme.light.matcha_leaf.detail"
    case settingsTerminalThemeLightSoftLinen = "settings.terminal.theme.light.soft_linen"
    case settingsTerminalThemeLightSoftLinenDetail = "settings.terminal.theme.light.soft_linen.detail"
    case settingsTerminalThemeLightMorningMist = "settings.terminal.theme.light.morning_mist"
    case settingsTerminalThemeLightMorningMistDetail = "settings.terminal.theme.light.morning_mist.detail"
    case settingsTerminalThemeDarkDefault = "settings.terminal.theme.dark.default"
    case settingsTerminalThemeDarkDefaultDetail = "settings.terminal.theme.dark.default.detail"
    case settingsTerminalThemeDarkWarmDusk = "settings.terminal.theme.dark.warm_dusk"
    case settingsTerminalThemeDarkWarmDuskDetail = "settings.terminal.theme.dark.warm_dusk.detail"
    case settingsTerminalThemeDarkPineMist = "settings.terminal.theme.dark.pine_mist"
    case settingsTerminalThemeDarkPineMistDetail = "settings.terminal.theme.dark.pine_mist.detail"
    case settingsTerminalThemeDarkNordicSlate = "settings.terminal.theme.dark.nordic_slate"
    case settingsTerminalThemeDarkNordicSlateDetail = "settings.terminal.theme.dark.nordic_slate.detail"
    case settingsTerminalThemeDarkVelvetRose = "settings.terminal.theme.dark.velvet_rose"
    case settingsTerminalThemeDarkVelvetRoseDetail = "settings.terminal.theme.dark.velvet_rose.detail"
    case settingsAboutShortcutsSection = "settings.about.shortcuts.section"
    case settingsAboutVersion = "settings.about.version"
    case settingsAboutVersionFormat = "settings.about.version_format"
    case settingsAboutVersionFooterFormat = "settings.about.version_footer_format"
    case settingsAboutTelegram = "settings.about.telegram"
    case settingsAboutTelegramDetail = "settings.about.telegram_detail"
    case settingsAboutIOSApp = "settings.about.ios_app"
    case settingsAboutIOSAppDetail = "settings.about.ios_app_detail"
    case settingsAboutRateAppStore = "settings.about.rate_app_store"
    case settingsAboutRateAppStoreDetail = "settings.about.rate_app_store_detail"
    // MARK: - Sidebar
    case sidebarMachines = "sidebar.machines"
    case sidebarLocalDevices = "sidebar.section.local_devices"
    case sidebarRemoteDevices = "sidebar.section.remote_devices"
    case sidebarNoRemoteDevices = "sidebar.no_remote_devices"
    case sidebarNoTerminals = "sidebar.no_terminals"
    case sidebarExpandSection = "sidebar.expand_section"
    case sidebarCollapseSection = "sidebar.collapse_section"
    case sidebarExpandTerminalGroup = "sidebar.expand_terminal_group"
    case sidebarCollapseTerminalGroup = "sidebar.collapse_terminal_group"
    case sidebarAddMachine = "sidebar.add_machine"
    case sidebarOpenLocalHelp = "sidebar.open_local_help"
    case sidebarOpenLocalLabel = "sidebar.open_local_label"
    case sidebarOpeningLocal = "sidebar.opening_local"
    case sidebarNewWorkspace = "sidebar.new_workspace"
    case sidebarExpandMachine = "sidebar.expand_machine"
    case sidebarCollapseMachine = "sidebar.collapse_machine"
    case sidebarRemoveConnectionEllipsis = "sidebar.remove_connection_ellipsis"
    case sidebarRemoveConnectionTitle = "sidebar.remove_connection.title"
    case sidebarRemoveConnectionMessage = "sidebar.remove_connection.message"
    case sidebarConnectionFailed = "sidebar.connection_failed"
    case sidebarAllTerminals = "sidebar.all_terminals"
    case sidebarNoWorkspaces = "sidebar.no_workspaces"
    case sidebarRenameWorkspace = "sidebar.rename_workspace"
    case sidebarRemoveWorkspaceKeepTerminals = "sidebar.remove_workspace_keep_terminals"
    case sidebarTerminals = "sidebar.terminals"
    case sidebarConnectTooltip = "sidebar.connect_tooltip"
    case sidebarExpandSidebar = "sidebar.expand"
    case sidebarHideSidebar = "sidebar.hide"
    case sidebarStatusConnected = "sidebar.status.connected"
    case sidebarStatusDisconnected = "sidebar.status.disconnected"
    // MARK: - Workspace
    case workspaceEmptyTitle = "workspace.empty.title"
    case workspaceEmptyDescription = "workspace.empty.description"
    case workspaceConnectOtherDevices = "workspace.connect_other_devices"
    case workspaceCreateCwdPlaceholder = "workspace.create.cwd_placeholder"
    case workspaceCreateScriptPlaceholder = "workspace.create.script_placeholder"
    case workspaceDefaultCwdPlaceholder = "workspace.edit.default_cwd"
    case workspaceCloseTerminalTitle = "workspace.close_terminal.title"
    case workspaceCloseTerminalConfirm = "workspace.close_terminal.confirm"
    case workspaceCloseTerminalMessage = "workspace.close_terminal.message"
    case workspaceCloseAllTabs = "workspace.close_all_tabs"
    case workspaceCloseAllTabsTitle = "workspace.close_all_tabs.title"
    case workspaceCloseAllTabsConfirm = "workspace.close_all_tabs.confirm"
    case workspaceCloseAllTabsMessage = "workspace.close_all_tabs.message"
    case workspaceCloseTerminalTooltip = "workspace.close_terminal_tooltip"
    case workspaceCloseTerminalAccessibility = "workspace.close_terminal_accessibility"
    case workspaceNewTabShortcutHelp = "workspace.new_tab_shortcut_help"
    case workspaceTerminalActions = "workspace.terminal_actions"
    case workspaceLayoutDisplay = "workspace.layout_display"
    case workspaceRefresh = "workspace.refresh"
    case workspaceOpenShell = "workspace.open_shell"
    case workspaceCustomTerminalEllipsis = "workspace.custom_terminal_ellipsis"
    case workspaceNewTerminalShortcutHelp = "workspace.new_terminal_shortcut_help"
    case workspacePreviousMatch = "workspace.search.previous_match"
    case workspaceNextMatch = "workspace.search.next_match"
    case workspaceNewTerminalHere = "workspace.context.new_terminal_here"
    case workspaceMoveToTab = "workspace.context.move_to_tab"
    case workspaceMoveToUngrouped = "workspace.context.move_to_ungrouped"
    case workspaceDefaultTabName = "workspace.default_tab_name"
    case workspaceDefaultWorkspaceName = "workspace.default_workspace_name"
    case workspaceScrollTabsLeft = "workspace.scroll_tabs_left"
    case workspaceScrollTabsRight = "workspace.scroll_tabs_right"
    case workspaceNewTerminalAgentsSection = "workspace.new_terminal.agents_section"
    case workspaceNewTerminalFullAccessBadge = "workspace.new_terminal.full_access_badge"
    case workspaceNewTerminalFullAccessHint = "workspace.new_terminal.full_access_hint"
    case workspaceNewTerminalFullAccessTooltip = "workspace.new_terminal.full_access_tooltip"
    case workspaceNewTerminalAgentAccessibility = "workspace.new_terminal.agent_accessibility"
    // MARK: - Terminal
    case terminalStatusDisconnected = "terminal.status.disconnected"
    case terminalStatusConnecting = "terminal.status.connecting"
    case terminalStatusDetached = "terminal.status.detached"
    case terminalStatusExited = "terminal.status.exited"
    case terminalStatusInterrupted = "terminal.status.interrupted"
    case terminalStatusError = "terminal.status.error"
    case terminalConnectionConnecting = "terminal.connection.connecting"
    case terminalConnectionReconnecting = "terminal.connection.reconnecting"
    case terminalConnectionInterrupted = "terminal.connection.interrupted"
    case terminalConnectionUnableToConnect = "terminal.connection.unable_to_connect"
    case terminalConnectionStopReconnecting = "terminal.connection.stop_reconnecting"
    case terminalConnectionDisconnectedDetail = "terminal.connection.disconnected_detail"
    case terminalConnectionSessionEnded = "terminal.connection.session_ended"
    case terminalConnectionExitedDetail = "terminal.connection.exited_detail"
    case terminalHistoryTruncatedBanner = "terminal.history.truncated_banner"
    case terminalSessionStateRunning = "terminal.session.state.running"
    case terminalSessionStateStarting = "terminal.session.state.starting"
    case terminalSessionStateDormant = "terminal.session.state.dormant"
    case terminalSessionStateLost = "terminal.session.state.lost"
    case terminalOptionsAccessibility = "terminal.options.accessibility"
    case terminalSearchPlaceholder = "terminal.search.placeholder"
    case terminalSearchClose = "terminal.search.close"
    case terminalSearchNoMatch = "terminal.search.no_match"
    case terminalShowKeyboard = "terminal.keyboard.show"
    case terminalHideKeyboard = "terminal.keyboard.hide"
    case terminalScrollToBottom = "terminal.scroll_to_bottom"
    case terminalScrollToBottomAccessibility = "terminal.scroll_to_bottom.accessibility"
    case terminalFontMenuTitle = "terminal.font.menu_title"
    case terminalFontDecrease = "terminal.font.decrease"
    case terminalFontIncrease = "terminal.font.increase"
    case terminalFontFitWidth = "terminal.font.fit_width"
    case terminalSessionsMenuTitle = "terminal.sessions.menu_title"
    case terminalMobileFitOption = "terminal.option.mobile_fit"
    case terminalMobileRestoreWidth = "terminal.mobile.restore_width"
    case terminalInputDisplayMenuTitle = "terminal.menu.input_display"
    case terminalSelectCopyOutput = "terminal.action.select_copy_output"
    case terminalFullHistory = "terminal.action.full_history"
    case terminalToolsMenuTitle = "terminal.menu.tools"
    case terminalSelectOutputTitle = "terminal.select_output.title"
    case terminalSelectOutputEmpty = "terminal.select_output.empty"
    case terminalSelectOutputHint = "terminal.select_output.hint"
    case terminalSelectOutputCopyButton = "terminal.select_output.copy_button"
    case terminalSelectOutputCopyRange = "terminal.select_output.copy_range"
    case terminalDiffTitle = "terminal.diff.title"
    case terminalDiffButton = "terminal.diff.button"
    case terminalDiffEmpty = "terminal.diff.empty"
    case terminalDiffLoading = "terminal.diff.loading"
    case terminalDiffTruncated = "terminal.diff.truncated"
    case terminalDiffCopyAll = "terminal.diff.copy_all"
    case terminalDiffCopyFile = "terminal.diff.copy_file"
    case terminalDiffCopied = "terminal.diff.copied"
    case terminalDiffSourceGit = "terminal.diff.source.git"
    case terminalDiffSourceClaude = "terminal.diff.source.claude"
    case terminalDiffSourceTerminal = "terminal.diff.source.terminal"
    case terminalDiffSummaryFormat = "terminal.diff.summary_format"
    case terminalDiffSendYes = "terminal.diff.send_yes"
    case terminalDiffSendNo = "terminal.diff.send_no"
    case terminalHistoryTabTranscript = "terminal.history.tab.transcript"
    case terminalHistoryTabRaw = "terminal.history.tab.raw"
    case terminalHistoryRoleUser = "terminal.history.role.user"
    case terminalHistoryRoleAssistant = "terminal.history.role.assistant"
    case terminalHistoryEmpty = "terminal.history.empty"
    case terminalHistoryJumpBottom = "terminal.history.jump_bottom"
    case terminalHistoryLoadEarlier = "terminal.history.load_earlier"
    case terminalHistoryLoadEarlierFailed = "terminal.history.load_earlier_failed"
    case terminalHistoryLoadingEarlier = "terminal.history.loading_earlier"
    case terminalHistoryShowOutput = "terminal.history.show_output"
    case terminalHistoryHideOutput = "terminal.history.hide_output"
    case terminalHistoryShowCommand = "terminal.history.show_command"
    case terminalHistoryOutputTruncated = "terminal.history.output_truncated"
    case terminalHistoryTruncatedNote = "terminal.history.truncated_note"
    case terminalHistoryAlternateLimited = "terminal.history.alternate_limited"
    case terminalHistorySynthesizedNote = "terminal.history.synthesized_note"
    case terminalHistorySynthesizedBanner = "terminal.history.synthesized_banner"
    case agentHistoryTitle = "agent.history.title"
    case agentHistorySearch = "agent.history.search"
    case agentHistoryEmpty = "agent.history.empty"
    case agentHistoryNoResults = "agent.history.no_results"
    case agentHistoryLoading = "agent.history.loading"
    case agentHistoryLoadMore = "agent.history.load_more"
    case autoResumeLocal = "terminal.auto_resume_local"
    case agentHistoryResume = "agent.history.resume"
    case agentHistoryOpen = "agent.history.open"
    case agentHistoryMessages = "agent.history.messages"
    case agentHistoryResumed = "agent.history.resumed"
    case agentHistoryNoResume = "agent.history.no_resume"
    case agentHistoryRefresh = "agent.history.refresh"
    case agentHistoryDetails = "agent.history.details"
    case agentHistoryStarted = "agent.history.started"
    case agentHistoryScopeSessions = "agent.history.scope.sessions"
    case agentHistoryScopeMessages = "agent.history.scope.messages"
    case agentHistoryDeepTruncated = "agent.history.deep_truncated"
    case agentHistoryOpenSession = "agent.history.open_session"
    case agentHistoryStopResume = "agent.history.stop_resume"
    case agentHistoryActiveTitle = "agent.history.active_title"
    case agentHistoryActiveMessage = "agent.history.active_message"
    case agentHistoryOffline = "agent.history.offline"
    case transcriptMermaid = "transcript.mermaid"
    case transcriptRenderDiagram = "transcript.render_diagram"
    case transcriptExpandDiagram = "transcript.expand_diagram"
    case transcriptCopySource = "transcript.copy_source"
    case transcriptViewSource = "transcript.view_source"
    case transcriptViewRendered = "transcript.view_rendered"
    case previewCodeLinesFormat = "preview.code.lines_format"
    case previewCopyContent = "preview.copy_content"
    // MARK: - Preview
    case previewMenuLinksFiles = "preview.menu.links_files"
    case previewTitle = "preview.title"
    case previewLoading = "preview.loading"
    case previewThumbnail = "preview.thumbnail"
    case previewOpenInBrowser = "preview.open_in_browser"
    case previewOpenAsWeb = "preview.open_as_web"
    case previewCopyPath = "preview.copy_path"
    case previewCopyLink = "preview.copy_link"
    case previewUnsupported = "preview.unsupported"
    case previewHostUnsupported = "preview.host_unsupported"
    case previewFileNotPreviewable = "preview.file.not_previewable"
    case previewFileEmpty = "preview.file.empty"
    case previewImageError = "preview.image.error"
    case previewImageLoading = "preview.image.loading"
    case previewWebError = "preview.web.error"
    case previewImageInfoFormat = "preview.image.info_format"
    case previewOutputTitle = "preview.output.title"
    case previewOutputEmpty = "preview.output.empty"
    case previewOutputLoading = "preview.output.loading"
    case previewOutputWebSection = "preview.output.web_section"
    case previewOutputImagesSection = "preview.output.images_section"
    case previewOutputFilesSection = "preview.output.files_section"
    case previewOutputMermaidSection = "preview.output.mermaid_section"
    case previewOutputOldHost = "preview.output.old_host"
    case previewOutputResolveFailed = "preview.output.resolve_failed"
    case previewOutputOccurrences = "preview.output.occurrences"
    case previewLocalhostPort = "preview.localhost.port"
    case previewLocalhostStartFailed = "preview.localhost.start_failed"
    case previewLocalhostUnsupported = "preview.localhost.unsupported"
    case previewLocalhostHostUnsupported = "preview.localhost.host_unsupported"
    // MARK: - Keyboard
    case keyArrowUp = "keyboard.arrow_up"
    case keyArrowDown = "keyboard.arrow_down"
    case keyArrowLeft = "keyboard.arrow_left"
    case keyArrowRight = "keyboard.arrow_right"
    case keyEscape = "keyboard.escape"
    case keyControl = "keyboard.control"
    case keyAltMeta = "keyboard.alt_meta"
    case keyTab = "keyboard.tab"
    case keyCtrlC = "keyboard.ctrl_c"
    case keyClear = "keyboard.clear"
    case keyClearShort = "keyboard.clear_short"
    case keyTilde = "keyboard.tilde"
    case keyPipe = "keyboard.pipe"
    case keySlash = "keyboard.slash"
    case keyHyphen = "keyboard.hyphen"
    case attachFiles = "workbench.attachFiles"
    case attachPhoto = "workbench.attachPhoto"
    case attachCamera = "workbench.attachCamera"
    case attachInsert = "workbench.attachInsert"
    case attachLimit = "workbench.attachLimit"
    case attachUpgrade = "workbench.attachUpgrade"
    case attachTarget = "workbench.attachTarget"
    case composeText = "workbench.composeText"
    case composeSend = "workbench.composeSend"
    case composePlain = "workbench.composePlain"
    case composeFile = "workbench.composeFile"
    case composeRetry = "workbench.composeRetry"
    case composePreview = "workbench.composePreview"
    case shortcutReset = "workbench.shortcutReset"
    case shortcutConflict = "workbench.shortcutConflict"
    case shortcutRecord = "workbench.shortcutRecord"
    case paletteOled = "workbench.paletteOled"
    case paletteInk = "workbench.paletteInk"
    case paletteLagoon = "workbench.paletteLagoon"
    case paletteMulberry = "workbench.paletteMulberry"
    case paletteCinder = "workbench.paletteCinder"
    case paletteMoss = "workbench.paletteMoss"
    case paletteGraphite = "workbench.paletteGraphite"
    case paletteSnow = "workbench.paletteSnow"
    case paletteCoast = "workbench.paletteCoast"
    case paletteApricot = "workbench.paletteApricot"
    case paletteLilac = "workbench.paletteLilac"
    case paletteReed = "workbench.paletteReed"
    case palettePeony = "workbench.palettePeony"
    case paletteFog = "workbench.paletteFog"
    case paletteCustom = "workbench.paletteCustom"
    case paletteEdit = "workbench.paletteEdit"
    case paletteImport = "workbench.paletteImport"
    case paletteExport = "workbench.paletteExport"
    case paletteInvalid = "workbench.paletteInvalid"
    case paletteContrast = "workbench.paletteContrast"
    case keyPaste = "keyboard.paste"
    // MARK: - iOSDirectory
    case iosSearchSessionsPlaceholder = "ios.directory.search_placeholder"
    case iosRecentSessionBadge = "ios.directory.recent_badge"
    case iosResetFilterAccessibility = "ios.directory.reset_filter"
    case iosHostPhaseOnline = "ios.directory.host_phase.online"
    case iosHostPhaseConnecting = "ios.directory.host_phase.connecting"
    case iosHostPhaseFailed = "ios.directory.host_phase.failed"
    case iosHostPhaseSaved = "ios.directory.host_phase.saved"
    case iosManageDevicesConnect = "ios.directory.manage_devices"
    case iosSwitchHostMenuTitle = "ios.directory.switch_host"
    case iosAllDevices = "ios.directory.all_devices"
    case iosAllDevicesSubtitleFormat = "ios.directory.all_devices_subtitle"
    case iosAllShort = "ios.directory.all_short"
    case iosHistoryShort = "ios.directory.history_short"
    case iosManageShort = "ios.directory.manage_short"
    case iosShowAll = "ios.directory.show_all"
    case iosHostRunningSummary = "ios.directory.host_running_summary"
    case iosCollapsedSummary = "ios.directory.collapsed_summary"
    case iosHostOfflineShort = "ios.directory.host_offline_short"
    case iosSessionsSectionHeader = "ios.directory.sessions_section_header"
    case iosFilteredSectionHeader = "ios.directory.filtered_section_header"
    case iosAddDeviceAccessibility = "ios.directory.add_device_accessibility"
    case iosHistoryOnHostAccessibility = "ios.directory.history_on_host"
    case iosShowOnlyThisDevice = "ios.directory.show_only_device"
    case iosHostNoSessionsRowTitle = "ios.directory.host_row.no_sessions"
    case iosHostNoSessionsRowAction = "ios.directory.host_row.new_terminal"
    case iosHostFailedRowAction = "ios.directory.host_row.tap_retry"
    case iosNewTerminalOnHostFormat = "ios.directory.new_terminal_on_host"
    case iosDeviceActionsAccessibility = "ios.directory.device_actions"
    case iosWorkspacesMenuTitle = "ios.directory.workspaces"
    case iosTabsForWorkspaceFormat = "ios.directory.tabs_for_workspace"
    case iosPromptWorkspaceName = "ios.directory.prompt.workspace_name"
    case iosPromptDefaultRemoteDir = "ios.directory.prompt.default_remote_dir"
    case iosPromptTabName = "ios.directory.prompt.tab_name"
    case iosPromptTerminalName = "ios.directory.prompt.terminal_name"
    case iosRenameTab = "ios.directory.rename_tab"
    case iosMoveTabLeft = "ios.directory.move_tab_left"
    case iosMoveTabRight = "ios.directory.move_tab_right"
    case iosRemoveTabKeepTerminals = "ios.directory.remove_tab_keep_terminals"
    case iosManageWorkspacesTabs = "ios.directory.manage_workspaces_tabs"
    case iosWorkspacesAndTabsMenuTitle = "ios.directory.workspaces_and_tabs"
    case iosStatusBannerDisconnected = "ios.directory.banner.disconnected"
    case iosStatusBannerConnecting = "ios.directory.banner.connecting"
    case iosEmptySearchTitle = "ios.directory.empty.search_title"
    case iosEmptySearchMessage = "ios.directory.empty.search_message"
    case iosEmptyNoSessionsTitle = "ios.directory.empty.no_sessions_title"
    case iosEmptyNoSessionsMessage = "ios.directory.empty.no_sessions_message"
    case iosEmptyNoHostTitle = "ios.directory.empty.no_host_title"
    case iosEmptyNoHostMessage = "ios.directory.empty.no_host_message"
    case iosOpenConnectButton = "ios.directory.open_connect"
    case iosSessionLostTitle = "ios.directory.session_lost.title"
    case iosSessionLostMessage = "ios.directory.session_lost.message"
    case iosSessionLostClearAction = "ios.directory.session_lost.clear"
    case iosEndSessionTitle = "ios.directory.end_session.title"
    case iosEndSessionMessage = "ios.directory.end_session.message"
    case iosUngrouped = "ios.directory.ungrouped"
    case iosMoveTo = "ios.directory.move_to"
    case iosMoveUp = "ios.directory.move_up"
    case iosMoveDown = "ios.directory.move_down"
    case iosNewSessionHint = "ios.new_session.hint"
    case iosNewSessionHostLabel = "ios.new_session.host_label"
    case iosNewSessionTitleLabel = "ios.new_session.title_label"
    case iosNewSessionCwdLabel = "ios.new_session.cwd_label"
    case iosNewSessionScriptLabel = "ios.new_session.script_label"
    case iosNewSessionScriptPlaceholder = "ios.new_session.script_placeholder"
    case iosNewSessionCreateButton = "ios.new_session.create_button"
    case iosNewSessionCreateFailed = "ios.new_session.create_failed"
    case iosSplitEmptyTitle = "ios.split.empty_title"
    case iosSplitEmptyMessage = "ios.split.empty_message"
    // MARK: - Connect
    case connectNavTitle = "connect.nav_title"
    case connectSegmentSharing = "connect.segment.sharing"
    case connectByAddressTitle = "connect.by_address.title"
    case connectVerifyAndConnect = "connect.verify_and_connect"
    case connectStatusConnecting = "connect.status.connecting"
    // MARK: - SignIn
    // MARK: - iOSConnections
    case iosConnSectionSaved = "ios.connections.section.saved"
    case iosConnFooterSavedEmpty = "ios.connections.footer.saved_empty"
    case iosConnFooterSavedNonEmpty = "ios.connections.footer.saved_non_empty"
    case iosConnSavedFailedDetail = "ios.connections.saved.failed_detail"
    case iosConnSavedIdleDetail = "ios.connections.saved.idle_detail"
    case iosConnDirectRowTitle = "ios.connections.direct.row_title"
    case iosConnDirectRowDetail = "ios.connections.direct.row_detail"
    case iosConnPausedTapContinue = "ios.connections.paused_tap_continue"
    case iosConnFailedTapRetry = "ios.connections.failed_tap_retry"
    case iosConnRemoveLocalConnection = "ios.connections.remove_local_connection"
    case iosConnForgetTitle = "ios.connections.forget.title"
    case iosConnForgetMessage = "ios.connections.forget.message"
    // MARK: - Direct
    case directConnectionMethod = "direct.connection_method"
    case directMethodHTTPS = "direct.method.https"
    case directSSHDescription = "direct.ssh.description"
    case directSSHAddress = "direct.ssh.address"
    case directSSHHint = "direct.ssh.hint"
    case directAdvancedOptions = "direct.advanced_options"
    case directRemoteHostExecutable = "direct.ssh.remote_executable"
    case directRemoteStateDir = "direct.ssh.remote_state_dir"
    case directHTTPSDescriptionMac = "direct.https.description_mac"
    case directHTTPSDescriptionIOS = "direct.https.description_ios"
    case directAddress = "direct.field.address"
    case directHostAddress = "direct.field.host_address"
    case directAccessToken = "direct.field.access_token"
    case directAccessTokenPlaceholder = "direct.field.access_token_placeholder"
    case directFingerprint = "direct.field.fingerprint"
    case directFingerprintPlaceholder = "direct.field.fingerprint_placeholder"
    case directImportJSON = "direct.import_json"
    case directBackToAddressInput = "direct.back_to_address_input"
    case directPairingJSON = "direct.pairing_json"
    case directPairingJSONPlaceholder = "direct.pairing_json_placeholder"
    case directEnterPairingJSON = "direct.error.enter_pairing_json"
    case directCameraPermissionTitle = "direct.camera_permission.title"
    case directCameraPermissionMessage = "direct.camera_permission.message"
    case directOpenSettings = "direct.open_settings"
    case directNetworkTroubleshootHint = "direct.network_troubleshoot_hint"
    // MARK: - QR
    case qrScanAccessibility = "qr.scan.accessibility"
    case qrTapToScan = "qr.tap_to_scan"
    case qrHint = "qr.hint"
    case qrRecognizedBadge = "qr.recognized_badge"
    case qrTapToRescan = "qr.tap_to_rescan"
    case qrCameraUnsupported = "qr.camera_unsupported"
    case qrCameraInputFailed = "qr.camera_input_failed"
    // MARK: - HostSettings
    case hostScreenLockUnconfirmed = "host.screen_sharing.lock_unconfirmed"
    case hostSharingStopFailed = "host.sharing.stop_failed"
    case hostSharingRunning = "host.sharing.running"
    case hostSharingNotRunning = "host.sharing.not_running"
    case hostSharingDescription = "host.sharing.description"
    case hostSharingEnableToPair = "host.sharing.enable_to_pair"
    case hostServiceSection = "host.service.section"
    case hostServiceAllowLAN = "host.service.allow_lan"
    case hostPowerEnabled = "host.power.enabled"
    case hostClosedToggle = "host.closed.toggle"
    case hostClosedExplanation = "host.closed.explanation"
    case hostClosedDisabled = "host.closed.disabled"
    case hostClosedInactive = "host.closed.inactive"
    case hostClosedActive = "host.closed.active"
    case hostClosedApproval = "host.closed.approval"
    case hostClosedNotRegistered = "host.closed.not_registered"
    case hostClosedReregisterAction = "host.closed.reregister_action"
    case hostClosedFailed = "host.closed.failed"
    case hostClosedLowBattery = "host.closed.low_battery"
    case hostClosedOpenSettings = "host.closed.open_settings"
    case hostClosedSigningRequired = "host.closed.signing_required"
    case hostClosedIsolated = "host.closed.isolated"
    case hostClosedHelperUnavailable = "host.closed.helper_unavailable"
    case hostClosedInvalidResponse = "host.closed.invalid_response"
    case hostClosedCommandFailed = "host.closed.command_failed"
    case hostClosedReadSleepFailed = "host.closed.read_sleep_failed"
    case hostClosedBatteryUnavailable = "host.closed.battery_unavailable"
    case hostClosedSleepUnchanged = "host.closed.sleep_unchanged"
    case hostClosedJournalFailed = "host.closed.journal_failed"
    case hostClosedInvalidRequest = "host.closed.invalid_request"
    case hostPowerTitle = "host.power.title"
    case hostPowerPolicy = "host.power.policy"
    case hostPowerOff = "host.power.off"
    case hostPowerAC = "host.power.ac"
    case hostPowerAlways = "host.power.always"
    case hostPowerStopped = "host.power.stopped"
    case hostPowerActive = "host.power.active"
    case hostPowerWaiting = "host.power.waiting"
    case hostPowerLocalOnly = "host.power.local_only"
    case hostPowerDisabled = "host.power.disabled"
    case hostPowerFailed = "host.power.failed"
    case hostPowerUnavailable = "host.power.unavailable"
    case hostPowerExplanation = "host.power.explanation"
    case hostPowerLidLimit = "host.power.lid_limit"
    case hostPowerProcessExited = "host.power.process_exited"
    case hostPowerSourceUnavailable = "host.power.source_unavailable"
    case hostPowerSourceUnrecognized = "host.power.source_unrecognized"
    case hostPowerInvalidMode = "host.power.invalid_mode"
    case hostServiceStart = "host.service.start"
    case hostServiceStop = "host.service.stop"
    case hostServiceRefreshStatus = "host.service.refresh_status"
    case hostServiceStartAtLogin = "host.service.start_at_login"
    case hostServiceOpenLoginSettings = "host.service.open_login_settings"
    case hostRequestsTitle = "host.requests.title"
    case hostRequestsEmpty = "host.requests.empty"
    case hostAuthorizedTitle = "host.authorized.title"
    case hostAuthorizedEmpty = "host.authorized.empty"
    case hostAuthorizedModelUnknown = "host.authorized.model_unknown"
    case hostAuthorizedLastConnectedFormat = "host.authorized.last_connected_format"
    case hostAuthorizedLastConnectedUnknown = "host.authorized.last_connected_unknown"
    case hostAuthorizedJustNow = "host.authorized.just_now"
    case hostPairingSection = "host.pairing.section"
    case hostPairingListeningLAN = "host.pairing.listening_lan"
    case hostPairingListeningAllInterfaces = "host.pairing.listening_all_interfaces"
    case hostPairingListeningNoNetwork = "host.pairing.listening_no_network"
    case hostPairingListeningLoopback = "host.pairing.listening_loopback"
    case hostPairingListeningStopped = "host.pairing.listening_stopped"
    case hostPairingEndpointKindTailscale = "host.pairing.endpoint_kind.tailscale"
    case hostPairingEndpointKindLAN = "host.pairing.endpoint_kind.lan"
    case hostPairingEndpointKindBonjour = "host.pairing.endpoint_kind.bonjour"
    case hostPairingListeningEmbeddedTailscale = "host.pairing.listening_embedded_tailscale"
    case hostTailscaleTitle = "host.tailscale.title"
    case hostTailscaleToggle = "host.tailscale.toggle"
    case hostTailscaleDescription = "host.tailscale.description"
    case hostTailscaleStatusOff = "host.tailscale.status.off"
    case hostTailscaleStatusStarting = "host.tailscale.status.starting"
    case hostTailscaleStatusNeedsLogin = "host.tailscale.status.needs_login"
    case hostTailscaleStatusRunning = "host.tailscale.status.running"
    case hostTailscaleStatusRunningTailnet = "host.tailscale.status.running_tailnet"
    case hostTailscaleStatusError = "host.tailscale.status.error"
    case hostTailscaleSignInButton = "host.tailscale.sign_in_button"
    case hostTailscaleSignOutButton = "host.tailscale.sign_out_button"
    case hostTailscaleSignOutConfirmTitle = "host.tailscale.sign_out_confirm.title"
    case hostTailscaleSignOutConfirmAction = "host.tailscale.sign_out_confirm.action"
    case hostTailscaleAddressLabel = "host.tailscale.address_label"
    case hostTailscaleDNSLabel = "host.tailscale.dns_label"
    case hostTailscaleShareTitle = "host.tailscale.share.title"
    case hostTailscaleShareToggle = "host.tailscale.share.toggle"
    case hostTailscaleShareDescription = "host.tailscale.share.description"
    case hostTailscaleShareActive = "host.tailscale.share.active"
    case hostTailscaleShareActiveTailnet = "host.tailscale.share.active_tailnet"
    case hostTailscaleShareOffSignedIn = "host.tailscale.share.off_signed_in"
    case hostTailscaleShareOffSignedOut = "host.tailscale.share.off_signed_out"
    case macTailscaleAccountFooter = "mac.tailscale.account.footer"
    case macTailscaleSignOutConfirmTitle = "mac.tailscale.sign_out_confirm.title"
    case tailscaleDevicesEnableHint = "tailscale.devices.enable_hint"
    case clientTailscaleSection = "client.tailscale.section"
    case clientTailscaleFooter = "client.tailscale.footer"
    case clientTailscaleToggle = "client.tailscale.toggle"
    case clientTailscaleStatusOff = "client.tailscale.status.off"
    case clientTailscaleStatusStarting = "client.tailscale.status.starting"
    case clientTailscaleStatusNeedsLogin = "client.tailscale.status.needs_login"
    case clientTailscaleStatusRunning = "client.tailscale.status.running"
    case clientTailscaleStatusRunningIP = "client.tailscale.status.running_ip"
    case clientTailscaleStatusFailed = "client.tailscale.status.failed"
    case clientTailscaleSignIn = "client.tailscale.sign_in"
    case clientTailscaleSignOut = "client.tailscale.sign_out"
    case clientTailscaleUnavailable = "client.tailscale.unavailable"
    case tailscaleDevicesSection = "tailscale.devices.section"
    case tailscaleDevicesFooter = "tailscale.devices.footer"
    case tailscaleDevicesEmpty = "tailscale.devices.empty"
    case tailscaleDeviceOnlineDetail = "tailscale.device.online_detail"
    case tailscaleDeviceOnlineIPDetail = "tailscale.device.online_ip_detail"
    case tailscaleDeviceOfflineDetail = "tailscale.device.offline_detail"
    case tailscaleDeviceOfflineIPDetail = "tailscale.device.offline_ip_detail"
    case tailscaleDeviceConnecting = "tailscale.device.connecting"
    case errorTailscalePeerUnavailable = "error.tailscale.peer_unavailable"
    case errorTailscaleNotReady = "error.tailscale.not_ready"
    case iosCustomTerminalEllipsis = "ios.custom_terminal_ellipsis"
    case iosDevicesEmptySelectPrompt = "ios.devices.select_prompt"
    case hostPairingFingerprintFormat = "host.pairing.fingerprint_format"
    case hostPairingEndpointPlaceholder = "host.pairing.endpoint_placeholder"
    case hostPairingDetectedEndpoints = "host.pairing.detected_endpoints"
    case hostPairingGenerateButton = "host.pairing.generate_button"
    case hostPairingRotateDialogTitle = "host.pairing.rotate_dialog.title"
    case hostPairingRotateConfirm = "host.pairing.rotate_dialog.confirm"
    case hostPairingSecurityNote = "host.pairing.security_note"
    case hostPairingQRAccessibility = "host.pairing.qr_accessibility"
    case hostPairingScanHeadline = "host.pairing.scan_headline"
    case hostPairingScanGuide = "host.pairing.scan_guide"
    case hostPairingShareJSON = "host.pairing.share_json"
    case hostPairingHideCredentials = "host.pairing.hide_credentials"
    // MARK: - HostManager
    case hostAutoStartEnabled = "host.autostart.enabled"
    case hostAutoStartRequiresApproval = "host.autostart.requires_approval"
    case hostAutoStartNotRegistered = "host.autostart.not_registered"
    case hostAutoStartNotFound = "host.autostart.not_found"
    case hostAutoStartUnknown = "host.autostart.unknown"
    case hostMessageAllowLANEnabled = "host.message.allow_lan_enabled"
    case hostMessageAllowLANDisabled = "host.message.allow_lan_disabled"
    case hostMessageStarted = "host.message.started"
    case hostMessageStopped = "host.message.stopped"
    case hostMessagePairGenerated = "host.message.pair_generated"
    case hostMessageRevokedClient = "host.message.revoked_client"
    // MARK: - Push
    // MARK: - Error
    case errorActiveWindowNotFound = "error.active_window_not_found"
    case errorTerminalInputQueueFull = "error.terminal.input_queue_full"
    case errorTerminalInvalidHandshake = "error.terminal.invalid_handshake"
    case errorTerminalOutputFormat = "error.terminal.output_format"
    case errorTerminalOutputGap = "error.terminal.output_gap"
    case errorTerminalInvalidURL = "error.terminal.invalid_url"
    case errorTerminalSessionGone = "error.terminal.session_gone"
    case errorTerminalRejectedHTTP = "error.terminal.rejected_http"
    case errorTerminalUnknownMessage = "error.terminal.unknown_message"
    case errorFileNotFound = "error.file.not_found"
    case errorFileUnreadable = "error.file.unreadable"
    case errorFileTooLarge = "error.file.too_large"
    case errorFileUnsupported = "error.file.unsupported"
    case errorWorkspaceMissingPairingFields = "error.workspace.missing_pairing_fields"
    case errorWorkspaceAssociateFailed = "error.workspace.associate_failed"
    case errorWorkspaceUnsupported = "error.workspace.unsupported"
    case errorWorkspaceSaveFailed = "error.workspace.save_failed"
    case errorHostHTTPSRequired = "error.host.https_required"
    case errorHostPinRequired = "error.host.pin_required"
    case errorHostSSHLoopbackRequired = "error.host.ssh_loopback_required"
    case errorHostSSHMacOSOnly = "error.host.ssh_macos_only"
    case errorHostRequestFailed = "error.host.request_failed"
    case errorHostIdentityMismatch = "error.host.identity_mismatch"
    case errorHostCertificateMismatch = "error.host.certificate_mismatch"
    case errorHostCertificateMismatchCheck = "error.host.certificate_mismatch_check"
    case errorDirectAddressFormat = "error.direct.address_format"
    case errorDirectAddressInvalid = "error.direct.address_invalid"
    case errorDirectFingerprintInvalid = "error.direct.fingerprint_invalid"
    case errorDirectTokenRequired = "error.direct.token_required"
    case errorDirectLoopbackDisallowed = "error.direct.loopback_disallowed"
    case errorDirectQRLoopback = "error.direct.qr_loopback"
    case errorDirectUnreachableMac = "error.direct.unreachable_mac"
    case errorPairingMissingFingerprint = "error.pairing.missing_fingerprint"
    case errorPairingMissingToken = "error.pairing.missing_token"
    case errorPairingEncodeFailed = "error.pairing.encode_failed"
    case errorPairingEmpty = "error.pairing.empty"
    case errorPairingMissingPin64 = "error.pairing.missing_pin64"
    case errorPairingUnrecognizedQR = "error.pairing.unrecognized_qr"
    case errorPairingQRMissingHostOrPin = "error.pairing.qr_missing_host_or_pin"
    case errorPairingQRMissingToken = "error.pairing.qr_missing_token"
    case errorKeychainReadFailed = "error.keychain.read_failed"
    case errorKeychainSaveFailed = "error.keychain.save_failed"
    case errorSSHAddressFormat = "error.ssh.address_format"
    case errorSSHInvalidComponents = "error.ssh.invalid_components"
    case errorSSHAbsolutePathsRequired = "error.ssh.absolute_paths_required"
    case errorSSHGenerateTokenFailed = "error.ssh.generate_token_failed"
    case errorSSHInvalidRemoteHostInfo = "error.ssh.invalid_remote_host_info"
    case errorSSHInvalidRemoteHostIdentity = "error.ssh.invalid_remote_host_identity"
    case errorSSHInvalidRemotePort = "error.ssh.invalid_remote_port"
    case errorSSHTunnelTimeout = "error.ssh.tunnel_timeout"
    case errorSSHLocalPortUnavailable = "error.ssh.local_port_unavailable"
    case errorSSHTunnelNoData = "error.ssh.tunnel_no_data"
    case errorSSHCreateFilesFailed = "error.ssh.create_files_failed"
    case errorSSHCreateAuthInputFailed = "error.ssh.create_auth_input_failed"
    case errorSSHOutputExceeded = "error.ssh.output_exceeded"
    case errorSSHConnectionFailed = "error.ssh.connection_failed"
    case errorSSHConnectionTimeout = "error.ssh.connection_timeout"
    case errorHostInvalidListenSettings = "error.host_manager.invalid_listen_settings"
    case errorHostNoLANIP = "error.host_manager.no_lan_ip"
    case errorHostNoLocalIdentity = "error.host_manager.no_local_identity"
    case errorHostGenerateLocalTokenFailed = "error.host_manager.generate_local_token_failed"
    case errorHostAutoStartIsolatedEnv = "error.host_manager.autostart_isolated_env"
    case errorHostManagedStartFailed = "error.host_manager.managed_start_failed"
    case errorHostOperationFailed = "error.host_manager.operation_failed"
    case errorHostMissingPtyHost = "error.host_manager.missing_pty_host"
    case errorHostLaunchFailed = "error.host_manager.launch_failed"
    case errorHostStillStopping = "error.host_manager.still_stopping"
    case errorHostMissingBinary = "error.host_manager.missing_binary"
    case errorBackendUnauthorized = "error.backend.unauthorized"
    case errorBackendForbidden = "error.backend.forbidden"
    case errorBackendNotFound = "error.backend.not_found"
    case errorBackendSessionNotFound = "error.backend.session_not_found"
    case errorBackendSessionLost = "error.backend.session_lost"
    case errorBackendRevisionConflict = "error.backend.revision_conflict"
    case errorBackendResourceExhausted = "error.backend.resource_exhausted"
    case errorBackendIdempotencyConflict = "error.backend.idempotency_conflict"
    case errorBackendPersistenceFailed = "error.backend.persistence_failed"
    case errorWorkspaceReviewCreate = "error.workspace.review_create"
    case errorCreateInProgress = "error.workspace.create_in_progress"
    case errorDeviceApprovalRequired = "error.backend.device_approval_required"
    case errorBackendUnknownResult = "error.backend.unknown_result"
    case errorBackendInvalidRequest = "error.backend.invalid_request"
    case errorBackendFetchFailed = "error.backend.fetch_failed"

    // MARK: - Token Usage
    case tokenUsageTitle = "token_usage.title"
    case tokenUsageMenuEntry = "token_usage.menu_entry"
    case tokenUsageToday = "token_usage.today"
    case tokenUsageTotal = "token_usage.total"
    case tokenUsageSessions = "token_usage.sessions"
    case tokenUsageInput = "token_usage.input"
    case tokenUsageOutput = "token_usage.output"
    case tokenUsageCacheRead = "token_usage.cache_read"
    case tokenUsageCacheWrite = "token_usage.cache_write"
    case tokenUsageContext = "token_usage.context"
    case tokenUsageByAgent = "token_usage.by_agent"
    case tokenUsageDailyTrend = "token_usage.daily_trend"
    case tokenUsageDailyHistory = "token_usage.daily_history"
    case tokenUsageLiveSessions = "token_usage.live_sessions"
    case tokenUsageRange7d = "token_usage.range_7d"
    case tokenUsageRange30d = "token_usage.range_30d"
    case tokenUsageRange90d = "token_usage.range_90d"
    case tokenUsageRangeAll = "token_usage.range_all"
    case tokenUsageEmptyTitle = "token_usage.empty_title"
    case tokenUsageEmptyDescription = "token_usage.empty_description"
    case tokenUsageUnsupportedTitle = "token_usage.unsupported_title"
    case tokenUsageUnsupportedDescription = "token_usage.unsupported_description"
    case tokenUsageNoHostTitle = "token_usage.no_host_title"
    case tokenUsageNoHostDescription = "token_usage.no_host_description"
    case tokenUsageSessionCountFormat = "token_usage.session_count_format"
    case tokenUsageActiveCountFormat = "token_usage.active_count_format"
    case tokenUsageHostLabel = "token_usage.host_label"
    case tokenUsageLoading = "token_usage.loading"
    case tokenUsageTodayCost = "token_usage.today_cost"
    case tokenUsageTotalCost = "token_usage.total_cost"
    case tokenUsageDailyAverageFormat = "token_usage.daily_average_format"
    case tokenUsageMetricTokens = "token_usage.metric_tokens"
    case tokenUsageMetricCost = "token_usage.metric_cost"
    case tokenUsageByModel = "token_usage.by_model"
    case tokenUsageUnpriced = "token_usage.unpriced"
    case tokenUsageCostDisclaimer = "token_usage.cost_disclaimer"
    case tokenUsageUnpricedNoticeFormat = "token_usage.unpriced_notice_format"

    // MARK: - Screen Sharing
    case hostScreenSharingTitle = "host.screen_sharing.title"
    case hostScreenSharingToggle = "host.screen_sharing.toggle"
    case hostScreenSharingLockToggle = "host.screen_sharing.lock_toggle"
    case hostScreenSharingGuide = "host.screen_sharing.guide"
    case hostScreenSharingOpenSystemSettings = "host.screen_sharing.open_system_settings"
    case hostScreenSharingStatusARDReady = "host.screen_sharing.status.ard_ready"
    case hostScreenSharingStatusBasicOnly = "host.screen_sharing.status.basic_only"
    case hostScreenSharingStatusNotEnabled = "host.screen_sharing.status.not_enabled"
    case screenSharingSystemAppAction = "screen_sharing.system_app_action"
    case screenSharingSystemAppLaunchFailed = "screen_sharing.system_app_launch_failed"
    case screenSharingShortAction = "screen_sharing.short_action"
    case screenSharingHostDisabledMessage = "screen_sharing.host_disabled.message"
    case screenSharingSystemDisabledMessage = "screen_sharing.system_disabled.message"
    case screenSharingHostOutdatedMessage = "screen_sharing.host_outdated.message"
    case relayActionTitle = "relay.action.title"
    case relayActionShort = "relay.action.short"
    case relaySheetTitle = "relay.sheet.title"
    case relaySheetSubtitle = "relay.sheet.subtitle"
    case relaySectionTarget = "relay.section.target"
    case relayTargetNewTab = "relay.target.new_tab"
    case relayTargetExistingTab = "relay.target.existing_tab"
    case relayTargetPreset = "relay.target.preset"
    case relayTargetTab = "relay.target.tab"
    case relayTargetNoOtherTabs = "relay.target.no_other_tabs"
    case relayTargetTitlePlaceholder = "relay.target.title_placeholder"
    case relaySectionTrigger = "relay.section.trigger"
    case relayTriggerImmediate = "relay.trigger.immediate"
    case relayTriggerOnIdle = "relay.trigger.on_idle"
    case relaySectionTask = "relay.section.task"
    case relayGoalLabel = "relay.goal.label"
    case relayGoalPlaceholder = "relay.goal.placeholder"
    case relaySummaryLabel = "relay.summary.label"
    case relaySummaryPlaceholder = "relay.summary.placeholder"
    case relayNextInstructionLabel = "relay.next_instruction.label"
    case relayNextInstructionPlaceholder = "relay.next_instruction.placeholder"
    case relayIncludeDiffToggle = "relay.include_diff.toggle"
    case relaySubmitImmediate = "relay.submit.immediate"
    case relaySubmitScheduled = "relay.submit.scheduled"
    case relayBannerFromFormat = "relay.banner.from_format"
    case relayBannerWaitingFormat = "relay.banner.waiting_format"
    case relayBannerDeferredConfirm = "relay.banner.deferred.confirm"
    case relayBannerDeferredTyping = "relay.banner.deferred.typing"
    case relayBannerDeferredAltScreen = "relay.banner.deferred.alt_screen"
    case relayBannerDeferredDepth = "relay.banner.deferred.depth"
    case relayBannerDeferredGeneric = "relay.banner.deferred.generic"
    case relayBannerDeliverNow = "relay.banner.deliver_now"
    case relayBannerInspect = "relay.banner.inspect"
    case relayBannerComplete = "relay.banner.complete"
    case relayBannerCancel = "relay.banner.cancel"
    case relayDetailTitle = "relay.detail.title"
    case relayDetailTabBrief = "relay.detail.tab.brief"
    case relayDetailTabDiff = "relay.detail.tab.diff"
    case relayDetailTabTranscript = "relay.detail.tab.transcript"
    case relayDetailTabTail = "relay.detail.tab.tail"
    case relayDetailEmpty = "relay.detail.empty"
    case relaySettingsTitle = "relay.settings.title"
    case relayPolicyAuto = "relay.policy.auto"
    case relayPolicyConfirm = "relay.policy.confirm"
    case relayPolicyOff = "relay.policy.off"
    case relayHooksTitle = "relay.hooks.title"
    case relayHooksInstall = "relay.hooks.install"
    case relayHooksUninstall = "relay.hooks.uninstall"
    case relayHooksInstalled = "relay.hooks.installed"
    case relayHooksNotInstalled = "relay.hooks.not_installed"
    case multiAgentTitle = "multi_agent.title"
    case multiAgentPlaybooksSection = "multi_agent.playbooks.section"
    case multiAgentPlaybooksLaunch = "multi_agent.playbooks.launch"
    case multiAgentQuickReview = "multi_agent.quick_review"
    case multiAgentQuickDetachWorktree = "multi_agent.quick_detach_worktree"
    case multiAgentSplitHorizontal = "multi_agent.split.horizontal"
    case multiAgentSplitVertical = "multi_agent.split.vertical"
    case multiAgentSplitClose = "multi_agent.split.close"
    case multiAgentSplitZoom = "multi_agent.split.zoom"
    case multiAgentAttentionInbox = "multi_agent.attention.inbox"
    case multiAgentAttentionEmpty = "multi_agent.attention.empty"
    case multiAgentAttentionJumpNext = "multi_agent.attention.jump_next"
    case multiAgentAttentionReplyPlaceholder = "multi_agent.attention.reply_placeholder"
    case multiAgentAttentionSendReply = "multi_agent.attention.send_reply"
    case multiAgentAttentionApprove = "multi_agent.attention.approve"
    case multiAgentAttentionReject = "multi_agent.attention.reject"
    case multiAgentAttentionDismiss = "multi_agent.attention.dismiss"
    case multiAgentDiffTitle = "multi_agent.diff.title"
    case multiAgentDiffEmpty = "multi_agent.diff.empty"
    case multiAgentDiffAddComment = "multi_agent.diff.add_comment"
    case multiAgentDiffCommentPlaceholder = "multi_agent.diff.comment_placeholder"
    case multiAgentDiffSendComments = "multi_agent.diff.send_comments"
    case multiAgentDiffSendCountFormat = "multi_agent.diff.send_count_format"
    case multiAgentRunInspector = "multi_agent.run.inspector"
    case multiAgentRunTabTopology = "multi_agent.run.tab.topology"
    case multiAgentRunTabBoard = "multi_agent.run.tab.board"
    case multiAgentRunTabAudit = "multi_agent.run.tab.audit"
    case multiAgentRunBroadcastPlaceholder = "multi_agent.run.broadcast_placeholder"
    case multiAgentRunBroadcastSend = "multi_agent.run.broadcast_send"
    case multiAgentRunAbort = "multi_agent.run.abort"
    case multiAgentRunAbortCleanup = "multi_agent.run.abort_cleanup"
    case multiAgentRunSpawnWorker = "multi_agent.run.spawn_worker"
    case multiAgentRunBudgetFormat = "multi_agent.run.budget_format"
    case multiAgentWorktreeTitle = "multi_agent.worktree.title"
    case multiAgentWorktreeMergeSquash = "multi_agent.worktree.merge_squash"
    case multiAgentWorktreeKeepBranch = "multi_agent.worktree.keep_branch"
    case multiAgentWorktreeHandoffMain = "multi_agent.worktree.handoff_main"
    case multiAgentWorktreeDiscard = "multi_agent.worktree.discard"
    case multiAgentWorktreeOpenIDE = "multi_agent.worktree.open_ide"
    case multiAgentWorktreeConflictWarning = "multi_agent.worktree.conflict_warning"
    case multiAgentPermissionReadonly = "multi_agent.permission.readonly"
    case multiAgentPermissionWorktreeAuto = "multi_agent.permission.worktree_auto"
    case multiAgentPermissionFullAccess = "multi_agent.permission.full_access"
    case multiAgentQuickReviewNodeTitleFormat = "multi_agent.quick_review.node_title_format"
    case multiAgentQuickReviewGoalFormat = "multi_agent.quick_review.goal_format"
    case multiAgentWorktreeEditorFinder = "multi_agent.worktree.editor.finder"
    case multiAgentRunRoundCompactFormat = "multi_agent.run.round_compact_format"
    case multiAgentWorktreePortFormat = "multi_agent.worktree.port_format"
    case multiAgentRunMaxBudgetLabel = "multi_agent.run.max_budget_label"
    case multiAgentRunMaxBudgetPlaceholder = "multi_agent.run.max_budget_placeholder"
    case multiAgentBoardAddTaskPlaceholder = "multi_agent.board.add_task_placeholder"
    case multiAgentBoardTasksHeaderFormat = "multi_agent.board.tasks_header_format"
    case multiAgentBoardSharedNotes = "multi_agent.board.shared_notes"
    case multiAgentDiffLinePlaceholder = "multi_agent.diff.line_placeholder"
    case relayFallbackSourceTab = "relay.fallback.source_tab"
    case relayFallbackTargetTab = "relay.fallback.target_tab"
    case agentHistoryJumpToMessageAccessibility = "agent.history.jump_to_message_accessibility"
    case keyShift = "keyboard.shift"
    case keyShiftTab = "keyboard.shift_tab"
    case keyYesEnter = "keyboard.yes_enter"
    case keyNoEnter = "keyboard.no_enter"
    case errorTailscaleStorageUnavailable = "error.tailscale.storage_unavailable"
    case errorHostWebSocketUpgradeFailed = "error.host.websocket_upgrade_failed"
    case previewLocalhostMissingPort = "preview.localhost.missing_port"
    case previewLocalhostListenerStopped = "preview.localhost.listener_stopped"
    case previewCodeDefaultLanguage = "preview.code.default_language"
    case notificationDefaultTitle = "notification.default_title"
    case notificationBellBodyFormat = "notification.bell.body_format"
    case notificationExitedBodyFormat = "notification.exited.body_format"
    case notificationAttentionBodyFormat = "notification.attention.body_format"
    case tokenUsageCountFormat = "token_usage.count_format"
    case tokenUsageChartDateAxis = "token_usage.chart.date_axis"
    case tokenUsageTooltipInputFormat = "token_usage.tooltip.input_format"
    case tokenUsageTooltipCacheFormat = "token_usage.tooltip.cache_format"
    case tokenUsageTooltipOutputFormat = "token_usage.tooltip.output_format"
    case tokenUsageTooltipContextWindowFormat = "token_usage.tooltip.context_window_format"
    case tokenUsageTooltipContextFormat = "token_usage.tooltip.context_format"
}

/// Unified key + `.strings` localization facade shared across SwiftPM modules, macOS, and iOS.
public enum L10n {
    public static var currentLanguage: AppLanguage {
        LocalizationStore.shared.language
    }

    public static func setLanguage(_ identifier: String?) {
        LocalizationStore.shared.setLanguage(identifier)
    }

    public static func selectLanguage(_ language: AppLanguage, defaults: UserDefaults = .standard) {
        LocalizationStore.shared.selectLanguage(language, defaults: defaults)
    }

    public static func bundle(for language: AppLanguage) -> Bundle {
        LocalizationStore.shared.bundle(for: language)
    }

    public static func string(_ key: L10nKey) -> String {
        let language = LocalizationStore.shared.language
        let bundle = LocalizationStore.shared.bundle(for: language)
        return bundle.localizedString(forKey: key.rawValue, value: nil, table: "Localizable")
    }

    public static func string(_ key: L10nKey, _ arguments: CVarArg...) -> String {
        let language = LocalizationStore.shared.language
        let bundle = LocalizationStore.shared.bundle(for: language)
        let format = bundle.localizedString(forKey: key.rawValue, value: nil, table: "Localizable")
        return String(format: format, locale: Locale(identifier: language.rawValue), arguments: arguments)
    }

    public static func string(_ key: L10nKey, language: AppLanguage) -> String {
        let bundle = LocalizationStore.shared.bundle(for: language)
        return bundle.localizedString(forKey: key.rawValue, value: nil, table: "Localizable")
    }

    public static func string(_ key: L10nKey, language: AppLanguage, _ arguments: CVarArg...) -> String {
        let bundle = LocalizationStore.shared.bundle(for: language)
        let format = bundle.localizedString(forKey: key.rawValue, value: nil, table: "Localizable")
        return String(format: format, locale: Locale(identifier: language.rawValue), arguments: arguments)
    }

    /// Known localized prefixes used by `host.local_prefix` across all supported languages.
    public static let localHostPrefixes: [String] = [
        "Local · ",
        "Lokal · ",
        "本机 · ",
        "本機 · ",
        "ローカル · ",
        "로컬 · ",
    ]

    /// Strips a known localized local-host prefix from a stored host display label if present.
    public static func stripLocalHostPrefix(_ raw: String) -> String {
        for prefix in localHostPrefixes where raw.hasPrefix(prefix) {
            return String(raw.dropFirst(prefix.count))
        }
        return raw
    }

    /// Formats a local host display label using the current language.
    public static func localHostLabel(hostName: String) -> String {
        string(.hostLocalPrefix, hostName)
    }

    /// Formats a transcript message role (`user`, `assistant`, etc.) using the current language.
    public static func localizedHistoryRole(_ role: String) -> String {
        switch role.lowercased() {
        case "user": string(.terminalHistoryRoleUser)
        case "assistant": string(.terminalHistoryRoleAssistant)
        default: role.uppercased()
        }
    }

    /// Formats a remote session state string (`running`, `starting`, `lost`, etc.) for display.
    public static func sessionStateLabel(_ state: String) -> String {
        switch state.lowercased() {
        case "running": string(.terminalSessionStateRunning)
        case "starting": string(.terminalSessionStateStarting)
        case "dormant": string(.terminalSessionStateDormant)
        case "lost": string(.terminalSessionStateLost)
        default: state
        }
    }

    /// Maps structured backend API error codes (from `tentacle-host`) to localized messages.
    public static func localizedBackendError(code: String?, message: String?) -> String {
        if let code {
            switch code.uppercased() {
            case "UNAUTHORIZED": return string(.errorBackendUnauthorized)
            case "FORBIDDEN": return string(.errorBackendForbidden)
            case "NOT_FOUND": return string(.errorBackendNotFound)
            case "SESSION_NOT_FOUND": return string(.errorBackendSessionNotFound)
            case "SESSION_LOST": return string(.errorBackendSessionLost)
            case "REVISION_CONFLICT": return string(.errorBackendRevisionConflict)
            case "RESOURCE_EXHAUSTED": return string(.errorBackendResourceExhausted)
            case "IDEMPOTENCY_CONFLICT": return string(.errorBackendIdempotencyConflict)
            case "PERSISTENCE_FAILED": return string(.errorBackendPersistenceFailed)
            case "REQUEST_IN_PROGRESS": return string(.errorCreateInProgress)
            case "DEVICE_APPROVAL_REQUIRED": return string(.errorDeviceApprovalRequired)
            case "UNKNOWN_RESULT": return string(.errorBackendUnknownResult)
            case "INVALID_REQUEST": return string(.errorBackendInvalidRequest)
            case "FETCH_FAILED": return string(.errorBackendFetchFailed)
            case "FILE_NOT_FOUND": return string(.errorFileNotFound)
            case "FILE_UNREADABLE": return string(.errorFileUnreadable)
            case "FILE_TOO_LARGE": return string(.errorFileTooLarge)
            case "UNSUPPORTED_FILE_TYPE": return string(.errorFileUnsupported)
            default: break
            }
        }
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return message
        }
        return string(.errorHostRequestFailed)
    }

    /// Maps known diagnostic error messages from `tentacle-host` / `tentacle-power` to localized text.
    public static func localizedHostPowerError(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "closed-display helper is unavailable; approve it in system settings",
             "closed-display helper is not responding":
            return string(.hostClosedHelperUnavailable)
        case "invalid closed-display helper response":
            return string(.hostClosedInvalidResponse)
        case "keep-awake process exited; retrying automatically":
            return string(.hostPowerProcessExited)
        case "cannot determine mac power source", "cannot determine power source":
            return string(.hostPowerSourceUnavailable)
        case "unrecognized mac power source":
            return string(.hostPowerSourceUnrecognized)
        case "invalid keep-awake mode; expected off, ac, or always":
            return string(.hostPowerInvalidMode)
        case "power management command failed":
            return string(.hostClosedCommandFailed)
        case "cannot read original system sleep setting":
            return string(.hostClosedReadSleepFailed)
        case "cannot determine remaining battery":
            return string(.hostClosedBatteryUnavailable)
        case "system sleep setting did not change":
            return string(.hostClosedSleepUnchanged)
        case "cannot open sleep recovery journal", "cannot persist sleep recovery journal":
            return string(.hostClosedJournalFailed)
        case "invalid power request":
            return string(.hostClosedInvalidRequest)
        case "closed-display mode requires a team-signed, notarized tentacle build":
            return string(.hostClosedSigningRequired)
        default:
            return trimmed
        }
    }
}
