import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct RelayBannerView: View {
    @Environment(\.terminalTheme) private var terminalTheme

    let handoff: HandoffPacket
    let isSourceSession: Bool
    let busy: Bool
    let onDeliverNow: () -> Void
    let onInspect: () -> Void
    let onComplete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isSourceSession ? "clock.badge.checkmark" : "arrow.triangle.branch")
                .font(.caption.weight(.semibold))
                .foregroundStyle(WorkspaceChrome.focus(for: terminalTheme))

            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(WorkspaceChrome.foreground(for: terminalTheme))
                    .lineLimit(1)
                if let detail = deferredSubtitle {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if isSourceSession && handoff.parsedStatus == .pendingTrigger {
                Button(L10n.string(.relayBannerDeliverNow), action: onDeliverNow)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(busy)
                Button(L10n.string(.relayBannerInspect), action: onInspect)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                Button(L10n.string(.relayBannerCancel), action: onCancel)
                    .buttonStyle(.borderless)
                    .controlSize(.mini)
                    .disabled(busy)
            } else {
                if handoff.isDeferred || handoff.parsedStatus == .published {
                    Button(L10n.string(.relayBannerDeliverNow), action: onDeliverNow)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .disabled(busy)
                }
                Button(L10n.string(.relayBannerInspect), action: onInspect)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                if handoff.parsedStatus == .running || handoff.parsedStatus == .claimed {
                    Button(L10n.string(.relayBannerComplete), action: onComplete)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(busy)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(WorkspaceChrome.surface(for: terminalTheme))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var headline: String {
        if isSourceSession && handoff.parsedStatus == .pendingTrigger {
            let targetName = handoff.target.title ?? handoff.target.preset ?? handoff.target.sessionId ?? L10n.string(.relayFallbackTargetTab)
            return L10n.string(.relayBannerWaitingFormat, targetName)
        }
        let fromName = handoff.source.tabName ?? handoff.source.agent ?? L10n.string(.relayFallbackSourceTab)
        return L10n.string(.relayBannerFromFormat, fromName, handoff.task.goal)
    }

    private var deferredSubtitle: String? {
        guard handoff.isDeferred, let reason = handoff.delivery.deferredReason else { return nil }
        switch reason {
        case "confirm_required": return L10n.string(.relayBannerDeferredConfirm)
        case "human_typing": return L10n.string(.relayBannerDeferredTyping)
        case "alternate_screen": return L10n.string(.relayBannerDeferredAltScreen)
        case "depth_exceeded": return L10n.string(.relayBannerDeferredDepth)
        default: return L10n.string(.relayBannerDeferredGeneric)
        }
    }
}
