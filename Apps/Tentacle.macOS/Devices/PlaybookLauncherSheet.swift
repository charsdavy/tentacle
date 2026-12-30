import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct PlaybookLauncherSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme

    let connection: HostConnection
    let workspaceID: String?
    let sourceSession: RemoteSession?
    let cwd: String
    let relayStore: SessionRelayStore
    let onCreated: (AgentRun) -> Void

    @State private var playbooks: [PlaybookTemplate] = []
    @State private var selectedPlaybookID: String = "multi_model_arena"
    @State private var goal: String = ""
    @State private var maxBudgetText: String = ""
    @State private var loading = true
    @State private var submitting = false
    @State private var errorMessage: String?

    private var selectedPlaybook: PlaybookTemplate? {
        playbooks.first { $0.id == selectedPlaybookID } ?? playbooks.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string(.multiAgentPlaybooksLaunch))
                    .font(.headline)
                Text(cwd.isEmpty ? connection.localizedDisplayLabel : cwd)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    Section(L10n.string(.multiAgentPlaybooksSection)) {
                        ForEach(playbooks) { pb in
                            let selected = pb.id == selectedPlaybookID
                            Button {
                                selectedPlaybookID = pb.id
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? WorkspaceChrome.focus(for: terminalTheme) : .secondary)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(pb.name)
                                                .font(.callout.weight(.semibold))
                                            Spacer()
                                            Text(pb.topology)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(WorkspaceChrome.hover(for: terminalTheme), in: Capsule())
                                        }
                                        Text(pb.description)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Section(L10n.string(.relaySectionTask)) {
                        TextField(L10n.string(.relayGoalLabel), text: $goal, prompt: Text(L10n.string(.relayGoalPlaceholder)))
                        TextField(
                            L10n.string(.multiAgentRunMaxBudgetLabel),
                            text: $maxBudgetText,
                            prompt: Text(L10n.string(.multiAgentRunMaxBudgetPlaceholder))
                        )
                    }

                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .foregroundStyle(.red)
                                .font(.callout)
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }

            Divider()

            HStack {
                Spacer()
                Button(L10n.string(.commonCancel)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.string(.multiAgentPlaybooksLaunch)) { launch() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submitting || goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedPlaybook == nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: 520)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
        .task { await loadPlaybooks() }
    }

    private func loadPlaybooks() async {
        let client = HostClient(connection: connection)
        do {
            let fetched = try await client.playbooks(cwd: cwd)
            playbooks = fetched
            if let first = fetched.first, !fetched.contains(where: { $0.id == selectedPlaybookID }) {
                selectedPlaybookID = first.id
            }
            loading = false
        } catch {
            errorMessage = error.localizedDescription
            loading = false
        }
    }

    private func launch() {
        guard let pb = selectedPlaybook else { return }
        submitting = true
        errorMessage = nil
        let budget = Double(maxBudgetText.trimmingCharacters(in: .whitespacesAndNewlines))
        let payload = CreateRunPayload(
            workspaceId: workspaceID,
            sourceSessionId: sourceSession?.id,
            title: pb.name,
            topology: pb.topology,
            playbookId: pb.id,
            goal: goal.trimmingCharacters(in: .whitespacesAndNewlines),
            cwd: cwd.isEmpty ? nil : cwd,
            maxRounds: pb.maxRounds,
            maxCostUsd: (budget ?? 0) > 0 ? budget : nil
        )
        Task {
            do {
                let run = try await relayStore.createRun(connection: connection, payload: payload)
                onCreated(run)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                submitting = false
            }
        }
    }
}
