import UIKit
@preconcurrency import QuickLook
import WebKit
import ImageIO
import ConnectAPI
import MultiPlatformKit
import TentacleKit
import TerminalUI

enum TerminalImageLoader {
    static func downsample(url: URL, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return downsample(source: source, maxPixelSize: maxPixelSize)
    }

    static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return downsample(source: source, maxPixelSize: maxPixelSize)
    }

    private static func downsample(source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
    }
}

/// Loads a host file once, then shows it with the native image viewer or
/// QuickLook. The downloaded file lives in a unique temp directory that is
/// removed when this sheet closes.
final class TerminalHostFilePreviewViewController: UIViewController, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
    private let model: TerminalModel
    private let path: String

    private var loadTask: Task<Void, Never>?
    private var download: RemoteFileDownload?
    private var originalByteCount = 0
    private var usedThumbnail = false
    private var didCleanup = false
    private var hasAppeared = false
    private var isPresentingQuickLook = false
    private var shouldPresentQuickLookOnAppear = false
    private var svgWebView: WKWebView?
    private var svgNavigationDelegate: SVGOnlyNavigationDelegate?
    private var mermaidWebView: MermaidWebView?
    private var richDocumentModeControl: UISegmentedControl?
    private var richDocumentFileName: String?
    private var shareButtonItem: UIBarButtonItem?
    private var loadedTextContent: String?

    private let contentContainer = UIView()
    private let loadingStack = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let loadingLabel = UILabel()
    private let errorStack = UIStackView()
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)

    init(model: TerminalModel, path: String) {
        self.model = model
        self.path = path
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        loadTask?.cancel()
        if !didCleanup, let fileURL = download?.fileURL {
            RemoteFilePreviewStorage.removeDirectory(for: fileURL)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.previewTitle)
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(close)
        )
        updateNavigationItems()
        configureContent()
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
        load()
    }

    @objc private func appearanceChanged() {
        applyThemeAppearance()
    }

    private func applyThemeAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.background.platformColor
        view.backgroundColor = canvas
        loadingLabel.textColor = theme.secondaryForegroundColor
        errorLabel.textColor = theme.secondaryForegroundColor
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        if let text = loadedTextContent, let fileName = richDocumentFileName,
           TerminalPreviewSupport.isMermaidFile(fileName: fileName) || TerminalPreviewSupport.isMarkdownFile(fileName: fileName) {
            renderRichDocument(text: text, fileName: fileName)
        }
    }

    private func configureContent() {
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.isHidden = true
        view.addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])

        spinner.startAnimating()
        loadingLabel.font = .preferredFont(forTextStyle: .body)
        loadingLabel.adjustsFontForContentSizeCategory = true
        loadingLabel.textColor = .secondaryLabel
        loadingLabel.textAlignment = .center
        loadingLabel.numberOfLines = 0
        loadingLabel.text = L10n.string(.previewLoading)

        loadingStack.axis = .vertical
        loadingStack.alignment = .center
        loadingStack.spacing = 12
        loadingStack.addArrangedSubview(spinner)
        loadingStack.addArrangedSubview(loadingLabel)
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingStack)

        let errorIcon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
        errorIcon.tintColor = .secondaryLabel
        errorIcon.contentMode = .scaleAspectFit
        errorIcon.translatesAutoresizingMaskIntoConstraints = false
        errorIcon.heightAnchor.constraint(equalToConstant: 34).isActive = true

        errorLabel.font = .preferredFont(forTextStyle: .body)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.textColor = .secondaryLabel
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0

        var retryConfiguration = UIButton.Configuration.borderedProminent()
        retryConfiguration.title = L10n.string(.commonRetry)
        retryButton.configuration = retryConfiguration
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        errorStack.axis = .vertical
        errorStack.alignment = .center
        errorStack.spacing = 14
        errorStack.addArrangedSubview(errorIcon)
        errorStack.addArrangedSubview(errorLabel)
        errorStack.addArrangedSubview(retryButton)
        errorStack.isHidden = true
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorStack)

        NSLayoutConstraint.activate([
            loadingStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            loadingStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            loadingStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),

            errorStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            errorStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
            errorStack.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
    }

    private func load() {
        loadTask?.cancel()
        resetDownload()
        showLoading()
        let model = self.model
        let path = self.path
        loadTask = Task { @MainActor [weak self] in
            do {
                let metadata = try await model.resolveFiles(paths: [path]).first
                guard !Task.isCancelled else { return }
                guard let metadata, metadata.exists else {
                    throw ServiceError(L10n.string(.errorFileNotFound))
                }
                guard metadata.kind == "image" || metadata.kind == "file" else {
                    throw ServiceError(L10n.string(.previewFileNotPreviewable))
                }

                var usedThumbnail = false
                var result: RemoteFileDownload?
                if metadata.kind == "image" {
                    do {
                        result = try await model.downloadThumbnail(path: path, maxDimension: 3072)
                        usedThumbnail = true
                    } catch {
                        if Task.isCancelled { return }
                    }
                }
                if result == nil {
                    result = try await model.downloadFile(path: path)
                }
                guard let result else { return }
                guard !Task.isCancelled else {
                    RemoteFilePreviewStorage.removeDirectory(for: result.fileURL)
                    return
                }
                guard let self else {
                    RemoteFilePreviewStorage.removeDirectory(for: result.fileURL)
                    return
                }
                self.originalByteCount = Int(metadata.size)
                self.usedThumbnail = usedThumbnail
                self.download = result
                self.show(result)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.showError(error.localizedDescription)
            }
        }
    }

    private func showLoading() {
        contentContainer.isHidden = true
        errorStack.isHidden = true
        loadingStack.isHidden = false
        spinner.startAnimating()
        loadingLabel.text = L10n.string(.previewLoading)
        title = L10n.string(.previewTitle)
        navigationItem.prompt = nil
        updateNavigationItems()
    }

    private func showError(_ message: String) {
        contentContainer.isHidden = true
        loadingStack.isHidden = true
        spinner.stopAnimating()
        errorStack.isHidden = false
        errorLabel.text = message
        title = L10n.string(.previewTitle)
        navigationItem.prompt = nil
        updateNavigationItems()
    }

    private func show(_ download: RemoteFileDownload) {
        loadingStack.isHidden = true
        errorStack.isHidden = true
        spinner.stopAnimating()
        contentContainer.isHidden = false
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        title = usedThumbnail ? (path as NSString).lastPathComponent : download.fileName
        if usedThumbnail {
            let size = originalByteCount > 0 ? originalByteCount : download.byteCount
            navigationItem.prompt = "\(L10n.string(.previewThumbnail)) · \(TerminalPreviewSupport.byteCount(size))"
        } else {
            navigationItem.prompt = TerminalPreviewSupport.byteCount(download.byteCount)
        }
        updateNavigationItems()

        if download.byteCount == 0 {
            showFileInfo(download, message: L10n.string(.previewFileEmpty))
            return
        }

        if isSVG(download) {
            showSVG(download)
            return
        }

        if TerminalPreviewSupport.isRasterImage(contentType: download.contentType, fileName: download.fileName) {
            let fileURL = download.fileURL
            loadingStack.isHidden = false
            spinner.startAnimating()
            contentContainer.isHidden = true
            Task { @MainActor [weak self] in
                let image = await Task.detached(priority: .userInitiated) {
                    TerminalImageLoader.downsample(url: fileURL, maxPixelSize: 3072)
                }.value
                guard let self, !Task.isCancelled, self.download?.fileURL == fileURL else { return }
                self.spinner.stopAnimating()
                self.loadingStack.isHidden = true
                self.contentContainer.isHidden = false
                if let image {
                    let viewer = TerminalZoomableImageView(image: image)
                    viewer.translatesAutoresizingMaskIntoConstraints = false
                    self.contentContainer.addSubview(viewer)
                    NSLayoutConstraint.activate([
                        viewer.topAnchor.constraint(equalTo: self.contentContainer.topAnchor),
                        viewer.leadingAnchor.constraint(equalTo: self.contentContainer.leadingAnchor),
                        viewer.trailingAnchor.constraint(equalTo: self.contentContainer.trailingAnchor),
                        viewer.bottomAnchor.constraint(equalTo: self.contentContainer.bottomAnchor),
                    ])
                } else {
                    self.showNonRasterFallback(download)
                }
            }
            return
        }

        showNonRasterFallback(download)
    }

    private func showNonRasterFallback(_ download: RemoteFileDownload) {
        if let text = loadPreviewableText(from: download) {
            loadedTextContent = text
            let lineCount = max(1, text.components(separatedBy: .newlines).count)
            navigationItem.prompt = "\(L10n.string(.previewCodeLinesFormat, Int64(lineCount))) · \(TerminalPreviewSupport.byteCount(download.byteCount))"
            updateNavigationItems()
            showTextCode(text, fileName: download.fileName)
            return
        }

        if QLPreviewController.canPreview(download.fileURL as NSURL) {
            showFileInfo(download, message: L10n.string(.previewTitle))
            if hasAppeared, presentedViewController == nil, transitionCoordinator == nil {
                presentQuickLook()
            } else {
                shouldPresentQuickLookOnAppear = true
            }
        } else {
            showFileInfo(download)
        }
    }

    private func loadPreviewableText(from download: RemoteFileDownload) -> String? {
        guard download.byteCount > 0, download.byteCount <= 2 * 1024 * 1024 else { return nil }
        let ext = (download.fileName as NSString).pathExtension.lowercased()
        let lowerMime = download.contentType.lowercased()
        let binaryExtensions: Set<String> = [
            "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
            "pages", "numbers", "key", "zip", "gz", "tar", "bz2",
            "xz", "7z", "rar", "dmg", "pkg", "ipa", "apk", "exe",
            "mp3", "mp4", "mov", "wav", "m4a", "avi", "mkv", "usdz",
        ]
        if binaryExtensions.contains(ext) { return nil }
        if lowerMime.hasPrefix("audio/") || lowerMime.hasPrefix("video/")
            || lowerMime == "application/pdf" || lowerMime == "application/zip" {
            return nil
        }

        let knownTextExtensions: Set<String> = [
            "swift", "go", "rs", "py", "js", "jsx", "ts", "tsx", "json", "jsonl",
            "md", "markdown", "mdown", "mkd", "mmd", "mermaid", "txt", "log", "yaml", "yml", "toml", "xml", "html", "htm",
            "css", "scss", "less", "c", "cc", "cpp", "h", "hpp", "m", "mm", "java",
            "kt", "rb", "php", "sh", "bash", "zsh", "fish", "sql", "graphql", "proto",
            "diff", "patch", "ini", "cfg", "conf", "env", "gitignore", "dockerfile",
            "makefile", "cmake", "gradle", "plist", "strings", "csv", "tsv", "lock",
        ]
        let isLikelyTextMime = lowerMime.hasPrefix("text/")
            || lowerMime.contains("json")
            || lowerMime.contains("xml")
            || lowerMime.contains("javascript")
            || lowerMime.contains("yaml")
            || lowerMime.contains("toml")
            || lowerMime == "application/octet-stream"
            || lowerMime.isEmpty
        guard knownTextExtensions.contains(ext) || isLikelyTextMime else { return nil }

        guard let data = try? Data(contentsOf: download.fileURL, options: [.mappedIfSafe]) else {
            return nil
        }
        // Reject binary data containing NUL bytes.
        let probe = data.prefix(4096)
        if probe.contains(0) { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func showTextCode(_ text: String, fileName: String) {
        if TerminalPreviewSupport.isMermaidFile(fileName: fileName)
            || TerminalPreviewSupport.isMarkdownFile(fileName: fileName) {
            richDocumentFileName = fileName
            let control = UISegmentedControl(items: [
                L10n.string(.transcriptViewRendered),
                L10n.string(.transcriptViewSource),
            ])
            control.selectedSegmentIndex = 0
            control.addTarget(self, action: #selector(richDocumentModeChanged), for: .valueChanged)
            richDocumentModeControl = control
            navigationItem.titleView = control
            renderRichDocument(text: text, fileName: fileName)
            return
        }

        navigationItem.titleView = nil
        richDocumentModeControl = nil
        richDocumentFileName = nil
        showPlainTextOrDiff(text, fileName: fileName)
    }

    @objc private func richDocumentModeChanged() {
        guard let text = loadedTextContent, let fileName = richDocumentFileName else { return }
        renderRichDocument(text: text, fileName: fileName)
    }

    private func renderRichDocument(text: String, fileName: String) {
        mermaidWebView?.stopLoading()
        mermaidWebView = nil
        contentContainer.subviews.forEach { $0.removeFromSuperview() }

        let showSource = richDocumentModeControl?.selectedSegmentIndex == 1
        if showSource {
            showPlainTextOrDiff(text, fileName: fileName)
            return
        }

        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        if TerminalPreviewSupport.isMermaidFile(fileName: fileName) {
            let webView = MermaidWebView(code: text, dark: theme.isDark, isInline: false)
            webView.translatesAutoresizingMaskIntoConstraints = false
            mermaidWebView = webView
            contentContainer.addSubview(webView)
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                webView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            ])
            return
        }

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        scrollView.backgroundColor = .clear
        scrollView.applyTentacleSoftScrollEdge()

        let richView = TranscriptRichBlocksUIView(
            text: text,
            theme: theme,
            onExpandMermaid: { [weak self] code in
                self?.presentMermaid(code)
            }
        )
        richView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(richView)
        contentContainer.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),

            richView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            richView.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 16),
            richView.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -16),
            richView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
        ])
    }

    private func presentMermaid(_ code: String) {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let controller = MermaidFullscreenViewController(
            code: code,
            theme: theme,
            title: TranscriptHighlighter.mermaidSummary(for: code)
        )
        let nav = UINavigationController(rootViewController: controller)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }

    private func showPlainTextOrDiff(_ text: String, fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext == "diff" || ext == "patch" {
            let outerScroll = UIScrollView()
            outerScroll.translatesAutoresizingMaskIntoConstraints = false
            outerScroll.alwaysBounceVertical = true
            outerScroll.showsHorizontalScrollIndicator = false
            outerScroll.backgroundColor = .clear

            let diffView = HorizontalDiffCodeView(unifiedDiff: text)
            diffView.translatesAutoresizingMaskIntoConstraints = false
            outerScroll.addSubview(diffView)
            contentContainer.addSubview(outerScroll)

            NSLayoutConstraint.activate([
                outerScroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                outerScroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                outerScroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                outerScroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),

                diffView.topAnchor.constraint(equalTo: outerScroll.contentLayoutGuide.topAnchor),
                diffView.leadingAnchor.constraint(equalTo: outerScroll.frameLayoutGuide.leadingAnchor),
                diffView.trailingAnchor.constraint(equalTo: outerScroll.frameLayoutGuide.trailingAnchor),
                diffView.bottomAnchor.constraint(equalTo: outerScroll.contentLayoutGuide.bottomAnchor),
            ])
            return
        }

        let codeView = TerminalCodePreviewView(text: text)
        codeView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(codeView)
        NSLayoutConstraint.activate([
            codeView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            codeView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            codeView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            codeView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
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

    private func showSVG(_ download: RemoteFileDownload) {
        svgWebView?.stopLoading()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let navDelegate = SVGOnlyNavigationDelegate(allowedFileURL: download.fileURL)
        svgNavigationDelegate = navDelegate
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = navDelegate
        webView.isOpaque = false
        webView.backgroundColor = AppAppearanceManager.shared.resolvedTheme(for: traitCollection).background.platformColor
        webView.scrollView.applyTentacleSoftScrollEdge()
        webView.translatesAutoresizingMaskIntoConstraints = false
        svgWebView = webView
        contentContainer.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            webView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
        webView.loadFileURL(download.fileURL, allowingReadAccessTo: download.fileURL.deletingLastPathComponent())
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        if shouldPresentQuickLookOnAppear, !isPresentingQuickLook, presentedViewController == nil {
            shouldPresentQuickLookOnAppear = false
            presentQuickLook()
        }
    }

    private func showFileInfo(_ download: RemoteFileDownload, message: String = L10n.string(.previewFileNotPreviewable)) {
        let icon = UIImageView(image: UIImage(systemName: "doc"))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let nameLabel = UILabel()
        nameLabel.text = download.fileName
        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textAlignment = .center
        nameLabel.numberOfLines = 0

        let sizeLabel = UILabel()
        sizeLabel.text = TerminalPreviewSupport.byteCount(download.byteCount)
        sizeLabel.font = .preferredFont(forTextStyle: .footnote)
        sizeLabel.adjustsFontForContentSizeCategory = true
        sizeLabel.textColor = .secondaryLabel
        sizeLabel.textAlignment = .center

        let pathLabel = UILabel()
        pathLabel.text = path
        pathLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        pathLabel.textColor = .secondaryLabel
        pathLabel.textAlignment = .center
        pathLabel.numberOfLines = 0

        let messageLabel = UILabel()
        messageLabel.text = message
        messageLabel.font = .preferredFont(forTextStyle: .body)
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.textColor = .secondaryLabel
        messageLabel.textAlignment = .center
        messageLabel.numberOfLines = 0

        var copyConfiguration = UIButton.Configuration.bordered()
        copyConfiguration.title = L10n.string(.previewCopyPath)
        let copyButton = UIButton(configuration: copyConfiguration, primaryAction: UIAction { [weak self] _ in
            self?.copyPath()
        })

        let stack = UIStackView(arrangedSubviews: [icon, nameLabel, sizeLabel, pathLabel, messageLabel, copyButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: contentContainer.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: contentContainer.trailingAnchor, constant: -32),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    private func presentQuickLook() {
        guard presentedViewController == nil else { return }
        isPresentingQuickLook = true
        let controller = QLPreviewController()
        controller.dataSource = self
        controller.delegate = self
        controller.currentPreviewItemIndex = 0
        present(controller, animated: true)
    }

    private func updateNavigationItems() {
        let copyActionTitle = loadedTextContent != nil
            ? L10n.string(.previewCopyContent)
            : L10n.string(.previewCopyPath)
        let copy = UIBarButtonItem(
            image: UIImage(systemName: "doc.on.doc"),
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                if let text = self.loadedTextContent {
                    UIPasteboard.general.string = text
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    self.copyPath()
                }
            }
        )
        copy.accessibilityLabel = copyActionTitle

        if download != nil {
            let share = UIBarButtonItem(
                image: UIImage(systemName: "square.and.arrow.up"),
                primaryAction: UIAction { [weak self] _ in self?.share() }
            )
            share.accessibilityLabel = L10n.string(.commonShare)
            shareButtonItem = share
            navigationItem.rightBarButtonItems = [share, copy]
        } else {
            shareButtonItem = nil
            navigationItem.rightBarButtonItem = copy
        }
    }

    private func copyPath() {
        UIPasteboard.general.string = path
    }

    private func share() {
        guard let download else { return }
        let controller = UIActivityViewController(activityItems: [download.fileURL], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.barButtonItem = shareButtonItem
        }
        present(controller, animated: true)
    }

    private func resetDownload() {
        if let download {
            RemoteFilePreviewStorage.removeDirectory(for: download.fileURL)
        }
        download = nil
        loadedTextContent = nil
        richDocumentFileName = nil
        richDocumentModeControl = nil
        navigationItem.titleView = nil
        mermaidWebView?.stopLoading()
        mermaidWebView = nil
        originalByteCount = 0
        usedThumbnail = false
        didCleanup = false
    }

    private func cleanupCurrentDownload() {
        guard !didCleanup else { return }
        didCleanup = true
        if let download {
            RemoteFilePreviewStorage.removeDirectory(for: download.fileURL)
        }
    }

    @objc private func close() {
        loadTask?.cancel()
        svgWebView?.stopLoading()
        mermaidWebView?.stopLoading()
        cleanupCurrentDownload()
        dismiss(animated: true)
    }

    @objc private func retryTapped() {
        load()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        hasAppeared = false
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            loadTask?.cancel()
            svgWebView?.stopLoading()
            mermaidWebView?.stopLoading()
            if !isPresentingQuickLook || presentedViewController == nil {
                cleanupCurrentDownload()
            }
        }
    }

    // MARK: - QLPreviewControllerDataSource

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        download == nil ? 0 : 1
    }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        (download?.fileURL ?? URL(fileURLWithPath: "/")) as NSURL
    }

    // MARK: - QLPreviewControllerDelegate

    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        isPresentingQuickLook = false
        resetDownload()
        if let navigationController {
            navigationController.dismiss(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}

/// Minimal zoomable image view: pinch to zoom, double-tap to toggle.
final class TerminalZoomableImageView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()

    init(image: UIImage) {
        super.init(frame: .zero)
        delegate = self
        applyTentacleSoftScrollEdge()
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        minimumZoomScale = 1
        maximumZoomScale = 4
        bouncesZoom = true

        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        applyThemeAppearance()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAppearanceChanged() {
        applyThemeAppearance()
    }

    private func applyThemeAppearance() {
        backgroundColor = AppAppearanceManager.shared.resolvedTheme(for: traitCollection).sidebarBackground.platformColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var lastBoundsSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            let savedScale = zoomScale
            if savedScale != minimumZoomScale {
                zoomScale = minimumZoomScale
            }
            imageView.transform = .identity
            imageView.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
            if savedScale != minimumZoomScale {
                zoomScale = min(max(savedScale, minimumZoomScale), maximumZoomScale)
            }
        }
        centerImageView()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    private func centerImageView() {
        let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
        let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
            x: contentSize.width * 0.5 + offsetX,
            y: contentSize.height * 0.5 + offsetY
        )
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let point = gesture.location(in: imageView)
        let width = bounds.width / 2.5
        let height = bounds.height / 2.5
        zoom(
            to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height),
            animated: true
        )
    }
}

private final class SVGOnlyNavigationDelegate: NSObject, WKNavigationDelegate {
    private let allowedFileURL: URL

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

/// Native code/text file preview with line numbers and independent horizontal +
/// vertical scrolling so long lines never wrap unreadably or get truncated.
final class TerminalCodePreviewView: UIView {
    private let scrollView = UIScrollView()
    private let canvasView = CodePreviewCanvasView()

    init(text: String) {
        super.init(frame: .zero)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.backgroundColor = .clear
        scrollView.applyTentacleSoftScrollEdge()

        canvasView.translatesAutoresizingMaskIntoConstraints = false
        canvasView.backgroundColor = .clear
        canvasView.configure(text: text)
        scrollView.addSubview(canvasView)
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            canvasView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            canvasView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            canvasView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            canvasView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            canvasView.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.widthAnchor),
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        applyThemeAppearance()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAppearanceChanged() {
        applyThemeAppearance()
    }

    private func applyThemeAppearance() {
        backgroundColor = AppAppearanceManager.shared.resolvedTheme(for: traitCollection).background.platformColor
        canvasView.updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class TiledCodeLayer: CATiledLayer, @unchecked Sendable {
    struct Snapshot: Sendable {
        let lines: [String]
        let gutterWidth: CGFloat
        let lineHeight: CGFloat
        let verticalPadding: CGFloat
        let theme: TerminalTheme
    }

    private let lock = NSLock()
    private var snapshot = Snapshot(lines: [], gutterWidth: 46, lineHeight: 19.5, verticalPadding: 10, theme: .light)

    func update(_ next: Snapshot) {
        lock.lock()
        snapshot = next
        lock.unlock()
        setNeedsDisplay()
    }

    nonisolated override func draw(in ctx: CGContext) {
        lock.lock()
        let snap = snapshot
        lock.unlock()

        let rect = ctx.boundingBoxOfClipPath
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let codeFont = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let gutterFont = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let fg = snap.theme.foreground.platformColor
        let dividerColor = fg.withAlphaComponent(snap.theme.isDark ? 0.12 : 0.10)
        let gutterColor = fg.withAlphaComponent(0.50)
        let textColor = fg

        let gutterParagraph = NSMutableParagraphStyle()
        gutterParagraph.alignment = .right
        let gutterAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: gutterColor,
            .paragraphStyle: gutterParagraph,
        ]
        let codeAttrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: textColor,
        ]

        let first = max(0, Int(floor((rect.minY - snap.verticalPadding) / snap.lineHeight)))
        let last = min(snap.lines.count - 1, Int(ceil((rect.maxY - snap.verticalPadding) / snap.lineHeight)))
        if first <= last {
            for idx in first...last {
                let y = snap.verticalPadding + CGFloat(idx) * snap.lineHeight
                let numRect = CGRect(x: 4, y: y + 2.5, width: snap.gutterWidth - 12, height: snap.lineHeight - 4)
                ("\(idx + 1)" as NSString).draw(in: numRect, withAttributes: gutterAttrs)

                let expanded = snap.lines[idx].replacingOccurrences(of: "\t", with: "    ")
                (expanded as NSString).draw(at: CGPoint(x: snap.gutterWidth + 12, y: y + 2), withAttributes: codeAttrs)
            }
        }

        ctx.setFillColor(dividerColor.cgColor)
        ctx.fill(CGRect(x: snap.gutterWidth, y: rect.minY, width: 0.5, height: rect.height))
    }
}

private final class CodePreviewCanvasView: UIView {
    override class var layerClass: AnyClass { TiledCodeLayer.self }

    private var lines: [String] = []
    private let codeFont = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private let lineHeight: CGFloat = 19.5
    private let verticalPadding: CGFloat = 10
    private var gutterWidth: CGFloat = 46
    private var measuredSize: CGSize = CGSize(width: 320, height: 100)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .redraw
        if let tiled = layer as? CATiledLayer {
            tiled.levelsOfDetail = 1
            tiled.levelsOfDetailBias = 1
            tiled.tileSize = CGSize(width: 512, height: 512)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        lines = normalized.components(separatedBy: "\n")
        let digits = max(2, String(max(1, lines.count)).count)
        gutterWidth = CGFloat(digits) * 7.8 + 18

        let glyphAdvance = ("M" as NSString).size(withAttributes: [.font: codeFont]).width
        var maxScore = 0
        var widestCandidates: [String] = []
        for line in lines {
            var cols = 0
            for scalar in line.unicodeScalars {
                cols += scalar == "\t" ? 4 : (scalar.value > 0x2E7F ? 2 : 1)
            }
            if cols >= maxScore {
                if cols > maxScore {
                    maxScore = cols
                    widestCandidates.removeAll(keepingCapacity: true)
                }
                if widestCandidates.count < 4 {
                    widestCandidates.append(line)
                }
            }
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: codeFont]
        var maxLineWidth: CGFloat = max(200, CGFloat(maxScore) * glyphAdvance)
        for candidate in widestCandidates {
            let expanded = candidate.replacingOccurrences(of: "\t", with: "    ")
            maxLineWidth = max(maxLineWidth, (expanded as NSString).size(withAttributes: attrs).width)
        }
        measuredSize = CGSize(
            width: ceil(gutterWidth + 12 + maxLineWidth + 24),
            height: ceil(CGFloat(max(1, lines.count)) * lineHeight + verticalPadding * 2)
        )
        invalidateIntrinsicContentSize()
        updateAppearance()
    }

    func updateAppearance() {
        (layer as? TiledCodeLayer)?.update(TiledCodeLayer.Snapshot(
            lines: lines,
            gutterWidth: gutterWidth,
            lineHeight: lineHeight,
            verticalPadding: verticalPadding,
            theme: AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        ))
    }

    override var intrinsicContentSize: CGSize {
        measuredSize
    }
}
