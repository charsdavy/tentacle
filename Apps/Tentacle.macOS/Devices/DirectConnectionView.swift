import SwiftUI
import OSLog
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

struct DirectConnectionView: View {
    let model: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var terminalTheme
    @State private var mode = "https"
    @State private var address = ""
    @State private var sshAddress = ""
    @State private var remoteExecutable = "/Applications/Tentacle.app/Contents/Helpers/tentacle-host"
    @State private var remoteState = ""
    @State private var token = ""
    @State private var fingerprint = ""
    @State private var importJSON = ""
    @State private var failure: String?
    @State private var connecting = false
    @State private var operation: Task<Void, Never>?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.string(.connectByAddressTitle)).font(.title2.bold())
            Picker(L10n.string(.directConnectionMethod), selection: $mode) {
                Text(verbatim: "SSH").tag("ssh")
                Text(L10n.string(.directMethodHTTPS)).tag("https")
            }.pickerStyle(.segmented).disabled(connecting)
            // Keep disclosure layout inside a bounded scroll region so expanding
            // fields never changes the sheet size or pushes its actions offscreen.
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if mode == "ssh" {
                        Text(L10n.string(.directSSHDescription))
                            .foregroundStyle(.secondary)
                        ConnectionField(L10n.string(.directSSHAddress)) {
                            TextField(L10n.string(.directSSHAddress), text: $sshAddress, prompt: Text(verbatim: "user@mac.local"))
                        }
                        Text(L10n.string(.directSSHHint))
                            .font(.caption).foregroundStyle(.secondary)
                        DisclosureGroup(L10n.string(.directAdvancedOptions)) {
                            VStack(alignment: .leading, spacing: 12) {
                                ConnectionField(L10n.string(.directRemoteHostExecutable)) {
                                    TextField(L10n.string(.directRemoteHostExecutable), text: $remoteExecutable)
                                }
                                ConnectionField(L10n.string(.directRemoteStateDir)) {
                                    TextField(L10n.string(.directRemoteStateDir), text: $remoteState)
                                }
                            }
                            .padding(.top, 8)
                        }
                    } else {
                        Text(L10n.string(.directHTTPSDescriptionMac))
                            .foregroundStyle(.secondary)
                        ConnectionField(L10n.string(.directAddress)) {
                            TextField(L10n.string(.directAddress), text: $address, prompt: Text(verbatim: "mac.local:8443"))
                        }
                        ConnectionField(L10n.string(.directAccessToken)) {
                            SecureField(L10n.string(.directAccessToken), text: $token)
                        }
                        ConnectionField(L10n.string(.directFingerprint)) {
                            TextField(L10n.string(.directFingerprint), text: $fingerprint)
                        }
                        DisclosureGroup(L10n.string(.directImportJSON)) {
                            ConnectionField(L10n.string(.directPairingJSON)) {
                                SecureField(L10n.string(.directPairingJSON), text: $importJSON)
                            }
                            .padding(.top, 8)
                        }
                    }
                    if let failure { Text(failure).foregroundStyle(WorkspaceChrome.destructive(for: terminalTheme)).textSelection(.enabled) }
                }
                .textFieldStyle(.roundedBorder)
                .disabled(connecting)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(2)
            }
            Divider()
            HStack {
                Button(L10n.string(.commonCancel)) { operation?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if connecting { ProgressView().controlSize(.small); Text(L10n.string(.directWaitingApproval)).font(.caption) }
                Button(L10n.string(connecting ? .connectStatusConnecting : .connectVerifyAndConnect), action: connect)
                    .keyboardShortcut(.defaultAction).disabled(connecting || (mode == "ssh" ? sshAddress.isEmpty || remoteExecutable.isEmpty : importJSON.isEmpty && (address.isEmpty || token.isEmpty || fingerprint.isEmpty)))
            }
        }.padding(24).frame(width: 540, height: 520)
            .themedCanvasBackground()
            .onDisappear { operation?.cancel() }
    }
    private func connect() {
        connecting = true; failure = nil
        Logger(subsystem: "com.tentacle", category: "interaction").info("[INTERACTION] remote_address_connect")
        operation = Task {
            defer { connecting = false }
            do {
                let connection: HostConnection
                if mode == "ssh" {
                    connection = try await SSHHostConfiguration(address: sshAddress).connection(remoteExecutable: remoteExecutable, stateDirectory: remoteState)
                } else if importJSON.isEmpty { connection = try await DirectHostAddress(address: address, fingerprint: fingerprint).connection(token: token) }
                else {
                    let imported = try JSONDecoder().decode(HostConnection.self, from: Data(importJSON.utf8))
                    if imported.ssh != nil {
                        connection = imported
                    } else {
                        connection = try await DirectHostAddress(address: imported.baseURL.absoluteString, fingerprint: imported.certificateSHA256 ?? "").connection(token: imported.token)
                        guard connection.hostId == imported.hostId else { throw ServiceError(L10n.string(.errorHostIdentityMismatch)) }
                    }
                }
                try Task.checkCancellation()
                try await model.pair(connection: connection)
                try Task.checkCancellation()
                token = ""; importJSON = ""; dismiss()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

/// Put long field labels above their controls instead of competing for a form column.
private struct ConnectionField<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline)
            content.labelsHidden()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
