import UIKit
@preconcurrency import WebKit
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

/// Routes a tapped link/path to the right preview sheet.
@MainActor
enum TerminalPreviewPresenter {
    static func present(
        _ request: TerminalPreviewRequest,
        from presenter: UIViewController,
        model: TerminalModel,
        supportsFilePreview: Bool,
        supportsLocalhostProxy: Bool,
        supportsURLFetch: Bool
    ) {
        switch request.target {
        case .web(let url):
            if TerminalLinkResolver.isLikelyImageURL(url) {
                if TerminalLinkResolver.isLoopbackURL(url), !supportsURLFetch {
                    presentWeb(
                        url,
                        from: presenter,
                        model: model,
                        supportsLocalhostProxy: supportsLocalhostProxy
                    )
                } else {
                    presentImage(
                        url,
                        from: presenter,
                        model: model,
                        supportsLocalhostProxy: supportsLocalhostProxy,
                        supportsURLFetch: supportsURLFetch
                    )
                }
            } else {
                presentWeb(
                    url,
                    from: presenter,
                    model: model,
                    supportsLocalhostProxy: supportsLocalhostProxy
                )
            }
        case .hostFile(let path, _):
            guard supportsFilePreview else {
                presentAlert(L10n.string(.previewHostUnsupported), from: presenter)
                return
            }
            presentSheet(TerminalHostFilePreviewViewController(model: model, path: path), from: presenter)
        case .mermaid(let code):
            let theme = AppAppearanceManager.shared.resolvedTheme(for: presenter.traitCollection)
            let controller = MermaidFullscreenViewController(
                code: code,
                theme: theme,
                title: TranscriptHighlighter.mermaidSummary(for: code)
            )
            presentSheet(controller, from: presenter)
        case .external(let url):
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
            } else {
                presentAlert(L10n.string(.previewUnsupported), from: presenter)
            }
        case .unsupported:
            presentAlert(L10n.string(.previewUnsupported), from: presenter)
        }
    }

    /// Image addresses printed in the terminal usually resolve on the Mac.
    /// Fetch through the Host whenever it supports URL previews.
    static func presentImage(
        _ url: URL,
        from presenter: UIViewController,
        model: TerminalModel,
        supportsLocalhostProxy: Bool,
        supportsURLFetch: Bool
    ) {
        let fetchViaHost: (() async throws -> RemoteFilePreview)? = supportsURLFetch
            ? { try await model.fetchURLPreview(url) }
            : nil
        let image = TerminalRemoteImagePreviewViewController(url: url, fetchViaHost: fetchViaHost)
        image.onOpenInWeb = { [weak presenter] in
            guard let presenter else { return }
            presenter.presentedViewController?.dismiss(animated: true) {
                Self.presentWeb(
                    url,
                    from: presenter,
                    model: model,
                    supportsLocalhostProxy: supportsLocalhostProxy
                )
            }
        }
        presentSheet(image, from: presenter)
    }

    static func presentWeb(
        _ url: URL,
        from presenter: UIViewController,
        model: TerminalModel,
        supportsLocalhostProxy: Bool
    ) {
        if TerminalLinkResolver.isLoopbackURL(url) {
            guard supportsLocalhostProxy else {
                presentAlert(L10n.string(.previewLocalhostHostUnsupported), from: presenter)
                return
            }
            guard let target = LocalhostPreviewTarget(url: url) else {
                presentAlert(L10n.string(.previewLocalhostUnsupported), from: presenter)
                return
            }
            Task { @MainActor in
                guard presenter.viewIfLoaded?.window != nil else { return }
                do {
                    let proxy = LocalhostPreviewProxy(baseURL: target.upstreamURL) { request in
                        try await model.proxyRequest(request)
                    }
                    let localPort = try await proxy.startEphemeral()
                    guard presenter.viewIfLoaded?.window != nil,
                          presenter.presentedViewController == nil else {
                        proxy.stop()
                        return
                    }
                    let controller = TerminalWebPreviewViewController(
                        url: target.previewURL(forLocalPort: localPort),
                        displayURL: target.previewURL,
                        localhostProxy: proxy
                    )
                    presentSheet(controller, from: presenter)
                } catch {
                    guard presenter.viewIfLoaded?.window != nil,
                          presenter.presentedViewController == nil else { return }
                    presentAlert(error.localizedDescription, from: presenter)
                }
            }
            return
        }
        presentSheet(TerminalWebPreviewViewController(url: url), from: presenter)
    }

    static func presentSheet(_ viewController: UIViewController, from presenter: UIViewController) {
        guard presenter.presentedViewController == nil else { return }
        let navigation = UINavigationController(rootViewController: viewController)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(navigation, animated: true)
    }

    static func presentAlert(_ message: String, from presenter: UIViewController) {
        guard presenter.viewIfLoaded?.window != nil,
              presenter.presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: L10n.string(.commonAlertTitle),
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
        presenter.present(alert, animated: true)
    }
}

/// In-app web preview. Only http(s) navigations stay inside the WKWebView.
final class TerminalWebPreviewViewController: UIViewController {
    private let initialURL: URL
    private let displayURL: URL
    private let webView: WKWebView
    private let localhostProxy: LocalhostPreviewProxy?
    private let navigationDelegate = TerminalWebNavigationDelegate()
    private let errorView = UIView()
    private let errorLabel = UILabel()
    private let openBrowserButton = UIButton(type: .system)
    private let retryButton = UIButton(type: .system)
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private let toolbar = UIToolbar()
    private lazy var backItem = UIBarButtonItem(
        image: UIImage(systemName: "chevron.backward"),
        primaryAction: UIAction { [weak self] _ in self?.webView.goBack() }
    )
    private lazy var forwardItem = UIBarButtonItem(
        image: UIImage(systemName: "chevron.forward"),
        primaryAction: UIAction { [weak self] _ in self?.webView.goForward() }
    )
    private lazy var reloadItem = UIBarButtonItem(
        image: UIImage(systemName: "arrow.clockwise"),
        primaryAction: UIAction { [weak self] _ in self?.reloadOrStop() }
    )
    private lazy var shareItem = UIBarButtonItem(
        image: UIImage(systemName: "square.and.arrow.up"),
        primaryAction: UIAction { [weak self] _ in self?.shareCurrentPage() }
    )
    private lazy var browserItem = UIBarButtonItem(
        image: UIImage(systemName: "safari"),
        primaryAction: UIAction { [weak self] _ in self?.openInBrowser() }
    )

    init(url: URL, displayURL: URL? = nil, localhostProxy: LocalhostPreviewProxy? = nil) {
        initialURL = url
        self.displayURL = displayURL ?? url
        self.localhostProxy = localhostProxy
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        localhostProxy?.stop()
    }

    private var isTunneledLoopback: Bool {
        localhostProxy != nil || TerminalLinkResolver.isLoopbackURL(displayURL)
    }

    private var currentURL: URL {
        if isTunneledLoopback {
            return displayURL
        }
        return webView.url ?? initialURL
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.previewTitle)

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(close)
        )
        backItem.accessibilityLabel = L10n.string(.keyArrowLeft)
        forwardItem.accessibilityLabel = L10n.string(.keyArrowRight)
        reloadItem.accessibilityLabel = L10n.string(.commonRefresh)
        shareItem.accessibilityLabel = L10n.string(.commonShare)
        browserItem.accessibilityLabel = L10n.string(.previewOpenInBrowser)
        var items: [UIBarButtonItem] = [
            backItem,
            forwardItem,
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            reloadItem,
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            shareItem,
        ]
        if !isTunneledLoopback {
            items.append(browserItem)
        }
        toolbar.items = items

        navigationDelegate.localhostProxy = localhostProxy
        navigationDelegate.onStart = { [weak self] in self?.handleNavigationStart() }
        navigationDelegate.onFinish = { [weak self] in self?.handleNavigationFinish() }
        navigationDelegate.onFailure = { [weak self] message in self?.handleNavigationFailure(message) }
        navigationDelegate.onLoadInPlace = { [weak self] request in self?.webView.load(request) }
        navigationDelegate.onOpenExternal = { url in
            UIApplication.shared.open(url)
        }

        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = navigationDelegate
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = true

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.hidesWhenStopped = true

        configureErrorView()
        errorView.isHidden = true
        errorView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(webView)
        view.addSubview(errorView)
        view.addSubview(toolbar)
        view.addSubview(loadingIndicator)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: toolbar.topAnchor),

            errorView.topAnchor.constraint(equalTo: webView.topAnchor),
            errorView.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            errorView.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            errorView.bottomAnchor.constraint(equalTo: webView.bottomAnchor),

            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        updateToolbar()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        applyThemeAppearance()
        loadingIndicator.startAnimating()
        webView.load(URLRequest(url: initialURL))
    }

    @objc private func appearanceChanged() {
        applyThemeAppearance()
    }

    private func applyThemeAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.background.platformColor
        view.backgroundColor = canvas
        webView.backgroundColor = canvas
        webView.scrollView.backgroundColor = canvas
        errorView.backgroundColor = canvas
        errorLabel.textColor = theme.secondaryForegroundColor
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        AppAppearanceManager.shared.applyToolbarAppearance(
            to: toolbar,
            backgroundColor: theme.sidebarBackground.platformColor,
            theme: theme
        )
    }

    private func configureErrorView() {
        let icon = UIImageView(image: UIImage(systemName: "wifi.exclamationmark"))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.heightAnchor.constraint(equalToConstant: 34).isActive = true

        errorLabel.text = L10n.string(.previewWebError)
        errorLabel.font = .preferredFont(forTextStyle: .body)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.textColor = .secondaryLabel
        errorLabel.numberOfLines = 0
        errorLabel.textAlignment = .center

        var retryConfiguration = UIButton.Configuration.borderedProminent()
        retryConfiguration.title = L10n.string(.commonRetry)
        retryButton.configuration = retryConfiguration
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        var browserConfiguration = UIButton.Configuration.bordered()
        browserConfiguration.title = L10n.string(.previewOpenInBrowser)
        openBrowserButton.configuration = browserConfiguration
        openBrowserButton.addTarget(self, action: #selector(openInBrowser), for: .touchUpInside)
        openBrowserButton.isHidden = isTunneledLoopback

        let buttons = UIStackView(arrangedSubviews: [retryButton, openBrowserButton])
        buttons.axis = .horizontal
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        let stack = UIStackView(arrangedSubviews: [icon, errorLabel, buttons])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        errorView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: errorView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: errorView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: errorView.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: errorView.trailingAnchor, constant: -32),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
    }

    @objc private func close() {
        webView.stopLoading()
        localhostProxy?.stop()
        dismiss(animated: true)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            localhostProxy?.stop()
        }
    }

    @objc private func retryTapped() {
        errorView.isHidden = true
        loadingIndicator.startAnimating()
        if webView.url == nil {
            webView.load(URLRequest(url: initialURL))
        } else {
            webView.reload()
        }
    }

    @objc private func openInBrowser() {
        UIApplication.shared.open(currentURL)
    }

    private func reloadOrStop() {
        if webView.isLoading {
            webView.stopLoading()
            loadingIndicator.stopAnimating()
        } else if webView.url == nil {
            errorView.isHidden = true
            loadingIndicator.startAnimating()
            webView.load(URLRequest(url: initialURL))
        } else {
            webView.reload()
        }
        updateToolbar()
    }

    private func shareCurrentPage() {
        let controller = UIActivityViewController(activityItems: [currentURL], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.barButtonItem = shareItem
        }
        present(controller, animated: true)
    }

    private func updateToolbar() {
        backItem.isEnabled = webView.canGoBack
        forwardItem.isEnabled = webView.canGoForward
        reloadItem.image = UIImage(systemName: webView.isLoading ? "xmark" : "arrow.clockwise")
        reloadItem.accessibilityLabel = webView.isLoading ? L10n.string(.commonCancel) : L10n.string(.commonRefresh)
    }

    private func handleNavigationStart() {
        errorView.isHidden = true
        loadingIndicator.startAnimating()
        updateToolbar()
    }

    private func handleNavigationFinish() {
        loadingIndicator.stopAnimating()
        let pageTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        title = pageTitle.isEmpty ? (webView.url?.host ?? L10n.string(.previewTitle)) : pageTitle
        updateToolbar()
    }

    private func handleNavigationFailure(_ message: String) {
        loadingIndicator.stopAnimating()
        errorLabel.text = L10n.string(.previewWebError)
        errorView.isHidden = false
        updateToolbar()
    }
}

/// WebKit calls navigation delegates on the main thread, so the delegate can
/// hop back to the main actor synchronously without sending SDK objects.
final class TerminalWebNavigationDelegate: NSObject, WKNavigationDelegate {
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
