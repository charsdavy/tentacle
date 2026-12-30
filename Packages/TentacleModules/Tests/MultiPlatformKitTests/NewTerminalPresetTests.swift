import Foundation
import SwiftUI
import Testing
import TentacleKit
import TerminalUI
@testable import MultiPlatformKit
#if os(macOS)
import AppKit
#endif

struct NewTerminalPresetTests {
    @Test func presetOrderAndAgentsMatchMenuSpecification() {
        #expect(NewTerminalPreset.allCases == [
            .terminal,
            .antigravity,
            .codex,
            .claudeCode,
            .grok,
        ])
        #expect(NewTerminalPreset.agentPresets == [
            .antigravity,
            .codex,
            .claudeCode,
            .grok,
        ])

        #expect(NewTerminalPreset.terminal.agent == nil)
        #expect(NewTerminalPreset.antigravity.agent == .agy)
        #expect(NewTerminalPreset.codex.agent == .codex)
        #expect(NewTerminalPreset.claudeCode.agent == .claude)
        #expect(NewTerminalPreset.grok.agent == .grok)
    }

    @Test func launchScriptsAndFullAccessWarningsAreAccurate() {
        #expect(NewTerminalPreset.terminal.launchScript.isEmpty)
        #expect(NewTerminalPreset.terminal.requiresFullAccessWarning == false)

        #expect(NewTerminalPreset.antigravity.launchScript == "agy --dangerously-skip-permissions")
        #expect(NewTerminalPreset.antigravity.requiresFullAccessWarning == true)

        #expect(NewTerminalPreset.codex.launchScript == "codex --dangerously-bypass-approvals-and-sandbox")
        #expect(NewTerminalPreset.codex.requiresFullAccessWarning == true)

        #expect(NewTerminalPreset.claudeCode.launchScript == "claude --permission-mode bypassPermissions")
        #expect(NewTerminalPreset.claudeCode.requiresFullAccessWarning == true)

        #expect(NewTerminalPreset.grok.launchScript == "grok --permission-mode bypassPermissions")
        #expect(NewTerminalPreset.grok.requiresFullAccessWarning == true)
    }

    #if os(macOS)
    @MainActor
    @Test func newTerminalMenuRendersInDarkAndLightThemes() throws {
        let previousLang = L10n.currentLanguage
        L10n.setLanguage("zh-Hans")
        defer { L10n.setLanguage(previousLang.rawValue) }

        let outputDir = ProcessInfo.processInfo.environment["TENTACLE_RENDER_NEW_TERMINAL_MENU_DIR"]
        for (name, theme, hoveredPreset) in [
            ("dark", TerminalTheme.dark, NewTerminalPreset.claudeCode),
            ("light", TerminalTheme.light, NewTerminalPreset.antigravity),
        ] {
            let canvas = NewTerminalMenuPreviewCanvas(
                theme: theme,
                highlightedPreset: hoveredPreset
            )
            let renderer = ImageRenderer(content: canvas)
            renderer.scale = 2.0
            let image = try #require(renderer.cgImage)
            #expect(image.width > 400)
            #expect(image.height > 400)

            if let outputDir, !outputDir.isEmpty {
                let url = URL(fileURLWithPath: outputDir)
                    .appendingPathComponent("new-terminal-menu-\(name).png")
                let rep = NSBitmapImageRep(cgImage: image)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                try png.write(to: url)
            }
        }
    }
    #endif
}

#if os(macOS)
private struct PopoverArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct NewTerminalMenuPreviewCanvas: View {
    let theme: TerminalTheme
    let highlightedPreset: NewTerminalPreset

    private var canvas: Color { theme.background.swiftUIColor }
    private var surface: Color { theme.surfaceBackground.swiftUIColor }
    private var fg: Color { theme.foreground.swiftUIColor }
    private var accent: Color { theme.accent.swiftUIColor }
    private var border: Color { fg.opacity(theme.isDark ? 0.12 : 0.10) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Terminal window backdrop
            VStack(spacing: 0) {
                // Tab bar (matches WorkspaceTabBar geometry)
                HStack(spacing: 8) {
                    tabPill(title: "tentacle", agent: .agy, selected: true)
                    tabPill(title: "tentacle", agent: nil, selected: false)
                    // Active "+" button
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 28, height: 28)
                        .background(
                            accent.opacity(theme.isDark ? 0.16 : 0.11),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    Image(systemName: "xmark.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 28, height: 28)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(height: 42)
                .background(canvas)

                Rectangle()
                    .fill(border)
                    .frame(height: 1)

                // Subtle terminal body lines underneath for realistic context
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("sample@Mac")
                            .foregroundStyle(theme.ansi[2].swiftUIColor)
                        Text("~/projects/tentacle")
                            .foregroundStyle(theme.ansi[4].swiftUIColor)
                        Text("git:(develop)")
                            .foregroundStyle(theme.ansi[5].swiftUIColor)
                        Text("%")
                            .foregroundStyle(fg.opacity(0.65))
                    }
                    Text("swift test --package-path Packages/TentacleModules")
                        .foregroundStyle(fg.opacity(0.80))
                    Text("✔ Test run with 4 tests in 2 suites passed.")
                        .foregroundStyle(theme.ansi[2].swiftUIColor.opacity(0.85))
                    Spacer()
                }
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(canvas)
            }

            // Popover floating cleanly below the "+" button (centered under x = 16 + 132 + 8 + 132 + 8 + 14 = 310)
            VStack(spacing: -1) {
                PopoverArrowShape()
                    .fill(surface)
                    .frame(width: 16, height: 8)
                    .overlay {
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: 8))
                            p.addLine(to: CGPoint(x: 8, y: 0))
                            p.addLine(to: CGPoint(x: 16, y: 8))
                        }
                        .stroke(border, lineWidth: 1)
                    }
                    .zIndex(1)

                NewTerminalMenuView(highlightedPreset: highlightedPreset) { _ in }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(border, lineWidth: 1)
                    }
            }
            .shadow(
                color: Color.black.opacity(theme.isDark ? 0.45 : 0.16),
                radius: 16,
                x: 0,
                y: 8
            )
            .offset(x: 310 - 128, y: 37)
        }
        .frame(width: 520, height: 340)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(border, lineWidth: 1)
        }
        .environment(\.terminalTheme, theme)
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
    }

    private func tabPill(title: String, agent: TerminalAgent?, selected: Bool) -> some View {
        HStack(spacing: 8) {
            if let agent {
                TerminalAgentIconView(agent: agent, selected: selected)
            } else {
                Image(systemName: "terminal")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selected ? accent : fg.opacity(0.65))
            }
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(fg.opacity(selected ? 1 : 0.75))
                .lineLimit(1)
            Spacer(minLength: 0)
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(fg.opacity(selected ? 0.7 : 0.45))
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(width: 132, height: 28)
        .background(
            selected ? accent.opacity(theme.isDark ? 0.18 : 0.10) : .clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(selected ? accent.opacity(0.5) : .clear, lineWidth: 1)
        }
    }
}
#endif
