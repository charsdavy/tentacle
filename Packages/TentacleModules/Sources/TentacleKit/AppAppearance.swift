import Foundation

/// User-selected application appearance mode shared across iOS and macOS.
public enum AppAppearance: String, CaseIterable, Equatable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    public static let storageKey = "app.appearance"

    public static func resolve(_ rawValue: String?) -> AppAppearance {
        guard let rawValue else { return .system }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return AppAppearance(rawValue: normalized) ?? .system
    }

    public var localizationKey: L10nKey {
        switch self {
        case .system: return .settingsGeneralAppearanceSystem
        case .light: return .settingsGeneralAppearanceLight
        case .dark: return .settingsGeneralAppearanceDark
        }
    }

    public var localizedTitle: String {
        L10n.string(localizationKey)
    }

    public var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

/// Persistent preference helpers for reading and storing `AppAppearance`.
public enum AppAppearancePreferences {
    public static let storageKey = AppAppearance.storageKey

    public static func current(defaults: UserDefaults = .standard) -> AppAppearance {
        AppAppearance.resolve(defaults.string(forKey: storageKey))
    }

    @discardableResult
    public static func set(_ appearance: AppAppearance, defaults: UserDefaults = .standard) -> AppAppearance {
        defaults.set(appearance.rawValue, forKey: storageKey)
        return appearance
    }
}

/// User-selectable application icon style shared across iOS and macOS.
public enum AppIconChoice: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case classic = "classic"
    case titanium = "titanium"
    case liquidGlass = "liquid-glass"
    case indieCraft = "indie-craft"
    case forestSignal = "forest-signal"

    public static let storageKey = "app.icon"

    public var id: String { rawValue }

    public static func resolve(_ rawValue: String?) -> AppIconChoice {
        guard let rawValue else { return .classic }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return AppIconChoice(rawValue: normalized) ?? .classic
    }

    /// Resolves from iOS `UIApplication.shared.alternateIconName` (`nil` maps to primary `.classic`).
    public static func fromAlternateIconName(_ name: String?) -> AppIconChoice {
        guard let name else { return .classic }
        return Self.allCases.first { $0.alternateIconName == name } ?? .classic
    }

    /// Value passed to `UIApplication.shared.setAlternateIconName(_:)`. `nil` selects the primary `AppIcon`.
    public var alternateIconName: String? {
        switch self {
        case .classic: return nil
        case .titanium: return "AppIconTitanium"
        case .liquidGlass: return "AppIconLiquidGlass"
        case .indieCraft: return "AppIconIndieCraft"
        case .forestSignal: return "AppIconForestSignal"
        }
    }

    /// Asset catalog imageset name for crisp in-app icon previews.
    public var previewAssetName: String {
        switch self {
        case .titanium: return "AppIconPreviewTitanium"
        case .liquidGlass: return "AppIconPreviewLiquidGlass"
        case .indieCraft: return "AppIconPreviewIndieCraft"
        case .forestSignal: return "AppIconPreviewForestSignal"
        case .classic: return "AppIconPreviewClassic"
        }
    }

    /// Asset catalog imageset name for macOS Dock-inset runtime switching (`NSApp.applicationIconImage`).
    public var macOSDockAssetName: String {
        switch self {
        case .titanium: return "AppIconDockTitanium"
        case .liquidGlass: return "AppIconDockLiquidGlass"
        case .indieCraft: return "AppIconDockIndieCraft"
        case .forestSignal: return "AppIconDockForestSignal"
        case .classic: return "AppIconDockClassic"
        }
    }

    public var localizationKey: L10nKey {
        switch self {
        case .titanium: return .settingsGeneralIconTitanium
        case .liquidGlass: return .settingsGeneralIconLiquidGlass
        case .indieCraft: return .settingsGeneralIconIndieCraft
        case .forestSignal: return .settingsGeneralIconForestSignal
        case .classic: return .settingsGeneralIconClassic
        }
    }

    public var detailLocalizationKey: L10nKey {
        switch self {
        case .titanium: return .settingsGeneralIconTitaniumDetail
        case .liquidGlass: return .settingsGeneralIconLiquidGlassDetail
        case .indieCraft: return .settingsGeneralIconIndieCraftDetail
        case .forestSignal: return .settingsGeneralIconForestSignalDetail
        case .classic: return .settingsGeneralIconClassicDetail
        }
    }

    public var localizedTitle: String {
        L10n.string(localizationKey)
    }

    public var localizedDetail: String {
        L10n.string(detailLocalizationKey)
    }
}

/// Persistent preference helpers for reading and storing `AppIconChoice`.
public enum AppIconPreferences {
    public static let storageKey = AppIconChoice.storageKey

    public static func current(defaults: UserDefaults = .standard) -> AppIconChoice {
        AppIconChoice.resolve(defaults.string(forKey: storageKey))
    }

    @discardableResult
    public static func set(_ icon: AppIconChoice, defaults: UserDefaults = .standard) -> AppIconChoice {
        defaults.set(icon.rawValue, forKey: storageKey)
        return icon
    }
}

/// Curated light-mode terminal color palettes, preserving the original default alongside eye-friendly options.
public enum LightTerminalThemePreset: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case standard = "default"
    case warmPaper = "warm-paper"
    case matchaLeaf = "matcha-leaf"
    case softLinen = "soft-linen"
    case morningMist = "morning-mist"

    case snow
    case coast
    case apricot
    case lilac
    case reed
    case peony
    case fog
    case custom

    public static let storageKey = "terminal.theme.light"

    public var id: String { rawValue }

    public static func resolve(_ rawValue: String?) -> LightTerminalThemePreset {
        guard let rawValue else { return .standard }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return LightTerminalThemePreset(rawValue: normalized) ?? .standard
    }

    public var localizationKey: L10nKey {
        switch self {
        case .standard: return .settingsTerminalThemeLightDefault
        case .warmPaper: return .settingsTerminalThemeLightWarmPaper
        case .matchaLeaf: return .settingsTerminalThemeLightMatchaLeaf
        case .softLinen: return .settingsTerminalThemeLightSoftLinen
        case .morningMist: return .settingsTerminalThemeLightMorningMist
        case .snow: return .paletteSnow
        case .coast: return .paletteCoast
        case .apricot: return .paletteApricot
        case .lilac: return .paletteLilac
        case .reed: return .paletteReed
        case .peony: return .palettePeony
        case .fog: return .paletteFog
        case .custom: return .paletteCustom
        }
    }

    public var detailLocalizationKey: L10nKey {
        switch self {
        case .standard: return .settingsTerminalThemeLightDefaultDetail
        case .warmPaper: return .settingsTerminalThemeLightWarmPaperDetail
        case .matchaLeaf: return .settingsTerminalThemeLightMatchaLeafDetail
        case .softLinen: return .settingsTerminalThemeLightSoftLinenDetail
        case .morningMist: return .settingsTerminalThemeLightMorningMistDetail
        case .snow, .coast, .apricot, .lilac, .reed, .peony, .fog, .custom: return .settingsTerminalPaletteLight
        }
    }

    public var localizedTitle: String {
        L10n.string(localizationKey)
    }

    public var localizedDetail: String {
        L10n.string(detailLocalizationKey)
    }
}

/// Curated dark-mode terminal color palettes, preserving the original default alongside eye-friendly options.
public enum DarkTerminalThemePreset: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case standard = "default"
    case warmDusk = "warm-dusk"
    case pineMist = "pine-mist"
    case nordicSlate = "nordic-slate"
    case velvetRose = "velvet-rose"

    case oled
    case contrast
    case ink
    case lagoon
    case mulberry
    case cinder
    case moss
    case graphite
    case custom

    public static let storageKey = "terminal.theme.dark"

    public var id: String { rawValue }

    public static func resolve(_ rawValue: String?) -> DarkTerminalThemePreset {
        guard let rawValue else { return .standard }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return DarkTerminalThemePreset(rawValue: normalized) ?? .standard
    }

    public var localizationKey: L10nKey {
        switch self {
        case .standard: return .settingsTerminalThemeDarkDefault
        case .warmDusk: return .settingsTerminalThemeDarkWarmDusk
        case .pineMist: return .settingsTerminalThemeDarkPineMist
        case .nordicSlate: return .settingsTerminalThemeDarkNordicSlate
        case .velvetRose: return .settingsTerminalThemeDarkVelvetRose
        case .oled: return .paletteOled
        case .contrast: return .paletteContrast
        case .ink: return .paletteInk
        case .lagoon: return .paletteLagoon
        case .mulberry: return .paletteMulberry
        case .cinder: return .paletteCinder
        case .moss: return .paletteMoss
        case .graphite: return .paletteGraphite
        case .custom: return .paletteCustom
        }
    }

    public var detailLocalizationKey: L10nKey {
        switch self {
        case .standard: return .settingsTerminalThemeDarkDefaultDetail
        case .warmDusk: return .settingsTerminalThemeDarkWarmDuskDetail
        case .pineMist: return .settingsTerminalThemeDarkPineMistDetail
        case .nordicSlate: return .settingsTerminalThemeDarkNordicSlateDetail
        case .velvetRose: return .settingsTerminalThemeDarkVelvetRoseDetail
        case .oled, .contrast, .ink, .lagoon, .mulberry, .cinder, .moss, .graphite, .custom: return .settingsTerminalPaletteDark
        }
    }

    public var localizedTitle: String {
        L10n.string(localizationKey)
    }

    public var localizedDetail: String {
        L10n.string(detailLocalizationKey)
    }
}

/// Persistent preference helpers for independent Light and Dark terminal color palettes.
public enum TerminalThemePreferences {
    public static let lightStorageKey = LightTerminalThemePreset.storageKey
    public static let darkStorageKey = DarkTerminalThemePreset.storageKey

    public static func light(defaults: UserDefaults = .standard) -> LightTerminalThemePreset {
        LightTerminalThemePreset.resolve(defaults.string(forKey: lightStorageKey))
    }

    public static func dark(defaults: UserDefaults = .standard) -> DarkTerminalThemePreset {
        DarkTerminalThemePreset.resolve(defaults.string(forKey: darkStorageKey))
    }

    @discardableResult
    public static func setLight(_ preset: LightTerminalThemePreset, defaults: UserDefaults = .standard) -> LightTerminalThemePreset {
        defaults.set(preset.rawValue, forKey: lightStorageKey)
        return preset
    }

    @discardableResult
    public static func setDark(_ preset: DarkTerminalThemePreset, defaults: UserDefaults = .standard) -> DarkTerminalThemePreset {
        defaults.set(preset.rawValue, forKey: darkStorageKey)
        return preset
    }
}
