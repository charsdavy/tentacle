import Foundation
import Network
import os
import Testing
@testable import ConnectAPI

struct ScreenSharingClientTests {
    @Test func decodesRemoteScreenSharingStatus() throws {
        let json = """
        {
            "enabled": true,
            "lockOnDisconnect": true,
            "systemListening": true,
            "remoteManagementEnabled": true,
            "systemUsername": "alice",
            "activeConnections": 1
        }
        """
        let status = try JSONDecoder().decode(RemoteScreenSharingStatus.self, from: Data(json.utf8))
        #expect(status.enabled)
        #expect(status.lockOnDisconnect)
        #expect(status.systemListening)
        #expect(status.remoteManagementEnabled)
        #expect(status.systemUsername == "alice")
        #expect(status.activeConnections == 1)
    }

    @Test func hostInfoAdvertisesScreenSharingCapability() throws {
        let supportedJSON = """
        {"protocolVersion":1,"hostId":"h1","name":"Studio","capabilities":["terminal","screenSharing"]}
        """
        let unsupportedJSON = """
        {"protocolVersion":1,"hostId":"h2","name":"Mini","capabilities":["terminal"]}
        """
        let supported = try JSONDecoder().decode(HostInfo.self, from: Data(supportedJSON.utf8))
        let unsupported = try JSONDecoder().decode(HostInfo.self, from: Data(unsupportedJSON.utf8))
        #expect(supported.supportsScreenSharing)
        #expect(!unsupported.supportsScreenSharing)
    }

    @Test func webSocketOpenWaiterResolvesImmediatelyWhenOpenedBeforeWait() async throws {
        let waiter = PinnedSessionDelegate.WebSocketOpenWaiter()
        waiter.resolve(.success(()))
        try await waiter.wait()
    }

    @Test func webSocketOpenWaiterResolvesAsynchronouslyAndPropagatesFailure() async {
        let waiter = PinnedSessionDelegate.WebSocketOpenWaiter()
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            waiter.resolve(.failure(ServiceError("WebSocket upgrade failed (HTTP 503)", httpStatus: 503)))
        }
        do {
            try await waiter.wait()
            Issue.record("Expected waiter to throw")
        } catch let error as ServiceError {
            #expect(error.httpStatus == 503)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    /// Regression test for the `URLSessionWebSocketTask.sendPing` deadlock:
    /// `screensharingd` immediately emits `RFB 003.889\n` as a binary WebSocket
    /// frame right after HTTP 101 upgrade. Using `prepareWebSocketOpen(for:)`
    /// (`didOpenWithProtocol`) must resolve immediately and allow the first
    /// `receive()` to read the RFB banner without hanging.
    @Test func webSocketOpenWaiterDoesNotDeadlockWhenServerSendsImmediateRFBBanner() async throws {
        let banner = Data("RFB 003.889\n".utf8)
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "test.screensharing.ws.server")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume, let rawPort = listener.port?.rawValue {
                        continuation.resume(returning: rawPort)
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.stateUpdateHandler = { state in
                    if case .ready = state {
                        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
                        let context = NWConnection.ContentContext(identifier: "rfb", metadata: [meta])
                        conn.send(content: banner, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
                    }
                }
                conn.start(queue: queue)
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let delegate = PinnedSessionDelegate(pin: nil)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = URL(string: "ws://127.0.0.1:\(port)/v1/screen-sharing/tunnel")!
        let wsTask = session.webSocketTask(with: url)
        let waiter = delegate.prepareWebSocketOpen(for: wsTask)
        wsTask.resume()

        try await waiter.wait()
        let firstMessage = try await wsTask.receive()
        switch firstMessage {
        case .data(let payload):
            #expect(payload == banner)
        case .string(let text):
            Issue.record("Expected binary RFB banner, got text: \(text)")
        @unknown default:
            Issue.record("Unexpected WebSocket message kind")
        }
        wsTask.cancel(with: .normalClosure, reason: nil)
    }
}
