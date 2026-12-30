import Foundation
import SwiftUI
import AppKit
@preconcurrency import WebKit
@preconcurrency import QuickLookUI
import ImageIO
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

struct TerminalOutputPreviewContext: Identifiable {
    let id = UUID()
    let surface: TerminalSurface
    let model: TerminalModel
    let cwd: String
    let supportsFilePreview: Bool
}

struct MacSessionHistoryView: View {
    let model: TerminalModel
    private static let pageSize = SessionTranscriptLoader.defaultPageSize

    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var theme
    @State private var rows: [SessionHistoryRow] = []
    @State private var raw = ""
    @State private var selectedTab = 0
    @State private var hasMore = false
    @State private var nextBefore: Int?
    @State private var isLoading = true
    @State private var isLoadingEarlier = false
    @State private var alternateScreen = false
    @State private var truncated = false
    @State private var rawSynthesized = false
    @State private var rawLoaded = false
    @State private var rawLoading = false
    @State private var rawError: String?
    @State private var errorMessage: String?
    @State private var earlierError: String?
    @State private var mermaidPayload: MermaidDiagramPayload?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("", selection: $selectedTab) {
                    Text(L10n.string(.terminalHistoryTabTranscript)).tag(0)
                    Text(L10n.string(.terminalHistoryTabRaw)).tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
                Spacer()
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(L10n.string(.commonRefresh))
                Button(L10n.string(.commonClose)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            content
        }
        .task { await load() }
        .onChange(of: selectedTab) { _, tab in
            guard tab == 1 else { return }
            Task { await loadRawIfNeeded() }
        }
        .sheet(item: $mermaidPayload) { payload in
            MermaidFullscreenSheetView(title: payload.title, code: payload.code) {
                mermaidPayload = nil
            }
            .modifier(AppPreferences())
        }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
            Text(errorMessage)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if selectedTab == 0 {
            transcriptContent
        } else {
            rawContent
        }
    }

    private var transcriptContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if rawSynthesized {
                    notice(L10n.string(.terminalHistorySynthesizedNote))
                } else if alternateScreen {
                    notice(L10n.string(.terminalHistoryAlternateLimited))
                }
                if truncated {
                    notice(L10n.string(.terminalHistoryTruncatedNote))
                }
                if let earlierError {
                    notice(earlierError)
                }
                if hasMore {
                    Button {
                        Task { await loadEarlier() }
                    } label: {
                        Label(L10n.string(.terminalHistoryLoadEarlier), systemImage: "arrow.up.to.line")
                    }
                    .disabled(isLoadingEarlier)
                }
                if rows.isEmpty {
                    Text(L10n.string(.terminalHistoryEmpty))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(rows) { row in
                        MacSessionHistoryRow(row: row) { code in
                            mermaidPayload = MermaidDiagramPayload(code: code)
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private var rawContent: some View {
        Group {
            if rawLoading || (!rawLoaded && rawError == nil) {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let rawError {
                Text(rawError)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(raw.isEmpty ? L10n.string(.terminalHistoryEmpty) : raw)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(WorkspaceChrome.foreground(for: theme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(14)
                }
            }
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @MainActor
    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let (first, result) = try await SessionTranscriptLoader.load(
                pageSize: Self.pageSize
            ) { turns, before in
                try await model.sessionTranscript(turns: turns, before: before)
            }
            applyInitial(
                first,
                turns: result.turns,
                hasMore: result.hasMore,
                nextBefore: result.nextBefore,
                pageTruncated: result.truncated
            )
            earlierError = result.olderError
        } catch {
            do {
                raw = try await model.history()
                rawLoaded = true
                rawLoading = false
                rawError = nil
                rows = []
                selectedTab = 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
    }

    @MainActor
    private func loadRawIfNeeded() async {
        guard !rawLoaded, !rawLoading else { return }
        rawLoading = true
        rawError = nil
        do {
            raw = try await model.history()
            rawLoaded = true
        } catch {
            rawError = error.localizedDescription
        }
        rawLoading = false
    }

    @MainActor
    private func loadEarlier() async {
        guard hasMore, let before = nextBefore, !isLoadingEarlier else { return }
        isLoadingEarlier = true
        earlierError = nil
        do {
            let page = try await model.sessionTranscript(turns: Self.pageSize, before: before)
            rows = SessionHistoryRowBuilder.rows(for: page.turns) + rows
            hasMore = page.hasMore ?? false
            nextBefore = page.nextBefore
            truncated = truncated || page.truncated
        } catch {
            earlierError = error.localizedDescription
        }
        isLoadingEarlier = false
    }

    private func applyInitial(
        _ page: RemoteSessionTranscript,
        turns: [RemoteTranscriptTurn],
        hasMore: Bool,
        nextBefore: Int?,
        pageTruncated: Bool
    ) {
        rows = SessionHistoryRowBuilder.rows(for: turns)
        selectedTab = rows.isEmpty ? 1 : 0
        rawSynthesized = page.terminalHistorySynthesized == true
        if page.terminalHistory.isEmpty {
            raw = ""
            rawLoaded = false
        } else {
            let banner = rawSynthesized
                ? L10n.string(.terminalHistorySynthesizedBanner) + "\n\n"
                : (page.terminalHistoryTruncated == true ? L10n.string(.terminalHistoryTruncatedBanner) : "")
            raw = banner + page.terminalHistory
            rawLoaded = true
            if rows.isEmpty {
                selectedTab = 1
            }
        }
        self.hasMore = hasMore
        self.nextBefore = nextBefore
        alternateScreen = page.alternateScreen ?? false
        truncated = page.truncated || pageTruncated
    }
}

private struct MacSessionHistoryRow: View {
    let row: SessionHistoryRow
    let onExpandMermaid: (String) -> Void

    @Environment(\.terminalTheme) private var theme

    var body: some View {
        Group {
            switch row.kind {
            case .message:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(row.role.lowercased() == "user"
                            ? L10n.string(.terminalHistoryRoleUser)
                            : L10n.string(.terminalHistoryRoleAssistant))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(WorkspaceChrome.selection(for: theme))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        if let timestamp = row.timestamp, !timestamp.isEmpty {
                            Text(timestamp)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    if !row.text.isEmpty {
                        TranscriptRichContentView(
                            text: row.text,
                            theme: theme,
                            onExpandMermaid: onExpandMermaid
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(WorkspaceChrome.surface(for: theme))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(WorkspaceChrome.border(for: theme), lineWidth: 0.5)
                }
            case .tool:
                if let tool = row.tool {
                    MacTranscriptToolRow(tool: tool)
                }
            }
        }
        .padding(.leading, row.kind == .tool ? 16 : 0)
    }
}

private struct MacTranscriptToolRow: View {
    let tool: RemoteTranscriptToolCall

    @Environment(\.terminalTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("▸ \(tool.name)\(tool.summary.isEmpty ? "" : " · \(tool.summary)")")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            if let detail = tool.detail, !detail.isEmpty {
                DisclosureGroup(L10n.string(.terminalHistoryShowCommand)) {
                    codeBlock(detail)
                }
                .font(.caption)
            }
            if let output = tool.output, !output.isEmpty {
                DisclosureGroup(L10n.string(.terminalHistoryShowOutput)) {
                    codeBlock(output)
                    if tool.outputTruncated == true {
                        Text(L10n.string(.terminalHistoryOutputTruncated))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            if let diff = tool.diff, !diff.isEmpty {
                DisclosureGroup("Diff") {
                    codeBlock(diff)
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(WorkspaceChrome.surface(for: theme).opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(WorkspaceChrome.border(for: theme), lineWidth: 0.5)
        }
    }

    private func codeBlock(_ text: String) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(WorkspaceChrome.foreground(for: theme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .padding(6)
        .background(WorkspaceChrome.canvas(for: theme).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

enum MacPreviewSheet: Identifiable {
    case preview(TerminalPreviewRequest)
    case output(TerminalOutputPreviewContext)

    var id: String {
        switch self {
        case .preview(let request):
            return "preview-\(request.id.uuidString)"
        case .output(let context):
            return "output-\(context.id.uuidString)"
        }
    }
}

struct TerminalPreviewSheetView: View {
    let request: TerminalPreviewRequest
    let model: TerminalModel
    let supportsFilePreview: Bool
    let supportsLocalhostProxy: Bool
    let supportsURLFetch: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch request.target {
            case .web(let url):
                if TerminalLinkResolver.isLikelyImageURL(url),
                   !TerminalLinkResolver.isLoopbackURL(url) || supportsURLFetch {
                    MacRemoteImagePreviewView(
                        url: url,
                        model: model,
                        supportsURLFetch: supportsURLFetch,
                        supportsLocalhostProxy: supportsLocalhostProxy,
                        onClose: { dismiss() }
                    )
                } else if TerminalLinkResolver.isLoopbackURL(url) {
                    if model.isLocalHost {
                        MacWebPreviewView(url: url, onClose: { dismiss() })
                    } else if !supportsLocalhostProxy {
                        MacPreviewMessageView(
                            title: L10n.string(.previewTitle),
                            message: L10n.string(.previewLocalhostHostUnsupported),
                            onClose: { dismiss() }
                        )
                    } else if let target = LocalhostPreviewTarget(url: url) {
                        MacLocalhostWebPreviewView(target: target, model: model, onClose: { dismiss() })
                    } else {
                        MacPreviewMessageView(
                            title: L10n.string(.previewTitle),
                            message: L10n.string(.previewLocalhostUnsupported),
                            onClose: { dismiss() }
                        )
                    }
                } else {
                    MacWebPreviewView(url: url, onClose: { dismiss() })
                }
            case .hostFile(let path, _):
                if supportsFilePreview {
                    MacHostFilePreviewView(model: model, path: path, onClose: { dismiss() })
                } else {
                    MacPreviewMessageView(
                        title: L10n.string(.previewTitle),
                        message: L10n.string(.previewHostUnsupported),
                        onClose: { dismiss() }
                    )
                }
            case .mermaid(let code):
                MermaidFullscreenSheetView(
                    title: TranscriptHighlighter.mermaidSummary(for: code),
                    code: code,
                    onClose: { dismiss() }
                )
            case .external(let url):
                MacPreviewMessageView(
                    title: L10n.string(.previewTitle),
                    message: url.absoluteString,
                    actionTitle: L10n.string(.commonOpen),
                    action: { NSWorkspace.shared.open(url) },
                    onClose: { dismiss() }
                )
            case .unsupported:
                MacPreviewMessageView(
                    title: L10n.string(.previewTitle),
                    message: L10n.string(.previewUnsupported),
                    onClose: { dismiss() }
                )
            }
        }
    }
}

private struct MacPreviewMessageView: View {
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            HStack {
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                }
                Button(L10n.string(.commonClose), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(32)
        .frame(minWidth: 440, minHeight: 260)
        .themedCanvasBackground()
    }
}

// MARK: - Web

@Observable
@MainActor
final class MacWebPreviewController: NSObject {
    let webView: WKWebView
    private let initialURL: URL
    private let navigationDelegate = MacWebNavigationDelegate()

    var title = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = true
    var errorMessage: String?

    var currentURL: URL { webView.url ?? initialURL }

    init(url: URL, localhostProxy: LocalhostPreviewProxy?) {
        initialURL = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        navigationDelegate.localhostProxy = localhostProxy
        navigationDelegate.onStart = { [weak self] in self?.handleStart() }
        navigationDelegate.onFinish = { [weak self] in self?.handleFinish() }
        navigationDelegate.onFailure = { [weak self] message in self?.handleFailure(message) }
        navigationDelegate.onLoadInPlace = { [weak self] request in self?.webView.load(request) }
        navigationDelegate.onOpenExternal = { url in
            NSWorkspace.shared.open(url)
        }
        webView.navigationDelegate = navigationDelegate
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func openInBrowser() { NSWorkspace.shared.open(currentURL) }

    func reloadOrStop() {
        if webView.isLoading {
            webView.stopLoading()
            isLoading = false
        } else {
            errorMessage = nil
            if webView.url == nil {
                webView.load(URLRequest(url: initialURL))
            } else {
                webView.reload()
            }
        }
        updateState()
    }

    private func updateState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if !webView.isLoading {
            isLoading = false
        }
    }

    private func handleStart() {
        isLoading = true
        errorMessage = nil
        updateState()
    }

    private func handleFinish() {
        isLoading = false
        let pageTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        title = pageTitle.isEmpty ? (webView.url?.host ?? L10n.string(.previewTitle)) : pageTitle
        updateState()
    }

    private func handleFailure(_ message: String) {
        isLoading = false
        errorMessage = message
        updateState()
    }
}

/// WebKit delivers navigation callbacks on the main thread; use an explicit
/// nonisolated delegate to satisfy the SDK's actor-annotated decision handler.
final class MacWebNavigationDelegate: NSObject, WKNavigationDelegate {
    weak var localhostProxy: LocalhostPreviewProxy?

    func webView(
        _ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let credential = localhostProxy?.credential(for: challenge) {
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    var onStart: (@MainActor () -> Void)?
    var onFinish: (@MainActor () -> Void)?
    var onFailure: (@MainActor (String) -> Void)?
    var onLoadInPlace: (@MainActor (URLRequest) -> Void)?
    var onOpenExternal: (@MainActor (URL) -> Void)?

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        MainActor.assumeIsolated {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "https" || (scheme == "http" && TerminalLinkResolver.isLoopbackURL(url)) {
                if navigationAction.targetFrame == nil {
                    onLoadInPlace?(navigationAction.request)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
                return
            }
            if scheme == "mailto" || scheme == "tel" || scheme == "sms" {
                if navigationAction.navigationType == .linkActivated {
                    onOpenExternal?(url)
                }
            }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            onStart?()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            onFinish?()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    private func report(_ error: Error) {
        if let urlError = error as? URLError, urlError.code == .cancelled { return }
        let nsError = error as NSError
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            onFailure?(message)
        }
    }
}

private struct MacWebPreviewView: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let url: URL
    let onClose: () -> Void
    var localhostProxy: LocalhostPreviewProxy? = nil
    @State private var controller: MacWebPreviewController?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { controller?.goBack() } label: {
                    Image(systemName: "chevron.backward")
                }
                .disabled(controller?.canGoBack != true)
                .help(L10n.string(.keyArrowLeft))

                Button { controller?.goForward() } label: {
                    Image(systemName: "chevron.forward")
                }
                .disabled(controller?.canGoForward != true)
                .help(L10n.string(.keyArrowRight))

                Button { controller?.reloadOrStop() } label: {
                    Image(systemName: controller?.isLoading == true ? "xmark" : "arrow.clockwise")
                }
                .help(controller?.isLoading == true ? L10n.string(.commonCancel) : L10n.string(.commonRefresh))

                Text(controller?.title.isEmpty == false ? controller?.title ?? "" : (url.host ?? L10n.string(.previewTitle)))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if controller?.isLoading == true {
                    ProgressView().controlSize(.small)
                }
                if localhostProxy == nil {
                    Button(L10n.string(.previewOpenInBrowser)) { controller?.openInBrowser() }
                        .disabled(controller == nil)
                }
                Button(L10n.string(.commonClose), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)

            Divider()

            ZStack {
                if let controller {
                    MacWebView(webView: controller.webView)
                    if let error = controller.errorMessage {
                        VStack(spacing: 12) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 30))
                                .foregroundStyle(.secondary)
                            Text(L10n.string(.previewWebError))
                                .font(.headline)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            HStack {
                                Button(L10n.string(.commonRetry)) { controller.reloadOrStop() }
                                if localhostProxy == nil {
                                    Button(L10n.string(.previewOpenInBrowser)) { controller.openInBrowser() }
                                }
                            }
                        }
                        .padding(24)
                        .background(WorkspaceChrome.surface(for: terminalTheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(WorkspaceChrome.border(for: terminalTheme), lineWidth: 0.75)
                        }
                        .padding()
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .frame(minWidth: 760, minHeight: 540)
        .themedCanvasBackground()
        .task {
            if controller == nil {
                controller = MacWebPreviewController(url: url, localhostProxy: localhostProxy)
            }
        }
    }
}

private struct MacWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

private struct MacLocalhostWebPreviewView: View {
    let target: LocalhostPreviewTarget
    let model: TerminalModel
    let onClose: () -> Void

    @State private var proxy: LocalhostPreviewProxy?
    @State private var previewURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let proxy, let previewURL {
                MacWebPreviewView(url: previewURL, onClose: onClose, localhostProxy: proxy)
                    .id(ObjectIdentifier(proxy))
            } else if let errorMessage {
                MacPreviewMessageView(
                    title: L10n.string(.previewTitle),
                    message: errorMessage,
                    onClose: onClose
                )
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(L10n.string(.previewLoading))
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 680, minHeight: 500)
                .themedCanvasBackground()
            }
        }
        .task { await start() }
        .onDisappear { proxy?.stop() }
    }

    @MainActor
    private func start() async {
        guard proxy == nil, errorMessage == nil else { return }
        do {
            let proxy = LocalhostPreviewProxy(baseURL: target.upstreamURL) { request in
                try await model.proxyRequest(request)
            }
            let localPort = try await proxy.startEphemeral()
            if Task.isCancelled {
                proxy.stop()
                return
            }
            self.previewURL = target.previewURL(forLocalPort: localPort)
            self.proxy = proxy
        } catch {
            if Task.isCancelled { return }
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Remote image URL

private enum MacRemoteImageError: LocalizedError {
    case invalidResponse
    case notImage
    case tooLarge
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .tooLarge:
            return L10n.string(.errorFileTooLarge)
        default:
            return L10n.string(.previewImageError)
        }
    }
}

private struct MacRemoteImagePreviewView: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let url: URL
    let model: TerminalModel
    let supportsURLFetch: Bool
    let supportsLocalhostProxy: Bool
    let onClose: () -> Void

    @State private var image: NSImage?
    @State private var byteCount = 0
    @State private var errorMessage: String?
    @State private var isLoading = true
    @State private var showWeb = false
    @State private var reloadToken = UUID()

    var body: some View {
        if showWeb {
            if TerminalLinkResolver.isLoopbackURL(url), !model.isLocalHost {
                if !supportsLocalhostProxy {
                    MacPreviewMessageView(
                        title: L10n.string(.previewTitle),
                        message: L10n.string(.previewLocalhostHostUnsupported),
                        onClose: onClose
                    )
                } else if let target = LocalhostPreviewTarget(url: url) {
                    MacLocalhostWebPreviewView(target: target, model: model, onClose: onClose)
                } else {
                    MacPreviewMessageView(
                        title: L10n.string(.previewTitle),
                        message: L10n.string(.previewLocalhostUnsupported),
                        onClose: onClose
                    )
                }
            } else {
                MacWebPreviewView(url: url, onClose: onClose)
            }
        } else {
            VStack(spacing: 0) {
                header
                Divider()
                content
            }
            .frame(minWidth: 680, minHeight: 500)
            .themedCanvasBackground()
            .task(id: reloadToken) { await load() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(url.lastPathComponent.isEmpty ? (url.host ?? L10n.string(.previewTitle)) : url.lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)
            if byteCount > 0 {
                Text(TerminalPreviewSupport.byteCount(byteCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ShareLink(item: url) {
                Image(systemName: "square.and.arrow.up")
            }
            .help(L10n.string(.commonShare))
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .help(L10n.string(.previewCopyLink))
            Button(L10n.string(.previewOpenAsWeb)) {
                showWeb = true
            }
            Button(L10n.string(.commonClose), action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding(10)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text(L10n.string(.previewImageLoading))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
            VStack(spacing: 12) {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
                Text(errorMessage)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack {
                    Button(L10n.string(.commonRetry)) {
                        reloadToken = UUID()
                    }
                    Button(L10n.string(.previewOpenAsWeb)) {
                        showWeb = true
                    }
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let image {
            ZStack {
                WorkspaceChrome.sidebar(for: terminalTheme)
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding()
            }
        }
    }

    @MainActor
    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let data = try await fetchImageData()
            guard !Task.isCancelled else { return }
            let cgImage = await Task.detached(priority: .userInitiated) {
                Self.downsample(data, maxPixelSize: 4096)
            }.value
            guard !Task.isCancelled else { return }
            guard let cgImage else {
                throw MacRemoteImageError.decodeFailed
            }
            image = NSImage(
                cgImage: cgImage,
                size: NSSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
            )
            byteCount = data.count
            isLoading = false
        } catch {
            if Task.isCancelled { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    // A failed host fetch must not silently retry a private URL on this network.
    private func fetchImageData() async throws -> Data {
        if supportsURLFetch {
            let preview = try await model.fetchURLPreview(url)
            return try Self.validatedImageData(preview.data, contentType: preview.contentType)
        }
        return try await Self.fetchDirect(url: url)
    }

    private static func fetchDirect(url: URL) async throws -> Data {
        let maxBytes = 25 << 20
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let session = try HostClient.directImageSession(for: url)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MacRemoteImageError.invalidResponse
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let mime = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard mime.hasPrefix("image/"), mime != "image/svg+xml" else {
            throw MacRemoteImageError.notImage
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw MacRemoteImageError.tooLarge
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        for try await byte in bytes {
            if data.count >= maxBytes {
                throw MacRemoteImageError.tooLarge
            }
            data.append(byte)
        }
        return data
    }

    private static func validatedImageData(_ data: Data, contentType: String) throws -> Data {
        let mime = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard mime.hasPrefix("image/"), mime != "image/svg+xml" else {
            throw MacRemoteImageError.notImage
        }
        guard data.count <= 25 << 20 else {
            throw MacRemoteImageError.tooLarge
        }
        return data
    }

    private nonisolated static func downsample(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

// MARK: - Host file

private struct MacHostFilePreviewView: View {
    let model: TerminalModel
    let path: String
    let onClose: () -> Void

    @Environment(\.terminalTheme) private var theme
    @State private var download: RemoteFileDownload?
    @State private var richTextContent: String?
    @State private var showRichSource = false
    @State private var mermaidPayload: MermaidDiagramPayload?
    @State private var errorMessage: String?
    @State private var isLoading = true
    @State private var originalByteCount = 0
    @State private var usedThumbnail = false
    @State private var reloadToken = UUID()

    private var isMermaidDocument: Bool {
        guard let download else { return false }
        return richTextContent != nil && TerminalPreviewSupport.isMermaidFile(fileName: download.fileName)
    }

    private var isMarkdownDocument: Bool {
        guard let download else { return false }
        return richTextContent != nil && TerminalPreviewSupport.isMarkdownFile(fileName: download.fileName)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(usedThumbnail ? (path as NSString).lastPathComponent : (download?.fileName ?? (path as NSString).lastPathComponent))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let download {
                    if usedThumbnail {
                        Text("\(L10n.string(.previewThumbnail)) · \(TerminalPreviewSupport.byteCount(originalByteCount > 0 ? originalByteCount : download.byteCount))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(TerminalPreviewSupport.byteCount(download.byteCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isMermaidDocument || isMarkdownDocument {
                    Picker("", selection: $showRichSource) {
                        Text(L10n.string(.transcriptViewRendered)).tag(false)
                        Text(L10n.string(.transcriptViewSource)).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                }
                if let download {
                    ShareLink(item: download.fileURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .help(L10n.string(.commonShare))
                }
                Button {
                    NSPasteboard.general.clearContents()
                    if let richTextContent {
                        NSPasteboard.general.setString(richTextContent, forType: .string)
                    } else {
                        NSPasteboard.general.setString(path, forType: .string)
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help(richTextContent != nil ? L10n.string(.previewCopyContent) : L10n.string(.previewCopyPath))
                Button(L10n.string(.commonClose), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)

            Divider()

            Group {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(L10n.string(.previewLoading))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(L10n.string(.commonRetry)) {
                            reloadToken = UUID()
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let download {
                    if download.byteCount == 0 {
                        VStack(spacing: 10) {
                            Image(systemName: "doc")
                                .font(.system(size: 34))
                                .foregroundStyle(.secondary)
                            Text(L10n.string(.previewFileEmpty))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if isMermaidDocument, let text = richTextContent {
                        if showRichSource {
                            ScrollView([.horizontal, .vertical]) {
                                Text(text)
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(WorkspaceChrome.foreground(for: theme))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        } else {
                            MermaidWebViewRepresentable(code: text, dark: theme.isDark, isInline: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if isMarkdownDocument, let text = richTextContent {
                        if showRichSource {
                            ScrollView([.horizontal, .vertical]) {
                                Text(text)
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(WorkspaceChrome.foreground(for: theme))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        } else {
                            ScrollView {
                                TranscriptRichContentView(text: text, theme: theme) { code in
                                    mermaidPayload = MermaidDiagramPayload(code: code)
                                }
                                .padding(20)
                            }
                        }
                    } else if isSVG(download) {
                        MacSVGPreviewView(fileURL: download.fileURL)
                    } else if TerminalPreviewSupport.isRasterImage(contentType: download.contentType, fileName: download.fileName) {
                        MacImagePreviewView(fileURL: download.fileURL)
                    } else {
                        MacQuickLookPreviewView(fileURL: download.fileURL)
                    }
                }
            }
        }
        .frame(minWidth: 680, minHeight: 500)
        .themedCanvasBackground()
        .task(id: reloadToken) { await load() }
        .sheet(item: $mermaidPayload) { payload in
            MermaidFullscreenSheetView(title: payload.title, code: payload.code) {
                mermaidPayload = nil
            }
            .modifier(AppPreferences())
        }
        .onDisappear {
            if let download {
                RemoteFilePreviewStorage.removeDirectory(for: download.fileURL)
            }
        }
    }

    private func loadRichDocumentText(from download: RemoteFileDownload) -> String? {
        guard TerminalPreviewSupport.isMermaidFile(fileName: download.fileName)
            || TerminalPreviewSupport.isMarkdownFile(fileName: download.fileName) else {
            return nil
        }
        guard download.byteCount > 0, download.byteCount <= 2 * 1024 * 1024 else { return nil }
        guard let data = try? Data(contentsOf: download.fileURL, options: [.mappedIfSafe]) else {
            return nil
        }
        if data.prefix(4096).contains(0) { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func isSVG(_ download: RemoteFileDownload) -> Bool {
        let mime = download.contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return mime == "image/svg+xml"
            || (download.fileName as NSString).pathExtension.lowercased() == "svg"
    }

    @MainActor
    private func load() async {
        if let download {
            RemoteFilePreviewStorage.removeDirectory(for: download.fileURL)
        }
        download = nil
        richTextContent = nil
        showRichSource = false
        usedThumbnail = false
        originalByteCount = 0
        isLoading = true
        errorMessage = nil

        do {
            let metadata = try await model.resolveFiles(paths: [path]).first
            guard let metadata, metadata.exists else {
                throw ServiceError(L10n.string(.errorFileNotFound))
            }
            guard metadata.kind == "image" || metadata.kind == "file" else {
                throw ServiceError(L10n.string(.previewFileNotPreviewable))
            }

            var thumbnailUsed = false
            var result: RemoteFileDownload?
            if metadata.kind == "image" {
                do {
                    result = try await model.downloadThumbnail(path: path, maxDimension: 3072)
                    thumbnailUsed = true
                } catch {
                    if Task.isCancelled { return }
                }
            }
            if result == nil {
                result = try await model.downloadFile(path: path)
            }
            guard let result else { return }
            if Task.isCancelled {
                RemoteFilePreviewStorage.removeDirectory(for: result.fileURL)
                return
            }
            originalByteCount = Int(metadata.size)
            usedThumbnail = thumbnailUsed
            download = result
            richTextContent = loadRichDocumentText(from: result)
            isLoading = false
        } catch {
            if Task.isCancelled { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }
}

private struct MacImagePreviewView: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let fileURL: URL
    @State private var image: NSImage?
    @State private var decodeFailed = false

    var body: some View {
        ZStack {
            WorkspaceChrome.sidebar(for: terminalTheme)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding()
            } else if decodeFailed {
                MacQuickLookPreviewView(fileURL: fileURL)
            } else {
                ProgressView()
            }
        }
        .task(id: fileURL) {
            image = nil
            decodeFailed = false
            let url = fileURL
            let cgImage = await Task.detached(priority: .userInitiated) {
                Self.downsampleCGImage(url, maxPixelSize: 4096)
            }.value
            guard !Task.isCancelled else { return }
            if let cgImage {
                image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            } else {
                decodeFailed = true
            }
        }
    }

    private nonisolated static func downsampleCGImage(_ url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private struct MacSVGPreviewView: NSViewRepresentable {
    let fileURL: URL

    final class Coordinator: NSObject, WKNavigationDelegate {
        let allowedFileURL: URL

        init(allowedFileURL: URL) {
            self.allowedFileURL = allowedFileURL.standardizedFileURL
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            MainActor.assumeIsolated {
                guard let url = navigationAction.request.url,
                      url.isFileURL,
                      url.standardizedFileURL == allowedFileURL else {
                    decisionHandler(.cancel)
                    return
                }
                decisionHandler(.allow)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(allowedFileURL: fileURL)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.loadFileURL(fileURL, allowingReadAccessTo: fileURL.deletingLastPathComponent())
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
    }
}

private struct MacQuickLookPreviewView: NSViewRepresentable {
    let fileURL: URL

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        if let preview = QLPreviewView(frame: .zero, style: .normal) {
            preview.translatesAutoresizingMaskIntoConstraints = false
            preview.autostarts = true
            preview.previewItem = fileURL as NSURL
            preview.refreshPreviewItem()
            container.addSubview(preview)
            NSLayoutConstraint.activate([
                preview.topAnchor.constraint(equalTo: container.topAnchor),
                preview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                preview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        } else {
            let label = NSTextField(labelWithString: L10n.string(.previewFileNotPreviewable))
            label.textColor = NSColor.secondaryLabelColor
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
                label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24),
            ])
        }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let preview = nsView.subviews.first as? QLPreviewView else { return }
        if (preview.previewItem as? URL) != fileURL {
            preview.previewItem = fileURL as NSURL
            preview.refreshPreviewItem()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        if let preview = nsView.subviews.first as? QLPreviewView {
            preview.close()
        }
    }
}
