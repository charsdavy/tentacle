import Foundation
import SwiftUI
import SwiftTerm
import TentacleKit
#if os(iOS)
import UIKit
public typealias PlatformColor = UIColor
#else
import AppKit
public typealias PlatformColor = NSColor
#endif

/// Curated Light and Dark terminal color themes with matched 16-color ANSI palettes,
/// ergonomic eye-care options for long sessions, and XTerm OSC 10/11 color reporting
/// so TUI apps (such as agy) accurately detect and render their own light and dark themes.
public struct TerminalTheme: Equatable, Sendable {
    public struct RGB: Equatable, Sendable {
        public let r: UInt8
        public let g: UInt8
        public let b: UInt8

        public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
            self.r = r
            self.g = g
            self.b = b
        }

        public var platformColor: PlatformColor {
            #if os(iOS)
            UIColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
            #else
            NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
            #endif
        }

        public var swiftUIColor: SwiftUI.Color {
            SwiftUI.Color(.sRGB, red: Double(r) / 255.0, green: Double(g) / 255.0, blue: Double(b) / 255.0, opacity: 1.0)
        }

        public var swiftTermColor: SwiftTerm.Color {
            SwiftTerm.Color(red8: UInt16(r), green8: UInt16(g), blue8: UInt16(b))
        }

        /// Formats as 16-bit XParseColor `rgb:RRRR/GGGG/BBBB` used by OSC 10/11 replies.
        public var xColor: String {
            let r16 = UInt16(r) * 257
            let g16 = UInt16(g) * 257
            let b16 = UInt16(b) * 257
            return String(format: "rgb:%04x/%04x/%04x", r16, g16, b16)
        }

        /// Formats as uppercase `#RRGGBB`.
        public var hexString: String {
            String(format: "#%02X%02X%02X", r, g, b)
        }

        /// WCAG 2.1 relative luminance in `[0.0, 1.0]`.
        public var relativeLuminance: Double {
            func linearize(_ channel: UInt8) -> Double {
                let s = Double(channel) / 255.0
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        /// WCAG 2.1 contrast ratio against another color in `[1.0, 21.0]`.
        public func contrastRatio(against other: RGB) -> Double {
            let l1 = relativeLuminance
            let l2 = other.relativeLuminance
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
    }

    public let isDark: Bool
    public let background: RGB
    public let sidebarBackground: RGB
    public let surfaceBackground: RGB
    public let foreground: RGB
    public let caret: RGB
    public let accent: RGB
    public let ansi: [RGB]

    public init(
        isDark: Bool,
        background: RGB,
        sidebarBackground: RGB? = nil,
        surfaceBackground: RGB? = nil,
        foreground: RGB,
        caret: RGB,
        accent: RGB? = nil,
        ansi: [RGB]
    ) {
        self.isDark = isDark
        self.background = background
        self.sidebarBackground = sidebarBackground ?? background
        self.surfaceBackground = surfaceBackground ?? background
        self.foreground = foreground
        self.caret = caret
        self.accent = accent ?? caret
        self.ansi = ansi
    }

    /// Choose legible text on a filled control, including custom ANSI colors.
    public static func labelColor(on fill: RGB) -> RGB {
        let black = RGB(0, 0, 0)
        let white = RGB(255, 255, 255)
        return black.contrastRatio(against: fill) >= white.contrastRatio(against: fill) ? black : white
    }

    /// An imported ANSI color may match the background. Keep terminal escape
    /// colors intact and use a readable fallback only for UI symbols.
    public func symbolColor(_ candidate: RGB) -> RGB {
        [background, sidebarBackground, surfaceBackground].allSatisfy {
            candidate.contrastRatio(against: $0) >= 3
        } ? candidate : foreground
    }

    public var colorScheme: TerminalColorScheme {
        isDark ? .dark : .light
    }

    public var swiftTermPalette: [SwiftTerm.Color] {
        ansi.map(\.swiftTermColor)
    }

    /// Representative semantic accent swatches (red, green, yellow, blue, magenta, cyan) for theme previews.
    public var previewSwatches: [RGB] {
        guard ansi.count >= 7 else { return [foreground, caret] }
        return [ansi[1], ansi[2], ansi[3], ansi[4], ansi[5], ansi[6]]
    }

    /// Unsolicited OSC 10 (foreground) + OSC 11 (background) report that keeps tmux's cached
    /// default colors synchronized with the client's active Light/Dark appearance and palette.
    public func oscColorReport() -> Data {
        Data("\u{1b}]10;\(foreground.xColor)\u{1b}\\\u{1b}]11;\(background.xColor)\u{1b}\\".utf8)
    }

    public static func resolved(
        isDark: Bool,
        lightPreset: LightTerminalThemePreset? = nil,
        darkPreset: DarkTerminalThemePreset? = nil,
        defaults: UserDefaults = .standard
    ) -> TerminalTheme {
        if isDark {
            return dark(preset: darkPreset ?? TerminalThemePreferences.dark(defaults: defaults), defaults: defaults)
        } else {
            return light(preset: lightPreset ?? TerminalThemePreferences.light(defaults: defaults), defaults: defaults)
        }
    }

    public static func dark(preset: DarkTerminalThemePreset, defaults: UserDefaults = .standard) -> TerminalTheme {
        switch preset {
        case .standard: return .dark
        case .warmDusk: return .darkWarmDusk
        case .pineMist: return .darkPineMist
        case .nordicSlate: return .darkNordicSlate
        case .velvetRose: return .darkVelvetRose
        case .contrast:
            return palette(dark: true, [
                0x050505, 0x101010, 0x181818, 0xFFFFFF, 0xFFFF80,
                0x141414, 0xFF8787, 0x66FF99, 0xFFE573, 0x87CEFF, 0xEF9DFF, 0x62F7FF, 0xE0E0E0,
                0x999999, 0xFFBFBF, 0xAEFFDA, 0xFFFCAE, 0xB7DFFF, 0xF8CDFF, 0xB9FFFF, 0xFFFFFF
            ])
        case .oled:
            return palette(dark: true, [
                0x000000, 0x0A0A0B, 0x121214, 0xBDBDBD, 0x95BAFA,
                0x0E0E0E, 0xDD8289, 0x82DD94, 0xDDC382, 0x82ABDD, 0xC482DD, 0x82DBDD, 0xAEAEAE,
                0x919098, 0xEAB3B8, 0xB3EABE, 0xEADBB3, 0xB3CCEA, 0xDBB3EA, 0xB3E9EA, 0xCDCDCD
            ])
        case .ink:
            return palette(dark: true, [
                0x09152B, 0x030F25, 0x0E1A30, 0xC7D0EB, 0xA0BFFD,
                0x172339, 0xDD8382, 0x82DD9D, 0xDDCC82, 0x82A2DD, 0xCE82DD, 0x82D2DD, 0xB8C1DC,
                0x919098, 0xEAB4B3, 0xB3EAC4, 0xEAE0B3, 0xB3C6EA, 0xE1B3EA, 0xB3E4EA, 0xD7E0FB
            ])
        case .lagoon:
            return palette(dark: true, [
                0x092426, 0x031E20, 0x0E292B, 0xC5DBD7, 0x5FD3CD,
                0x173234, 0xDD8292, 0x82DD8B, 0xDDBA82, 0x82B4DD, 0xBB82DD, 0x82DDD5, 0xB6CCC8,
                0x919098, 0xEAB3BD, 0xB3EAB8, 0xEAD5B3, 0xB3D1EA, 0xD6B3EA, 0xB3EAE6, 0xD5EBE7
            ])
        case .mulberry:
            return palette(dark: true, [
                0x26182D, 0x201227, 0x2B1D32, 0xE0CCE3, 0xE3A0CF,
                0x34263B, 0xDD8582, 0x82DD9F, 0xDDCE82, 0x82A0DD, 0xCF82DD, 0x82D1DD, 0xD1BDD4,
                0x919098, 0xEAB5B3, 0xB3EAC4, 0xEAE1B3, 0xB3C5EA, 0xE2B3EA, 0xB3E3EA, 0xF0DCF3
            ])
        case .cinder:
            return palette(dark: true, [
                0x281910, 0x22130A, 0x2D1E15, 0xDECFBE, 0xF6B85A,
                0x36271E, 0xDD8297, 0x82DD86, 0xDDB582, 0x82B8DD, 0xB782DD, 0x82DDD1, 0xCFC0AF,
                0x919098, 0xEAB3C0, 0xB3EAB6, 0xEAD2B3, 0xB3D4EA, 0xD3B3EA, 0xB3EAE3, 0xEEDFCE
            ])
        case .moss:
            return palette(dark: true, [
                0x162315, 0x101D0F, 0x1B281A, 0xC8DAC4, 0x99D178,
                0x243123, 0xDD8285, 0x82DD98, 0xDDC782, 0x82A6DD, 0xC982DD, 0x82D7DD, 0xB9CBB5,
                0x919098, 0xEAB3B5, 0xB3EAC1, 0xEADDB3, 0xB3C9EA, 0xDEB3EA, 0xB3E6EA, 0xD8EAD4
            ])
        case .graphite:
            return palette(dark: true, [
                0x181A1C, 0x121416, 0x1D1F21, 0xD3D5D8, 0xBFC9D2,
                0x26282A, 0xC8969D, 0x96C89E, 0xC8B796, 0x96AFC8, 0xB896C8, 0x96C8C6, 0xC4C6C9,
                0x919098, 0xDEC0C4, 0xC0DEC4, 0xDED4C0, 0xC0CFDE, 0xD4C0DE, 0xC0DEDD, 0xE3E5E8
            ])
        case .custom:
            return customPalette(dark: true, defaults: defaults, [
                0x1D1922, 0x17131C, 0x221E27, 0xDBD0DE, 0xC4A4EC,
                0x2B2730, 0xDD8286, 0x82DD97, 0xDDC682, 0x82A8DD, 0xC782DD, 0x82D8DD, 0xCCC1CF,
                0x919098, 0xEAB3B6, 0xB3EAC0, 0xEADCB3, 0xB3CAEA, 0xDDB3EA, 0xB3E7EA, 0xEBE0EE
            ])
        }
    }

    public static func light(preset: LightTerminalThemePreset, defaults: UserDefaults = .standard) -> TerminalTheme {
        switch preset {
        case .standard: return .light
        case .warmPaper: return .lightWarmPaper
        case .matchaLeaf: return .lightMatchaLeaf
        case .softLinen: return .lightSoftLinen
        case .morningMist: return .lightMorningMist
        case .snow:
            return palette(dark: false, [
                0xFFFFFF, 0xF9F9F9, 0xFBFBFB, 0x3E444C, 0x1445B7,
                0x555555, 0x701F2A, 0x1F702B, 0x70551F, 0x1F4770, 0x561F70, 0x1F706D, 0xE9E9E9,
                0x757176, 0x902735, 0x1B842B, 0x906D27, 0x275C90, 0x6F2790, 0x18817E, 0xFFFFFF
            ])
        case .coast:
            return palette(dark: false, [
                0xE5F5FA, 0xDFEFF4, 0xE1F1F6, 0x263F4B, 0x125375,
                0x3B4B50, 0x701F1F, 0x1F7036, 0x70601F, 0x1F3D70, 0x611F70, 0x1F6870, 0xCFDFE4,
                0x757176, 0x902727, 0x127B30, 0x7E6915, 0x274E90, 0x7D2790, 0x187781, 0xE9F9FE
            ])
        case .apricot:
            return palette(dark: false, [
                0xFFF0DF, 0xF9EAD9, 0xFBECDB, 0x52362B, 0x913A17,
                0x554635, 0x701F2E, 0x1F7027, 0x70511F, 0x1F4B70, 0x521F70, 0x1F7069, 0xE9DAC9,
                0x757176, 0x90273B, 0x157E20, 0x8D6524, 0x276190, 0x6A2790, 0x0F786F, 0xFFF4E3
            ])
        case .lilac:
            return palette(dark: false, [
                0xF1EDFF, 0xEBE7F9, 0xEDE9FB, 0x3F3655, 0x65429D,
                0x474355, 0x701F25, 0x1F702F, 0x70591F, 0x1F4370, 0x5A1F70, 0x1F6F70, 0xDBD7E9,
                0x757176, 0x902730, 0x127B27, 0x84661B, 0x275790, 0x742790, 0x0F7678, 0xF5F1FF
            ])
        case .reed:
            return palette(dark: false, [
                0xF3F5DB, 0xEDEFD5, 0xEFF1D7, 0x374024, 0x3A6114,
                0x494B31, 0x701F20, 0x1F7034, 0x705E1F, 0x1F3E70, 0x601F70, 0x1F6970, 0xDDDFC5,
                0x757176, 0x902729, 0x157E31, 0x816A18, 0x275090, 0x7B2790, 0x187881, 0xF7F9DF
            ])
        case .peony:
            return palette(dark: false, [
                0xFFECF2, 0xF9E6EC, 0xFBE8EE, 0x503243, 0x913153,
                0x554248, 0x701F30, 0x1F7024, 0x704E1F, 0x1F4E70, 0x501F70, 0x1F7067, 0xE9D6DC,
                0x757176, 0x90273E, 0x127B19, 0x8D6224, 0x276590, 0x662790, 0x0F786C, 0xFFF0F6
            ])
        case .fog:
            return palette(dark: false, [
                0xE9EEF0, 0xE3E8EA, 0xE5EAEC, 0x303B44, 0x285070,
                0x3F4446, 0x70211F, 0x1F7038, 0x70631F, 0x1F3A70, 0x641F70, 0x1F6570, 0xD3D8DA,
                0x757176, 0x902B27, 0x0F7831, 0x78670F, 0x274A90, 0x802790, 0x187381, 0xEDF2F4
            ])
        case .custom:
            return customPalette(dark: false, defaults: defaults, [
                0xF2F3EC, 0xECEDE6, 0xEEEFE8, 0x343F33, 0x39663F,
                0x484942, 0x701F2B, 0x1F702A, 0x70541F, 0x1F4970, 0x551F70, 0x1F706C, 0xDCDDD6,
                0x757176, 0x902737, 0x157E23, 0x8A6521, 0x275E90, 0x6D2790, 0x0F7873, 0xF6F7F0
            ])
        }
    }

    // MARK: - Dark Palettes

    /// Original default dark theme (preserved exact).
    public static let dark = TerminalTheme(
        isDark: true,
        background: RGB(0x1E, 0x1F, 0x25),
        sidebarBackground: RGB(0x18, 0x19, 0x1F),
        surfaceBackground: RGB(0x25, 0x27, 0x2F),
        foreground: RGB(0xE2, 0xE6, 0xEE),
        caret: RGB(0x7A, 0xAA, 0xE0),
        accent: RGB(0xAB, 0xD1, 0xFF),
        ansi: [
            RGB(0x28, 0x2C, 0x34), // 0 black
            RGB(0xE0, 0x6C, 0x75), // 1 red
            RGB(0x98, 0xC3, 0x79), // 2 green
            RGB(0xE5, 0xC0, 0x7B), // 3 yellow
            RGB(0x61, 0xAF, 0xEF), // 4 blue
            RGB(0xC6, 0x78, 0xDD), // 5 magenta
            RGB(0x56, 0xB6, 0xC2), // 6 cyan
            RGB(0xAB, 0xB2, 0xBF), // 7 white
            RGB(0x5C, 0x63, 0x70), // 8 brightBlack
            RGB(0xF4, 0x87, 0x90), // 9 brightRed
            RGB(0xB5, 0xDA, 0x96), // 10 brightGreen
            RGB(0xF2, 0xD2, 0x94), // 11 brightYellow
            RGB(0x82, 0xC4, 0xF8), // 12 brightBlue
            RGB(0xD8, 0x98, 0xEB), // 13 brightMagenta
            RGB(0x72, 0xCE, 0xD8), // 14 brightCyan
            RGB(0xF0, 0xF4, 0xF8), // 15 brightWhite
        ]
    )

    /// Warm Dusk (暖墨夜色) — low-blue-light warm espresso charcoal for late-night sessions.
    public static let darkWarmDusk = TerminalTheme(
        isDark: true,
        background: RGB(0x23, 0x21, 0x1E),
        sidebarBackground: RGB(0x1C, 0x1A, 0x17),
        surfaceBackground: RGB(0x2B, 0x28, 0x24),
        foreground: RGB(0xDD, 0xD5, 0xC7),
        caret: RGB(0xD9, 0xA8, 0x6C),
        accent: RGB(0xE0, 0xB4, 0x7A),
        ansi: [
            RGB(0x2E, 0x2B, 0x27), // 0 black
            RGB(0xE0, 0x7A, 0x6E), // 1 red
            RGB(0xA3, 0xBE, 0x7B), // 2 green
            RGB(0xDE, 0xC0, 0x78), // 3 yellow
            RGB(0x7A, 0xAA, 0xD1), // 4 blue
            RGB(0xC9, 0x8E, 0xB8), // 5 magenta
            RGB(0x74, 0xB8, 0xAE), // 6 cyan
            RGB(0xB5, 0xAD, 0xA0), // 7 white
            RGB(0x7E, 0x76, 0x6B), // 8 brightBlack
            RGB(0xEE, 0x94, 0x88), // 9 brightRed
            RGB(0xBA, 0xD3, 0x94), // 10 brightGreen
            RGB(0xEC, 0xD1, 0x8E), // 11 brightYellow
            RGB(0x97, 0xC2, 0xE4), // 12 brightBlue
            RGB(0xDC, 0xA7, 0xCD), // 13 brightMagenta
            RGB(0x8E, 0xCE, 0xC4), // 14 brightCyan
            RGB(0xEF, 0xE9, 0xDF), // 15 brightWhite
        ]
    )

    /// Pine Mist (松烟护眼) — muted deep pine-slate dark tuned to human peak mid-spectrum comfort.
    public static let darkPineMist = TerminalTheme(
        isDark: true,
        background: RGB(0x1F, 0x26, 0x23),
        sidebarBackground: RGB(0x19, 0x1F, 0x1C),
        surfaceBackground: RGB(0x26, 0x2F, 0x2B),
        foreground: RGB(0xD4, 0xDD, 0xD2),
        caret: RGB(0x83, 0xB8, 0x91),
        accent: RGB(0x8E, 0xC4, 0x9C),
        ansi: [
            RGB(0x2A, 0x33, 0x2F), // 0 black
            RGB(0xDF, 0x7E, 0x7A), // 1 red
            RGB(0x9D, 0xC4, 0x82), // 2 green
            RGB(0xD9, 0xBF, 0x77), // 3 yellow
            RGB(0x7C, 0xB0, 0xCE), // 4 blue
            RGB(0xC8, 0x92, 0xB8), // 5 magenta
            RGB(0x78, 0xBD, 0xB0), // 6 cyan
            RGB(0xA9, 0xB5, 0xAA), // 7 white
            RGB(0x75, 0x84, 0x7B), // 8 brightBlack
            RGB(0xED, 0x98, 0x94), // 9 brightRed
            RGB(0xB5, 0xD7, 0x9C), // 10 brightGreen
            RGB(0xE8, 0xD1, 0x8F), // 11 brightYellow
            RGB(0x98, 0xC6, 0xE0), // 12 brightBlue
            RGB(0xDA, 0xAA, 0xCC), // 13 brightMagenta
            RGB(0x92, 0xD2, 0xC6), // 14 brightCyan
            RGB(0xE7, 0xEF, 0xE5), // 15 brightWhite
        ]
    )

    /// Nordic Slate (静谧灰蓝) — lifted low-glare arctic slate reducing astigmatic halation.
    public static let darkNordicSlate = TerminalTheme(
        isDark: true,
        background: RGB(0x24, 0x29, 0x33),
        sidebarBackground: RGB(0x1E, 0x22, 0x2B),
        surfaceBackground: RGB(0x2C, 0x32, 0x3E),
        foreground: RGB(0xD6, 0xDC, 0xE8),
        caret: RGB(0x88, 0xB2, 0xD6),
        accent: RGB(0x94, 0xBE, 0xE0),
        ansi: [
            RGB(0x2E, 0x34, 0x40), // 0 black
            RGB(0xD9, 0x7B, 0x84), // 1 red
            RGB(0x9E, 0xC2, 0x8A), // 2 green
            RGB(0xE0, 0xC3, 0x82), // 3 yellow
            RGB(0x81, 0xAE, 0xD6), // 4 blue
            RGB(0xC0, 0x96, 0xC4), // 5 magenta
            RGB(0x7E, 0xBC, 0xC7), // 6 cyan
            RGB(0xB4, 0xBC, 0xC9), // 7 white
            RGB(0x7A, 0x84, 0x96), // 8 brightBlack
            RGB(0xE8, 0x94, 0x9D), // 9 brightRed
            RGB(0xB5, 0xD6, 0xA3), // 10 brightGreen
            RGB(0xEE, 0xD4, 0x9B), // 11 brightYellow
            RGB(0x9C, 0xC4, 0xE8), // 12 brightBlue
            RGB(0xD4, 0xAE, 0xD8), // 13 brightMagenta
            RGB(0x98, 0xD1, 0xDB), // 14 brightCyan
            RGB(0xE8, 0xED, 0xF5), // 15 brightWhite
        ]
    )

    /// Velvet Rose (暮色玫瑰) — low-saturation dusk plum charcoal with velvety ivory text.
    public static let darkVelvetRose = TerminalTheme(
        isDark: true,
        background: RGB(0x23, 0x20, 0x2E),
        sidebarBackground: RGB(0x1C, 0x1A, 0x26),
        surfaceBackground: RGB(0x2B, 0x27, 0x38),
        foreground: RGB(0xDB, 0xD8, 0xE8),
        caret: RGB(0xC5, 0xA8, 0xE8),
        accent: RGB(0xCB, 0xB0, 0xEC),
        ansi: [
            RGB(0x2F, 0x2B, 0x3D), // 0 black
            RGB(0xE3, 0x7E, 0x94), // 1 red
            RGB(0x94, 0xC4, 0xA4), // 2 green
            RGB(0xE2, 0xBE, 0x84), // 3 yellow
            RGB(0x7F, 0xB2, 0xDE), // 4 blue
            RGB(0xC7, 0x9E, 0xE8), // 5 magenta
            RGB(0x7B, 0xC0, 0xC8), // 6 cyan
            RGB(0xB2, 0xAE, 0xC2), // 7 white
            RGB(0x7E, 0x79, 0x92), // 8 brightBlack
            RGB(0xF0, 0x98, 0xAC), // 9 brightRed
            RGB(0xAD, 0xD6, 0xBA), // 10 brightGreen
            RGB(0xEE, 0xD0, 0x9E), // 11 brightYellow
            RGB(0x9A, 0xC6, 0xEC), // 12 brightBlue
            RGB(0xD8, 0xB6, 0xF2), // 13 brightMagenta
            RGB(0x95, 0xD3, 0xDA), // 14 brightCyan
            RGB(0xEC, 0xEA, 0xF5), // 15 brightWhite
        ]
    )

    // MARK: - Light Palettes

    /// Original default light theme (preserved exact).
    public static let light = TerminalTheme(
        isDark: false,
        background: RGB(0xF7, 0xF7, 0xFA),
        sidebarBackground: RGB(0xEF, 0xEF, 0xF4),
        surfaceBackground: RGB(0xFF, 0xFF, 0xFF),
        foreground: RGB(0x1F, 0x23, 0x28),
        caret: RGB(0x28, 0x64, 0xB4),
        accent: RGB(0x29, 0x66, 0xB8),
        ansi: [
            RGB(0x24, 0x29, 0x2F), // 0 black
            RGB(0xCF, 0x22, 0x2E), // 1 red
            RGB(0x11, 0x63, 0x29), // 2 green
            RGB(0x9A, 0x67, 0x00), // 3 yellow
            RGB(0x09, 0x69, 0xDA), // 4 blue
            RGB(0x82, 0x50, 0xDF), // 5 magenta
            RGB(0x1B, 0x7C, 0x83), // 6 cyan
            RGB(0x6E, 0x77, 0x81), // 7 white
            RGB(0x57, 0x60, 0x6A), // 8 brightBlack
            RGB(0xA4, 0x0E, 0x26), // 9 brightRed
            RGB(0x1A, 0x7F, 0x37), // 10 brightGreen
            RGB(0x7D, 0x4E, 0x00), // 11 brightYellow
            RGB(0x21, 0x8B, 0xFF), // 12 brightBlue
            RGB(0xA4, 0x75, 0xF9), // 13 brightMagenta
            RGB(0x31, 0x92, 0xAA), // 14 brightCyan
            RGB(0x8C, 0x95, 0x9F), // 15 brightWhite
        ]
    )

    /// Warm Paper (暖纸护眼) — natural book parchment reducing short-wavelength daylight glare.
    public static let lightWarmPaper = TerminalTheme(
        isDark: false,
        background: RGB(0xF4, 0xEF, 0xE6),
        sidebarBackground: RGB(0xEB, 0xE5, 0xDA),
        surfaceBackground: RGB(0xFA, 0xF6, 0xEE),
        foreground: RGB(0x36, 0x31, 0x2B),
        caret: RGB(0x2B, 0x66, 0x84),
        accent: RGB(0x2B, 0x66, 0x84),
        ansi: [
            RGB(0x38, 0x34, 0x2E), // 0 black
            RGB(0xB4, 0x38, 0x32), // 1 red
            RGB(0x2B, 0x6B, 0x38), // 2 green
            RGB(0x8A, 0x5D, 0x08), // 3 yellow
            RGB(0x1E, 0x5F, 0x9E), // 4 blue
            RGB(0x7E, 0x44, 0x99), // 5 magenta
            RGB(0x19, 0x6E, 0x72), // 6 cyan
            RGB(0x6E, 0x67, 0x5D), // 7 white
            RGB(0x68, 0x60, 0x55), // 8 brightBlack
            RGB(0x96, 0x27, 0x22), // 9 brightRed
            RGB(0x1F, 0x58, 0x2C), // 10 brightGreen
            RGB(0x70, 0x4A, 0x04), // 11 brightYellow
            RGB(0x16, 0x4E, 0x85), // 12 brightBlue
            RGB(0x66, 0x33, 0x80), // 13 brightMagenta
            RGB(0x12, 0x5A, 0x5E), // 14 brightCyan
            RGB(0x88, 0x80, 0x73), // 15 brightWhite
        ]
    )

    /// Matcha Leaf (豆沙护眼) — refined muted sage-green paper tuned for long daytime reading.
    public static let lightMatchaLeaf = TerminalTheme(
        isDark: false,
        background: RGB(0xEB, 0xF0, 0xE8),
        sidebarBackground: RGB(0xE1, 0xE8, 0xDD),
        surfaceBackground: RGB(0xF4, 0xF8, 0xF1),
        foreground: RGB(0x2B, 0x37, 0x2F),
        caret: RGB(0x27, 0x6B, 0x55),
        accent: RGB(0x27, 0x6B, 0x55),
        ansi: [
            RGB(0x2E, 0x3A, 0x32), // 0 black
            RGB(0xB0, 0x36, 0x38), // 1 red
            RGB(0x21, 0x6A, 0x36), // 2 green
            RGB(0x84, 0x5A, 0x0A), // 3 yellow
            RGB(0x1E, 0x5D, 0x96), // 4 blue
            RGB(0x7B, 0x43, 0x94), // 5 magenta
            RGB(0x17, 0x6B, 0x6B), // 6 cyan
            RGB(0x5E, 0x6B, 0x62), // 7 white
            RGB(0x58, 0x66, 0x5C), // 8 brightBlack
            RGB(0x92, 0x25, 0x28), // 9 brightRed
            RGB(0x17, 0x56, 0x2A), // 10 brightGreen
            RGB(0x6A, 0x47, 0x04), // 11 brightYellow
            RGB(0x15, 0x4C, 0x7E), // 12 brightBlue
            RGB(0x63, 0x32, 0x7B), // 13 brightMagenta
            RGB(0x10, 0x57, 0x57), // 14 brightCyan
            RGB(0x78, 0x86, 0x7C), // 15 brightWhite
        ]
    )

    /// Soft Linen (素雅暖灰) — matte low-glare warm stone for bright monitors.
    public static let lightSoftLinen = TerminalTheme(
        isDark: false,
        background: RGB(0xEB, 0xE7, 0xE0),
        sidebarBackground: RGB(0xE2, 0xDD, 0xD5),
        surfaceBackground: RGB(0xF5, 0xF2, 0xEC),
        foreground: RGB(0x31, 0x30, 0x2D),
        caret: RGB(0x32, 0x5F, 0x8C),
        accent: RGB(0x32, 0x5F, 0x8C),
        ansi: [
            RGB(0x35, 0x33, 0x30), // 0 black
            RGB(0xAD, 0x32, 0x31), // 1 red
            RGB(0x22, 0x66, 0x34), // 2 green
            RGB(0x80, 0x56, 0x08), // 3 yellow
            RGB(0x1B, 0x5A, 0x96), // 4 blue
            RGB(0x76, 0x40, 0x91), // 5 magenta
            RGB(0x15, 0x67, 0x6C), // 6 cyan
            RGB(0x62, 0x5E, 0x57), // 7 white
            RGB(0x5B, 0x57, 0x50), // 8 brightBlack
            RGB(0x8F, 0x22, 0x21), // 9 brightRed
            RGB(0x18, 0x52, 0x28), // 10 brightGreen
            RGB(0x66, 0x43, 0x03), // 11 brightYellow
            RGB(0x13, 0x49, 0x7D), // 12 brightBlue
            RGB(0x5E, 0x2F, 0x78), // 13 brightMagenta
            RGB(0x0F, 0x53, 0x58), // 14 brightCyan
            RGB(0x7A, 0x75, 0x6D), // 15 brightWhite
        ]
    )

    /// Morning Mist (晨雾微蓝) — calm overcast daylight paper with softened contrast.
    public static let lightMorningMist = TerminalTheme(
        isDark: false,
        background: RGB(0xEC, 0xF1, 0xF6),
        sidebarBackground: RGB(0xE2, 0xE8, 0xF0),
        surfaceBackground: RGB(0xF6, 0xF9, 0xFC),
        foreground: RGB(0x2A, 0x33, 0x40),
        caret: RGB(0x26, 0x5E, 0x94),
        accent: RGB(0x26, 0x5E, 0x94),
        ansi: [
            RGB(0x2D, 0x36, 0x42), // 0 black
            RGB(0xB5, 0x34, 0x3C), // 1 red
            RGB(0x1D, 0x6B, 0x3A), // 2 green
            RGB(0x85, 0x5C, 0x08), // 3 yellow
            RGB(0x1A, 0x5D, 0xA1), // 4 blue
            RGB(0x76, 0x45, 0x9E), // 5 magenta
            RGB(0x15, 0x6C, 0x78), // 6 cyan
            RGB(0x5F, 0x69, 0x75), // 7 white
            RGB(0x58, 0x63, 0x70), // 8 brightBlack
            RGB(0x96, 0x24, 0x2C), // 9 brightRed
            RGB(0x14, 0x57, 0x2D), // 10 brightGreen
            RGB(0x6B, 0x48, 0x04), // 11 brightYellow
            RGB(0x12, 0x4B, 0x85), // 12 brightBlue
            RGB(0x5F, 0x34, 0x82), // 13 brightMagenta
            RGB(0x0F, 0x58, 0x62), // 14 brightCyan
            RGB(0x7A, 0x85, 0x92), // 15 brightWhite
        ]
    )
}

private struct TerminalThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue: TerminalTheme = .light
}

public extension EnvironmentValues {
    var terminalTheme: TerminalTheme {
        get { self[TerminalThemeEnvironmentKey.self] }
        set { self[TerminalThemeEnvironmentKey.self] = newValue }
    }
}

#if os(macOS)
/// AppKit's prominent style can force white text on a light custom tint.
public struct TerminalPrimaryButtonStyle: ButtonStyle {
    @Environment(\.terminalTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        let fill = theme.symbolColor(theme.accent)
        let compact = size == .mini || size == .small
        configuration.label
            .foregroundStyle(TerminalTheme.labelColor(on: fill).swiftUIColor)
            .padding(.horizontal, compact ? 7 : 11)
            .padding(.vertical, compact ? 2 : 4)
            .background(fill.swiftUIColor, in: RoundedRectangle(cornerRadius: compact ? 5 : 7))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
    }
}
#endif
