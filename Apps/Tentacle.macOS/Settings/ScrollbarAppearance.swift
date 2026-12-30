import AppKit
import SwiftUI

@MainActor
enum AppScrollbarAppearance {
    static func targetAlpha(isDark: Bool) -> CGFloat {
        isDark ? 0.50 : 0.28
    }

    static func targetAlpha(for appearance: NSAppearance) -> CGFloat {
        targetAlpha(isDark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    static func apply(to scrollView: NSScrollView, alpha: CGFloat) {
        for scroller in [scrollView.verticalScroller, scrollView.horizontalScroller] {
            guard let scroller, !scroller.isHidden, scroller.knobProportion > 0 else { continue }
            if abs(scroller.alphaValue - alpha) > 0.001 {
                scroller.alphaValue = alpha
            }
        }
    }

    static func apply(in window: NSWindow) {
        guard let contentView = window.contentView else { return }
        apply(in: contentView, alpha: targetAlpha(for: window.effectiveAppearance))
    }

    private static func apply(in view: NSView, alpha: CGFloat) {
        guard !view.isHidden else { return }
        if let scrollView = view as? NSScrollView {
            apply(to: scrollView, alpha: alpha)
        }
        for subview in view.subviews {
            apply(in: subview, alpha: alpha)
        }
    }
}

/// Styles the enclosing `NSScrollView` so sidebar content and page content share one scrollbar appearance.
struct AppScrollbarStyle: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        AppScrollbarProbe(colorScheme: colorScheme)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct AppScrollbarProbe: NSViewRepresentable {
    let colorScheme: ColorScheme

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.colorScheme = colorScheme
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.colorScheme = colorScheme
        view.applyStyle()
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        view.stopObserving()
    }

    final class ProbeView: NSView {
        var colorScheme: ColorScheme = .light
        private var styleObserver: (any NSObjectProtocol)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            applyStyle()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                startObserving()
                applyStyle()
            } else {
                stopObserving()
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyStyle()
        }

        override func layout() {
            super.layout()
            applyStyle()
        }

        private func startObserving() {
            guard styleObserver == nil else { return }
            styleObserver = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyStyle()
                }
            }
        }

        func stopObserving() {
            if let styleObserver {
                NotificationCenter.default.removeObserver(styleObserver)
                self.styleObserver = nil
            }
        }

        func applyStyle() {
            guard let scrollView = enclosingScrollView else { return }
            let alpha = AppScrollbarAppearance.targetAlpha(isDark: colorScheme == .dark)
            if let scroller = scrollView.verticalScroller,
               abs(scroller.alphaValue - alpha) > 0.001 {
                scroller.alphaValue = alpha
            }
        }
    }
}

/// Applies the shared scrollbar appearance to every scroll view in the host window,
/// including SwiftUI `List`, `Form`, and dynamically created page content.
struct WindowScrollbarAppearanceBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> BridgeView {
        BridgeView()
    }

    func updateNSView(_ view: BridgeView, context: Context) {
        view.apply(force: true)
    }

    static func dismantleNSView(_ view: BridgeView, coordinator: ()) {
        view.stopObserving()
    }

    final class BridgeView: NSView {
        private var observers: [any NSObjectProtocol] = []
        private weak var observedWindow: NSWindow?
        private var lastApply = Date.distantPast

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncWindowObservation()
            apply(force: true)
            Task { @MainActor [weak self] in
                self?.apply(force: true)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            apply(force: true)
        }

        override func layout() {
            super.layout()
            apply()
        }

        private func syncWindowObservation() {
            guard window !== observedWindow else { return }
            stopObserving()
            guard let window else { return }
            observedWindow = window

            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSWindow.didUpdateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.apply()
                }
            })
            observers.append(center.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.apply(force: true)
                }
            })
        }

        func stopObserving() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            observedWindow = nil
        }

        func apply(force: Bool = false) {
            guard let window else { return }
            let now = Date()
            if !force && now.timeIntervalSince(lastApply) < 0.05 { return }
            lastApply = now
            AppScrollbarAppearance.apply(in: window)
        }
    }
}
