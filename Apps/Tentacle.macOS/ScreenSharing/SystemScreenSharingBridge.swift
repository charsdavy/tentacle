import AppKit
import ConnectAPI
import Foundation
import Network
import Observation
import os
import TentacleKit

/// Manages on-demand local loopback TCP bridges so macOS's built-in `Screen Sharing.app`
/// (`vnc://...`) can connect to remote Macs over LAN, SSH, or embedded Tailscale (`tsnet`).
///
/// - Direct LAN hosts whose TCP 5900 port is directly reachable open `vnc://[user@]<host>:5900`
///   directly so macOS retains native hostname labels, Keychain entries, and optional High Performance mode.
/// - Embedded Tailscale, SSH, and firewalled LAN hosts get a deterministic per-host loopback
///   `NWListener` on `127.0.0.1:<port>` that pumps raw RFB bytes through Tentacle's authenticated,
///   TLS-pinned `/v1/screen-sharing/tunnel` binary WebSocket.
@MainActor
@Observable
final class SystemScreenSharingBridge {
    static let shared = SystemScreenSharingBridge()

    private(set) var launchingHostID: String?
    private(set) var activeHostIDs: Set<String> = []
    private var pending: [String: UUID] = [:]
    private var bridges: [String: LoopbackScreenSharingTunnel] = [:]

    private init() {}

    func launch(for connection: HostConnection) async throws {
        guard !connection.isLocal else { return }
        let requestID = UUID()
        pending[connection.id] = requestID
        launchingHostID = connection.id
        defer {
            if pending[connection.id] == requestID { pending[connection.id] = nil }
            if launchingHostID == connection.id && pending[connection.id] == nil {
                launchingHostID = nil
            }
        }

        let client = HostClient(connection: connection)
        let status: RemoteScreenSharingStatus
        do {
            status = try await client.screenSharingStatus()
        } catch let error as ServiceError where error.httpStatus == 404 {
            throw ServiceError(L10n.string(.screenSharingHostOutdatedMessage))
        }
        guard status.enabled else {
            throw ServiceError(L10n.string(.screenSharingHostDisabledMessage, connection.localizedDisplayLabel))
        }
        guard status.systemListening else {
            throw ServiceError(L10n.string(.screenSharingSystemDisabledMessage, connection.localizedDisplayLabel))
        }

        let savedUser = ScreenSharingCredentialsVault.loadUsername(hostID: connection.id)
        let username = Self.nonEmpty(savedUser) ?? Self.nonEmpty(status.systemUsername)

        // Direct LAN / system-routed Tailscale hosts: prefer native direct vnc:// when port 5900 is directly reachable.
        // A direct system session cannot report disconnection to the Host.
        if !status.lockOnDisconnect, connection.ssh == nil,
           let directHost = connection.remoteHostAddress,
           await Self.isDirectPortReachable(host: directHost, port: 5900) {
            guard pending[connection.id] == requestID else { throw CancellationError() }
            try Self.openSystemScreenSharingApp(host: directHost, port: 5900, username: username)
            return
        }

        // Embedded Tailscale, SSH, or firewalled LAN: tunnel through Host's authenticated WSS endpoint.
        let tunnel: LoopbackScreenSharingTunnel
        if let existing = bridges[connection.id], await existing.isRunning {
            tunnel = existing
        } else {
            if let stale = bridges.removeValue(forKey: connection.id) {
                await stale.stop()
            }
            guard pending[connection.id] == requestID else { throw CancellationError() }
            let created = LoopbackScreenSharingTunnel(
                hostID: connection.id,
                client: client,
                onStopped: { [weak self] hostID, stopped in
                    Task { @MainActor [weak self] in
                        guard self?.bridges[hostID] === stopped else { return }
                        self?.bridges.removeValue(forKey: hostID)
                        self?.activeHostIDs.remove(hostID)
                    }
                }
            )
            bridges[connection.id] = created
            activeHostIDs.insert(connection.id)
            tunnel = created
        }

        do {
            let localPort = try await tunnel.start()
            guard pending[connection.id] == requestID, bridges[connection.id] === tunnel else { throw CancellationError() }
            try Self.openSystemScreenSharingApp(host: "127.0.0.1", port: localPort, username: username)
        } catch {
            if bridges[connection.id] === tunnel {
                bridges.removeValue(forKey: connection.id)
                activeHostIDs.remove(connection.id)
            }
            await tunnel.stop()
            throw error
        }
    }

    func invalidate(hostID: String) {
        pending[hostID] = nil
        guard let tunnel = bridges.removeValue(forKey: hostID) else { return }
        activeHostIDs.remove(hostID)
        Task { await tunnel.stop() }
    }

    func stopAll() async {
        pending.removeAll()
        let all = Array(bridges.values)
        bridges.removeAll()
        activeHostIDs.removeAll()
        for tunnel in all {
            await tunnel.stop()
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func openSystemScreenSharingApp(host: String, port: UInt16, username: String?) throws {
        var components = URLComponents()
        components.scheme = "vnc"
        components.host = host
        components.port = Int(port)
        if let username {
            components.user = username
        }
        guard let url = components.url else {
            throw ServiceError(L10n.string(.screenSharingSystemAppLaunchFailed))
        }
        let opened = NSWorkspace.shared.open(url)
        if !opened {
            throw ServiceError(L10n.string(.screenSharingSystemAppLaunchFailed))
        }
    }

    static func isDirectPortReachable(host: String, port: UInt16) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "cn.charsdavy.tentacle.screensharing.probe")
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let resumed = OSAllocatedUnfairLock(initialState: false)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            let shouldResume = resumed.withLock { done -> Bool in
                                guard !done else { return false }
                                done = true
                                return true
                            }
                            if shouldResume {
                                connection.cancel()
                                continuation.resume(returning: true)
                            }
                        case .failed, .cancelled:
                            let shouldResume = resumed.withLock { done -> Bool in
                                guard !done else { return false }
                                done = true
                                return true
                            }
                            if shouldResume {
                                continuation.resume(returning: false)
                            }
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(400))
                connection.cancel()
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// Loopback TCP listener that forwards each accepted connection from macOS `Screen Sharing.app`
/// into an isolated `/v1/screen-sharing/tunnel` binary WebSocket connection.
private actor LoopbackScreenSharingTunnel {
    private let hostID: String
    private let client: HostClient
    private let onStopped: @Sendable (String, LoopbackScreenSharingTunnel) -> Void

    private var listener: NWListener?
    private var localPort: UInt16?
    private var activePeers: [UUID: ActivePeer] = [:]
    private var idleShutdownTask: Task<Void, Never>?
    private var hasEverConnected = false
    private var stopped = false

    private struct ActivePeer {
        let tcp: NWConnection
        let session: URLSession
        let ws: URLSessionWebSocketTask
        let task: Task<Void, Never>

        func cancel() {
            task.cancel()
            tcp.cancel()
            ws.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
    }

    init(hostID: String, client: HostClient, onStopped: @escaping @Sendable (String, LoopbackScreenSharingTunnel) -> Void) {
        self.hostID = hostID
        self.client = client
        self.onStopped = onStopped
    }

    var isRunning: Bool {
        !stopped && listener != nil && localPort != nil
    }

    func start() async throws -> UInt16 {
        if let localPort, listener != nil, !stopped {
            resetIdleShutdown(timeout: hasEverConnected ? .seconds(30) : .seconds(60))
            return localPort
        }
        guard !stopped else { throw CancellationError() }

        let preferredPort = Self.preferredLocalPort(for: hostID)
        let bound: (NWListener, UInt16)
        if let port = NWEndpoint.Port(rawValue: preferredPort),
           let result = try? await startListener(port: port) {
            bound = result
        } else {
            bound = try await startListener(port: .any)
        }

        guard !stopped else { bound.0.cancel(); throw CancellationError() }
        self.listener = bound.0
        self.localPort = bound.1
        resetIdleShutdown(timeout: .seconds(60))
        return bound.1
    }

    private func startListener(port: NWEndpoint.Port) async throws -> (NWListener, UInt16) {
        let startedListener = try makeListener(port: port)
        startedListener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            startedListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        if let raw = startedListener.port?.rawValue {
                            continuation.resume(returning: raw)
                        } else {
                            startedListener.cancel()
                            continuation.resume(throwing: ServiceError(L10n.string(.screenSharingSystemAppLaunchFailed)))
                        }
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        startedListener.cancel()
                        continuation.resume(throwing: error)
                    } else {
                        Task { await self?.stop() }
                    }
                case .cancelled:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            startedListener.start(queue: DispatchQueue(label: "cn.charsdavy.tentacle.screensharing.loopback"))
        }
        return (startedListener, boundPort)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        idleShutdownTask?.cancel()
        idleShutdownTask = nil
        listener?.cancel()
        listener = nil
        localPort = nil
        for peer in activePeers.values {
            peer.cancel()
        }
        activePeers.removeAll()
        onStopped(hostID, self)
    }

    private func makeListener(port: NWEndpoint.Port) throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        return try NWListener(using: parameters)
    }

    private func accept(_ tcp: NWConnection) {
        guard !stopped, listener != nil, activePeers.count < 2 else {
            tcp.cancel()
            return
        }
        hasEverConnected = true
        idleShutdownTask?.cancel()
        idleShutdownTask = nil

        let peerID = UUID()
        let queue = DispatchQueue(label: "cn.charsdavy.tentacle.screensharing.peer.\(peerID.uuidString)")
        tcp.start(queue: queue)

        let client = self.client
        let task = Task { [weak self] in
            var wsSession: URLSession?
            var wsTask: URLSessionWebSocketTask?
            do {
                let (session, socket, _) = try await client.openScreenSharingTunnel()
                wsSession = session
                wsTask = socket
                socket.resume()

                guard let self, await self.register(peerID: peerID, tcp: tcp, session: session, ws: socket) else {
                    tcp.cancel()
                    socket.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                    return
                }

                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await Self.pumpTCPToWS(tcp: tcp, ws: socket) }
                    group.addTask { await Self.pumpWSToTCP(ws: socket, tcp: tcp) }
                    await group.next()
                    group.cancelAll()
                    tcp.cancel()
                    socket.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                }
            } catch {
                tcp.cancel()
                wsTask?.cancel(with: .normalClosure, reason: nil)
                wsSession?.invalidateAndCancel()
            }
            await self?.removePeer(peerID)
        }

        // Placeholder cleanup if tunnel stops before WebSocket opens.
        Task {
            await Task.yield()
            _ = task
        }
    }

    private func register(peerID: UUID, tcp: NWConnection, session: URLSession, ws: URLSessionWebSocketTask) -> Bool {
        guard !stopped else { return false }
        let task = Task<Void, Never> {}
        activePeers[peerID] = ActivePeer(tcp: tcp, session: session, ws: ws, task: task)
        return true
    }

    private func removePeer(_ peerID: UUID) {
        if let peer = activePeers.removeValue(forKey: peerID) {
            peer.cancel()
        }
        if activePeers.isEmpty && !stopped {
            resetIdleShutdown(timeout: .seconds(30))
        }
    }

    private func resetIdleShutdown(timeout: Duration) {
        idleShutdownTask?.cancel()
        idleShutdownTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self else { return }
            await self.shutdownIfIdle()
        }
    }

    private func shutdownIfIdle() {
        if activePeers.isEmpty {
            stop()
        }
    }

    private static func pumpTCPToWS(tcp: NWConnection, ws: URLSessionWebSocketTask) async {
        do {
            while !Task.isCancelled {
                let data: Data = try await withCheckedThrowingContinuation { continuation in
                    tcp.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let data, !data.isEmpty {
                            continuation.resume(returning: data)
                        } else if isComplete {
                            continuation.resume(returning: Data())
                        } else {
                            continuation.resume(returning: Data())
                        }
                    }
                }
                guard !data.isEmpty else { break }
                try await ws.send(.data(data))
            }
        } catch {}
    }

    private static func pumpWSToTCP(ws: URLSessionWebSocketTask, tcp: NWConnection) async {
        do {
            while !Task.isCancelled {
                let message = try await ws.receive()
                let data: Data
                switch message {
                case .data(let payload): data = payload
                case .string(let text): data = Data(text.utf8)
                @unknown default: continue
                }
                guard !data.isEmpty else { continue }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    tcp.send(content: data, completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    })
                }
            }
        } catch {}
    }

    /// Deterministically maps `hostID` into an ephemeral port range (`51000...58999`)
    /// so macOS Keychain can reuse saved Screen Sharing credentials across launches.
    private static func preferredLocalPort(for hostID: String) -> UInt16 {
        var hash: UInt64 = 14695981039346656037
        for byte in hostID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return UInt16(51000 + (hash % 8000))
    }
}
