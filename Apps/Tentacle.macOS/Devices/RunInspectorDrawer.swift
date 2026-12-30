import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct RunInspectorDrawer: View {
    @Environment(\.terminalTheme) private var terminalTheme

    let connection: HostConnection
    let run: AgentRun
    let relayStore: SessionRelayStore
    let onSelectSession: (String) -> Void
    let onClose: () -> Void

    enum Tab: String, CaseIterable {
        case topology
        case board
        case audit
    }

    @State private var selectedTab: Tab = .topology
    @State private var broadcastText = ""
    @State private var newWorkerPrompt = ""
    @State private var newWorkerPreset: NewTerminalPreset = .codex
    @State private var newWorkerUseWorktree = true
    @State private var newTaskTitle = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var board: RunBlackboard? {
        relayStore.state(for: connection.id).boards[run.id]
    }

    private var auditEntries: [RelayAuditEntry] {
        relayStore.state(for: connection.id).auditEntries
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text("\(run.topology) · \(run.status)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Picker("", selection: $selectedTab) {
                Text(L10n.string(.multiAgentRunTabTopology)).tag(Tab.topology)
                Text(L10n.string(.multiAgentRunTabBoard)).tag(Tab.board)
                Text(L10n.string(.multiAgentRunTabAudit)).tag(Tab.audit)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            Divider()

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }

            switch selectedTab {
            case .topology:
                topologyView
            case .board:
                boardView
            case .audit:
                auditView
            }

            Divider()

            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    TextField(L10n.string(.multiAgentRunBroadcastPlaceholder), text: $broadcastText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    Button(L10n.string(.multiAgentRunBroadcastSend)) {
                        sendBroadcast()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(busy || broadcastText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !run.isTerminal {
                    HStack(spacing: 6) {
                        Button(L10n.string(.multiAgentRunAbort), role: .destructive) {
                            abortRun(cleanup: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy)

                        Button(L10n.string(.multiAgentRunAbortCleanup), role: .destructive) {
                            abortRun(cleanup: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy)
                    }
                }
            }
            .padding(10)
        }
        .frame(width: 310)
        .background(WorkspaceChrome.sidebar(for: terminalTheme))
        .overlay(alignment: .leading) { Divider() }
        .task(id: run.id) {
            _ = try? await relayStore.refreshBlackboard(connection: connection, runID: run.id)
        }
    }

    private var topologyView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(run.nodes) { node in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(node.displayTitle)
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(node.status)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 6) {
                            Text(node.role)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.secondary)
                            Text(node.permissionProfile)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            if let port = node.worktreePort, port > 0 {
                                Text(":\(port)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            if let cost = node.costUsd, cost > 0 {
                                Text(String(format: "$%.2f", cost))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let summary = node.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let sid = node.sessionId, !sid.isEmpty {
                            onSelectSession(sid)
                        }
                    }
                }

                if !run.isTerminal {
                    Divider().padding(.vertical, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.string(.multiAgentRunSpawnWorker))
                            .font(.caption.weight(.semibold))
                        Picker("", selection: $newWorkerPreset) {
                            ForEach(NewTerminalPreset.agentPresets) { preset in
                                Text(preset.agent?.displayName ?? preset.rawValue).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        Toggle("Git Worktree", isOn: $newWorkerUseWorktree)
                            .controlSize(.small)
                        TextField(L10n.string(.relayGoalPlaceholder), text: $newWorkerPrompt)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button(L10n.string(.multiAgentRunSpawnWorker)) {
                            spawnWorker()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(busy || newWorkerPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .padding(10)
        }
    }

    private var boardView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    TextField(L10n.string(.multiAgentBoardAddTaskPlaceholder), text: $newTaskTitle)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    Button("+") { addBoardTask() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy || newTaskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let board {
                    if !board.tasks.isEmpty {
                        Text(L10n.string(.multiAgentBoardTasksHeaderFormat, Int64(board.revision)))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(board.tasks) { task in
                            HStack(spacing: 6) {
                                Image(systemName: task.status == "done" ? "checkmark.circle.fill" : "circle")
                                    .font(.caption2)
                                    .foregroundStyle(task.status == "done" ? WorkspaceChrome.positive(for: terminalTheme) : .secondary)
                                Text(task.title)
                                    .font(.caption)
                                Spacer()
                                Text(task.status)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(6)
                            .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }

                    if !board.notes.isEmpty {
                        Text(L10n.string(.multiAgentBoardSharedNotes))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(board.notes.keys.sorted(), id: \.self) { key in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(key)
                                    .font(.caption2.monospaced().weight(.semibold))
                                Text(board.notes[key] ?? "")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
            .padding(10)
        }
    }

    private var auditView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(auditEntries.prefix(40)) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.action)
                                .font(.caption2.monospaced().weight(.semibold))
                            Spacer()
                            Text(entry.triggerSource ?? "")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if let detail = entry.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(10)
        }
    }

    private func spawnWorker() {
        busy = true
        errorMessage = nil
        let presetKey = newWorkerPreset.hostPresetKey ?? "codex"
        let payload = SpawnRunNodePayload(
            role: "worker",
            agentPreset: presetKey,
            permissionProfile: newWorkerUseWorktree ? AgentPermissionProfile.worktreeAuto.rawValue : AgentPermissionProfile.fullAccess.rawValue,
            useWorktree: newWorkerUseWorktree,
            prompt: newWorkerPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        Task {
            defer { busy = false }
            do {
                _ = try await relayStore.spawnRunNode(connection: connection, runID: run.id, payload: payload)
                newWorkerPrompt = ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func addBoardTask() {
        busy = true
        errorMessage = nil
        let title = newTaskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                _ = try await relayStore.updateBlackboard(
                    connection: connection,
                    runID: run.id,
                    payload: UpdateBlackboardPayload(upsertTasks: [BoardTask(title: title, status: "open")])
                )
                newTaskTitle = ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func sendBroadcast() {
        busy = true
        errorMessage = nil
        let text = broadcastText.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                _ = try await relayStore.broadcastToRun(connection: connection, runID: run.id, body: text)
                broadcastText = ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func abortRun(cleanup: Bool) {
        busy = true
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                _ = try await relayStore.abortRun(connection: connection, runID: run.id, cleanupWorktrees: cleanup)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
