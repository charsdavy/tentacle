import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct RelayHandoffSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme

    let connection: HostConnection
    let sourceSession: RemoteSession
    let siblingSessions: [RemoteSession]
    let relayStore: SessionRelayStore
    let onCreated: (HandoffPacket) -> Void

    enum TargetChoice: String, CaseIterable {
        case newTab
        case existingTab
    }

    enum TriggerChoice: String, CaseIterable {
        case immediate
        case onIdle
    }

    @State private var targetChoice: TargetChoice = .newTab
    @State private var selectedPreset: NewTerminalPreset = .codex
    @State private var selectedTargetSessionID: String = ""
    @State private var customTitle = ""
    @State private var triggerChoice: TriggerChoice = .immediate
    @State private var goal = ""
    @State private var summary = ""
    @State private var nextInstruction = ""
    @State private var includeEvidence = true
    @State private var submitting = false
    @State private var errorMessage: String?

    private var otherRunningSessions: [RemoteSession] {
        siblingSessions.filter { $0.id != sourceSession.id && $0.state.lowercased() == "running" }
    }

    private var canSubmit: Bool {
        guard !submitting else { return false }
        if targetChoice == .existingTab && selectedTargetSessionID.isEmpty {
            return false
        }
        return !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !nextInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Form {
                Section(L10n.string(.relaySectionTarget)) {
                    Picker("", selection: $targetChoice) {
                        Text(L10n.string(.relayTargetNewTab)).tag(TargetChoice.newTab)
                        Text(L10n.string(.relayTargetExistingTab)).tag(TargetChoice.existingTab)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if targetChoice == .newTab {
                        Picker(L10n.string(.relayTargetPreset), selection: $selectedPreset) {
                            ForEach(NewTerminalPreset.allCases) { preset in
                                Text(presetDisplayName(preset)).tag(preset)
                            }
                        }
                        TextField(L10n.string(.relayTargetTitlePlaceholder), text: $customTitle)
                    } else if otherRunningSessions.isEmpty {
                        Text(L10n.string(.relayTargetNoOtherTabs))
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    } else {
                        Picker(L10n.string(.relayTargetTab), selection: $selectedTargetSessionID) {
                            ForEach(otherRunningSessions) { session in
                                Text(sessionLabel(session)).tag(session.id)
                            }
                        }
                    }
                }

                Section(L10n.string(.relaySectionTrigger)) {
                    Picker("", selection: $triggerChoice) {
                        Text(L10n.string(.relayTriggerImmediate)).tag(TriggerChoice.immediate)
                        Text(L10n.string(.relayTriggerOnIdle)).tag(TriggerChoice.onIdle)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Section(L10n.string(.relaySectionTask)) {
                    TextField(L10n.string(.relayGoalLabel), text: $goal, prompt: Text(L10n.string(.relayGoalPlaceholder)))
                    TextField(L10n.string(.relaySummaryLabel), text: $summary, prompt: Text(L10n.string(.relaySummaryPlaceholder)))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.string(.relayNextInstructionLabel))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $nextInstruction)
                            .font(.body)
                            .frame(minHeight: 72, maxHeight: 130)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
                            }
                    }
                    Toggle(L10n.string(.relayIncludeDiffToggle), isOn: $includeEvidence)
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
            Divider()
            footer
        }
        .frame(width: 520, height: 540)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
        .onAppear {
            if selectedTargetSessionID.isEmpty, let first = otherRunningSessions.first {
                selectedTargetSessionID = first.id
            }
            // Pick a complementary default preset for heterogeneous handoff.
            if let currentAgent = TerminalAgent(rawIdentifier: sourceSession.agent) {
                selectedPreset = currentAgent == .codex ? .claudeCode : .codex
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.string(.relaySheetTitle))
                .font(.headline)
            Text(L10n.string(.relaySheetSubtitle, sourceSession.title.isEmpty ? sourceSession.cwd : sourceSession.title))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button(L10n.string(.commonCancel)) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.string(triggerChoice == .immediate ? .relaySubmitImmediate : .relaySubmitScheduled)) {
                submit()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmit)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func presetDisplayName(_ preset: NewTerminalPreset) -> String {
        if let agent = preset.agent {
            return agent.displayName
        }
        return L10n.string(.menuTerminal)
    }

    private func presetHostKey(_ preset: NewTerminalPreset) -> String {
        switch preset {
        case .terminal: "terminal"
        case .antigravity: "agy"
        case .codex: "codex"
        case .claudeCode: "claude"
        case .grok: "grok"
        }
    }

    private func sessionLabel(_ session: RemoteSession) -> String {
        let base = session.title.isEmpty ? session.cwd : session.title
        if let agent = TerminalAgentIdentity(rawIdentifier: session.agent) {
            return "\(base) · \(agent.displayName)"
        }
        return base
    }

    private func submit() {
        submitting = true
        errorMessage = nil
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNext = nextInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveGoal = trimmedGoal.isEmpty ? trimmedNext : trimmedGoal
        let autoCollect = includeEvidence ? ["diff", "transcript", "terminalTail"] : ["terminalTail"]

        let payload = CreateHandoffPayload(
            sourceSessionId: sourceSession.id,
            triggerMode: triggerChoice == .immediate ? "immediate" : "on_source_idle",
            minConfidence: triggerChoice == .onIdle ? "observed" : nil,
            targetMode: targetChoice == .newTab ? "new_session" : "existing_session",
            targetSessionId: targetChoice == .existingTab ? selectedTargetSessionID : nil,
            targetPreset: targetChoice == .newTab ? presetHostKey(selectedPreset) : nil,
            targetTitle: customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            goal: effectiveGoal,
            summary: trimmedSummary.isEmpty ? nil : trimmedSummary,
            nextInstruction: trimmedNext.isEmpty ? nil : trimmedNext,
            autoCollect: autoCollect
        )

        Task {
            do {
                let packet = try await relayStore.createHandoff(connection: connection, payload: payload)
                onCreated(packet)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                submitting = false
            }
        }
    }
}

struct RelayHandoffDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme

    let connection: HostConnection
    let handoff: HandoffPacket
    let relayStore: SessionRelayStore

    enum SectionTab: String, CaseIterable {
        case brief
        case diff
        case transcript
        case tail
    }

    @State private var selectedTab: SectionTab = .brief
    @State private var detail: HandoffDetail?
    @State private var loading = true
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string(.relayDetailTitle))
                        .font(.headline)
                    Text("\(handoff.id) · \(handoff.task.goal)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(L10n.string(.commonClose)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Picker("", selection: $selectedTab) {
                Text(L10n.string(.relayDetailTabBrief)).tag(SectionTab.brief)
                Text(L10n.string(.relayDetailTabDiff)).tag(SectionTab.diff)
                Text(L10n.string(.relayDetailTabTranscript)).tag(SectionTab.transcript)
                Text(L10n.string(.relayDetailTabTail)).tag(SectionTab.tail)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Divider()

            Group {
                if loading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let content = currentText
                    if content.isEmpty {
                        Text(L10n.string(.relayDetailEmpty))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            Text(content)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                        }
                    }
                }
            }
        }
        .frame(width: 640, height: 500)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
        .task {
            do {
                detail = try await relayStore.handoffDetail(connection: connection, id: handoff.id)
                loading = false
            } catch {
                errorMessage = error.localizedDescription
                loading = false
            }
        }
    }

    private var currentText: String {
        guard let detail else { return "" }
        switch selectedTab {
        case .brief: return detail.brief ?? ""
        case .diff: return detail.diff ?? ""
        case .transcript: return detail.transcriptDigest ?? ""
        case .tail: return detail.terminalTail ?? ""
        }
    }
}
