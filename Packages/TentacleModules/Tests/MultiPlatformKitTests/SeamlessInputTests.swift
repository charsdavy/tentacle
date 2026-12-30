import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

@MainActor struct SeamlessInputTests {
    @Test func terminalStatusConnectedIsNotFailureAndDoesNotRequireReconnect() {
        #expect(TerminalStatus.connected.isConnected)
        #expect(!TerminalStatus.connected.isFailure)
        #expect(!TerminalStatus.connected.needsReconnect)

        #expect(!TerminalStatus.interrupted("timeout").isConnected)
        #expect(TerminalStatus.interrupted("timeout").isFailure)
        #expect(TerminalStatus.interrupted("timeout").needsReconnect)

        #expect(!TerminalStatus.exited(0).isConnected)
        #expect(TerminalStatus.exited(0).isFailure)
        #expect(!TerminalStatus.exited(0).needsReconnect)
    }

    @Test func terminalModelInitialStateIsDisconnectedAndNonWriter() {
        let conn = HostConnection(
            hostId: "host-seamless",
            baseURL: URL(string: "https://remote.example:8443")!,
            token: "tok",
            certificateSHA256: String(repeating: "a", count: 64)
        )
        let model = TerminalModel(connection: conn, sessionID: "sess-1")
        #expect(!model.isConnected)
        #expect(!model.isWriter)
        // Calling prepareForInput or input before connecting is a safe no-op.
        model.prepareForInput()
        model.input(Data("ls\r".utf8))
        #expect(!model.isWriter)
        #expect(model.statusKind == .disconnected)
    }

    @Test func lostTerminalModelDoesNotReconnectAutomatically() async {
        let conn = HostConnection(
            hostId: "host-lost",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            certificateSHA256: String(repeating: "a", count: 64)
        )
        let model = TerminalModel(connection: conn, sessionID: "sess-lost")
        model.markLost("Session ended")
        #expect(model.statusKind == .lost("Session ended"))
        #expect(!model.statusKind.needsReconnect)
        model.ensureConnected()
        #expect(model.statusKind == .lost("Session ended"))
        await model.verifyOrReconnect()
        #expect(model.statusKind == .lost("Session ended"))
    }
}
