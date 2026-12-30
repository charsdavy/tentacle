import ConnectAPI
import Foundation
import MultiPlatformKit
import Network
import TerminalUI
import Testing
import os

@MainActor
struct ConnectionLifetimeTests {
    // An unavailable loopback endpoint exercises reconnect without a paired host.
    private let host = HostConnection(hostId: "lifetime", baseURL: URL(string: "http://127.0.0.1:1")!, token: "test")

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    // Complete the handshake, then leave receive() suspended until the owner goes away.
    private func withIdleSocket(_ frame: String, test: (HostConnection) async throws -> Void) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "test.lifetime.loopback")
        let peers = OSAllocatedUnfairLock(initialState: [NWConnection]())
        defer {
            listener.cancel()
            peers.withLock { $0 }.forEach { $0.cancel() }
        }
        listener.newConnectionHandler = { peer in
            peers.withLock { $0.append(peer) }
            peer.stateUpdateHandler = { [weak peer] state in
                guard case .ready = state else { return }
                let meta = NWProtocolWebSocket.Metadata(opcode: .text)
                let context = NWConnection.ContentContext(identifier: "ready", metadata: [meta])
                peer?.send(content: Data(frame.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            }
            peer.start(queue: queue)
        }
        let ready = OSAllocatedUnfairLock(initialState: false)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.withLock { $0 = true } }
        }
        listener.start(queue: queue)
        try await waitUntil { ready.withLock { $0 } }
        let port = try #require(listener.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)"))
        try await test(HostConnection(hostId: "idle", baseURL: url, token: "test"))
    }

    @Test func droppingConnectedTerminalWhileIdle() async throws {
        try await withIdleSocket(#"{"type":"ready","attachmentId":"a","epoch":"e"}"#) { connection in
            var model: TerminalModel? = TerminalModel(connection: connection, sessionID: "test", supportsTerminalReplies: true)
            weak let reference = model
            defer { reference?.disconnect() }
            model?.connect()
            try await waitUntil { model?.statusKind.isConnected == true }
            model = nil
            try await waitUntil { reference == nil }
        }
    }

    @Test func droppingConnectedRelayWhileIdle() async throws {
        try await withIdleSocket(#"{"type":"bus.ready"}"#) { connection in
            var store: SessionRelayStore? = SessionRelayStore()
            weak let reference = store
            defer { reference?.disconnectAll() }
            store?.connect(to: connection)
            try await waitUntil { store?.state(for: connection.id).isConnected == true }
            store = nil
            try await waitUntil { reference == nil }
        }
    }

    @Test func droppingTerminalStopsRetrying() async throws {
        var model: TerminalModel? = TerminalModel(connection: host, sessionID: "test", supportsTerminalReplies: true)
        weak let reference = model
        defer { reference?.disconnect() }
        model?.connect()
        try await waitUntil {
            guard case .interrupted = model?.statusKind else { return false }
            return true
        }
        model = nil
        try await waitUntil { reference == nil }
    }

    @Test func closingTerminalReleasesSurfaceAndRenderer() async throws {
        var surface: TerminalSurface? = TerminalSurface(
            model: TerminalModel(connection: host, sessionID: "surface"),
            theme: .dark
        )
        weak let model = surface?.model
        weak let renderer = surface?.terminal
        weak let view = surface
        surface?.close()
        surface = nil
        try await waitUntil { view == nil && model == nil && renderer == nil }
    }

    @Test func droppingRelayStopsRetrying() async throws {
        var store: SessionRelayStore? = SessionRelayStore()
        weak let reference = store
        defer { reference?.disconnectAll() }
        store?.connect(to: host)
        try await waitUntil { store?.state(for: host.id).lastError != nil }
        store = nil
        try await waitUntil { reference == nil }
    }
}
