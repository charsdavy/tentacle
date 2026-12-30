import Foundation
import Testing
import ConnectAPI
import MultiPlatformKit
import TerminalUI
#if os(macOS)
import WebKit
#endif

struct PreviewPrivacyTests {
    @Test func externalPreviewsRequireHTTPS() throws {
        for text in ["http://example.invalid/shot.png", "https://name@example.invalid/shot.png"] {
            guard case .unsupported = TerminalLinkResolver.classify(text) else {
                Issue.record("Unsafe link accepted")
                continue
            }
            #expect(throws: URLError.self) { try HostClient.directImageSession(for: URL(string: text)!) }
        }
        #expect(TerminalLinkResolver.classify("http://127.0.0.1:4000/").isWeb)
        let session = try HostClient.directImageSession(for: URL(string: "https://example.invalid/image.png")!)
        defer { session.invalidateAndCancel() }
        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.urlCredentialStorage == nil)
        #expect(session.configuration.urlCache == nil)
    }

    #if os(macOS)
    @MainActor @Test func offlineMermaidRendersSVG() async throws {
        let web = MermaidWebView(code: "flowchart TD\nA --> B", dark: false)
        #expect(!web.configuration.websiteDataStore.isPersistent)
        for _ in 0..<100 {
            if let ok = try? await web.evaluateJavaScript("!!document.querySelector('pre.mermaid svg')") as? Bool, ok {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Bundled Mermaid failed to draw the sample diagram")
    }

    @MainActor @Test func inlineMermaidReportsContentHeight() async throws {
        var reportedHeight: CGFloat?
        let web = MermaidWebView(code: "flowchart TD\nA --> B\nB --> C", dark: true, isInline: true)
        web.frame = NSRect(x: 0, y: 0, width: 600, height: 200)
        web.onContentHeightChange = { height in
            reportedHeight = height
        }
        for _ in 0..<100 {
            if let height = reportedHeight, height >= 64 {
                return
            }
            if let ok = try? await web.evaluateJavaScript("!!document.querySelector('pre.mermaid svg')") as? Bool,
               ok, web.renderedContentHeight >= 64 {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Inline Mermaid did not render and report content height")
    }
    #endif
}

#if os(macOS)
@MainActor private final class PreviewAuthenticationDelegate: NSObject, WKNavigationDelegate {
    let proxy: LocalhostPreviewProxy
    init(proxy: LocalhostPreviewProxy) { self.proxy = proxy }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let credential = proxy.credential(for: challenge) else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, credential)
    }
}

extension PreviewPrivacyTests {
    @MainActor @Test func privateWebViewAuthenticatesPageAndSubrequests() async throws {
        let target = try #require(LocalhostPreviewTarget(url: URL(string: "http://localhost:4000/home")!))
        let proxy = LocalhostPreviewProxy(baseURL: target.upstreamURL) { request in
            #expect(!request.headers.keys.contains { $0.lowercased() == "authorization" })
            let html = """
            <html><body><script>
            fetch('/result', {method: 'POST',body:'test'}).then(r => r.text()).then(t => document.title = t);
            </script></body></html>
            """
            return RemoteProxyResponse(status: 200, headers: ["Content-Type": ["text/html"]],
                body: Data((request.method == "POST" ? "complete" : html).utf8))
        }
        let port = try await proxy.startEphemeral()
        defer { proxy.stop() }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        let delegate = PreviewAuthenticationDelegate(proxy: proxy)
        web.navigationDelegate = delegate
        defer { web.navigationDelegate = nil; withExtendedLifetime(delegate) {} }
        web.load(URLRequest(url: target.previewURL(forLocalPort: port)))
        for _ in 0..<80 {
            if web.title == "complete" { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("WebKit preview did not complete the authenticated POST")
    }
}
#endif
