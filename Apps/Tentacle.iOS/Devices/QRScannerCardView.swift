import UIKit
import AVFoundation
import TentacleKit
import TerminalUI

/// Inline rounded QR scanner card inspired by T3 Code's mobile pairing flow.
@MainActor
final class QRScannerCardView: UIView {
    var onScanned: ((String) -> Void)?
    var onPermissionDenied: (() -> Void)?

    private let backgroundGradient = CAGradientLayer()
    private let previewContainer = UIView()
    private let overlayView = UIView()
    private let reticleView = UIView()
    private let iconView = UIImageView()
    private let actionLabel = UILabel()
    private let hintLabel = UILabel()
    private let statusBadge = PaddedPillLabel()

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var metadataDelegate: MetadataDelegate?
    private var isCameraActive = false
    private var scannerLocked = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureView() {
        layer.cornerRadius = 22
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = L10n.string(.qrScanAccessibility)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 244).isActive = true

        backgroundGradient.type = .radial
        backgroundGradient.startPoint = CGPoint(x: 0.5, y: 0.45)
        backgroundGradient.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer.addSublayer(backgroundGradient)

        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.isHidden = true
        addSubview(previewContainer)

        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.isUserInteractionEnabled = false
        addSubview(overlayView)

        reticleView.translatesAutoresizingMaskIntoConstraints = false
        reticleView.layer.cornerRadius = 24
        reticleView.layer.cornerCurve = .continuous
        reticleView.layer.borderWidth = 2.5
        overlayView.addSubview(reticleView)

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 36, weight: .light)
        iconView.image = UIImage(systemName: "qrcode.viewfinder", withConfiguration: iconConfig)
        iconView.contentMode = .scaleAspectFit

        actionLabel.text = L10n.string(.qrTapToScan)
        actionLabel.font = .preferredFont(forTextStyle: .subheadline)
        actionLabel.adjustsFontForContentSizeCategory = true
        actionLabel.textAlignment = .center
        actionLabel.numberOfLines = 2

        statusBadge.font = .preferredFont(forTextStyle: .caption1)
        statusBadge.adjustsFontForContentSizeCategory = true
        statusBadge.textAlignment = .center
        statusBadge.numberOfLines = 1
        statusBadge.clipsToBounds = true
        statusBadge.isHidden = true

        let reticleContentStack = UIStackView(arrangedSubviews: [iconView, actionLabel, statusBadge])
        reticleContentStack.axis = .vertical
        reticleContentStack.alignment = .center
        reticleContentStack.spacing = 6
        reticleContentStack.translatesAutoresizingMaskIntoConstraints = false
        reticleView.addSubview(reticleContentStack)

        hintLabel.text = L10n.string(.qrHint)
        hintLabel.font = .preferredFont(forTextStyle: .footnote)
        hintLabel.adjustsFontForContentSizeCategory = true
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 0
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        overlayView.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            previewContainer.topAnchor.constraint(equalTo: topAnchor),
            previewContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            previewContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            overlayView.topAnchor.constraint(equalTo: topAnchor),
            overlayView.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlayView.bottomAnchor.constraint(equalTo: bottomAnchor),

            reticleView.centerXAnchor.constraint(equalTo: overlayView.centerXAnchor),
            reticleView.topAnchor.constraint(equalTo: overlayView.topAnchor, constant: 24),
            reticleView.widthAnchor.constraint(equalToConstant: 176),
            reticleView.heightAnchor.constraint(greaterThanOrEqualToConstant: 148),

            reticleContentStack.centerYAnchor.constraint(equalTo: reticleView.centerYAnchor),
            reticleContentStack.topAnchor.constraint(greaterThanOrEqualTo: reticleView.topAnchor, constant: 12),
            reticleContentStack.bottomAnchor.constraint(lessThanOrEqualTo: reticleView.bottomAnchor, constant: -12),
            reticleContentStack.leadingAnchor.constraint(equalTo: reticleView.leadingAnchor, constant: 12),
            reticleContentStack.trailingAnchor.constraint(equalTo: reticleView.trailingAnchor, constant: -12),

            hintLabel.topAnchor.constraint(equalTo: reticleView.bottomAnchor, constant: 14),
            hintLabel.leadingAnchor.constraint(equalTo: overlayView.leadingAnchor, constant: 18),
            hintLabel.trailingAnchor.constraint(equalTo: overlayView.trailingAnchor, constant: -18),
            hintLabel.bottomAnchor.constraint(lessThanOrEqualTo: overlayView.bottomAnchor, constant: -16),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChanged),
            name: AppAppearanceManager.didChangeNotification,
            object: nil
        )
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: QRScannerCardView, _) in
            view.applyTheme()
        }
        applyTheme()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAppearanceChanged() {
        applyTheme()
    }

    func refreshTheme() {
        applyTheme()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backgroundGradient.frame = bounds
        previewLayer?.frame = previewContainer.bounds
    }

    private func applyTheme() {
        let theme = AppAppearanceManager.shared.resolvedTheme(for: traitCollection)
        backgroundGradient.colors = [
            theme.surfaceBackground.platformColor.cgColor,
            theme.background.platformColor.cgColor,
        ]
        let ink: UIColor = isCameraActive
            ? UIColor.white.withAlphaComponent(0.90)
            : theme.foreground.platformColor.withAlphaComponent(0.84)
        reticleView.layer.borderColor = ink.cgColor
        iconView.tintColor = ink
        actionLabel.textColor = ink
        hintLabel.textColor = isCameraActive
            ? UIColor.white.withAlphaComponent(0.76)
            : theme.secondaryForegroundColor
        statusBadge.backgroundColor = theme.positiveColor.withAlphaComponent(0.92)
        statusBadge.textColor = .white
    }

    @objc private func handleTap() {
        if isCameraActive {
            stopScanning()
            return
        }
        requestAndStartScanning()
    }

    func markScannedSuccess() {
        stopScanning()
        statusBadge.text = L10n.string(.qrRecognizedBadge)
        statusBadge.isHidden = false
        actionLabel.text = L10n.string(.qrTapToRescan)
    }

    func unlockAfterError() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            self?.scannerLocked = false
        }
    }

    func stopScanning() {
        let session = captureSession
        captureSession = nil
        metadataDelegate = nil
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
        previewContainer.isHidden = true
        iconView.isHidden = false
        actionLabel.isHidden = false
        isCameraActive = false
        scannerLocked = false
        applyTheme()
        if let session {
            let box = CaptureSessionBox(session: session)
            DispatchQueue.global(qos: .userInitiated).async {
                box.session.stopRunning()
            }
        }
    }

    private func requestAndStartScanning() {
        statusBadge.isHidden = true
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if granted { self.startCaptureSession() }
                    else { self.onPermissionDenied?() }
                }
            }
        case .denied, .restricted:
            onPermissionDenied?()
        @unknown default:
            onPermissionDenied?()
        }
    }

    private func startCaptureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            hintLabel.text = L10n.string(.qrCameraUnsupported)
            return
        }
        let session = AVCaptureSession()
        guard session.canAddInput(input) else {
            hintLabel.text = L10n.string(.qrCameraInputFailed)
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)

        let delegate = MetadataDelegate { [weak self] value in
            Task { @MainActor in
                guard let self, !self.scannerLocked else { return }
                self.scannerLocked = true
                self.onScanned?(value)
            }
        }
        output.setMetadataObjectsDelegate(delegate, queue: DispatchQueue.main)
        if output.availableMetadataObjectTypes.contains(.qr) {
            output.metadataObjectTypes = [.qr]
        }

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = previewContainer.bounds
        previewContainer.layer.addSublayer(preview)

        self.captureSession = session
        self.previewLayer = preview
        self.metadataDelegate = delegate
        self.isCameraActive = true
        self.scannerLocked = false
        previewContainer.isHidden = false
        iconView.isHidden = true
        actionLabel.isHidden = true
        applyTheme()

        let box = CaptureSessionBox(session: session)
        DispatchQueue.global(qos: .userInitiated).async {
            box.session.startRunning()
        }
    }

    private final class CaptureSessionBox: @unchecked Sendable {
        let session: AVCaptureSession
        init(session: AVCaptureSession) { self.session = session }
    }

    private final class MetadataDelegate: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        private let handler: (String) -> Void
        init(handler: @escaping (String) -> Void) { self.handler = handler }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let value = readable.stringValue, !value.isEmpty else { return }
            handler(value)
        }
    }
}

private final class PaddedPillLabel: UILabel {
    private let insets = UIEdgeInsets(top: 3, left: 10, bottom: 3, right: 10)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let base = super.intrinsicContentSize
        return CGSize(
            width: base.width + insets.left + insets.right,
            height: base.height + insets.top + insets.bottom
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        layer.cornerCurve = .continuous
    }
}
