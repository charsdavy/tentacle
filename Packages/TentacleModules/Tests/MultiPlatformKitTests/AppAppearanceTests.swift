import Foundation
import Testing
import TentacleKit

@Suite("AppAppearance")
struct AppAppearanceTests {
    @Test("Resolves valid, case-insensitive, and fallback raw values")
    func resolveRawValues() {
        #expect(AppAppearance.resolve(nil) == .system)
        #expect(AppAppearance.resolve("") == .system)
        #expect(AppAppearance.resolve("unknown") == .system)
        #expect(AppAppearance.resolve("system") == .system)
        #expect(AppAppearance.resolve("light") == .light)
        #expect(AppAppearance.resolve("dark") == .dark)
        #expect(AppAppearance.resolve("  DARK \n") == .dark)
        #expect(AppAppearance.resolve("Light") == .light)
    }

    @Test("Persists and restores selected appearance via UserDefaults")
    func persistenceRoundTrip() {
        let suiteName = "AppAppearanceTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(AppAppearancePreferences.current(defaults: defaults) == .system)

        AppAppearancePreferences.set(.dark, defaults: defaults)
        #expect(defaults.string(forKey: AppAppearance.storageKey) == "dark")
        #expect(AppAppearancePreferences.current(defaults: defaults) == .dark)

        AppAppearancePreferences.set(.light, defaults: defaults)
        #expect(defaults.string(forKey: AppAppearance.storageKey) == "light")
        #expect(AppAppearancePreferences.current(defaults: defaults) == .light)

        AppAppearancePreferences.set(.system, defaults: defaults)
        #expect(defaults.string(forKey: AppAppearance.storageKey) == "system")
        #expect(AppAppearancePreferences.current(defaults: defaults) == .system)
    }

    @Test("Exposes localized titles in Chinese and English in expected order")
    func localizedTitlesAndOrder() {
        #expect(AppAppearance.allCases == [.system, .light, .dark])

        #expect(L10n.string(AppAppearance.system.localizationKey, language: .simplifiedChinese) == "跟随系统")
        #expect(L10n.string(AppAppearance.light.localizationKey, language: .simplifiedChinese) == "浅色")
        #expect(L10n.string(AppAppearance.dark.localizationKey, language: .simplifiedChinese) == "深色")

        #expect(L10n.string(AppAppearance.system.localizationKey, language: .english) == "System")
        #expect(L10n.string(AppAppearance.light.localizationKey, language: .english) == "Light")
        #expect(L10n.string(AppAppearance.dark.localizationKey, language: .english) == "Dark")
    }

    @Test("Resolves, persists, and maps AppIconChoice across primary and alternate icon names")
    func appIconChoiceBehavior() {
        #expect(AppIconChoice.allCases == [.classic, .titanium, .liquidGlass, .indieCraft, .forestSignal])
        #expect(AppIconChoice.resolve(nil) == .classic)
        #expect(AppIconChoice.resolve("unknown") == .classic)
        #expect(AppIconChoice.resolve("titanium") == .titanium)
        #expect(AppIconChoice.resolve("liquid-glass") == .liquidGlass)
        #expect(AppIconChoice.resolve("indie-craft") == .indieCraft)
        #expect(AppIconChoice.resolve("forest-signal") == .forestSignal)
        #expect(AppIconChoice.resolve("  CLASSIC \n") == .classic)

        #expect(AppIconChoice.classic.alternateIconName == nil)
        #expect(AppIconChoice.titanium.alternateIconName == "AppIconTitanium")
        #expect(AppIconChoice.liquidGlass.alternateIconName == "AppIconLiquidGlass")
        #expect(AppIconChoice.indieCraft.alternateIconName == "AppIconIndieCraft")
        #expect(AppIconChoice.forestSignal.alternateIconName == "AppIconForestSignal")

        #expect(AppIconChoice.fromAlternateIconName(nil) == .classic)
        #expect(AppIconChoice.fromAlternateIconName("AppIconTitanium") == .titanium)
        #expect(AppIconChoice.fromAlternateIconName("AppIconLiquidGlass") == .liquidGlass)
        #expect(AppIconChoice.fromAlternateIconName("AppIconIndieCraft") == .indieCraft)
        #expect(AppIconChoice.fromAlternateIconName("AppIconForestSignal") == .forestSignal)
        #expect(AppIconChoice.fromAlternateIconName("Other") == .classic)

        let suiteName = "AppIconTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(AppIconPreferences.current(defaults: defaults) == .classic)
        AppIconPreferences.set(.titanium, defaults: defaults)
        #expect(defaults.string(forKey: AppIconChoice.storageKey) == "titanium")
        #expect(AppIconPreferences.current(defaults: defaults) == .titanium)
        AppIconPreferences.set(.liquidGlass, defaults: defaults)
        #expect(AppIconPreferences.current(defaults: defaults) == .liquidGlass)
        AppIconPreferences.set(.indieCraft, defaults: defaults)
        #expect(AppIconPreferences.current(defaults: defaults) == .indieCraft)
        AppIconPreferences.set(.forestSignal, defaults: defaults)
        #expect(AppIconPreferences.current(defaults: defaults) == .forestSignal)
        AppIconPreferences.set(.classic, defaults: defaults)
        #expect(AppIconPreferences.current(defaults: defaults) == .classic)

        #expect(L10n.string(AppIconChoice.classic.localizationKey, language: .simplifiedChinese) == "经典负形")
        #expect(L10n.string(AppIconChoice.titanium.localizationKey, language: .simplifiedChinese) == "精密钛金")
        #expect(L10n.string(AppIconChoice.liquidGlass.localizationKey, language: .simplifiedChinese) == "液态玻璃")
        #expect(L10n.string(AppIconChoice.indieCraft.localizationKey, language: .simplifiedChinese) == "荧光章鱼")
        #expect(L10n.string(AppIconChoice.forestSignal.localizationKey, language: .simplifiedChinese) == "暗夜森林")
        #expect(L10n.string(AppIconChoice.classic.localizationKey, language: .english) == "Classic")
        #expect(L10n.string(AppIconChoice.titanium.localizationKey, language: .english) == "Titanium")
        #expect(L10n.string(AppIconChoice.liquidGlass.localizationKey, language: .english) == "Liquid Glass")
        #expect(L10n.string(AppIconChoice.indieCraft.localizationKey, language: .english) == "Indie Craft")
        #expect(L10n.string(AppIconChoice.forestSignal.localizationKey, language: .english) == "Forest Signal")
    }
}
