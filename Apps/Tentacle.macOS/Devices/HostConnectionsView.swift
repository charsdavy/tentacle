import SwiftUI
import AppKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct HostConnectionsView: View {
    let model: WorkspaceModel
    let onPair: () -> Void
    var embedded = false
    var onOpenHost: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var sharing = false
    @State private var tailscale = EmbeddedTailscaleManager.shared
    @State private var confirmClientTailscaleSignOut = false
    @State private var autoOpenClientTailscaleLogin = false
    @State private var connectingPeerID: String?
    @State private var peerError: String?

    private var remoteTailscalePeers: [TailscalePeerDevice] {
        tailscale.peers.filter { !HostManager.isLocalTailscalePeer($0) }
    }

    private var otherSavedConnections: [HostConnection] {
        let remote = model.connections.filter { !$0.isLocal }
        guard tailscale.isRunning else { return remote }
        return remote.filter { conn in
            !remoteTailscalePeers.contains { $0.matches(connection: conn) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.string(.connectNavTitle)).font(.title2.bold())

            GroupBox(L10n.string(.clientTailscaleSection)) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Toggle(L10n.string(.clientTailscaleToggle), isOn: Binding(
                            get: { tailscale.enabled },
                            set: { enabled in
                                autoOpenClientTailscaleLogin = enabled
                                Task { await tailscale.setEnabled(enabled) }
                            }
                        ))
                        .disabled(tailscale.busy || !EmbeddedTailscaleManager.isAvailable)
                        .accessibilityIdentifier("unified-tailscale-toggle")

                        Spacer(minLength: 8)

                        if tailscale.busy {
                            ProgressView().controlSize(.small)
                        }
                        if let url = tailscale.loginURL {
                            Button(L10n.string(.clientTailscaleSignIn)) {
                                NSWorkspace.shared.open(url)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        if tailscale.isRunning {
                            Button(L10n.string(.commonRefresh)) {
                                Task { await tailscale.refreshPeers() }
                            }
                            .controlSize(.small)
                            .disabled(tailscale.busy)
                            Button(L10n.string(.clientTailscaleSignOut), role: .destructive) {
                                confirmClientTailscaleSignOut = true
                            }
                            .controlSize(.small)
                            .disabled(tailscale.busy)
                        }
                    }

                    HStack(spacing: 6) {
                        if let account = tailscale.accountLoginName, tailscale.isRunning {
                            Text("\(account) · \(tailscale.statusText)")
                        } else {
                            Text(tailscale.statusText)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(tailscaleStatusColor)
                    .accessibilityIdentifier("unified-tailscale-status")

                    Text(L10n.string(.macTailscaleAccountFooter))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)
            }
            .accessibilityIdentifier("unified-tailscale-section")

            Picker(L10n.string(.connectNavTitle), selection: $sharing) {
                Text(L10n.string(.connectByAddressTitle)).tag(false)
                Text(L10n.string(.connectSegmentSharing)).tag(true)
            }.pickerStyle(.segmented)

            if sharing {
                HostSettingsView(embedded: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if tailscale.isRunning {
                            GroupBox(L10n.string(.tailscaleDevicesSection)) {
                                VStack(alignment: .leading, spacing: 8) {
                                    if remoteTailscalePeers.isEmpty {
                                        Text(L10n.string(.tailscaleDevicesEmpty))
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                            .padding(.vertical, 4)
                                    } else {
                                        ForEach(remoteTailscalePeers) { peer in
                                            let existing = model.existingConnection(for: peer)
                                            let phase = existing.flatMap { model.hosts[$0.id]?.phase }
                                            let isConnected = existing != nil && phase == .online
                                            TailscalePeerDeviceRow(
                                                title: existing?.localizedDisplayLabel ?? peer.displayName,
                                                isPeerOnline: peer.online,
                                                isConnected: isConnected,
                                                isConnecting: connectingPeerID == peer.id,
                                                disableConnect: !isConnected && connectingPeerID != nil,
                                                ipAddress: peer.displayAddress(fallbackConnection: existing),
                                                onConnect: {
                                                    if let existing, isConnected {
                                                        openConnectedHost(existing)
                                                    } else {
                                                        connectPeer(peer)
                                                    }
                                                },
                                                onSystemScreenShare: {
                                                    if let existing {
                                                        launchSystemScreenSharing(existing)
                                                    } else {
                                                        connectPeer(peer, thenScreenShareMode: .systemApp)
                                                    }
                                                }
                                            )
                                            if peer.id != remoteTailscalePeers.last?.id {
                                                Divider()
                                            }
                                        }
                                    }
                                    Text(L10n.string(.tailscaleDevicesFooter))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                            }
                        } else if !tailscale.enabled {
                            Text(L10n.string(.tailscaleDevicesEnableHint))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let peerError {
                            Text(peerError).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)).font(.callout)
                        }

                        HStack {
                            Button(L10n.string(.connectByAddressTitle), systemImage: "plus", action: onPair)
                                .buttonStyle(.bordered)
                            Spacer()
                        }
                        Text(L10n.string(.directNetworkGuide))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if !otherSavedConnections.isEmpty {
                            GroupBox(L10n.string(.iosConnSectionSaved)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(otherSavedConnections) { connection in
                                        SavedHostConnectionRow(
                                            title: connection.localizedDisplayLabel,
                                            address: connection.remoteHostAddress,
                                            fullAddressTooltip: connection.ssh?.address ?? connection.baseURL.absoluteString,
                                            isSSH: connection.ssh != nil,
                                            phase: model.hosts[connection.id]?.phase,
                                            onReconnect: { Task { await model.refreshHost(connection.id) } },
                                            onSystemScreenShare: { launchSystemScreenSharing(connection) }
                                        )
                                        if connection.id != otherSavedConnections.last?.id {
                                            Divider()
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                            }
                        }

                        if let error = model.error { Text(error).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)) }
                    }
                }
                .scrollIndicators(embedded ? .never : .automatic, axes: .vertical)
            }
            if !embedded { HStack { Spacer(); Button(L10n.string(.commonClose)) { dismiss() } } }
        }
        .padding(24)
        .frame(minWidth: 540, minHeight: 520)
        .themedCanvasBackground()
        .task {
            await tailscale.syncFromExternalBackend(startHostIfNeeded: false)
        }
        .onChange(of: tailscale.isRunning) { _, running in
            if running {
                autoOpenClientTailscaleLogin = false
                Task {
                    await tailscale.refreshPeers()
                    await model.refreshAllHosts()
                }
            }
        }
        .onChange(of: tailscale.loginURL, initial: true) { _, _ in openClientLoginIfPending() }
        .onChange(of: autoOpenClientTailscaleLogin) { _, _ in openClientLoginIfPending() }
        .confirmationDialog(L10n.string(.macTailscaleSignOutConfirmTitle), isPresented: $confirmClientTailscaleSignOut) {
            Button(L10n.string(.hostTailscaleSignOutConfirmAction), role: .destructive) { Task { await tailscale.signOut() } }
            Button(L10n.string(.commonCancel), role: .cancel) {}
        }
    }

    private func openConnectedHost(_ connection: HostConnection) {
        peerError = nil
        if let onOpenHost {
            onOpenHost(connection.id)
        } else {
            let alreadySelected = model.selectedHostID == connection.id
            model.selectedHostID = connection.id
            if alreadySelected {
                Task { await model.refreshHost(connection.id, reportError: false, background: true) }
            }
            if !embedded {
                dismiss()
            }
        }
    }

    private enum PostConnectScreenShareMode {
        case none
        case systemApp
    }

    private func connectPeer(_ peer: TailscalePeerDevice, thenScreenShareMode mode: PostConnectScreenShareMode = .none) {
        guard connectingPeerID == nil else { return }
        connectingPeerID = peer.id
        peerError = nil
        Task {
            defer { connectingPeerID = nil }
            do {
                let connection = try await model.connectTailscalePeer(peer)
                switch mode {
                case .systemApp:
                    try await SystemScreenSharingBridge.shared.launch(for: connection)
                    if !embedded { dismiss() }
                case .none:
                    if !embedded { dismiss() }
                }
            } catch {
                peerError = error.localizedDescription
            }
        }
    }

    private func launchSystemScreenSharing(_ connection: HostConnection) {
        peerError = nil
        Task {
            do {
                try await SystemScreenSharingBridge.shared.launch(for: connection)
                if !embedded {
                    dismiss()
                }
            } catch {
                peerError = error.localizedDescription
            }
        }
    }

    private func openClientLoginIfPending() {
        guard autoOpenClientTailscaleLogin, let url = tailscale.loginURL else { return }
        autoOpenClientTailscaleLogin = false
        NSWorkspace.shared.open(url)
    }

    private var tailscaleStatusColor: Color {
        switch tailscale.state {
        case .running: return WorkspaceChrome.positive(for: terminalTheme)
        case .needsLogin, .starting: return WorkspaceChrome.warning(for: terminalTheme)
        case .failed: return WorkspaceChrome.destructive(for: terminalTheme)
        case .disabled: return .secondary
        }
    }
}

private struct TailscalePeerDeviceRow: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let title: String
    let isPeerOnline: Bool
    let isConnected: Bool
    let isConnecting: Bool
    let disableConnect: Bool
    let ipAddress: String?
    let onConnect: () -> Void
    let onSystemScreenShare: () -> Void

    private var statusText: String {
        if isConnecting {
            return L10n.string(.tailscaleDeviceConnecting)
        }
        if isConnected {
            return L10n.string(.sidebarStatusConnected)
        }
        if isPeerOnline {
            return ipAddress != nil
                ? L10n.string(.iosHostPhaseOnline)
                : L10n.string(.tailscaleDeviceOnlineDetail)
        }
        return L10n.string(.tailscaleDeviceOfflineDetail)
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isPeerOnline ? WorkspaceChrome.positive(for: terminalTheme) : Color.secondary.opacity(0.45))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                HStack(alignment: .center, spacing: 6) {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let ipAddress {
                        Text(verbatim: "·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(verbatim: ipAddress)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        CopyAddressButton(address: ipAddress)
                    }
                }
            }
            Spacer(minLength: 12)
            if isConnecting {
                ProgressView().controlSize(.small)
            } else {
                HStack(spacing: 6) {
                    Button(action: onSystemScreenShare) {
                        Label(L10n.string(.screenSharingShortAction), systemImage: "rectangle.inset.filled.and.person.filled")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled((!isPeerOnline && !isConnected) || disableConnect)
                    .help(L10n.string(.screenSharingSystemAppAction))
                    Button(isConnected ? L10n.string(.commonOpen) : L10n.string(.commonConnect), action: onConnect)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(disableConnect)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct SavedHostConnectionRow: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let title: String
    let address: String?
    let fullAddressTooltip: String
    let isSSH: Bool
    let phase: WorkspaceHostSnapshot.Phase?
    let onReconnect: () -> Void
    let onSystemScreenShare: () -> Void

    private var statusDotColor: Color {
        switch phase {
        case .online: WorkspaceChrome.positive(for: terminalTheme)
        case .connecting: WorkspaceChrome.warning(for: terminalTheme)
        case .failed: WorkspaceChrome.destructive(for: terminalTheme)
        case .idle, nil: Color.secondary.opacity(0.45)
        }
    }

    private var statusText: String {
        switch phase {
        case .online: L10n.string(.sidebarStatusConnected)
        case .connecting: L10n.string(.iosHostPhaseConnecting)
        case .failed: L10n.string(.iosHostPhaseFailed)
        case .idle, nil: isSSH ? "SSH" : L10n.string(.iosHostPhaseSaved)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                HStack(alignment: .center, spacing: 6) {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(
                            phase == .failed
                                ? AnyShapeStyle(WorkspaceChrome.destructive(for: terminalTheme))
                                : AnyShapeStyle(.secondary)
                        )
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(verbatim: "·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    if let address {
                        Text(verbatim: address)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(fullAddressTooltip)
                        CopyAddressButton(address: address)
                    } else {
                        Text(verbatim: fullAddressTooltip)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Button(action: onSystemScreenShare) {
                    Label(L10n.string(.screenSharingShortAction), systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help(L10n.string(.screenSharingSystemAppAction))
                Button(L10n.string(.menuReconnect), action: onReconnect)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct CopyAddressButton: View {
    let address: String
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(address, forType: .string)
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
        .fixedSize(horizontal: true, vertical: false)
        .help(address)
        .accessibilityLabel(L10n.string(copied ? .commonCopied : .commonCopy))
        .accessibilityValue(address)
        .accessibilityIdentifier("copy-device-ip-\(address)")
        .onChange(of: address) { _, _ in
            resetTask?.cancel()
            copied = false
        }
        .onDisappear {
            resetTask?.cancel()
        }
    }
}
