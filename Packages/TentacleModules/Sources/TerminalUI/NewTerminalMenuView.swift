import SwiftUI
import TentacleKit
import MultiPlatformKit

/// Themed popover menu shown when clicking the "+" new-terminal button on macOS.
/// Lists a standard shell alongside AI coding agent presets that launch with full-access
/// permissions, pairing each agent entry with an explicit warning icon.
public struct NewTerminalMenuView: View {
    @Environment(\.terminalTheme) private var terminalTheme

    public let highlightedPreset: NewTerminalPreset?
    public let onSelect: (NewTerminalPreset) -> Void

    public init(
        highlightedPreset: NewTerminalPreset? = nil,
        onSelect: @escaping (NewTerminalPreset) -> Void
    ) {
        self.highlightedPreset = highlightedPreset
        self.onSelect = onSelect
    }

    private var foreground: Color {
        terminalTheme.foreground.swiftUIColor
    }

    private var surface: Color {
        terminalTheme.surfaceBackground.swiftUIColor
    }

    private var border: Color {
        foreground.opacity(terminalTheme.isDark ? 0.12 : 0.10)
    }

    private var selection: Color {
        terminalTheme.accent.swiftUIColor.opacity(terminalTheme.isDark ? 0.16 : 0.11)
    }

    private var accent: Color {
        terminalTheme.accent.swiftUIColor
    }

    private var warningColor: Color {
        terminalTheme.ansi.count > 3 ? terminalTheme.ansi[3].swiftUIColor : .orange
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            NewTerminalMenuItemRow(
                preset: .terminal,
                title: L10n.string(.menuTerminal),
                shortcut: "⌘N",
                tooltip: L10n.string(.workspaceNewTerminalShortcutHelp),
                accessibilityLabel: L10n.string(.menuTerminal),
                isHighlighted: highlightedPreset == .terminal,
                foreground: foreground,
                accent: accent,
                selection: selection,
                warningColor: warningColor,
                action: { onSelect(.terminal) }
            )

            menuDivider
                .padding(.vertical, 4)

            Text(L10n.string(.workspaceNewTerminalAgentsSection))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(foreground.opacity(0.48))
                .padding(.horizontal, 8)
                .padding(.top, 1)
                .padding(.bottom, 2)

            ForEach(NewTerminalPreset.agentPresets) { preset in
                if let agent = preset.agent {
                    NewTerminalMenuItemRow(
                        preset: preset,
                        title: agent.displayName,
                        shortcut: nil,
                        tooltip: L10n.string(.workspaceNewTerminalFullAccessTooltip, preset.launchScript),
                        accessibilityLabel: L10n.string(.workspaceNewTerminalAgentAccessibility, agent.displayName),
                        isHighlighted: highlightedPreset == preset,
                        foreground: foreground,
                        accent: accent,
                        selection: selection,
                        warningColor: warningColor,
                        action: { onSelect(preset) }
                    )
                }
            }

            menuDivider
                .padding(.top, 5)
                .padding(.bottom, 4)

            HStack(alignment: .center, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(warningColor.opacity(0.88))
                    .accessibilityHidden(true)
                Text(L10n.string(.workspaceNewTerminalFullAccessHint))
                    .font(.system(size: 10.5))
                    .foregroundStyle(foreground.opacity(0.56))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
        }
        .padding(6)
        .frame(width: 256)
        .background(surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-terminal-menu-popover")
    }

    private var menuDivider: some View {
        Rectangle()
            .fill(border)
            .frame(height: 1)
            .padding(.horizontal, 6)
    }
}

private struct NewTerminalMenuItemRow: View {
    @State private var hovered = false

    let preset: NewTerminalPreset
    let title: String
    let shortcut: String?
    let tooltip: String
    let accessibilityLabel: String
    let isHighlighted: Bool
    let foreground: Color
    let accent: Color
    let selection: Color
    let warningColor: Color
    let action: () -> Void

    private var isActive: Bool {
        hovered || isHighlighted
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Group {
                    if let agent = preset.agent {
                        TerminalAgentIconView(agent: agent, selected: true, size: 15)
                    } else {
                        Image(systemName: "terminal")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isActive ? accent : foreground.opacity(0.78))
                    }
                }
                .frame(width: 20, height: 20)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(foreground.opacity(isActive ? 1.0 : 0.90))
                    .lineLimit(1)

                Spacer(minLength: 8)

                if preset.requiresFullAccessWarning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(warningColor.opacity(isActive ? 1.0 : 0.86))
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                } else if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(foreground.opacity(isActive ? 0.58 : 0.38))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                isActive ? selection : .clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.10)) {
                hovered = isHovering
            }
        }
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("new-terminal-preset-" + preset.rawValue)
    }
}
