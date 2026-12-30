import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import TentacleKit
import ConnectAPI
import TerminalUI

struct HostSettingsView: View {
    var embedded = false
    @State private var manager = HostManager()
    @State private var tailscale = EmbeddedTailscaleManager.shared
    @State private var confirmInvitation = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme

    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Toggle(L10n.string(.connectSegmentSharing), isOn: Binding(
                get: { manager.isSharingEnabled },
                set: { enabled in Task { await manager.setSharingEnabled(enabled) } }
            ))
            .toggleStyle(.switch)
            .font(.title2.bold())
            .disabled(manager.busy || manager.runtime == nil)
            .accessibilityIdentifier("host-sharing-toggle")
            Text(L10n.string(manager.isSharingEnabled ? .hostSharingRunning : .hostSharingNotRunning))
                .foregroundStyle(manager.isSharingEnabled ? WorkspaceChrome.positive(for: terminalTheme) : .secondary)
                .accessibilityIdentifier("host-sharing-status")
            Text(L10n.string(.hostSharingDescription))
                .foregroundStyle(.secondary)
            if manager.tailscaleAcceptIncoming {
                Toggle(L10n.string(.hostServiceAllowLAN), isOn: Binding(
                    get: { manager.isLANSharing },
                    set: { enabled in Task { await manager.setSharingEnabled(enabled, lanOnly: true) } }
                ))
                .disabled(manager.busy)
                .accessibilityIdentifier("host-lan-toggle")
            }
            GroupBox(L10n.string(.hostTailscaleShareTitle)) {
                HostTailscaleGroupView(manager: manager)
            }
            GroupBox(L10n.string(.hostScreenSharingTitle)) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L10n.string(.hostScreenSharingToggle), isOn: Binding(
                        get: { manager.screenSharingEnabled },
                        set: { enabled in Task { await manager.setScreenSharingEnabled(enabled) } }
                    ))
                    .disabled(manager.busy)
                    .accessibilityIdentifier("host-screen-sharing-toggle")

                    Toggle(L10n.string(.hostScreenSharingLockToggle), isOn: Binding(
                        get: { manager.screenSharingLockOnDisconnect },
                        set: { enabled in Task { await manager.setScreenSharingLockOnDisconnect(enabled) } }
                    ))
                    .disabled(manager.busy || !manager.screenSharingEnabled)
                    .accessibilityIdentifier("host-screen-sharing-lock-toggle")

                    HStack(spacing: 6) {
                        Circle()
                            .fill(screenSharingSystemStatusColor)
                            .frame(width: 7, height: 7)
                        Text(screenSharingSystemStatusText)
                            .font(.callout)
                            .foregroundStyle(screenSharingSystemStatusColor)
                    }

                    Text(L10n.string(.hostScreenSharingGuide))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button(L10n.string(.hostScreenSharingOpenSystemSettings)) {
                            manager.openSystemSharingSettings()
                        }
                        .controlSize(.small)
                        Button(L10n.string(.commonRefresh)) {
                            Task { await manager.refreshScreenSharingStatus() }
                        }
                        .controlSize(.small)
                        .disabled(manager.busy)
                    }

                    if let error = manager.screenSharingError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            GroupBox(L10n.string(.hostPowerTitle)) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L10n.string(.hostPowerEnabled), isOn: Binding(
                        get: { manager.powerMode != .off },
                        set: { enabled in Task { await manager.setPowerMode(enabled ? .ac : .off) } }
                    )).disabled(manager.busy)
                    Picker(L10n.string(.hostPowerPolicy), selection: Binding(
                        get: { manager.powerMode == .off ? .ac : manager.powerMode },
                        set: { mode in Task { await manager.setPowerMode(mode) } }
                    )) {
                        ForEach([HostPowerMode.ac, .always], id: \.self) { mode in
                            Text(L10n.string(mode.title)).tag(mode)
                        }
                    }
                    .disabled(manager.busy || manager.powerMode == .off)
                    .accessibilityIdentifier("host-keep-awake-policy")
                    Label(L10n.string(manager.powerStatusKey), systemImage: "power")
                        .font(.callout)
                        .accessibilityIdentifier("host-keep-awake-status")
                    Text(L10n.string(.hostPowerExplanation)).font(.caption).foregroundStyle(.secondary)
                    Text(L10n.string(.hostPowerLidLimit)).font(.caption).foregroundStyle(.secondary)
                    if let detail = manager.runtime?.power?.error, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(L10n.localizedHostPowerError(detail)).font(.caption).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)).textSelection(.enabled)
                    }
                    Divider()
                    Toggle(L10n.string(.hostClosedToggle), isOn: Binding(
                        get: { manager.closedDisplayEnabled },
                        set: { enabled in Task { await manager.setClosedDisplay(enabled) } }
                    ))
                    .disabled(manager.busy || manager.powerMode == .off)
                    .accessibilityIdentifier("host-closed-display-toggle")
                    Text(L10n.string(.hostClosedExplanation)).font(.caption).foregroundStyle(.secondary)
                    Text(L10n.string(manager.closedDisplayStatusKey)).font(.callout)
                    if let error = manager.powerError {
                        Text(error).font(.callout).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)).textSelection(.enabled)
                            .accessibilityIdentifier("host-power-error")
                    }
                    if manager.powerHelperNeedsApproval {
                        Button(L10n.string(.hostClosedOpenSettings)) { manager.openLoginSettings() }
                    } else if manager.powerHelperNeedsReregister {
                        Button(L10n.string(.hostClosedReregisterAction)) {
                            Task { await manager.setClosedDisplay(true) }
                        }
                        .disabled(manager.busy)
                    }
                    if let detail = manager.runtime?.power?.closedDisplayError,
                       !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !manager.powerHelperNeedsApproval,
                       !(manager.powerHelperNeedsReregister && (manager.runtime?.power?.closedDisplayState == "needsApproval" || manager.runtime?.power?.closedDisplayState == "unavailable")) {
                        Text(L10n.localizedHostPowerError(detail)).font(.caption).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            DisclosureGroup(L10n.string(.hostServiceSection)) {
            VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(L10n.string(.hostServiceStart)) { Task { await manager.start() } }
                    .disabled(manager.runtime?.running == true || manager.busy)
                Button(L10n.string(.hostServiceStop)) { Task { await manager.stop() } }
                    .disabled(manager.runtime?.running != true || manager.busy)
                Button(L10n.string(.hostServiceRefreshStatus)) { Task { await manager.refresh() } }.disabled(manager.busy)
            }
            Toggle(L10n.string(.hostServiceStartAtLogin), isOn: Binding(get: { manager.autoStartEnabled }, set: { enabled in Task { await manager.setAutoStart(enabled) } })).disabled(manager.busy)
            Text(manager.autoStartStatus).font(.caption)
            Button(L10n.string(.hostServiceOpenLoginSettings)) { manager.openLoginSettings() }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            GroupBox(L10n.string(.hostRequestsTitle)) {
                VStack(alignment: .leading, spacing: 8) {
                    if manager.requests.isEmpty {
                        Text(L10n.string(.hostRequestsEmpty))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 2)
                    } else {
                        ForEach(manager.requests) { request in
                            HostAccessRequestRow(
                                request: request,
                                disabled: manager.busy,
                                onApprove: { Task { await manager.decide(request, approve: true) } },
                                onReject: { Task { await manager.decide(request, approve: false) } }
                            )
                            if request.id != manager.requests.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            GroupBox(L10n.string(.hostAuthorizedTitle)) {
                VStack(alignment: .leading, spacing: 8) {
                    if manager.clients.isEmpty {
                        Text(L10n.string(.hostAuthorizedEmpty))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 2)
                    } else {
                        ForEach(manager.clients) { client in
                            HostAuthorizedDeviceRow(
                                client: client,
                                disabled: manager.busy,
                                onRevoke: { Task { await manager.revoke(client) } }
                            )
                            if client.id != manager.clients.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            GroupBox(L10n.string(.hostPairingSection)) {
                VStack(alignment: .leading, spacing: 12) {
                    if manager.runtime != nil {
                        HostListeningStatusView(
                            mode: manager.listeningMode,
                            embeddedTailscaleEndpoints: manager.embeddedTailscaleEndpoints
                        )
                    }
                    if let pin = manager.runtime?.certificateSHA256, !pin.isEmpty {
                        HostFingerprintRow(fingerprint: pin)
                    }
                    TextField(L10n.string(.hostPairingEndpointPlaceholder), text: $manager.pairingEndpoint)
                        .textFieldStyle(.roundedBorder)
                    if !manager.detectedEndpointDetails.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.string(.hostPairingDetectedEndpoints)).font(.caption).foregroundStyle(.secondary)
                            ForEach(manager.detectedEndpointDetails) { endpoint in
                                Button {
                                    manager.pairingEndpoint = endpoint.url
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(L10n.string(endpoint.kind.l10nKey))
                                            .foregroundStyle(.secondary)
                                        Text(endpoint.url)
                                            .monospaced()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    Button(L10n.string(.hostPairingGenerateButton)) { confirmInvitation = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(manager.busy || !manager.canGeneratePairingInvitation)
                    if !manager.pairingJSON.isEmpty {
                        HostPairingDisplay(
                            json: manager.pairingJSON,
                            alternateEndpoints: manager.detectedEndpoints,
                            hide: manager.hidePairing
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
            if let message = manager.message { Text(message).font(.callout) }
            if let error = manager.error { Text(error).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)).textSelection(.enabled) }
            Spacer(minLength: 0)
            HStack { if manager.busy { ProgressView().controlSize(.small) }; Spacer(); if !embedded { Button(L10n.string(.commonClose)) { dismiss() } } }
        }
        }
        .scrollIndicators(embedded ? .never : .automatic, axes: .vertical)
        .padding(embedded ? 0 : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .themedCanvasBackground()
        .task {
            while !Task.isCancelled {
                await manager.refresh()
                let delay: Duration = manager.isEmbeddedTailscalePending ? .milliseconds(1500) : .seconds(4)
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
        .onChange(of: tailscale.enabled) { _, _ in
            Task { await manager.refresh() }
        }
        .onChange(of: tailscale.state) { _, _ in
            Task { await manager.refresh() }
        }
        .onDisappear { manager.hidePairing() }
        .confirmationDialog(L10n.string(.hostPairingRotateDialogTitle), isPresented: $confirmInvitation) {
            Button(L10n.string(.hostPairingRotateConfirm)) { Task { await manager.pair() } }
            Button(L10n.string(.commonCancel), role: .cancel) {}
        }
    }

    private var screenSharingSystemStatusColor: Color {
        if manager.screenSharingSystemListening && manager.screenSharingRemoteManagementEnabled {
            return WorkspaceChrome.positive(for: terminalTheme)
        }
        if manager.screenSharingSystemListening {
            return WorkspaceChrome.warning(for: terminalTheme)
        }
        return .secondary
    }

    private var screenSharingSystemStatusText: String {
        if manager.screenSharingSystemListening && manager.screenSharingRemoteManagementEnabled {
            return L10n.string(.hostScreenSharingStatusARDReady)
        }
        if manager.screenSharingSystemListening {
            return L10n.string(.hostScreenSharingStatusBasicOnly)
        }
        return L10n.string(.hostScreenSharingStatusNotEnabled)
    }
}

private struct HostAccessRequestRow: View {
    let request: HostAccess
    let disabled: Bool
    let onApprove: () -> Void
    let onReject: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: HostAccessPresentation.symbolName(for: request))
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(request.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if let modelSummary = HostAccessPresentation.modelSummary(for: request, includeUnknownFallback: false) {
                    Text(modelSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            Button(L10n.string(.commonApprove), action: onApprove)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button(L10n.string(.commonReject), action: onReject)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
        .disabled(disabled)
    }
}

private struct HostAuthorizedDeviceRow: View {
    let client: HostAccess
    let disabled: Bool
    let onRevoke: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: HostAccessPresentation.symbolName(for: client))
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(client.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if let modelSummary = HostAccessPresentation.modelSummary(for: client, includeUnknownFallback: true) {
                    Text(modelSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(HostAccessPresentation.lastConnectedLabel(for: client.lastConnectedAt, locale: locale))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help(HostAccessPresentation.fullTimestampTooltip(for: client.lastConnectedAt, locale: locale) ?? "")
            }
            Spacer(minLength: 12)
            Button(L10n.string(.commonRevoke), role: .destructive, action: onRevoke)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
        .disabled(disabled)
    }
}

@MainActor
private enum HostAccessPresentation {
    private static var relativeFormatters: [String: DateFormatter] = [:]
    private static var fullFormatters: [String: DateFormatter] = [:]

    static func symbolName(for access: HostAccess) -> String {
        let model = access.deviceModel?.lowercased() ?? ""
        let platform = access.platform?.lowercased() ?? ""
        if model.contains("ipad") || platform == "ipados" {
            return "ipad"
        }
        if platform == "ios" || model.contains("iphone") {
            return "iphone"
        }
        if model.contains("macbook") {
            return "laptopcomputer"
        }
        if platform == "macos" || model.contains("mac") || access.clientId.hasPrefix("local-desktop-") {
            return "desktopcomputer"
        }
        return "laptopcomputer.and.iphone"
    }

    static func modelSummary(for access: HostAccess, includeUnknownFallback: Bool) -> String? {
        let platform = access.platform?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = access.deviceModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPlatform = (platform?.isEmpty == false) ? platform : nil
        let cleanModel = (model?.isEmpty == false) ? model : nil

        switch (cleanPlatform, cleanModel) {
        case let (p?, m?):
            return "\(p) · \(m)"
        case let (nil, m?):
            return m
        case let (p?, nil):
            return includeUnknownFallback ? "\(p) · \(L10n.string(.hostAuthorizedModelUnknown))" : p
        case (nil, nil):
            return includeUnknownFallback ? L10n.string(.hostAuthorizedModelUnknown) : nil
        }
    }

    static func lastConnectedLabel(for date: Date?, locale: Locale, now: Date = .now) -> String {
        guard let date else {
            return L10n.string(.hostAuthorizedLastConnectedUnknown)
        }
        let elapsed = now.timeIntervalSince(date)
        if elapsed >= -60 && elapsed < 60 {
            return L10n.string(.hostAuthorizedLastConnectedFormat, L10n.string(.hostAuthorizedJustNow))
        }
        let formatter = relativeFormatter(for: locale)
        return L10n.string(.hostAuthorizedLastConnectedFormat, formatter.string(from: date))
    }

    static func fullTimestampTooltip(for date: Date?, locale: Locale) -> String? {
        guard let date else { return nil }
        return fullFormatter(for: locale).string(from: date)
    }

    private static func relativeFormatter(for locale: Locale) -> DateFormatter {
        if let existing = relativeFormatters[locale.identifier] {
            return existing
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        relativeFormatters[locale.identifier] = formatter
        return formatter
    }

    private static func fullFormatter(for locale: Locale) -> DateFormatter {
        if let existing = fullFormatters[locale.identifier] {
            return existing
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .long
        formatter.timeStyle = .medium
        fullFormatters[locale.identifier] = formatter
        return formatter
    }
}

private struct HostTailscaleGroupView: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let manager: HostManager
    @State private var autoOpenLogin = false

    private var status: HostTailscaleStatus? { manager.tailscaleStatus }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.string(.hostTailscaleShareToggle), isOn: Binding(
                get: { manager.tailscaleAcceptIncoming },
                set: { enabled in
                    autoOpenLogin = enabled
                    Task { await manager.setTailscaleAcceptIncoming(enabled) }
                }
            ))
            .disabled(manager.busy)
            .accessibilityIdentifier("host-tailscale-toggle")

            Text(L10n.string(.hostTailscaleShareDescription))
                .font(.caption)
                .foregroundStyle(.secondary)

            if manager.tailscaleAcceptIncoming {
                switch status?.state {
                case "running":
                    let label = (status?.tailnet).flatMap { $0.isEmpty ? nil : $0 }
                        .map { L10n.string(.hostTailscaleShareActiveTailnet, $0) }
                        ?? L10n.string(.hostTailscaleShareActive)
                    Label(label, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(WorkspaceChrome.positive(for: terminalTheme))
                    if let ip = status?.ipv4, !ip.isEmpty {
                        LabeledContent(L10n.string(.hostTailscaleAddressLabel)) {
                            Text("https://\(ip):\(HostEndpoints.listenPort(of: manager.runtime?.baseURL))")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if let dns = status?.dnsName, !dns.isEmpty {
                        LabeledContent(L10n.string(.hostTailscaleDNSLabel)) {
                            Text("https://\(dns):\(HostEndpoints.listenPort(of: manager.runtime?.baseURL))")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                case "needsLogin":
                    if let rawURL = status?.authURL, let url = URL(string: rawURL) {
                        Label(L10n.string(.hostTailscaleStatusNeedsLogin), systemImage: "person.badge.key")
                            .font(.callout)
                            .foregroundStyle(WorkspaceChrome.warning(for: terminalTheme))
                        Button(L10n.string(.hostTailscaleSignInButton)) {
                            NSWorkspace.shared.open(url)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L10n.string(.hostTailscaleStatusStarting))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                case "error":
                    Label(L10n.string(.hostTailscaleStatusError), systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme))
                    if let detail = status?.error, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme))
                            .textSelection(.enabled)
                    }
                default:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L10n.string(.hostTailscaleStatusStarting))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if manager.tailscaleEnabled {
                Text(L10n.string(.hostTailscaleShareOffSignedIn))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.string(.hostTailscaleShareOffSignedOut))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = manager.tailscaleError, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme))
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
        .accessibilityIdentifier("host-tailscale-section")
        .onChange(of: status?.authURL, initial: true) { _, _ in openLoginIfPending() }
        .onChange(of: autoOpenLogin) { _, _ in openLoginIfPending() }
        .onChange(of: status?.state) { _, newState in
            if newState == "running" || newState == "off" {
                autoOpenLogin = false
            } else {
                openLoginIfPending()
            }
        }
    }

    private func openLoginIfPending() {
        guard autoOpenLogin, status?.state == "needsLogin",
              let rawURL = status?.authURL, !rawURL.isEmpty, let url = URL(string: rawURL) else { return }
        autoOpenLogin = false
        NSWorkspace.shared.open(url)
    }
}

private struct HostFingerprintRow: View {
    let fingerprint: String
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private var abbreviated: String {
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 20 else { return trimmed }
        return "\(trimmed.prefix(8))…\(trimmed.suffix(8))"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(L10n.string(.hostPairingFingerprintFormat, abbreviated))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .help(fingerprint)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(fingerprint, forType: .string)
                copied = true
                resetTask?.cancel()
                resetTask = Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            } label: {
                Label(
                    L10n.string(copied ? .commonCopied : .commonCopy),
                    systemImage: copied ? "checkmark" : "doc.on.doc"
                )
                .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help(fingerprint)
        }
        .onDisappear {
            resetTask?.cancel()
        }
    }
}

private struct HostListeningStatusView: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let mode: HostListeningMode
    let embeddedTailscaleEndpoints: [DiscoveredEndpoint]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch mode {
            case .networkAllInterfaces(let scheme, let port, let endpoints):
                Label(
                    L10n.string(.hostPairingListeningAllInterfaces, scheme, String(port)),
                    systemImage: "network"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(WorkspaceChrome.positive(for: terminalTheme))
                if endpoints.isEmpty {
                    Text(L10n.string(.hostPairingListeningNoNetwork))
                        .font(.caption)
                        .foregroundStyle(WorkspaceChrome.warning(for: terminalTheme))
                }
            case .networkSpecific(let baseURL):
                Label(
                    L10n.string(.hostPairingListeningLAN, baseURL),
                    systemImage: "network"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(WorkspaceChrome.positive(for: terminalTheme))
                .textSelection(.enabled)
            case .loopback(let baseURL):
                if !embeddedTailscaleEndpoints.isEmpty {
                    let summary = embeddedTailscaleEndpoints.map(\.url).joined(separator: " · ")
                    Label(
                        L10n.string(.hostPairingListeningEmbeddedTailscale, summary),
                        systemImage: "network"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(WorkspaceChrome.positive(for: terminalTheme))
                    .textSelection(.enabled)
                } else {
                    Label(
                        L10n.string(.hostPairingListeningLoopback, baseURL),
                        systemImage: "lock.laptopcomputer"
                    )
                    .font(.caption)
                    .foregroundStyle(WorkspaceChrome.warning(for: terminalTheme))
                }
            case .stopped:
                Label(
                    L10n.string(.hostPairingListeningStopped),
                    systemImage: "pause.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("host-listening-status")
    }
}

private extension HostEndpointKind {
    var l10nKey: L10nKey {
        switch self {
        case .tailscale: .hostPairingEndpointKindTailscale
        case .lan: .hostPairingEndpointKindLAN
        case .bonjour: .hostPairingEndpointKindBonjour
        }
    }
}

private struct HostPairingDisplay: View {
    let json: String
    let alternateEndpoints: [String]
    let hide: () -> Void

    private var connection: HostConnection? {
        try? JSONDecoder().decode(HostConnection.self, from: Data(json.utf8))
    }

    private var qrPayload: String? {
        guard let connection else { return nil }
        return try? PairingPayload.encode(connection, alternateAddresses: alternateEndpoints)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string(.hostPairingSecurityNote)).font(.caption)
            if let qrPayload, let image = PairingQRCodeRenderer.image(for: qrPayload) {
                HStack(alignment: .center, spacing: 16) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 164, height: 164)
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(.separator)
                        )
                        .accessibilityLabel(L10n.string(.hostPairingQRAccessibility))
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L10n.string(.hostPairingScanHeadline), systemImage: "qrcode.viewfinder")
                            .font(.headline)
                        Text(L10n.string(.hostPairingScanGuide))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let connection {
                LabeledContent(L10n.string(.directAddress)) { Text(connection.baseURL.absoluteString).textSelection(.enabled) }
                LabeledContent(L10n.string(.directAccessToken)) { Text(connection.token).textSelection(.enabled) }
                LabeledContent(L10n.string(.directFingerprint)) { Text(connection.certificateSHA256 ?? "").textSelection(.enabled) }
            }
            DisclosureGroup(L10n.string(.directPairingJSON)) {
                Text(json).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            }
            HStack { ShareLink(L10n.string(.hostPairingShareJSON), item: json); Button(L10n.string(.hostPairingHideCredentials), action: hide) }
        }
    }
}

private enum PairingQRCodeRenderer {
    private static let context = CIContext()

    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
