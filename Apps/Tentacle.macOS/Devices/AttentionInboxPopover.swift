import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct AttentionInboxPopover: View {
    @Environment(\.terminalTheme) private var terminalTheme

    let model: WorkspaceModel
    let relayStore: SessionRelayStore
    let onJumpToSession: (String, String) -> Void
    let onDismissPopover: () -> Void

    @State private var replyDrafts: [String: String] = [:]
    @State private var busyIDs: Set<String> = []
    @State private var errorMessage: String?

    private var entries: [(hostID: String, item: AttentionItem)] {
        relayStore.allOpenAttentionEntries()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(L10n.string(.multiAgentAttentionInbox), systemImage: "bell.badge")
                    .font(.headline)
                Spacer()
                if !entries.isEmpty {
                    Text("\(entries.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(WorkspaceChrome.focus(for: terminalTheme).opacity(0.2), in: Capsule())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }

            if entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.title2)
                        .foregroundStyle(WorkspaceChrome.positive(for: terminalTheme))
                    Text(L10n.string(.multiAgentAttentionEmpty))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(entries, id: \.item.id) { entry in
                            attentionCard(hostID: entry.hostID, item: entry.item)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 420)
            }
        }
        .frame(width: 420)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
    }

    @ViewBuilder
    private func attentionCard(hostID: String, item: AttentionItem) -> some View {
        let isBusy = busyIDs.contains(item.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: iconName(for: item.kind))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accentColor(for: item.kind))
                Text(item.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                Spacer()
                if let sessionID = item.sessionId, !sessionID.isEmpty {
                    Button {
                        onJumpToSession(hostID, sessionID)
                        onDismissPopover()
                    } label: {
                        Image(systemName: "arrow.right.circle")
                            .font(.callout)
                    }
                    .buttonStyle(.plain)
                    .help(item.sessionTitle ?? sessionID)
                }
            }

            if let body = item.body, !body.isEmpty {
                Text(body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }

            if let diff = item.diffSummary, diff.files > 0 {
                Text(L10n.string(.terminalDiffSummaryFormat, Int64(diff.files), Int64(diff.additions), Int64(diff.deletions)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let options = item.options, !options.isEmpty {
                FlowOptionButtons(options: options, disabled: isBusy) { optID in
                    respond(hostID: hostID, item: item, action: "respond", optionID: optID, text: nil)
                }
            }

            if item.kind == "approval" {
                HStack(spacing: 8) {
                    Button(L10n.string(.multiAgentAttentionApprove)) {
                        respond(hostID: hostID, item: item, action: "approve", optionID: nil, text: nil)
                    }
                    .buttonStyle(TerminalPrimaryButtonStyle())
                    .controlSize(.small)
                    .disabled(isBusy)

                    Button(L10n.string(.multiAgentAttentionReject), role: .destructive) {
                        respond(hostID: hostID, item: item, action: "reject", optionID: nil, text: replyDrafts[item.id])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)

                    Spacer()
                }
            }

            HStack(spacing: 6) {
                TextField(
                    L10n.string(.multiAgentAttentionReplyPlaceholder),
                    text: Binding(
                        get: { replyDrafts[item.id] ?? "" },
                        set: { replyDrafts[item.id] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .onSubmit {
                    let draft = (replyDrafts[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !draft.isEmpty else { return }
                    respond(hostID: hostID, item: item, action: "respond", optionID: nil, text: draft)
                }

                Button(L10n.string(.multiAgentAttentionSendReply)) {
                    let draft = (replyDrafts[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !draft.isEmpty else { return }
                    respond(hostID: hostID, item: item, action: "respond", optionID: nil, text: draft)
                }
                .buttonStyle(TerminalPrimaryButtonStyle())
                .controlSize(.small)
                .disabled(isBusy || (replyDrafts[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button(L10n.string(.multiAgentAttentionDismiss)) {
                    respond(hostID: hostID, item: item, action: "dismiss", optionID: nil, text: nil)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(isBusy)
            }
        }
        .padding(10)
        .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
        }
    }

    private func respond(hostID: String, item: AttentionItem, action: String, optionID: String?, text: String?) {
        guard let connection = model.connections.first(where: { $0.id == hostID }) else { return }
        busyIDs.insert(item.id)
        errorMessage = nil
        Task {
            defer { busyIDs.remove(item.id) }
            do {
                _ = try await relayStore.respondAttention(
                    connection: connection,
                    id: item.id,
                    payload: RespondAttentionPayload(action: action, selectedOption: optionID, responseText: text)
                )
                replyDrafts.removeValue(forKey: item.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func iconName(for kind: String) -> String {
        switch kind {
        case "question": "questionmark.circle.fill"
        case "approval": "checkmark.shield.fill"
        case "review_ready", "completed": "checkmark.seal.fill"
        case "budget": "dollarsign.circle.fill"
        case "stall", "error": "exclamationmark.triangle.fill"
        default: "bell.fill"
        }
    }

    private func accentColor(for kind: String) -> Color {
        switch kind {
        case "error", "budget", "stall": WorkspaceChrome.destructive(for: terminalTheme)
        case "completed", "review_ready": WorkspaceChrome.positive(for: terminalTheme)
        default: WorkspaceChrome.warning(for: terminalTheme)
        }
    }
}

private struct FlowOptionButtons: View {
    let options: [AttentionOption]
    let disabled: Bool
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(options) { option in
                Button {
                    onSelect(option.id)
                } label: {
                    HStack(spacing: 6) {
                        Text(option.label)
                            .font(.caption.weight(option.recommended == true ? .semibold : .regular))
                        if option.recommended == true {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled)
            }
        }
    }
}

struct ActivitySidebar: View {
    @Environment(\.terminalTheme) private var theme
    let model: WorkspaceModel
    let openInbox: () -> Void
    var onOpenSession: (() -> Void)?
    @State private var byHost = false

    var body: some View {
        let store = model.activityStore
        let sections = store.activitySections(model.connections, byHost: byHost)
        VStack(spacing: 0) {
            HStack {
                Button(action: openInbox) {
                    Label { Text(L10n.string(.multiAgentAttentionInbox)) } icon: { WorkspaceIcon(systemName: "bell") }
                    Text("\(store.totalOpenAttentionCount)").monospacedDigit()
                }
                Spacer()
                Menu {
                    Button(L10n.string(.activityByPriority)) { byHost = false }
                    Button(L10n.string(.activityByHost)) { byHost = true }
                } label: { WorkspaceIcon(systemName: "line.3.horizontal.decrease") }
                .menuStyle(.borderlessButton).fixedSize()
            }
            .buttonStyle(.plain).padding(10)
            List {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.entries) { row in
                            Button {
                                model.focus(hostID: row.hostID, sessionID: row.tab.id)
                                store.acknowledge(hostID: row.hostID, sessionID: row.tab.id)
                                onOpenSession?()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: row.tab.programState.symbol)
                                        .foregroundStyle(tint(row.tab.programState))
                                        .accessibilityLabel(row.tab.programState.label)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.tab.title).lineLimit(1)
                                            .fontWeight(row.tab.program?.acknowledged == false ? .semibold : .regular)
                                        Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                let router = TerminalNotificationRouter.shared
                                Button(L10n.string(router.muted(row.hostID, row.tab.id) ? .activityUnmute : .activityMuted)) {
                                    router.toggleMute(row.hostID, row.tab.id)
                                }
                            }
                        }
                    }
                }
            }.listStyle(.sidebar).scrollContentBackground(.hidden)
        }
        .foregroundStyle(WorkspaceChrome.foreground(for: theme))
        .background(WorkspaceChrome.sidebar(for: theme))
        .tint(WorkspaceChrome.focus(for: theme))

    }

    private func tint(_ state: ProgramState) -> Color {
        switch state {
        case .blocked: WorkspaceChrome.warning(for: theme)
        case .error: WorkspaceChrome.destructive(for: theme)
        case .working: WorkspaceChrome.focus(for: theme)
        case .done: WorkspaceChrome.positive(for: theme)
        case .idle: .secondary
        }
    }
}
