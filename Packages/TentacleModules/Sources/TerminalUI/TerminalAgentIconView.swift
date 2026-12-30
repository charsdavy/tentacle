import SwiftUI
import MultiPlatformKit
#if os(iOS)
import UIKit
#endif

/// System symbols for AI coding agents running inside a terminal tab or list row.
/// Agent identifiers this app does not know yet render a neutral robot fallback, so they
/// never look like a blank slot or like a plain terminal with no agent attached.
public struct TerminalAgentIconView: View {
    @Environment(\.colorScheme) private var colorScheme
    public let identity: TerminalAgentIdentity
    public let selected: Bool
    public let size: CGFloat

    public init(agent: TerminalAgent, selected: Bool = true, size: CGFloat = 14) {
        self.init(identity: .known(agent), selected: selected, size: size)
    }

    public init(identity: TerminalAgentIdentity, selected: Bool = true, size: CGFloat = 14) {
        self.identity = identity
        self.selected = selected
        self.size = size
    }

    private var scaleFactor: CGFloat {
        size / 14.0
    }

    public var body: some View {
        iconBody
            .frame(width: size, height: size)
            .opacity(selected ? 1.0 : 0.78)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var iconBody: some View {
        switch identity {
        case .known(let agent):
            knownAgentBody(agent)
        case .unsupported:
            UnsupportedAgentGlyph(
                tint: colorScheme == .dark
                    ? Color(white: 0.82)
                    : Color(white: 0.40)
            )
        }
    }

    private func knownAgentBody(_ agent: TerminalAgent) -> some View {
        let symbol: String = switch agent {
        case .agy: "arrow.up.circle.fill"
        case .codex: "terminal.fill"
        case .claude: "sun.max.fill"
        case .gemini: "sparkles"
        case .cursor: "cursorarrow.rays"
        case .copilot: "airplane"
        case .opencode: "chevron.left.forwardslash.chevron.right"
        case .aider: "sparkle.magnifyingglass"
        case .amp: "bolt.fill"
        case .goose: "bird.fill"
        case .kiro: "moon.stars.fill"
        case .qwen: "hexagon.fill"
        case .droid: "cpu.fill"
        case .grok: "globe"
        }
        return Image(systemName: symbol)
            .font(.system(size: 11.5 * scaleFactor, weight: .semibold))
            .foregroundStyle(Color.primary)
    }
}

#if os(iOS)
/// Cached Retina UIImage renderer for `TerminalAgentIconView`, suitable for UIKit cells, navigation headers, and menus.
@MainActor
public enum TerminalAgentIconImage {
    private struct CacheKey: Hashable {
        let identity: TerminalAgentIdentity
        let isDark: Bool
        let sizeTenths: Int
        let scaleTenths: Int
    }

    private static var cache: [CacheKey: UIImage] = [:]

    public static func image(
        for agent: TerminalAgent,
        isDark: Bool,
        size: CGFloat = 18,
        scale: CGFloat = 3.0
    ) -> UIImage? {
        image(for: .known(agent), isDark: isDark, size: size, scale: scale)
    }

    public static func image(
        for identity: TerminalAgentIdentity,
        isDark: Bool,
        size: CGFloat = 18,
        scale: CGFloat = 3.0
    ) -> UIImage? {
        let effectiveScale = scale > 0 ? scale : 2.0
        let key = CacheKey(
            identity: identity,
            isDark: isDark,
            sizeTenths: Int((size * 10).rounded()),
            scaleTenths: Int((effectiveScale * 10).rounded())
        )
        if let cached = cache[key] {
            return cached
        }
        let view = TerminalAgentIconView(identity: identity, selected: true, size: size)
            .environment(\.colorScheme, isDark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = effectiveScale
        renderer.proposedSize = ProposedViewSize(width: size, height: size)
        guard let rendered = renderer.uiImage else { return nil }
        let original = rendered.withRenderingMode(.alwaysOriginal)
        cache[key] = original
        return original
    }
}
#endif

/// Neutral robot-head mark for agent identifiers this app does not know yet.
/// Kept deliberately unbranded so an unrecognized agent never reads as a
/// plain terminal or as one of the supported agents.
private struct UnsupportedAgentGlyph: View {
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height) / 14.0
            let dx = (size.width - 14.0 * s) / 2.0
            let dy = (size.height - 14.0 * s) / 2.0

            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: dx + x * s, y: dy + y * s)
            }

            let head = Path(
                roundedRect: CGRect(x: dx + 2.5 * s, y: dy + 4.9 * s, width: 9.0 * s, height: 6.8 * s),
                cornerRadius: 2.2 * s,
                style: .continuous
            )
            context.stroke(
                head,
                with: .color(tint),
                style: StrokeStyle(lineWidth: 1.25 * s, lineCap: .round, lineJoin: .round)
            )

            var antenna = Path()
            antenna.move(to: point(7.0, 4.9))
            antenna.addLine(to: point(7.0, 3.4))
            let antennaTip = Path(ellipseIn: CGRect(
                x: dx + 6.2 * s,
                y: dy + 1.9 * s,
                width: 1.6 * s,
                height: 1.6 * s
            ))
            context.fill(antennaTip, with: .color(tint))
            context.stroke(
                antenna,
                with: .color(tint),
                style: StrokeStyle(lineWidth: 1.2 * s, lineCap: .round)
            )

            for eyeX in [5.25, 8.75] {
                let eye = Path(ellipseIn: CGRect(
                    x: dx + (eyeX - 0.88) * s,
                    y: dy + (8.3 - 0.88) * s,
                    width: 1.76 * s,
                    height: 1.76 * s
                ))
                context.fill(eye, with: .color(tint))
            }

            var mouth = Path()
            mouth.move(to: point(6.0, 10.15))
            mouth.addLine(to: point(8.0, 10.15))
            context.stroke(
                mouth,
                with: .color(tint),
                style: StrokeStyle(lineWidth: 1.0 * s, lineCap: .round)
            )
        }
    }
}
