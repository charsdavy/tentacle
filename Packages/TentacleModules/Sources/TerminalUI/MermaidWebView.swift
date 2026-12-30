#if canImport(WebKit)
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Only the shipped renderer runs, in an isolated world with network access
/// blocked by the document policy. Keep the source visible on rendering errors.
public final class MermaidWebView: WKWebView, WKNavigationDelegate {
    private static let heightMessageName = "mermaidHeight"

    private static let renderer: String? = {
        guard let url = Bundle.module.url(forResource: "mermaid.min", withExtension: "js") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()

    public let isInline: Bool
    public var onContentHeightChange: ((CGFloat) -> Void)?
    public private(set) var renderedContentHeight: CGFloat = 140

    private var lastCode: String?
    private var lastDark: Bool?

    public init(code: String, dark: Bool, isInline: Bool = false) {
        self.isInline = isInline
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let proxy = HeightMessageProxy()
        configuration.userContentController.add(proxy, contentWorld: .defaultClient, name: Self.heightMessageName)
        super.init(frame: .zero, configuration: configuration)
        proxy.onHeight = { [weak self] height in
            self?.handleReportedHeight(height)
        }
        #if os(iOS)
        isOpaque = false
        backgroundColor = .clear
        scrollView.backgroundColor = .clear
        if isInline {
            scrollView.isScrollEnabled = false
            scrollView.bounces = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.showsHorizontalScrollIndicator = false
        } else {
            scrollView.minimumZoomScale = 1.0
            scrollView.maximumZoomScale = 4.0
            scrollView.bouncesZoom = true
        }
        #else
        setValue(false, forKey: "drawsBackground")
        underPageBackgroundColor = .clear
        allowsMagnification = !isInline
        #endif
        navigationDelegate = self
        setCode(code, dark: dark)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if os(macOS)
    public override func scrollWheel(with event: NSEvent) {
        if isInline {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
    #endif

    public func setCode(_ code: String, dark: Bool) {
        if lastCode == code && lastDark == dark {
            return
        }
        lastCode = code
        lastDark = dark

        let controller = configuration.userContentController
        controller.removeAllUserScripts()
        if let renderer = Self.renderer {
            let theme = dark ? "dark" : "default"
            let bootstrap = """
            (function() {
              const diagram = document.querySelector('pre.mermaid');
              if (!diagram) return;
              const original = diagram.textContent;
              const reportHeight = () => {
                try {
                  const svg = diagram.querySelector('svg');
                  let h = 0;
                  if (svg) {
                    const rect = svg.getBoundingClientRect();
                    if (rect.height > 0) h = rect.height + 24;
                  }
                  const bodyH = Math.max(
                    document.body ? document.body.scrollHeight : 0,
                    document.documentElement ? document.documentElement.scrollHeight : 0
                  );
                  const finalH = Math.ceil(Math.max(h, bodyH));
                  if (finalH > 0 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Self.heightMessageName)) {
                    window.webkit.messageHandlers.\(Self.heightMessageName).postMessage(finalH);
                  }
                } catch (_) {}
              };
              if (typeof ResizeObserver !== 'undefined' && document.body) {
                const ro = new ResizeObserver(() => reportHeight());
                ro.observe(document.body);
              }
              try {
                mermaid.initialize({
                  startOnLoad: false,
                  theme: '\(theme)',
                  securityLevel: 'strict',
                  suppressErrorRendering: true,
                  fontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif'
                });
                mermaid.run({ nodes: [diagram] }).then(() => {
                  reportHeight();
                  requestAnimationFrame(reportHeight);
                }).catch(() => {
                  diagram.textContent = original;
                  diagram.classList.add('mermaid-error');
                  reportHeight();
                });
              } catch (_) {
                diagram.textContent = original;
                diagram.classList.add('mermaid-error');
                reportHeight();
              }
            })();
            """
            controller.addUserScript(WKUserScript(
                source: renderer + "\n" + bootstrap, injectionTime: .atDocumentEnd,
                forMainFrameOnly: true, in: .defaultClient
            ))
        }
        loadHTMLString(TranscriptHighlighter.mermaidHTML(code: code, dark: dark, inline: isInline), baseURL: nil)
    }

    private func handleReportedHeight(_ height: CGFloat) {
        let clamped = min(max(height, 64), 2400)
        guard abs(clamped - renderedContentHeight) > 1 else { return }
        renderedContentHeight = clamped
        onContentHeightChange?(clamped)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.request.url?.absoluteString == "about:blank" && navigationAction.navigationType == .other ? .allow : .cancel
    }
}

private final class HeightMessageProxy: NSObject, WKScriptMessageHandler {
    var onHeight: ((CGFloat) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let number = message.body as? NSNumber {
            onHeight?(CGFloat(number.doubleValue))
        } else if let value = message.body as? Double {
            onHeight?(CGFloat(value))
        }
    }
}
#endif
