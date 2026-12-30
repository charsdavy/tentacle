import Foundation
import Testing
import ConnectAPI
import TentacleKit
import MultiPlatformKit
@testable import TerminalUI

@Suite("TerminalTheme")
struct TerminalThemeTests {
    @Test("Preserves original default dark and light palettes verbatim")
    func preservesOriginalDefaultPalettes() {
        let dark = TerminalTheme.dark(preset: .standard)
        #expect(dark == TerminalTheme.dark)
        #expect(dark.isDark)
        #expect(dark.background == .init(0x1E, 0x1F, 0x25))
        #expect(dark.foreground == .init(0xE2, 0xE6, 0xEE))
        #expect(dark.caret == .init(0x7A, 0xAA, 0xE0))
        #expect(dark.ansi.count == 16)
        #expect(dark.ansi[0] == .init(0x28, 0x2C, 0x34))
        #expect(dark.ansi[1] == .init(0xE0, 0x6C, 0x75))
        #expect(dark.ansi[15] == .init(0xF0, 0xF4, 0xF8))

        let light = TerminalTheme.light(preset: .standard)
        #expect(light == TerminalTheme.light)
        #expect(!light.isDark)
        #expect(light.background == .init(0xF7, 0xF7, 0xFA))
        #expect(light.foreground == .init(0x1F, 0x23, 0x28))
        #expect(light.caret == .init(0x28, 0x64, 0xB4))
        #expect(light.ansi.count == 16)
        #expect(light.ansi[0] == .init(0x24, 0x29, 0x2F))
        #expect(light.ansi[1] == .init(0xCF, 0x22, 0x2E))
        #expect(light.ansi[15] == .init(0x8C, 0x95, 0x9F))
    }

    @Test("Resolves preset raw values and persists light/dark themes independently")
    func persistenceAndResolutionRoundTrip() {
        #expect(LightTerminalThemePreset.resolve(nil) == .standard)
        #expect(LightTerminalThemePreset.resolve("unknown") == .standard)
        #expect(LightTerminalThemePreset.resolve("  WARM-PAPER \n") == .warmPaper)
        #expect(LightTerminalThemePreset.resolve("matcha-leaf") == .matchaLeaf)

        #expect(DarkTerminalThemePreset.resolve(nil) == .standard)
        #expect(DarkTerminalThemePreset.resolve("unknown") == .standard)
        #expect(DarkTerminalThemePreset.resolve("  PINE-MIST \n") == .pineMist)
        #expect(DarkTerminalThemePreset.resolve("warm-dusk") == .warmDusk)

        let suiteName = "TerminalThemeTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(TerminalThemePreferences.light(defaults: defaults) == .standard)
        #expect(TerminalThemePreferences.dark(defaults: defaults) == .standard)
        #expect(TerminalTheme.resolved(isDark: false, defaults: defaults) == .light)
        #expect(TerminalTheme.resolved(isDark: true, defaults: defaults) == .dark)

        TerminalThemePreferences.setLight(.warmPaper, defaults: defaults)
        TerminalThemePreferences.setDark(.pineMist, defaults: defaults)

        #expect(TerminalThemePreferences.light(defaults: defaults) == .warmPaper)
        #expect(TerminalThemePreferences.dark(defaults: defaults) == .pineMist)
        #expect(TerminalTheme.resolved(isDark: false, defaults: defaults) == .lightWarmPaper)
        #expect(TerminalTheme.resolved(isDark: true, defaults: defaults) == .darkPineMist)

        defaults.set("background = #010206", forKey: TerminalTheme.customKey(true))
        TerminalThemePreferences.setDark(.custom, defaults: defaults)
        #expect(TerminalTheme.resolved(isDark: true, defaults: defaults).background == .init(1, 2, 6))
        #expect(TerminalTheme.resolved(isDark: false, defaults: defaults) == .lightWarmPaper)
    }

    @Test("All presets have valid 16-color ANSI palettes, distinct backgrounds, and OSC reports")
    func allPresetsStructuralIntegrity() {
        let darkThemes = DarkTerminalThemePreset.allCases.filter { $0 != .custom }.map { TerminalTheme.dark(preset: $0) }
        let lightThemes = LightTerminalThemePreset.allCases.filter { $0 != .custom }.map { TerminalTheme.light(preset: $0) }

        #expect(darkThemes.count == 13)
        #expect(lightThemes.count == 12)
        #expect(Set(darkThemes.map(\.background.hexString)).count == darkThemes.count)
        #expect(Set(lightThemes.map(\.background.hexString)).count == lightThemes.count)

        for theme in darkThemes {
            #expect(theme.isDark)
            #expect(theme.colorScheme == .dark)
            #expect(theme.ansi.count == 16)
            #expect(theme.previewSwatches.count == 6)
            #expect(TerminalProtocolReply.isSupported(theme.oscColorReport()))
        }

        for theme in lightThemes {
            #expect(!theme.isDark)
            #expect(theme.colorScheme == .light)
            #expect(theme.ansi.count == 16)
            #expect(theme.previewSwatches.count == 6)
            #expect(TerminalProtocolReply.isSupported(theme.oscColorReport()))
        }
    }

    @Test("All new eye-care themes satisfy ergonomic WCAG contrast and low-glare targets")
    func eyeCareContrastInvariants() {
        let chromaticIndices = [1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14]
        let eyeCareDark = DarkTerminalThemePreset.allCases
            .filter { $0 != .standard && $0 != .custom && $0 != .contrast }
            .map { ($0.rawValue, TerminalTheme.dark(preset: $0)) }
        let eyeCareLight = LightTerminalThemePreset.allCases
            .filter { $0 != .standard && $0 != .custom }
            .map { ($0.rawValue, TerminalTheme.light(preset: $0)) }

        for (name, theme) in eyeCareDark + eyeCareLight {
            let fgContrast = theme.foreground.contrastRatio(against: theme.background)
            #expect(fgContrast >= 9.5 && fgContrast <= 12.2, "Unexpected foreground contrast \(fgContrast) for \(name)")

            let sidebarContrast = theme.foreground.contrastRatio(against: theme.sidebarBackground)
            #expect(sidebarContrast >= 9.0, "Sidebar foreground contrast \(sidebarContrast) too low for \(name)")
            #expect(theme.sidebarBackground != theme.background, "Sidebar background should subtly differ from canvas for \(name)")

            let surfaceContrast = theme.foreground.contrastRatio(against: theme.surfaceBackground)
            #expect(surfaceContrast >= 9.0, "Surface foreground contrast \(surfaceContrast) too low for \(name)")

            let caretContrast = theme.caret.contrastRatio(against: theme.background)
            #expect(caretContrast >= 4.5, "Caret contrast \(caretContrast) too low for \(name)")

            let accentContrast = theme.accent.contrastRatio(against: theme.background)
            #expect(accentContrast >= 4.5, "Accent contrast \(accentContrast) too low for \(name)")

            let commentContrast = theme.ansi[8].contrastRatio(against: theme.background)
            #expect(commentContrast >= 3.5, "Comment (ANSI 8) contrast \(commentContrast) too low for \(name)")

            for idx in chromaticIndices {
                let ratio = theme.ansi[idx].contrastRatio(against: theme.background)
                #expect(ratio >= 4.5, "ANSI[\(idx)] contrast \(ratio) below AA 4.5:1 for \(name)")
            }
        }
    }

    @Test func controlsStayReadableOnAllSurfaces() throws {
        let palettes = LightTerminalThemePreset.allCases.map { TerminalTheme.light(preset: $0) }
            + DarkTerminalThemePreset.allCases.map { TerminalTheme.dark(preset: $0) }
        for theme in palettes {
            for fill in [theme.accent] + theme.ansi {
                #expect(TerminalTheme.labelColor(on: fill).contrastRatio(against: fill) >= 4.5)
                for surface in [theme.background, theme.sidebarBackground, theme.surfaceBackground] {
                    #expect(theme.symbolColor(fill).contrastRatio(against: surface) >= 3)
                }
            }
        }
        let custom = try TerminalTheme.dark.importColors("palette = 3=#1E1F25")
        #expect(custom.ansi[3] == custom.background)
        #expect(custom.symbolColor(custom.ansi[3]) == custom.foreground)
    }

    @Test func importedColorsAreDataOnly() throws {
        let theme = TerminalTheme.dark(preset: .contrast)
        #expect(theme.background.contrastRatio(against: theme.foreground) > 20)
        let saved = try theme.importColors(theme.colorFile)
        #expect(saved.ansi == theme.ansi)
        #expect(saved.foreground == theme.foreground)
        let edited = try theme.importColors("command = ignored\n# comment\npalette = 4=#0088FF")
        #expect(edited.ansi[4].hexString == "#0088FF")
        for invalid in ["config-file = /tmp/other", "palette = 256=#112233", "background = #FFFFFF", "cursor-color = #AA"] {
            #expect(throws: Error.self) { try theme.importColors(invalid) }
        }
    }

    @Test @MainActor
    func terminalSurfaceEnforcesWCAGTextContrast() {
        let connection = HostConnection(
            hostId: "theme-contrast",
            baseURL: URL(string: "https://localhost")!,
            token: "test"
        )
        let model = TerminalModel(connection: connection, sessionID: "theme-contrast")
        let surface = TerminalSurface(model: model, theme: .light)
        defer { surface.close() }

        #expect(surface.terminal.minimumContrastRatio == 4.5)
    }
}
