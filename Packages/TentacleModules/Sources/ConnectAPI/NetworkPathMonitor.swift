import Foundation
import Network
import Observation
import OSLog

/// Represents a normalized snapshot of the active system network path.
public struct NetworkPathSnapshot: Equatable, Sendable {
    public let isSatisfied: Bool
    /// Sorted list of available interface descriptors (type + interface name, e.g. "wifi:en0", "cellular:pdp_ip0").
    public let interfaces: [String]
    public let isExpensive: Bool
    public let isConstrained: Bool
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool

    public init(
        isSatisfied: Bool,
        interfaces: [String] = [],
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        supportsIPv4: Bool = true,
        supportsIPv6: Bool = false
    ) {
        self.isSatisfied = isSatisfied
        self.interfaces = interfaces
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }

    init(path: NWPath) {
        self.isSatisfied = path.status == .satisfied
        self.interfaces = path.availableInterfaces
            .map { "\(Self.label(for: $0.type)):\($0.name)" }
            .sorted()
        self.isExpensive = path.isExpensive
        self.isConstrained = path.isConstrained
        self.supportsIPv4 = path.supportsIPv4
        self.supportsIPv6 = path.supportsIPv6
    }

    /// Whether transitioning from `previous` to `self` likely invalidated existing sockets or routes
    /// (for example Wi-Fi <-> Cellular, interface switch, or offline -> online recovery).
    public func requiresConnectionRecovery(from previous: NetworkPathSnapshot) -> Bool {
        guard isSatisfied else { return false }
        if !previous.isSatisfied { return true }
        if interfaces != previous.interfaces { return true }
        if isExpensive != previous.isExpensive { return true }
        if supportsIPv4 != previous.supportsIPv4 || supportsIPv6 != previous.supportsIPv6 { return true }
        return false
    }

    private static func label(for type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: "wifi"
        case .cellular: "cellular"
        case .wiredEthernet: "wired"
        case .loopback: "loopback"
        case .other: "other"
        @unknown default: "unknown"
        }
    }
}

/// Observes system network path transitions (`NWPathMonitor`) and publishes coalesced change events
/// so HTTP pools, WebSockets, and the embedded Tailscale node recover immediately on Wi-Fi <-> 5G
/// switches and offline -> online transitions.
@MainActor
@Observable
public final class NetworkPathMonitor {
    public static let shared = NetworkPathMonitor()

    public static let pathDidChangeNotification = Notification.Name("com.tentacle.networkPathDidChange")
    public static let isOnlineUserInfoKey = "isOnline"
    public static let generationUserInfoKey = "generation"
    public static let requiresRecoveryUserInfoKey = "requiresRecovery"

    public private(set) var isOnline: Bool = true
    public private(set) var isExpensive: Bool = false
    public private(set) var currentSnapshot: NetworkPathSnapshot?
    /// Incremented every time the active network path meaningfully changes after initial startup.
    public private(set) var generation: UInt64 = 0

    private let logger = Logger(subsystem: "com.tentacle", category: "network")
    private let queue = DispatchQueue(label: "com.tentacle.network-path-monitor", qos: .utility)
    private var monitor: NWPathMonitor?
    private var started = false
    private var pendingDebounceTask: Task<Void, Never>?

    public init() {}

    public func start() {
        guard !started else { return }
        started = true
        let nwMonitor = NWPathMonitor()
        nwMonitor.pathUpdateHandler = { [weak self] path in
            let snapshot = NetworkPathSnapshot(path: path)
            Task { @MainActor [weak self] in
                self?.scheduleUpdate(snapshot)
            }
        }
        monitor = nwMonitor
        nwMonitor.start(queue: queue)
    }

    public func stop() {
        pendingDebounceTask?.cancel()
        pendingDebounceTask = nil
        monitor?.cancel()
        monitor = nil
        started = false
    }

    /// Immediately apply a path snapshot (also used directly by unit tests).
    public func applySnapshot(_ snapshot: NetworkPathSnapshot) {
        let previous = currentSnapshot
        currentSnapshot = snapshot
        isOnline = snapshot.isSatisfied
        isExpensive = snapshot.isExpensive

        // Initial snapshot establishes the baseline without triggering spurious reconnects.
        guard let previous else { return }
        guard previous != snapshot else { return }

        let requiresRecovery = snapshot.requiresConnectionRecovery(from: previous)
        if requiresRecovery || (previous.isSatisfied && !snapshot.isSatisfied) {
            generation &+= 1
            logger.info("Network path changed (online=\(snapshot.isSatisfied), expensive=\(snapshot.isExpensive), recovery=\(requiresRecovery), gen=\(self.generation))")
            NotificationCenter.default.post(
                name: Self.pathDidChangeNotification,
                object: self,
                userInfo: [
                    Self.isOnlineUserInfoKey: snapshot.isSatisfied,
                    Self.generationUserInfoKey: generation,
                    Self.requiresRecoveryUserInfoKey: requiresRecovery,
                ]
            )
        }
    }

    private func scheduleUpdate(_ snapshot: NetworkPathSnapshot) {
        if currentSnapshot == nil {
            applySnapshot(snapshot)
            return
        }
        // Coalesce rapid interface flaps (e.g. Wi-Fi drop followed 100ms later by 5G up)
        // while reacting promptly when connectivity is restored.
        pendingDebounceTask?.cancel()
        let delay: Duration = snapshot.isSatisfied ? .milliseconds(250) : .milliseconds(450)
        pendingDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            self?.applySnapshot(snapshot)
        }
    }
}
