import UIKit
import OSLog
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

final class ConnectionFormViewController: UIViewController {
    private let model: WorkspaceModel
    private let onSuccess: () -> Void

    // Direct mode fields
    private let address = UITextField()
    private let credential = UITextField()
    private let fingerprint = UITextField()
    private let importJSON = UITextField()
    private var fieldLabels: [UILabel] = []
    private var descriptionLabels: [UILabel] = []
    private var scannerCard: QRScannerCardView?
    private let submit = UIButton(type: .system)
    private let advanced = UIButton(type: .system)
    private var importing = false

    // Shared status
    private let errorLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var operation: Task<Void, Never>?
    private var busy = false

    init(model: WorkspaceModel, onSuccess: @escaping () -> Void) {
        self.model = model
        self.onSuccess = onSuccess
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.connectByAddressTitle)
        NotificationCenter.default.addObserver(self, selector: #selector(background(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged), name: AppAppearanceManager.didChangeNotification, object: nil)

        let scroll = UIScrollView()
        scroll.keyboardDismissMode = .interactive
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        view.addSubview(scroll)
        scroll.addSubview(stack)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: tentacleContentTopAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
        ])

        buildDirectMode(in: stack)

        errorLabel.numberOfLines = 0
        errorLabel.font = .preferredFont(forTextStyle: .callout)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.accessibilityIdentifier = "connection-form-error"
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(errorLabel)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyThemeAppearance()
        }
        applyThemeAppearance()
    }

    @objc private func appearanceChanged() {
        applyThemeAppearance()
    }

    private func applyThemeAppearance() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        let canvas = theme.sidebarBackground.platformColor
        let surface = theme.surfaceBackground.platformColor
        let ink = theme.foreground.platformColor
        let border = theme.borderColor.cgColor

        view.backgroundColor = canvas
        AppAppearanceManager.shared.applyNavigationBarAppearance(
            to: navigationItem,
            backgroundColor: canvas,
            theme: theme
        )
        for label in fieldLabels {
            label.textColor = ink
        }
        for label in descriptionLabels {
            label.textColor = theme.secondaryForegroundColor
        }
        for field in [address, credential, fingerprint, importJSON] {
            field.backgroundColor = surface
            field.textColor = ink
            field.tintColor = theme.accent.platformColor
            field.layer.borderColor = border
        }
        errorLabel.textColor = busy ? theme.secondaryForegroundColor : theme.destructiveColor
        scannerCard?.refreshTheme()
    }

    // MARK: - Direct Mode (QR + Address + JSON)

    private func buildDirectMode(in stack: UIStackView) {
        let scanner = QRScannerCardView()
        scanner.onScanned = { [weak self] raw in self?.handleScannedQR(raw) }
        scanner.onPermissionDenied = { [weak self] in self?.presentCameraPermissionAlert() }
        scannerCard = scanner
        stack.addArrangedSubview(scanner)

        let description = makeDescription(L10n.string(.directHTTPSDescriptionIOS))
        stack.addArrangedSubview(description)

        let addressGroup = addField(address, title: L10n.string(.directHostAddress), placeholder: "mac.local:8443", to: stack)
        address.keyboardType = .URL
        let credentialGroup = addField(credential, title: L10n.string(.directAccessToken), placeholder: L10n.string(.directAccessTokenPlaceholder), to: stack)
        credential.isSecureTextEntry = true
        let fingerprintGroup = addField(fingerprint, title: L10n.string(.directFingerprint), placeholder: L10n.string(.directFingerprintPlaceholder), to: stack)

        var configuration = UIButton.Configuration.plain()
        configuration.title = L10n.string(.directImportJSON)
        configuration.image = UIImage(systemName: "chevron.down")
        configuration.imagePadding = 8
        configuration.contentInsets = .zero
        advanced.configuration = configuration
        advanced.contentHorizontalAlignment = .leading

        let importGroup = UIStackView()
        importGroup.axis = .vertical
        importGroup.spacing = 8
        importGroup.isHidden = true
        addField(importJSON, title: L10n.string(.directPairingJSON), placeholder: L10n.string(.directPairingJSONPlaceholder), to: importGroup)
        importJSON.isSecureTextEntry = true

        advanced.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.importing.toggle()
            importGroup.isHidden = !self.importing
            self.scannerCard?.isHidden = self.importing
            if self.importing { self.scannerCard?.stopScanning() }
            for group in [addressGroup, credentialGroup, fingerprintGroup] { group.isHidden = self.importing }
            self.advanced.configuration?.title = L10n.string(self.importing ? .directBackToAddressInput : .directImportJSON)
            self.advanced.configuration?.image = UIImage(systemName: self.importing ? "chevron.up" : "chevron.down")
            self.errorLabel.text = nil
        }, for: .touchUpInside)

        stack.addArrangedSubview(advanced)
        stack.addArrangedSubview(importGroup)

        var submitConfig = UIButton.Configuration.filled()
        submitConfig.title = L10n.string(.connectVerifyAndConnect)
        submitConfig.titleLineBreakMode = .byWordWrapping
        submitConfig.titleAlignment = .center
        submitConfig.cornerStyle = .large
        submit.configuration = submitConfig
        submit.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        submit.addTarget(self, action: #selector(connect), for: .touchUpInside)
        stack.addArrangedSubview(submit)
    }

    private func makeDescription(_ text: String) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .callout)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.text = text
        descriptionLabels.append(label)
        return label
    }

    @discardableResult
    private func addField(_ field: UITextField, title: String, placeholder: String, to stack: UIStackView) -> UIView {
        let label = UILabel()
        label.text = title
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        fieldLabels.append(label)

        field.placeholder = placeholder
        field.accessibilityLabel = title
        field.borderStyle = .none
        field.layer.cornerRadius = 12
        field.layer.cornerCurve = .continuous
        field.layer.borderWidth = 0.5
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 1))
        field.leftViewMode = .always
        field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.rightViewMode = .unlessEditing
        field.clearButtonMode = .whileEditing
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        field.addTarget(self, action: #selector(edited), for: .editingChanged)

        let group = UIStackView(arrangedSubviews: [label, field])
        group.axis = .vertical
        group.spacing = 6
        stack.addArrangedSubview(group)
        return group
    }

    @objc private func edited() { errorLabel.text = nil; expectedHostID = nil; pendingAlternateAddresses = [] }

    private func setBusy(_ value: Bool) {
        busy = value
        for field in [address, credential, fingerprint, importJSON] {
            field.isEnabled = !value
        }
        submit.isEnabled = !value
        advanced.isEnabled = !value
        value ? spinner.startAnimating() : spinner.stopAnimating()
        if value { errorLabel.text = nil; view.endEditing(true) }
    }

    private var pendingAlternateAddresses: [String] = []
    private var expectedHostID: String?

    // MARK: - Direct Connection & QR

    private func handleScannedQR(_ raw: String) {
        do {
            let decoded = try PairingPayload.decode(raw)
            let candidates = decoded.allCandidateAddresses.filter { !HostEndpoints.isLoopbackEndpoint($0) }
            guard let primary = candidates.first else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                errorLabel.text = L10n.string(.errorDirectQRLoopback)
                scannerCard?.unlockAfterError()
                return
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            address.text = primary
            credential.text = decoded.token
            fingerprint.text = decoded.fingerprint
            pendingAlternateAddresses = Array(candidates.dropFirst())
            expectedHostID = decoded.hostId
            errorLabel.text = nil
            scannerCard?.markScannedSuccess()
            connect()
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            errorLabel.text = error.localizedDescription
            scannerCard?.unlockAfterError()
        }
    }

    private func presentCameraPermissionAlert() {
        let alert = UIAlertController(
            title: L10n.string(.directCameraPermissionTitle),
            message: L10n.string(.directCameraPermissionMessage),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.string(.directOpenSettings), style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        })
        present(alert, animated: true)
    }

    @objc private func connect() {
        guard !busy else { return }
        let address = address.text ?? ""
        let token = credential.text ?? ""
        let clientName = UIDevice.current.name
        let pin = fingerprint.text ?? ""
        let json = importJSON.text ?? ""
        let importing = importing
        let alternates = pendingAlternateAddresses
        let expectedHostID = expectedHostID
        if importing && json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorLabel.text = L10n.string(.directEnterPairingJSON)
            return
        }
        setBusy(true)
        errorLabel.textColor = AppAppearanceManager.shared.resolvedTheme(for: traitCollection).secondaryForegroundColor
        errorLabel.text = L10n.string(.directWaitingApproval)
        Logger(subsystem: "cn.charsdavy.tentacle", category: "interaction").info("[INTERACTION] remote_address_connect")
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.setBusy(false) }
            do {
                let connection: HostConnection
                if !importing {
                    if HostEndpoints.isLoopbackEndpoint(address) {
                        throw ServiceError(L10n.string(.errorDirectLoopbackDisallowed))
                    }
                    let primary = try DirectHostAddress(address: address, fingerprint: pin)
                    let candidates = [primary.url.absoluteString] + alternates
                    connection = try await Self.connectFastestCandidate(
                        candidates: candidates,
                        fingerprint: pin,
                        token: token,
                        clientName: clientName
                    )
                } else {
                    let imported = try JSONDecoder().decode(HostConnection.self, from: Data(json.utf8))
                    guard imported.ssh == nil else { throw ServiceError(L10n.string(.errorHostSSHMacOSOnly)) }
                    let direct = try DirectHostAddress(address: imported.baseURL.absoluteString, fingerprint: imported.certificateSHA256 ?? "")
                    guard !HostEndpoints.isLoopbackEndpoint(imported.baseURL.absoluteString) else { throw ServiceError(L10n.string(.errorDirectLoopbackDisallowed)) }
                    connection = try await direct.connection(token: imported.token, clientName: clientName)
                    guard connection.hostId == imported.hostId else { throw ServiceError(L10n.string(.errorHostIdentityMismatch)) }
                }
                try Task.checkCancellation()
                if let expectedHostID, !importing, connection.hostId != expectedHostID { throw ServiceError(L10n.string(.errorHostIdentityMismatch)) }
                try await self.model.pair(connection: connection)
                try Task.checkCancellation()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.credential.text = ""
                self.importJSON.text = ""
                self.errorLabel.text = nil
                self.onSuccess()
            } catch {
                if !Task.isCancelled {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    self.errorLabel.textColor = AppAppearanceManager.shared.resolvedTheme(for: self.traitCollection).destructiveColor
                    let detail = error.localizedDescription
                    if let urlError = error as? URLError,
                       [.cannotConnectToHost, .timedOut, .cannotFindHost, .networkConnectionLost].contains(urlError.code) {
                        self.errorLabel.text = L10n.string(.directNetworkTroubleshootHint, detail)
                    } else {
                        self.errorLabel.text = detail
                    }
                }
            }
        }
    }

    private static func connectFastestCandidate(
        candidates: [String],
        fingerprint: String,
        token: String,
        clientName: String
    ) async throws -> HostConnection {
        let validated = try candidates.map { try DirectHostAddress(address: $0, fingerprint: fingerprint) }
        guard let first = validated.first else {
            throw ServiceError(L10n.string(.errorDirectUnreachableMac))
        }
        if validated.count == 1 {
            return try await first.connection(token: token, clientName: clientName)
        }

        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedToken.hasPrefix("pair_") {
            // Probe all candidates concurrently with pinned TLS first so we only submit a single
            // pairing approval request to the fastest reachable endpoint.
            let reachable = try await raceReachableAddress(validated)
            return try await reachable.connection(token: trimmedToken, clientName: clientName)
        }

        return try await withThrowingTaskGroup(of: Result<HostConnection, Error>.self) { group in
            for candidate in validated {
                group.addTask {
                    do {
                        let conn = try await candidate.connection(token: trimmedToken, clientName: clientName)
                        return .success(conn)
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var lastError: Error?
            var nonReachabilityError: Error?
            while let result = try await group.next() {
                switch result {
                case .success(let conn):
                    group.cancelAll()
                    return conn
                case .failure(let error):
                    if let urlError = error as? URLError,
                       [.cannotConnectToHost, .timedOut, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet].contains(urlError.code) {
                        lastError = error
                    } else if nonReachabilityError == nil {
                        nonReachabilityError = error
                    }
                }
            }
            throw nonReachabilityError ?? lastError ?? ServiceError(L10n.string(.errorDirectUnreachableMac))
        }
    }

    private static func raceReachableAddress(_ candidates: [DirectHostAddress]) async throws -> DirectHostAddress {
        try await withThrowingTaskGroup(of: Result<DirectHostAddress, Error>.self) { group in
            for candidate in candidates {
                group.addTask {
                    let timeout: TimeInterval = HostEndpoints.isTailscaleAddress(candidate.url) ? 10 : 5
                    let probeClient = HostClient(
                        connection: HostConnection(
                            hostId: "probe",
                            baseURL: candidate.url,
                            token: "probe",
                            certificateSHA256: candidate.fingerprint
                        )
                    )
                    do {
                        try await probeClient.probeReachability(timeout: timeout)
                        return .success(candidate)
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var lastError: Error?
            var nonReachabilityError: Error?
            while let result = try await group.next() {
                switch result {
                case .success(let winner):
                    group.cancelAll()
                    return winner
                case .failure(let error):
                    if let urlError = error as? URLError,
                       [.cannotConnectToHost, .timedOut, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet].contains(urlError.code) {
                        lastError = error
                    } else if nonReachabilityError == nil {
                        nonReachabilityError = error
                    }
                }
            }
            throw nonReachabilityError ?? lastError ?? ServiceError(L10n.string(.errorDirectUnreachableMac))
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.applyTentacleSoftScrollEdges()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        scannerCard?.stopScanning()
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            operation?.cancel()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true {
            operation?.cancel()
        }
    }

    @objc private func background(_ notification: Notification) {
        guard notification.object as? UIScene === view.window?.windowScene else { return }
        scannerCard?.stopScanning()
        operation?.cancel()
        errorLabel.text = nil
    }

    deinit {
        operation?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
}
