import UIKit
import Observation
import TentacleKit
import TerminalUI

extension AppAppearance {
    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

extension UINavigationBarAppearance {
    /// Liquid Glass bars stay transparent so the page has no separate bar
    /// region; the system's soft scroll-edge treatment supplies the blur.
    /// Older systems keep the opaque bar.
    static var tentacleUsesLiquidGlass: Bool {
        if #available(iOS 26.0, *) {
            return true
        }
        return false
    }

    static func tentacleNavigationBarAppearance(
        backgroundColor: UIColor,
        theme: TerminalTheme
    ) -> UINavigationBarAppearance {
        let appearance = UINavigationBarAppearance()
        if tentacleUsesLiquidGlass {
            appearance.configureWithTransparentBackground()
            appearance.shadowColor = .clear
        } else {
            appearance.configureWithOpaqueBackground()
            appearance.backgroundColor = backgroundColor
            appearance.shadowColor = theme.borderColor
        }
        appearance.titleTextAttributes = [.foregroundColor: theme.foreground.platformColor]
        appearance.largeTitleTextAttributes = [.foregroundColor: theme.foreground.platformColor]
        return appearance
    }
}

extension UIViewController {
    /// On Liquid Glass the bar floats over the page, so edge-to-edge content
    /// starts at the view's top instead of below the navigation bar.
    var tentacleContentTopAnchor: NSLayoutYAxisAnchor {
        if #available(iOS 26.0, *) {
            return view.topAnchor
        }
        return view.safeAreaLayoutGuide.topAnchor
    }
}

extension UIScrollView {
    /// UIKit's default scroll-edge treatment can draw a hard cutoff and divider
    /// under the navigation bar. Prefer the soft Liquid Glass edge instead.
    func applyTentacleSoftScrollEdge() {
        if #available(iOS 26.0, *) {
            topEdgeEffect.style = .soft
        }
    }
}

extension UIView {
    /// Applies the soft scroll-edge style to every scroll view in this subtree.
    /// Must run before the navigation bar installs its edge effect.
    func applyTentacleSoftScrollEdges() {
        if let scrollView = self as? UIScrollView {
            scrollView.applyTentacleSoftScrollEdge()
        }
        for subview in subviews {
            subview.applyTentacleSoftScrollEdges()
        }
    }
}

/// Manages the iOS app's persisted Light / Dark / System appearance and terminal color palettes across all connected scenes.
@MainActor
@Observable
final class AppAppearanceManager {
    static let shared = AppAppearanceManager()
    static let didChangeNotification = Notification.Name("TentacleAppAppearanceDidChange")

    private(set) var appearance: AppAppearance
    private(set) var lightTheme: LightTerminalThemePreset
    private(set) var darkTheme: DarkTerminalThemePreset
    private(set) var appIcon: AppIconChoice

    private init() {
        appearance = AppAppearancePreferences.current()
        lightTheme = TerminalThemePreferences.light()
        darkTheme = TerminalThemePreferences.dark()
        if UIApplication.shared.supportsAlternateIcons {
            appIcon = AppIconChoice.fromAlternateIconName(UIApplication.shared.alternateIconName)
            AppIconPreferences.set(appIcon)
        } else {
            appIcon = AppIconPreferences.current()
        }
    }

    func resolvedTheme(isDark: Bool) -> TerminalTheme {
        TerminalTheme.resolved(isDark: isDark, lightPreset: lightTheme, darkPreset: darkTheme)
    }

    func resolvedTheme(for traits: UITraitCollection) -> TerminalTheme {
        let isDark: Bool
        switch appearance {
        case .system: isDark = traits.userInterfaceStyle == .dark
        case .light: isDark = false
        case .dark: isDark = true
        }
        return resolvedTheme(isDark: isDark)
    }

    func apply(to window: UIWindow) {
        let style = appearance.userInterfaceStyle
        if window.overrideUserInterfaceStyle != style {
            window.overrideUserInterfaceStyle = style
        }
        window.tintColor = dynamicAccentColor()
        window.backgroundColor = dynamicCanvasColor()
    }

    // SwiftUI resolves dynamic colors from its rendering queue. Snapshot
    // preferences on MainActor and keep the provider independent of the UI.
    private nonisolated static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { @Sendable traits in traits.userInterfaceStyle == .dark ? dark : light }
    }

    private func dynamicAccentColor() -> UIColor {
        Self.dynamic(light: resolvedTheme(isDark: false).controlTint,
                     dark: resolvedTheme(isDark: true).controlTint)
    }

    private func dynamicCanvasColor() -> UIColor {
        Self.dynamic(light: resolvedTheme(isDark: false).background.platformColor,
                     dark: resolvedTheme(isDark: true).background.platformColor)
    }

    func applyNavigationBarAppearance(
        to navigationItem: UINavigationItem,
        backgroundColor: UIColor,
        theme: TerminalTheme
    ) {
        let navAppearance = UINavigationBarAppearance.tentacleNavigationBarAppearance(
            backgroundColor: backgroundColor,
            theme: theme
        )
        navigationItem.standardAppearance = navAppearance
        navigationItem.scrollEdgeAppearance = navAppearance
        navigationItem.compactAppearance = navAppearance
        // Liquid Glass can supply its own monochrome tint even with a
        // window tint. Assign the current palette to the app's items.
        for item in (navigationItem.leftBarButtonItems ?? []) + (navigationItem.rightBarButtonItems ?? []) {
            item.tintColor = theme.controlTint
        }
    }

    func applyToolbarAppearance(
        to toolbar: UIToolbar,
        backgroundColor: UIColor,
        theme: TerminalTheme
    ) {
        let toolbarAppearance = UIToolbarAppearance()
        toolbarAppearance.configureWithOpaqueBackground()
        toolbarAppearance.backgroundColor = backgroundColor
        toolbarAppearance.shadowColor = theme.borderColor
        toolbar.standardAppearance = toolbarAppearance
        toolbar.scrollEdgeAppearance = toolbarAppearance
        toolbar.compactAppearance = toolbarAppearance
        toolbar.tintColor = theme.controlTint
    }

    func set(_ newAppearance: AppAppearance) {
        let persisted = AppAppearancePreferences.set(newAppearance)
        let changed = appearance != persisted
        appearance = persisted
        applyToConnectedWindows()
        if changed {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    func setLightTheme(_ preset: LightTerminalThemePreset) {
        let persisted = TerminalThemePreferences.setLight(preset)
        guard lightTheme != persisted || persisted == .custom else { return }
        lightTheme = persisted
        applyToConnectedWindows()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func setDarkTheme(_ preset: DarkTerminalThemePreset) {
        let persisted = TerminalThemePreferences.setDark(preset)
        guard darkTheme != persisted || persisted == .custom else { return }
        darkTheme = persisted
        applyToConnectedWindows()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func syncAppIconFromSystem() {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        let current = AppIconChoice.fromAlternateIconName(UIApplication.shared.alternateIconName)
        guard appIcon != current else { return }
        appIcon = AppIconPreferences.set(current)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func setAppIcon(_ choice: AppIconChoice, completion: (@MainActor (Error?) -> Void)? = nil) {
        guard UIApplication.shared.supportsAlternateIcons else {
            let persisted = AppIconPreferences.set(choice)
            if appIcon != persisted {
                appIcon = persisted
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            }
            completion?(nil)
            return
        }

        let targetName = choice.alternateIconName
        if UIApplication.shared.alternateIconName == targetName {
            let persisted = AppIconPreferences.set(choice)
            if appIcon != persisted {
                appIcon = persisted
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            }
            completion?(nil)
            return
        }

        UIApplication.shared.setAlternateIconName(targetName) { error in
            Task { @MainActor in
                if let error {
                    self.syncAppIconFromSystem()
                    completion?(error)
                    return
                }
                self.appIcon = AppIconPreferences.set(choice)
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
                completion?(nil)
            }
        }
    }

    func applyToConnectedWindows() {
        let style = appearance.userInterfaceStyle
        let accent = dynamicAccentColor()
        let canvas = dynamicCanvasColor()
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.windowLevel == .normal {
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
                window.tintColor = accent
                window.backgroundColor = canvas
            }
        }
    }

    /// Renders a crisp rounded palette swatch icon showing background, foreground, and accent dots for iOS menus and settings rows.
    static func paletteSwatchImage(for theme: TerminalTheme, size: CGSize = CGSize(width: 22, height: 22)) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 5.5)
            theme.background.platformColor.setFill()
            path.fill()

            // Mini syntax line
            let lineRect = CGRect(x: rect.minX + 3.5, y: rect.minY + 5.0, width: rect.width - 7.0, height: 2.5)
            theme.foreground.platformColor.withAlphaComponent(0.88).setFill()
            UIBezierPath(roundedRect: lineRect, cornerRadius: 1.25).fill()

            // Three semantic ANSI dots (green, blue, yellow)
            let dots: [TerminalTheme.RGB] = theme.ansi.count >= 5
                ? [theme.ansi[2], theme.ansi[4], theme.ansi[3]]
                : [theme.accent, theme.foreground, theme.caret]
            let dotSize: CGFloat = 3.4
            let spacing: CGFloat = 2.0
            let totalWidth = CGFloat(dots.count) * dotSize + CGFloat(dots.count - 1) * spacing
            var x = rect.midX - totalWidth / 2
            let y = rect.maxY - 6.8
            for dot in dots {
                dot.platformColor.setFill()
                UIBezierPath(ovalIn: CGRect(x: x, y: y, width: dotSize, height: dotSize)).fill()
                x += dotSize + spacing
            }

            let borderColor: UIColor = theme.isDark
                ? UIColor.white.withAlphaComponent(0.24)
                : UIColor.black.withAlphaComponent(0.16)
            borderColor.setStroke()
            path.lineWidth = 0.85
            path.stroke()
        }
        return image.withRenderingMode(.alwaysOriginal)
    }

    /// Renders a rounded squircle preview thumbnail of an AppIcon option for iOS settings cells and menus.
    static func appIconPreviewImage(
        for choice: AppIconChoice,
        traits: UITraitCollection? = nil,
        size: CGSize = CGSize(width: 24, height: 24)
    ) -> UIImage? {
        guard let source = UIImage(named: choice.previewAssetName, in: nil, compatibleWith: traits) else {
            return nil
        }
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            let cornerRadius = rect.width * 0.2237
            let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
            path.addClip()
            source.draw(in: rect)

            let isDark = traits?.userInterfaceStyle == .dark
            let borderColor: UIColor = isDark
                ? UIColor.white.withAlphaComponent(0.18)
                : UIColor.black.withAlphaComponent(0.12)
            borderColor.setStroke()
            path.lineWidth = 0.75
            path.stroke()
        }
        return image.withRenderingMode(.alwaysOriginal)
    }
}

extension TerminalTheme {
    var controlTint: UIColor {
        symbolColor(accent).platformColor
    }

    var labelOnAccent: UIColor {
        let fill = symbolColor(accent)
        let ink = background.contrastRatio(against: fill) >= 4.5 ? background : Self.labelColor(on: fill)
        return ink.platformColor
    }

    var positiveColor: UIColor {
        ansi.count > 2 ? symbolColor(ansi[2]).platformColor : .systemGreen
    }

    var warningColor: UIColor {
        ansi.count > 3 ? symbolColor(ansi[3]).platformColor : .systemOrange
    }

    var destructiveColor: UIColor {
        ansi.count > 1 ? symbolColor(ansi[1]).platformColor : .systemRed
    }

    var infoColor: UIColor {
        ansi.count > 4 ? symbolColor(ansi[4]).platformColor : controlTint
    }

    var cyanColor: UIColor {
        ansi.count > 6 ? symbolColor(ansi[6]).platformColor : controlTint
    }

    var borderColor: UIColor {
        foreground.platformColor.withAlphaComponent(isDark ? 0.16 : 0.12)
    }

    var secondaryForegroundColor: UIColor {
        foreground.platformColor.withAlphaComponent(isDark ? 0.68 : 0.65)
    }
}
