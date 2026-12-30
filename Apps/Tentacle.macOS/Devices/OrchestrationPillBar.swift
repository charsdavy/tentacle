import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct OrchestrationPillBar: View {
    @Environment(\.terminalTheme) private var terminalTheme

    let connection: HostConnection
    let run: AgentRun?
    let worktree: ManagedWorktree?
    let activeSessionID: String
    let relayStore: SessionRelayStore
    let showingInspector: Bool
    let onSelectSession: (String, Bool) -> Void // (sessionID, splitIntoSidePane)
    let onSplitAllRunNodes: (AgentRun) -> Void
    let onToggleInspector: () -> Void
    let onOpenDiff: () -> Void
    let onDetachWorktree: (() -> Void)?

    var body: some View {
        if run != nil || worktree != nil {
            HStack(spacing: 8) {
                if let run {
                    runPills(run)
                } else if let worktree {
                    worktreeBadge(worktree)
                }

                Spacer(minLength: 8)

                if let worktree {
                    worktreeQuickActions(worktree)
                }

                if let run {
                    if let budget = run.budget, let maxCost = budget.maxCostUsd, maxCost > 0 {
                        let spent = budget.spentCostUsd ?? 0
                        Text(L10n.string(.multiAgentRunBudgetFormat, spent, maxCost))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(budget.exceeded == true ? WorkspaceChrome.destructive(for: terminalTheme) : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(WorkspaceChrome.hover(for: terminalTheme), in: Capsule())
                    }

                    Button {
                        onSplitAllRunNodes(run)
                    } label: {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .padding(4)
                    .workspaceButtonHover()
                    .help(L10n.string(.multiAgentSplitHorizontal))

                    Button(action: onToggleInspector) {
                        HStack(spacing: 4) {
                            Image(systemName: "sidebar.right")
                                .font(.caption)
                            Text(L10n.string(.multiAgentRunInspector))
                                .font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .workspaceButtonHover(isActive: showingInspector)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(WorkspaceChrome.surface(for: terminalTheme))
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    @ViewBuilder
    private func runPills(_ run: AgentRun) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: topologyIcon(run.topology))
                        .font(.caption2)
                        .foregroundStyle(WorkspaceChrome.focus(for: terminalTheme))
                    Text(run.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if run.topology == "review_loop", let round = run.currentRound, let maxR = run.maxRounds, maxR > 0 {
                        Text(L10n.string(.multiAgentRunRoundCompactFormat, Int64(round), Int64(maxR)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.trailing, 4)

                ForEach(run.nodes) { node in
                    let isSelected = node.sessionId == activeSessionID
                    Button {
                        if let sid = node.sessionId, !sid.isEmpty {
                            let optionHeld = NSEvent.modifierFlags.contains(.option)
                            onSelectSession(sid, optionHeld)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(statusColor(node.status))
                                .frame(width: 6, height: 6)
                            Text(node.displayTitle)
                                .font(.caption2.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
                            if let port = node.worktreePort, port > 0 {
                                Text(":\(port)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if let verdict = node.verdict, !verdict.isEmpty {
                                Image(systemName: verdict == "approve" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(verdict == "approve" ? WorkspaceChrome.positive(for: terminalTheme) : WorkspaceChrome.warning(for: terminalTheme))
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            isSelected ? WorkspaceChrome.selection(for: terminalTheme) : WorkspaceChrome.hover(for: terminalTheme),
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .strokeBorder(isSelected ? WorkspaceChrome.focus(for: terminalTheme).opacity(0.6) : WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(node.sessionId == nil || node.sessionId?.isEmpty == true)
                }
            }
        }
    }

    @ViewBuilder
    private func worktreeBadge(_ wt: ManagedWorktree) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .font(.caption2)
                .foregroundStyle(WorkspaceChrome.focus(for: terminalTheme))
            Text(wt.branch)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            if wt.port > 0 {
                Text(L10n.string(.multiAgentWorktreePortFormat, Int64(wt.port)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(WorkspaceChrome.hover(for: terminalTheme), in: Capsule())
            }
            if wt.hasConflicts {
                Label(L10n.string(.multiAgentWorktreeConflictWarning), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(WorkspaceChrome.warning(for: terminalTheme))
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func worktreeQuickActions(_ wt: ManagedWorktree) -> some View {
        HStack(spacing: 4) {
            Button(action: onOpenDiff) {
                Label(L10n.string(.multiAgentDiffTitle), systemImage: "doc.text.magnifyingglass")
                    .labelStyle(.iconOnly)
                    .font(.caption)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .workspaceButtonHover()
            .help(L10n.string(.multiAgentDiffTitle))

            if connection.isLocal {
                Menu {
                    ForEach(ExternalEditor.availableEditors) { editor in
                        Button(editor.displayName) {
                            editor.open(directoryPath: wt.path)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.caption)
                        .padding(4)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .workspaceButtonHover()
                .help(L10n.string(.multiAgentWorktreeOpenIDE))
            }
        }
    }

    private func topologyIcon(_ topology: String) -> String {
        switch topology {
        case "arena": "square.split.2x1"
        case "review_loop": "arrow.triangle.2.circlepath"
        case "fanout": "point.3.connected.trianglepath.dotted"
        default: "sparkles"
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "running": WorkspaceChrome.focus(for: terminalTheme)
        case "waiting_human": WorkspaceChrome.warning(for: terminalTheme)
        case "completed": WorkspaceChrome.positive(for: terminalTheme)
        case "failed", "cancelled": WorkspaceChrome.destructive(for: terminalTheme)
        default: .secondary
        }
    }
}
