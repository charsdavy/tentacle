import SwiftUI
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

struct MacOutputPreviewListView: View {
    let context: TerminalOutputPreviewContext
    let onSelect: (TerminalPreviewRequest) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var allCandidates: [TerminalPreviewCandidate] = []
    @State private var metadata: [String: RemoteFileMetadata] = [:]
    @State private var isResolving = false
    @State private var resolveFailed = false
    @State private var didLoad = false
    @State private var refreshToken = UUID()

    private struct CandidateSection: Identifiable {
        let id: String
        let title: String
        let candidates: [TerminalPreviewCandidate]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !didLoad {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sections.isEmpty {
                emptyView
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 480)
        .themedCanvasBackground()
        .task(id: refreshToken) { await load() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(L10n.string(.previewOutputTitle))
                .font(.headline)
            Spacer()
            Button {
                refreshToken = UUID()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help(L10n.string(.commonRefresh))
            Button(L10n.string(.commonClose)) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(10)
    }

    private var list: some View {
        List {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.candidates) { candidate in
                        if let code = candidate.mermaidCode {
                            MermaidInlineCardView(code: code, theme: terminalTheme) { _ in
                                select(candidate)
                            }
                            .padding(.vertical, 4)
                        } else {
                            Button {
                                select(candidate)
                            } label: {
                                row(candidate)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(copyTitle(for: candidate)) {
                                    copy(candidate)
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(WorkspaceChrome.canvas(for: terminalTheme))
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "link")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(emptyMessage)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var footer: some View {
        if isResolving {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.string(.previewOutputLoading))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } else if !context.supportsFilePreview {
            Text(L10n.string(.previewOutputOldHost))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        } else if resolveFailed {
            Text(L10n.string(.previewOutputResolveFailed))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
    }

    private var emptyMessage: String {
        if !context.supportsFilePreview, allCandidates.contains(where: { $0.hostPath != nil }) {
            return L10n.string(.previewOutputOldHost)
        }
        if resolveFailed, allCandidates.contains(where: { $0.hostPath != nil }) {
            return L10n.string(.previewOutputResolveFailed)
        }
        return L10n.string(.previewOutputEmpty)
    }

    private var sections: [CandidateSection] {
        var mermaid: [TerminalPreviewCandidate] = []
        var web: [TerminalPreviewCandidate] = []
        var images: [TerminalPreviewCandidate] = []
        var files: [TerminalPreviewCandidate] = []

        for candidate in allCandidates {
            if candidate.isMermaid {
                mermaid.append(candidate)
                continue
            }
            if candidate.isWeb {
                web.append(candidate)
                continue
            }
            guard let path = candidate.hostPath, context.supportsFilePreview else { continue }

            if isResolving || resolveFailed {
                if candidate.isLikelyImage {
                    images.append(candidate)
                } else {
                    files.append(candidate)
                }
                continue
            }

            guard let item = metadata[path], item.exists else { continue }
            switch item.kind {
            case "image":
                images.append(candidate)
            case "file":
                files.append(candidate)
            default:
                break
            }
        }

        var result: [CandidateSection] = []
        if !mermaid.isEmpty {
            result.append(CandidateSection(id: "mermaid", title: L10n.string(.previewOutputMermaidSection), candidates: mermaid))
        }
        if !web.isEmpty {
            result.append(CandidateSection(id: "web", title: L10n.string(.previewOutputWebSection), candidates: web))
        }
        if !images.isEmpty {
            result.append(CandidateSection(id: "images", title: L10n.string(.previewOutputImagesSection), candidates: images))
        }
        if !files.isEmpty {
            result.append(CandidateSection(id: "files", title: L10n.string(.previewOutputFilesSection), candidates: files))
        }
        return result
    }

    private func row(_ candidate: TerminalPreviewCandidate) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol(for: candidate))
                .frame(width: 20)
                .foregroundStyle(color(for: candidate))
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detailLine(for: candidate))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    private func detailLine(for candidate: TerminalPreviewCandidate) -> String {
        let occurrences = candidate.occurrences > 1
            ? L10n.string(.previewOutputOccurrences, Int64(candidate.occurrences))
            : nil
        return [candidate.detail, occurrences]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private func symbol(for candidate: TerminalPreviewCandidate) -> String {
        if candidate.isMermaid { return "point.3.connected.trianglepath.dotted" }
        if candidate.isWeb { return "globe" }
        if isImageCandidate(candidate) { return "photo" }
        if let path = candidate.hostPath, TerminalPreviewSupport.isMermaidFile(fileName: path) {
            return "point.3.connected.trianglepath.dotted"
        }
        return "doc"
    }

    private func color(for candidate: TerminalPreviewCandidate) -> Color {
        if candidate.isMermaid { return WorkspaceChrome.focus(for: terminalTheme) }
        if candidate.isWeb { return WorkspaceChrome.info(for: terminalTheme) }
        if isImageCandidate(candidate) { return WorkspaceChrome.cyan(for: terminalTheme) }
        if let path = candidate.hostPath, TerminalPreviewSupport.isMermaidFile(fileName: path) {
            return WorkspaceChrome.focus(for: terminalTheme)
        }
        return .secondary
    }

    private func isImageCandidate(_ candidate: TerminalPreviewCandidate) -> Bool {
        if let path = candidate.hostPath, metadata[path]?.kind == "image" {
            return true
        }
        return candidate.isLikelyImage
    }

    private func copyTitle(for candidate: TerminalPreviewCandidate) -> String {
        if candidate.isMermaid { return L10n.string(.transcriptCopySource) }
        return candidate.isWeb ? L10n.string(.previewCopyLink) : L10n.string(.previewCopyPath)
    }

    private func copy(_ candidate: TerminalPreviewCandidate) {
        let value = candidate.mermaidCode ?? (candidate.isWeb ? candidate.detail : (candidate.hostPath ?? candidate.detail))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func select(_ candidate: TerminalPreviewCandidate) {
        let request = TerminalPreviewRequest(
            rawLink: candidate.detail,
            target: candidate.target,
            cwd: context.cwd,
            isExplicit: false
        )
        onSelect(request)
    }

    @MainActor
    private func load() async {
        metadata = [:]
        isResolving = false
        resolveFailed = false
        didLoad = false

        let data = context.surface.terminal.getBufferAsData(kind: .active, encoding: .utf8)
        let activeText = String(decoding: data, as: UTF8.self)
        let cwd = context.cwd

        let initialCandidates = await Task.detached(priority: .userInitiated) {
            TerminalOutputScanner.scan(activeText, cwd: cwd)
        }.value
        guard !Task.isCancelled else { return }
        allCandidates = initialCandidates
        didLoad = true

        if let historyText = try? await context.model.history(),
           !historyText.isEmpty,
           !Task.isCancelled {
            let combined = historyText + "\n" + activeText
            let combinedCandidates = await Task.detached(priority: .userInitiated) {
                TerminalOutputScanner.scan(combined, cwd: cwd)
            }.value
            guard !Task.isCancelled else { return }
            allCandidates = combinedCandidates
        }

        guard context.supportsFilePreview else { return }
        let paths = Array(allCandidates.compactMap(\.hostPath))
        guard !paths.isEmpty else { return }

        isResolving = true
        do {
            let resolved = try await context.model.resolveFiles(paths: paths)
            guard !Task.isCancelled else { return }
            var map: [String: RemoteFileMetadata] = [:]
            for item in resolved {
                map[item.path] = item
            }
            metadata = map
            isResolving = false
            resolveFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            isResolving = false
            resolveFailed = true
        }
    }
}
