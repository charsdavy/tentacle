import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct DiffInlineReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme

    let connection: HostConnection
    let session: RemoteSession
    let worktree: ManagedWorktree?
    let relayStore: SessionRelayStore

    struct ParsedDiffLine: Identifiable {
        let id: Int
        let raw: String
        let lineNumber: Int?
        let kind: Kind

        enum Kind { case header, hunk, added, removed, context }
    }

    @State private var diff: RemoteSessionDiff?
    @State private var selectedFilePath: String?
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var comments: [DiffInlineComment] = []
    @State private var activeLineKey: String?
    @State private var activeLineNumber: Int?
    @State private var activeCodeSnippet: String = ""
    @State private var draftCommentText: String = ""
    @State private var overallSummary: String = ""
    @State private var submitting = false
    @State private var merging = false

    private var selectedFile: RemoteDiffFile? {
        guard let files = diff?.files else { return nil }
        if let selectedFilePath, let match = files.first(where: { $0.path == selectedFilePath }) {
            return match
        }
        return files.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let diff, !diff.files.isEmpty {
                HSplitView {
                    fileList(diff.files)
                        .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)
                    diffContentView
                        .frame(minWidth: 460, maxWidth: .infinity)
                }
            } else {
                Text(L10n.string(.multiAgentDiffEmpty))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: 920, height: 620)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
        .task { await loadDiff() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string(.multiAgentDiffTitle))
                    .font(.headline)
                HStack(spacing: 8) {
                    Text(session.title.isEmpty ? session.cwd : session.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let summary = diff?.summary {
                        Text(L10n.string(.terminalDiffSummaryFormat, Int64(summary.files), Int64(summary.additions), Int64(summary.deletions)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let worktree {
                        Text(worktree.branch)
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(WorkspaceChrome.hover(for: terminalTheme), in: Capsule())
                    }
                }
            }
            Spacer()
            if let worktree {
                Menu {
                    Button(L10n.string(.multiAgentWorktreeMergeSquash)) {
                        performWorktreeMerge(mode: "squash_apply")
                    }
                    Button(L10n.string(.multiAgentWorktreeKeepBranch)) {
                        performWorktreeMerge(mode: "keep_branch")
                    }
                    Button(L10n.string(.multiAgentWorktreeHandoffMain)) {
                        performWorktreeHandoffToMain()
                    }
                    Divider()
                    if connection.isLocal {
                        ForEach(ExternalEditor.availableEditors) { editor in
                            Button("\(L10n.string(.multiAgentWorktreeOpenIDE)) · \(editor.displayName)") {
                                editor.open(directoryPath: worktree.path)
                            }
                        }
                        Divider()
                    }
                    Button(L10n.string(.multiAgentWorktreeDiscard), role: .destructive) {
                        performWorktreeMerge(mode: "discard")
                    }
                } label: {
                    Label(L10n.string(.multiAgentWorktreeTitle), systemImage: "arrow.triangle.merge")
                }
                .disabled(merging)
            }
            Button {
                Task { await loadDiff() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(L10n.string(.commonClose)) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func fileList(_ files: [RemoteDiffFile]) -> some View {
        List(files, id: \.path, selection: $selectedFilePath) { file in
            let fileCommentCount = comments.filter { $0.path == file.path }.count
            HStack(spacing: 6) {
                Text(file.status)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(file.status == "A" ? WorkspaceChrome.positive(for: terminalTheme) : WorkspaceChrome.focus(for: terminalTheme))
                Text(file.path)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if fileCommentCount > 0 {
                    Text("\(fileCommentCount)")
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 5)
                        .background(WorkspaceChrome.warning(for: terminalTheme).opacity(0.25), in: Capsule())
                }
                Text("+\(file.additions)/-\(file.deletions)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .tag(file.path)
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private var diffContentView: some View {
        if let file = selectedFile {
            let lines = parseUnifiedDiff(file.unifiedDiff)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { line in
                        let key = "\(file.path):\(line.id)"
                        let existingComments = comments.filter {
                            $0.path == file.path && $0.lineStart == line.lineNumber && line.lineNumber != nil
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 8) {
                                Text(line.lineNumber.map(String.init) ?? "")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, alignment: .trailing)

                                Text(line.raw)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                if line.lineNumber != nil {
                                    Button {
                                        activeLineKey = (activeLineKey == key) ? nil : key
                                        activeLineNumber = line.lineNumber
                                        activeCodeSnippet = line.raw
                                        draftCommentText = ""
                                    } label: {
                                        Image(systemName: "plus.bubble")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(WorkspaceChrome.focus(for: terminalTheme))
                                    .help(L10n.string(.multiAgentDiffAddComment))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                            .background(lineBackground(line.kind))

                            ForEach(existingComments) { item in
                                HStack(spacing: 8) {
                                    Image(systemName: "text.bubble.fill")
                                        .font(.caption2)
                                        .foregroundStyle(WorkspaceChrome.warning(for: terminalTheme))
                                    Text(item.body)
                                        .font(.caption)
                                    Spacer()
                                    Button {
                                        comments.removeAll { $0.id == item.id }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 6)
                                .background(WorkspaceChrome.surface(for: terminalTheme))
                            }

                            if activeLineKey == key {
                                HStack(spacing: 8) {
                                    TextField(L10n.string(.multiAgentDiffCommentPlaceholder), text: $draftCommentText)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                        .onSubmit { saveInlineComment(filePath: file.path) }
                                    Button(L10n.string(.multiAgentDiffAddComment)) {
                                        saveInlineComment(filePath: file.path)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(draftCommentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(WorkspaceChrome.surface(for: terminalTheme))
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            TextField(L10n.string(.relaySummaryPlaceholder), text: $overallSummary)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(WorkspaceChrome.positive(for: terminalTheme))
            }

            Button {
                sendComments()
            } label: {
                Text(comments.isEmpty
                     ? L10n.string(.multiAgentDiffSendComments)
                     : L10n.string(.multiAgentDiffSendCountFormat, comments.count))
            }
            .buttonStyle(.borderedProminent)
            .disabled(submitting || comments.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func saveInlineComment(filePath: String) {
        let trimmed = draftCommentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        comments.append(DiffInlineComment(
            path: filePath,
            lineStart: activeLineNumber,
            lineEnd: activeLineNumber,
            side: "new",
            codeSnippet: activeCodeSnippet,
            body: trimmed
        ))
        draftCommentText = ""
        activeLineKey = nil
    }

    private func sendComments() {
        submitting = true
        statusMessage = nil
        errorMessage = nil
        let payload = DiffCommentsPayload(
            comments: comments,
            summary: overallSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : overallSummary,
            force: true
        )
        Task {
            defer { submitting = false }
            do {
                _ = try await relayStore.submitDiffComments(connection: connection, sessionID: session.id, payload: payload)
                comments.removeAll()
                overallSummary = ""
                statusMessage = L10n.string(.multiAgentDiffSendComments)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadDiff() async {
        loading = true
        errorMessage = nil
        let client = HostClient(connection: connection)
        do {
            let loaded: RemoteSessionDiff
            if let worktree {
                loaded = try await client.worktreeDiff(id: worktree.id)
            } else {
                loaded = try await client.sessionDiff(sessionID: session.id)
            }
            diff = loaded
            if selectedFilePath == nil || !loaded.files.contains(where: { $0.path == selectedFilePath }) {
                selectedFilePath = loaded.files.first?.path
            }
            loading = false
        } catch {
            errorMessage = error.localizedDescription
            loading = false
        }
    }

    private func performWorktreeMerge(mode: String) {
        guard let worktree else { return }
        merging = true
        errorMessage = nil
        Task {
            defer { merging = false }
            do {
                _ = try await relayStore.mergeWorktree(connection: connection, id: worktree.id, payload: MergeWorktreePayload(mode: mode))
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func performWorktreeHandoffToMain() {
        guard let worktree else { return }
        merging = true
        errorMessage = nil
        Task {
            defer { merging = false }
            do {
                _ = try await relayStore.handoffWorktreeToMain(connection: connection, id: worktree.id, cleanup: true)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func lineBackground(_ kind: ParsedDiffLine.Kind) -> Color {
        switch kind {
        case .added: WorkspaceChrome.positive(for: terminalTheme).opacity(0.14)
        case .removed: WorkspaceChrome.destructive(for: terminalTheme).opacity(0.14)
        case .hunk: WorkspaceChrome.info(for: terminalTheme).opacity(0.10)
        case .header, .context: .clear
        }
    }

    private func parseUnifiedDiff(_ raw: String) -> [ParsedDiffLine] {
        var result: [ParsedDiffLine] = []
        var newLine = 0
        for (idx, line) in raw.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let text = String(line)
            if text.hasPrefix("@@") {
                if let plusRange = text.range(of: "+") {
                    let afterPlus = text[plusRange.upperBound...]
                    let numStr = afterPlus.prefix { $0.isNumber }
                    if let parsed = Int(numStr) { newLine = parsed - 1 }
                }
                result.append(ParsedDiffLine(id: idx, raw: text, lineNumber: nil, kind: .hunk))
            } else if text.hasPrefix("+++") || text.hasPrefix("---") || text.hasPrefix("diff --git") || text.hasPrefix("index ") {
                result.append(ParsedDiffLine(id: idx, raw: text, lineNumber: nil, kind: .header))
            } else if text.hasPrefix("+") {
                newLine += 1
                result.append(ParsedDiffLine(id: idx, raw: text, lineNumber: newLine, kind: .added))
            } else if text.hasPrefix("-") {
                result.append(ParsedDiffLine(id: idx, raw: text, lineNumber: nil, kind: .removed))
            } else {
                if newLine > 0 { newLine += 1 }
                result.append(ParsedDiffLine(id: idx, raw: text, lineNumber: newLine > 0 ? newLine : nil, kind: .context))
            }
        }
        return result
    }
}
