#if os(macOS)
import Foundation
import Network
import TentacleKit

/// TLS stays end-to-end in HostClient. The SSH forward binds a private Unix socket,
/// avoiding races over a preselected TCP port and exposing only a loopback listener.
actor SSHBridge {
    private var child: SSHProcess?
    private var listener: NWListener?
    private var endpoint: URL?
    private var startup: Task<URL, Error>?
    private var monitor: Task<Void, Never>?
    private var peers: [UUID: (NWConnection, NWConnection, Task<Void, Never>)] = [:]

    func start(configuration: SSHHostConfiguration, remotePort: Int, configurationFile: String? = nil) async throws -> URL {
        try configuration.validate()
        guard (1...65535).contains(remotePort) else { throw ServiceError(L10n.string(.errorSSHInvalidRemotePort)) }
        if let endpoint, child?.process.isRunning == true { return endpoint }
        if let startup { return try await startup.value }
        clear()
        let task = Task { try await self.listen(configuration: configuration, remotePort: remotePort, configurationFile: configurationFile) }
        startup = task
        defer { startup = nil }
        do { return try await task.value }
        catch { clear(); throw error }
    }
    private func listen(configuration: SSHHostConfiguration, remotePort: Int, configurationFile: String?) async throws -> URL {
        try Task.checkCancellation()
        let directory = URL(fileURLWithPath: "/tmp/tssh-" + UUID().uuidString)
        let socket = directory.appendingPathComponent("s").path
        let arguments = configuration.arguments(configurationFile: configurationFile) + [
            "-N", "-n", "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindMask=0177",
            "-L", "\(socket):127.0.0.1:\(remotePort)", configuration.destination
        ]
        let child = try SSHProcess(arguments: arguments, directory: directory)
        self.child = child
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: socket) {
            try Task.checkCancellation()
            guard child.process.isRunning else { throw child.failure() }
            try child.checkOutputLimit()
            guard ContinuousClock.now < deadline else { throw ServiceError(L10n.string(.errorSSHTunnelTimeout)) }
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, socket: socket) }
        }
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    if let port = listener.port { continuation.resume(returning: port) }
                    else { continuation.resume(throwing: ServiceError(L10n.string(.errorSSHLocalPortUnavailable))) }
                case .failed(let error): listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                case .cancelled: listener.stateUpdateHandler = nil; continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "cn.charsdavy.tentacle.ssh"))
        }
        try Task.checkCancellation()
        let endpoint = URL(string: "https://127.0.0.1:\(port.rawValue)")!
        self.endpoint = endpoint
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard await self?.checkChild() == true else { return }
            }
        }
        return endpoint
    }
    private func checkChild() -> Bool {
        guard let child, child.process.isRunning, (try? child.checkOutputLimit()) != nil else { clear(); return false }
        return true
    }
    private func accept(_ local: NWConnection, socket: String) {
        guard listener != nil, child?.process.isRunning == true, peers.count < 32 else { local.cancel(); return }
        let remote = NWConnection(to: .unix(path: socket), using: .tcp)
        let id = UUID(), queue = DispatchQueue(label: "cn.charsdavy.tentacle.ssh.\(UUID())")
        local.start(queue: queue); remote.start(queue: queue)
        let task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await Self.pump(local, remote) }
                group.addTask { await Self.pump(remote, local) }
                await group.next(); group.cancelAll()
                local.cancel(); remote.cancel()
            }
            await self?.remove(id)
        }
        peers[id] = (local, remote, task)
    }
    private static func pump(_ source: NWConnection, _ target: NWConnection) async {
        do {
            while !Task.isCancelled {
                let data: Data = try await withCheckedThrowingContinuation { continuation in
                    source.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, complete, error in
                        if let error { continuation.resume(throwing: error) }
                        else if let data, !data.isEmpty { continuation.resume(returning: data) }
                        else if complete { continuation.resume(returning: Data()) }
                        else { continuation.resume(throwing: ServiceError(L10n.string(.errorSSHTunnelNoData))) }
                    }
                }
                guard !data.isEmpty else { break }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    target.send(content: data, completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                    })
                }
            }
        } catch { }
        source.cancel(); target.cancel()
    }
    private func remove(_ id: UUID) { peers.removeValue(forKey: id) }
    private func clear() {
        monitor?.cancel(); monitor = nil
        listener?.cancel(); listener = nil; endpoint = nil
        for (local, remote, task) in peers.values { task.cancel(); local.cancel(); remote.cancel() }
        peers.removeAll(); child?.stop(); child = nil
    }
    func stop() { startup?.cancel(); clear() }
}
#endif
