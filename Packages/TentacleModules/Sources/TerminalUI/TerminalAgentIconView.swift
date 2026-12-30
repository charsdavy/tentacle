import SwiftUI
import MultiPlatformKit
#if os(iOS)
import UIKit
#endif

/// Crisp vector brand marks for AI coding agents running inside a terminal tab or list row.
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

    @ViewBuilder
    private func knownAgentBody(_ agent: TerminalAgent) -> some View {
        switch agent {
        case .agy:
            AntigravityGlyph()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.259, green: 0.522, blue: 0.957),
                            Color(red: 0.204, green: 0.659, blue: 0.325),
                            Color(red: 0.984, green: 0.737, blue: 0.020),
                            Color(red: 0.918, green: 0.263, blue: 0.208),
                        ],
                        startPoint: .bottomLeading,
                        endPoint: .topTrailing
                    )
                )
        case .codex:
            CodexGlyph()
                .fill(
                    colorScheme == .dark ? Color.white : Color.black,
                    style: FillStyle(eoFill: true)
                )
        case .claude:
            ClaudeSunburstGlyph()
                .stroke(
                    colorScheme == .dark
                        ? Color(red: 0.91, green: 0.55, blue: 0.42)
                        : Color(red: 0.85, green: 0.47, blue: 0.34),
                    style: StrokeStyle(lineWidth: 1.35 * scaleFactor, lineCap: .round)
                )
        case .gemini:
            GeminiSparkleGlyph()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.30, green: 0.55, blue: 1.00),
                            Color(red: 0.61, green: 0.45, blue: 0.80),
                            Color(red: 0.85, green: 0.40, blue: 0.44),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        case .cursor:
            CursorPrismIcon(isDark: colorScheme == .dark)
        case .copilot:
            CopilotVisorIcon(
                tint: colorScheme == .dark
                    ? Color(red: 0.65, green: 0.55, blue: 0.98)
                    : Color(red: 0.43, green: 0.16, blue: 0.85),
                scale: scaleFactor
            )
        case .opencode:
            OpenCodeFrameIcon(
                tint: colorScheme == .dark
                    ? Color(red: 0.35, green: 0.80, blue: 0.98)
                    : Color(red: 0.02, green: 0.52, blue: 0.78),
                scale: scaleFactor
            )
        case .aider:
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 11.5 * scaleFactor, weight: .semibold))
                .foregroundStyle(
                    colorScheme == .dark
                        ? Color(red: 0.29, green: 0.87, blue: 0.50)
                        : Color(red: 0.09, green: 0.64, blue: 0.29)
                )
        case .amp:
            Image(systemName: "bolt.fill")
                .font(.system(size: 11.5 * scaleFactor, weight: .semibold))
                .foregroundStyle(
                    colorScheme == .dark
                        ? Color(red: 0.98, green: 0.75, blue: 0.14)
                        : Color(red: 0.85, green: 0.47, blue: 0.02)
                )
        case .goose:
            Image(systemName: "bird.fill")
                .font(.system(size: 11.0 * scaleFactor, weight: .semibold))
                .foregroundStyle(
                    colorScheme == .dark
                        ? Color(red: 0.22, green: 0.74, blue: 0.97)
                        : Color(red: 0.01, green: 0.52, blue: 0.78)
                )
        case .kiro:
            KiroSparkIcon(
                tint: colorScheme == .dark
                    ? Color(red: 0.75, green: 0.52, blue: 0.99)
                    : Color(red: 0.49, green: 0.23, blue: 0.93)
            )
        case .qwen:
            QwenCrystalGlyph()
                .fill(
                    colorScheme == .dark
                        ? Color(red: 0.51, green: 0.55, blue: 0.97)
                        : Color(red: 0.31, green: 0.27, blue: 0.90)
                )
        case .droid:
            Image(systemName: "cpu.fill")
                .font(.system(size: 11.0 * scaleFactor, weight: .semibold))
                .foregroundStyle(
                    colorScheme == .dark
                        ? Color(red: 0.98, green: 0.57, blue: 0.24)
                        : Color(red: 0.92, green: 0.35, blue: 0.05)
                )
        case .grok:
            GrokGlyph()
                .fill(
                    colorScheme == .dark ? Color.white : Color.black,
                    style: FillStyle(eoFill: true)
                )
        }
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

/// Smooth rising levitation arch ("A") mark for Antigravity (`agy`).
private struct AntigravityGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let x0 = rect.minX
        let y0 = rect.minY

        var p = Path()
        p.move(to: CGPoint(x: x0 + w * 0.50, y: y0 + h * 0.08))
        p.addCurve(
            to: CGPoint(x: x0 + w * 0.89, y: y0 + h * 0.86),
            control1: CGPoint(x: x0 + w * 0.66, y: y0 + h * 0.08),
            control2: CGPoint(x: x0 + w * 0.84, y: y0 + h * 0.58)
        )
        p.addQuadCurve(
            to: CGPoint(x: x0 + w * 0.74, y: y0 + h * 0.90),
            control: CGPoint(x: x0 + w * 0.90, y: y0 + h * 0.96)
        )
        p.addCurve(
            to: CGPoint(x: x0 + w * 0.50, y: y0 + h * 0.54),
            control1: CGPoint(x: x0 + w * 0.66, y: y0 + h * 0.72),
            control2: CGPoint(x: x0 + w * 0.60, y: y0 + h * 0.54)
        )
        p.addCurve(
            to: CGPoint(x: x0 + w * 0.26, y: y0 + h * 0.90),
            control1: CGPoint(x: x0 + w * 0.40, y: y0 + h * 0.54),
            control2: CGPoint(x: x0 + w * 0.34, y: y0 + h * 0.72)
        )
        p.addQuadCurve(
            to: CGPoint(x: x0 + w * 0.11, y: y0 + h * 0.86),
            control: CGPoint(x: x0 + w * 0.10, y: y0 + h * 0.96)
        )
        p.addCurve(
            to: CGPoint(x: x0 + w * 0.50, y: y0 + h * 0.08),
            control1: CGPoint(x: x0 + w * 0.16, y: y0 + h * 0.58),
            control2: CGPoint(x: x0 + w * 0.34, y: y0 + h * 0.08)
        )
        p.closeSubpath()
        return p
    }
}

/// Official OpenAI Codex mark (`codex`): six-lobe blossom silhouette with a `>_` terminal prompt cutout.
private struct CodexGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height) * 0.88
        let scale = side / 24.0
        let ox = rect.midX - side / 2.0
        let oy = rect.midY - side / 2.0

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * scale, y: oy + y * scale)
        }

        var p = Path()

        // Six-lobe outer blossom silhouette (6-fold rotational symmetry tilted -15°).
        let centerX: CGFloat = 12.0
        let centerY: CGFloat = 12.0
        let lobeOrbit: CGFloat = 6.025
        let lobeRadius: CGFloat = 6.180
        let cuspRadius = lobeOrbit * sqrt(3.0) / 2.0
            + sqrt(lobeRadius * lobeRadius - (lobeOrbit / 2.0) * (lobeOrbit / 2.0))

        for i in 0..<6 {
            let lobeAngle = CGFloat(-105.0 + Double(i) * 60.0) * .pi / 180.0
            let startCuspAngle = CGFloat(-135.0 + Double(i) * 60.0) * .pi / 180.0
            let endCuspAngle = CGFloat(-75.0 + Double(i) * 60.0) * .pi / 180.0

            let lcx = centerX + lobeOrbit * cos(lobeAngle)
            let lcy = centerY + lobeOrbit * sin(lobeAngle)
            let sx = centerX + cuspRadius * cos(startCuspAngle)
            let sy = centerY + cuspRadius * sin(startCuspAngle)
            let ex = centerX + cuspRadius * cos(endCuspAngle)
            let ey = centerY + cuspRadius * sin(endCuspAngle)

            let startAngle = Angle(radians: Double(atan2(sy - lcy, sx - lcx)))
            let endAngle = Angle(radians: Double(atan2(ey - lcy, ex - lcx)))

            if i == 0 {
                p.move(to: pt(sx, sy))
            }
            p.addArc(
                center: pt(lcx, lcy),
                radius: lobeRadius * scale,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: false
            )
        }
        p.closeSubpath()

        // Prompt chevron `>` cutout (single non-self-intersecting closed contour for eoFill).
        let r: CGFloat = 0.90
        let p0 = CGPoint(x: 6.55, y: 8.73)
        let p1 = CGPoint(x: 8.49, y: 12.06)
        let p2 = CGPoint(x: 6.55, y: 15.39)
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        let len = hypot(dx, dy)
        let ux = dy / len
        let uy = -dx / len
        let lx = dy / len
        let ly = dx / len
        let upperOuterAngle = Angle(radians: Double(atan2(uy, ux)))
        let upperInnerAngle = Angle(radians: Double(atan2(-uy, -ux)))
        let lowerOuterAngle = Angle(radians: Double(atan2(ly, lx)))
        let lowerInnerAngle = Angle(radians: Double(atan2(-ly, -lx)))
        let innerVertex = CGPoint(x: p1.x - r / (dy / len), y: p1.y)

        p.move(to: pt(p0.x + r * ux, p0.y + r * uy))
        p.addLine(to: pt(p1.x + r * ux, p1.y + r * uy))
        p.addArc(
            center: pt(p1.x, p1.y),
            radius: r * scale,
            startAngle: upperOuterAngle,
            endAngle: lowerOuterAngle,
            clockwise: false
        )
        p.addLine(to: pt(p2.x + r * lx, p2.y + r * ly))
        p.addArc(
            center: pt(p2.x, p2.y),
            radius: r * scale,
            startAngle: lowerOuterAngle,
            endAngle: lowerInnerAngle,
            clockwise: false
        )
        p.addLine(to: pt(innerVertex.x, innerVertex.y))
        p.addLine(to: pt(p0.x - r * ux, p0.y - r * uy))
        p.addArc(
            center: pt(p0.x, p0.y),
            radius: r * scale,
            startAngle: upperInnerAngle,
            endAngle: upperOuterAngle,
            clockwise: false
        )
        p.closeSubpath()

        // Underscore `_` pill cutout aligned with chevron baseline.
        let barRect = CGRect(
            x: ox + (12.73 - r) * scale,
            y: oy + (15.39 - r) * scale,
            width: (4.85 + 2.0 * r) * scale,
            height: 2.0 * r * scale
        )
        p.addRoundedRect(in: barRect, cornerSize: CGSize(width: r * scale, height: r * scale))

        return p
    }
}

/// Radial sunburst asterisk for Anthropic Claude Code (`claude`).
private struct ClaudeSunburstGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let outerLong = min(rect.width, rect.height) * 0.45
        let outerShort = min(rect.width, rect.height) * 0.34
        let inner = min(rect.width, rect.height) * 0.12
        var p = Path()
        let rays = 10
        for i in 0..<rays {
            let angle = Double(i) * (2.0 * .pi / Double(rays)) - .pi / 2.0
            let outer = i.isMultiple(of: 2) ? outerLong : outerShort
            let dx = CGFloat(cos(angle))
            let dy = CGFloat(sin(angle))
            p.move(to: CGPoint(x: cx + dx * inner, y: cy + dy * inner))
            p.addLine(to: CGPoint(x: cx + dx * outer, y: cy + dy * outer))
        }
        return p
    }
}

/// Four-point concave sparkle star for Google Gemini CLI (`gemini`).
private struct GeminiSparkleGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.46
        let k = r * 0.18
        var p = Path()
        p.move(to: CGPoint(x: cx, y: cy - r))
        p.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + k, y: cy - k))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx + k, y: cy + k))
        p.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - k, y: cy + k))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx - k, y: cy - k))
        p.closeSubpath()
        return p
    }
}

/// Isometric 3D prism icon for Cursor Agent (`cursor`).
private struct CursorPrismIcon: View {
    let isDark: Bool

    var body: some View {
        let base = isDark ? Color.white : Color(red: 0.12, green: 0.15, blue: 0.22)
        Canvas { context, size in
            let cx = size.width / 2
            let cy = size.height / 2
            let r = min(size.width, size.height) * 0.44
            let pts: [CGPoint] = (0..<6).map { i in
                let a = Double(i) * (.pi / 3.0) - .pi / 2.0
                return CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
            }
            let center = CGPoint(x: cx, y: cy)

            var topFace = Path()
            topFace.addLines([pts[5], pts[0], pts[1], center])
            topFace.closeSubpath()
            context.fill(topFace, with: .color(base.opacity(0.92)))

            var rightFace = Path()
            rightFace.addLines([center, pts[1], pts[2], pts[3]])
            rightFace.closeSubpath()
            context.fill(rightFace, with: .color(base.opacity(0.60)))

            var leftFace = Path()
            leftFace.addLines([center, pts[3], pts[4], pts[5]])
            leftFace.closeSubpath()
            context.fill(leftFace, with: .color(base.opacity(0.35)))
        }
    }
}

/// Stylized goggles/visor silhouette for GitHub Copilot (`copilot`).
private struct CopilotVisorIcon: View {
    let tint: Color
    let scale: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5 * scale, style: .continuous)
                .stroke(tint, lineWidth: 1.35 * scale)
                .frame(width: 12.5 * scale, height: 8.5 * scale)
            HStack(spacing: 2.5 * scale) {
                Capsule()
                    .fill(tint)
                    .frame(width: 2.2 * scale, height: 3.6 * scale)
                Capsule()
                    .fill(tint)
                    .frame(width: 2.2 * scale, height: 3.6 * scale)
            }
        }
    }
}

/// Nested geometric square frame for OpenCode (`opencode`).
private struct OpenCodeFrameIcon: View {
    let tint: Color
    let scale: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2.5 * scale, style: .continuous)
                .stroke(tint, lineWidth: 1.4 * scale)
                .frame(width: 11.5 * scale, height: 11.5 * scale)
            RoundedRectangle(cornerRadius: 1.0 * scale, style: .continuous)
                .fill(tint)
                .frame(width: 4.5 * scale, height: 4.5 * scale)
        }
    }
}

/// Ghost-spark silhouette for Kiro (`kiro`).
private struct KiroSparkIcon: View {
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            var bodyPath = Path()
            bodyPath.move(to: CGPoint(x: w * 0.22, y: h * 0.85))
            bodyPath.addLine(to: CGPoint(x: w * 0.22, y: h * 0.44))
            bodyPath.addQuadCurve(
                to: CGPoint(x: w * 0.50, y: h * 0.14),
                control: CGPoint(x: w * 0.22, y: h * 0.14)
            )
            bodyPath.addQuadCurve(
                to: CGPoint(x: w * 0.78, y: h * 0.44),
                control: CGPoint(x: w * 0.78, y: h * 0.14)
            )
            bodyPath.addLine(to: CGPoint(x: w * 0.78, y: h * 0.85))
            bodyPath.addQuadCurve(
                to: CGPoint(x: w * 0.58, y: h * 0.78),
                control: CGPoint(x: w * 0.68, y: h * 0.90)
            )
            bodyPath.addQuadCurve(
                to: CGPoint(x: w * 0.42, y: h * 0.78),
                control: CGPoint(x: w * 0.50, y: h * 0.72)
            )
            bodyPath.addQuadCurve(
                to: CGPoint(x: w * 0.22, y: h * 0.85),
                control: CGPoint(x: w * 0.32, y: h * 0.90)
            )
            bodyPath.closeSubpath()
            context.fill(bodyPath, with: .color(tint))
        }
    }
}

/// Six-point hexagonal crystal star for Qwen Code (`qwen`).
private struct QwenCrystalGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let outer = min(rect.width, rect.height) * 0.46
        let inner = min(rect.width, rect.height) * 0.22
        var p = Path()
        for i in 0..<12 {
            let a = Double(i) * (.pi / 6.0) - .pi / 2.0
            let r = i.isMultiple(of: 2) ? outer : inner
            let pt = CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Slashed singularity orbit mark for xAI Grok (`grok`).
private struct GrokGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height) * 0.90
        let scale = side / 24.0
        let ox = rect.midX - side / 2.0
        let oy = rect.midY - side / 2.0

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * scale, y: oy + y * scale)
        }

        var p = Path()
        // Lower-right crescent & ascending diagonal slash
        p.move(to: pt(9.270, 15.290))
        p.addLine(to: pt(17.248, 9.393))
        p.addCurve(to: pt(18.385, 9.665), control1: pt(17.639, 9.103), control2: pt(18.198, 9.216))
        p.addCurve(to: pt(16.975, 16.834), control1: pt(19.365, 12.034), control2: pt(18.927, 14.880))
        p.addCurve(to: pt(9.826, 18.240), control1: pt(15.024, 18.788), control2: pt(12.308, 19.216))
        p.addLine(to: pt(7.115, 19.497))
        p.addCurve(to: pt(18.677, 18.544), control1: pt(11.004, 22.158), control2: pt(15.726, 21.500))
        p.addCurve(to: pt(21.065, 10.124), control1: pt(21.018, 16.200), control2: pt(21.743, 13.005))
        p.addLine(to: pt(21.071, 10.131))
        p.addCurve(to: pt(23.821, 0.748), control1: pt(20.088, 5.899), control2: pt(21.313, 4.207))
        p.addCurve(to: pt(24.000, 0.500), control1: pt(23.881, 0.666), control2: pt(23.941, 0.584))
        p.addLine(to: pt(20.699, 3.805))
        p.addLine(to: pt(20.699, 3.795))
        p.addLine(to: pt(9.267, 15.292))
        p.closeSubpath()

        // Upper-left arc & descending tail
        p.move(to: pt(7.623, 16.723))
        p.addCurve(to: pt(7.694, 7.539), control1: pt(4.831, 14.053), control2: pt(5.313, 9.922))
        p.addCurve(to: pt(14.860, 6.114), control1: pt(9.455, 5.776), control2: pt(12.341, 5.056))
        p.addLine(to: pt(17.565, 4.864))
        p.addCurve(to: pt(15.736, 3.864), control1: pt(17.003, 4.450), control2: pt(16.388, 4.114))
        p.addCurve(to: pt(5.984, 5.830), control1: pt(12.386, 2.493), control2: pt(8.541, 3.268))
        p.addCurve(to: pt(4.022, 15.594), control1: pt(3.451, 8.366), control2: pt(2.654, 12.266))
        p.addCurve(to: pt(1.682, 21.616), control1: pt(5.044, 18.081), control2: pt(3.369, 19.840))
        p.addCurve(to: pt(0.000, 23.541), control1: pt(1.083, 22.246), control2: pt(0.483, 22.875))
        p.addLine(to: pt(7.620, 16.726))
        p.closeSubpath()

        return p
    }
}
