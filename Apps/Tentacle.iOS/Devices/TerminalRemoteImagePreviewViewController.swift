import UIKit
import ConnectAPI
import TentacleKit
import TerminalUI

enum TerminalRemoteImageError: LocalizedError {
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

struct TerminalRemoteImagePayload: Sendable {
    let data: Data
    let contentType: String
    let byteCount: Int
}

@MainActor
enum TerminalRemoteImageLoader {
    /// Keep private URLs on the Host network, including when a request fails.
    static func load(
        url: URL,
        maxBytes: Int = 25 << 20,
        hostFetch: (() async throws -> RemoteFilePreview)? = nil
    ) async throws -> TerminalRemoteImagePayload {
        if let hostFetch {
            return try payload(from: try await hostFetch(), maxBytes: maxBytes)
        }
        return try await loadDirect(url: url, maxBytes: maxBytes)
    }

    static func loadDirect(url: URL, maxBytes: Int = 25 << 20) async throws -> TerminalRemoteImagePayload {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let session = try HostClient.directImageSession(for: url)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw TerminalRemoteImageError.invalidResponse
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let mime = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard mime.hasPrefix("image/"), mime != "image/svg+xml" else {
            throw TerminalRemoteImageError.notImage
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw TerminalRemoteImageError.tooLarge
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        for try await byte in bytes {
            if data.count >= maxBytes {
                throw TerminalRemoteImageError.tooLarge
            }
            data.append(byte)
        }
        return TerminalRemoteImagePayload(data: data, contentType: contentType, byteCount: data.count)
    }

    private static func payload(from preview: RemoteFilePreview, maxBytes: Int) throws -> TerminalRemoteImagePayload {
        let mime = preview.contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard mime.hasPrefix("image/"), mime != "image/svg+xml" else {
            throw TerminalRemoteImageError.notImage
        }
        guard preview.data.count <= maxBytes else {
            throw TerminalRemoteImageError.tooLarge
        }
        return TerminalRemoteImagePayload(data: preview.data, contentType: preview.contentType, byteCount: preview.data.count)
    }
}

/// Direct image viewer for web image URLs. Falls back to the in-app web preview
/// through the caller-provided action when the response is not a usable image.
final class TerminalRemoteImagePreviewViewController: UIViewController {
    private let url: URL
    private let fetchViaHost: (() async throws -> RemoteFilePreview)?
    var onOpenInWeb: (() -> Void)?

    private var loadTask: Task<Void, Never>?
    private var shareButtonItem: UIBarButtonItem?
    private var loadedImage: UIImage?

    private let contentContainer = UIView()
    private let loadingStack = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let loadingLabel = UILabel()
    private let errorStack = UIStackView()
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let openWebButton = UIButton(type: .system)
    private let toolbar = UIToolbar()

    init(url: URL, fetchViaHost: (() async throws -> RemoteFilePreview)? = nil) {
        self.url = url
        self.fetchViaHost = fetchViaHost
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = url.lastPathComponent.isEmpty ? (url.host ?? L10n.string(.previewTitle)) : url.lastPathComponent
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(close)
        )
        installNavigationItems()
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

    deinit {
        NotificationCenter.default.removeObserver(self)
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
        AppAppearanceManager.shared.applyToolbarAppearance(
            to: toolbar,
            backgroundColor: theme.sidebarBackground.platformColor,
            theme: theme
        )
    }

    private func installNavigationItems() {
        let share = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            primaryAction: UIAction { [weak self] _ in self?.share() }
        )
        share.accessibilityLabel = L10n.string(.commonShare)
        let copy = UIBarButtonItem(
            image: UIImage(systemName: "doc.on.doc"),
            primaryAction: UIAction { [weak self] _ in
                UIPasteboard.general.string = self?.url.absoluteString
            }
        )
        copy.accessibilityLabel = L10n.string(.previewCopyLink)
        shareButtonItem = share
        navigationItem.rightBarButtonItems = [share, copy]
    }

    private func configureContent() {
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.isHidden = true
        view.addSubview(contentContainer)

        spinner.startAnimating()
        loadingLabel.text = L10n.string(.previewImageLoading)
        loadingLabel.font = .preferredFont(forTextStyle: .body)
        loadingLabel.adjustsFontForContentSizeCategory = true
        loadingLabel.textColor = .secondaryLabel
        loadingLabel.textAlignment = .center
        loadingLabel.numberOfLines = 0

        loadingStack.axis = .vertical
        loadingStack.alignment = .center
        loadingStack.spacing = 12
        loadingStack.addArrangedSubview(spinner)
        loadingStack.addArrangedSubview(loadingLabel)
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingStack)

        let errorIcon = UIImageView(image: UIImage(systemName: "photo.badge.exclamationmark"))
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

        var webConfiguration = UIButton.Configuration.bordered()
        webConfiguration.title = L10n.string(.previewOpenAsWeb)
        openWebButton.configuration = webConfiguration
        openWebButton.addTarget(self, action: #selector(openAsWebTapped), for: .touchUpInside)
        openWebButton.isHidden = onOpenInWeb == nil

        let buttons = UIStackView(arrangedSubviews: [retryButton, openWebButton])
        buttons.axis = .horizontal
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        errorStack.axis = .vertical
        errorStack.alignment = .center
        errorStack.spacing = 14
        errorStack.addArrangedSubview(errorIcon)
        errorStack.addArrangedSubview(errorLabel)
        errorStack.addArrangedSubview(buttons)
        errorStack.isHidden = true
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorStack)

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        var toolbarItems: [UIBarButtonItem] = []
        if onOpenInWeb != nil {
            toolbarItems.append(UIBarButtonItem(
                title: L10n.string(.previewOpenAsWeb),
                primaryAction: UIAction { [weak self] _ in self?.openAsWebTapped() }
            ))
        }
        if !TerminalLinkResolver.isLoopbackURL(url) {
            if !toolbarItems.isEmpty {
                toolbarItems.append(UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil))
            }
            toolbarItems.append(UIBarButtonItem(
                title: L10n.string(.previewOpenInBrowser),
                primaryAction: UIAction { [weak self] _ in self?.openInBrowser() }
            ))
        }
        toolbar.items = toolbarItems
        toolbar.isHidden = toolbarItems.isEmpty
        view.addSubview(toolbar)

        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: toolbar.topAnchor),

            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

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
        showLoading()
        let url = self.url
        let hostFetch = self.fetchViaHost
        loadTask = Task { @MainActor [weak self] in
            do {
                let payload = try await TerminalRemoteImageLoader.load(url: url, hostFetch: hostFetch)
                guard !Task.isCancelled else { return }
                let imageData = payload.data
                let image = await Task.detached(priority: .userInitiated) {
                    TerminalImageLoader.downsample(data: imageData, maxPixelSize: 3072)
                }.value
                guard !Task.isCancelled else { return }
                guard let image else {
                    throw TerminalRemoteImageError.decodeFailed
                }
                self?.show(image: image, payload: payload)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.showError(error.localizedDescription)
            }
        }
    }

    private func showLoading() {
        loadedImage = nil
        contentContainer.isHidden = true
        errorStack.isHidden = true
        loadingStack.isHidden = false
        spinner.startAnimating()
        navigationItem.prompt = nil
    }

    private func show(image: UIImage, payload: TerminalRemoteImagePayload) {
        loadedImage = image
        loadingStack.isHidden = true
        errorStack.isHidden = true
        spinner.stopAnimating()
        contentContainer.isHidden = false
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        navigationItem.prompt = TerminalPreviewSupport.byteCount(payload.byteCount)

        let viewer = TerminalZoomableImageView(image: image)
        viewer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(viewer)
        NSLayoutConstraint.activate([
            viewer.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            viewer.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            viewer.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            viewer.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    private func showError(_ message: String) {
        contentContainer.isHidden = true
        loadingStack.isHidden = true
        spinner.stopAnimating()
        errorStack.isHidden = false
        errorLabel.text = message
        navigationItem.prompt = nil
    }

    private func share() {
        let items: [Any] = loadedImage.map { [$0] } ?? [url]
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.barButtonItem = shareButtonItem
        }
        present(controller, animated: true)
    }

    @objc private func openAsWebTapped() {
        onOpenInWeb?()
    }

    @objc private func openInBrowser() {
        UIApplication.shared.open(url)
    }

    @objc private func retryTapped() {
        load()
    }

    @objc private func close() {
        loadTask?.cancel()
        dismiss(animated: true)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            loadTask?.cancel()
        }
    }
}
