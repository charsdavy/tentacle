import Foundation
import Observation
import OSLog
import TentacleKit
#if canImport(UIKit)
import UIKit
#endif
#if canImport(TailscaleKit)
import TailscaleKit
#endif

/// SOCKS5 loopback proxy endpoint exposed by an embedded `TailscaleKit` node.
public struct TailscaleProxyEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let username: String
    public let password: String

    public init(host: String, port: UInt16, username: String, password: String) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }
}

/// Loopback SOCKS5 + LocalAPI bridge published by an external embedded Tailscale host process
/// (used on macOS to share `tentacle-host`'s single `tsnet.Server` node for both inbound and outbound).
public struct TailscaleLoopbackBridge: Equatable, Sendable {
    public let generation: UInt64
    public let proxy: TailscaleProxyEndpoint
    public let localAPIKey: String

    public init(generation: UInt64, proxy: TailscaleProxyEndpoint, localAPIKey: String) {
        self.generation = generation
        self.proxy = proxy
        self.localAPIKey = localAPIKey
    }
}

/// Optional external backend delegating client Tailscale lifecycle & discovery to `tentacle-host` on macOS.
public struct ExternalTailscaleBackend: Sendable {
    public let isEnabled: @Sendable () async -> Bool
    public let setEnabled: @Sendable (Bool) async throws -> Void
    public let signOut: @Sendable () async throws -> Void
    public let ensureBridge: @Sendable (_ startHostIfNeeded: Bool) async throws -> TailscaleLoopbackBridge?
    public let currentBridge: @Sendable () async -> TailscaleLoopbackBridge?
    public let isHostUserStopped: @Sendable () async -> Bool
    public let fetchStatusData: (@Sendable (TailscaleLoopbackBridge) async throws -> Data)?

    public init(
        isEnabled: @escaping @Sendable () async -> Bool,
        setEnabled: @escaping @Sendable (Bool) async throws -> Void,
        signOut: @escaping @Sendable () async throws -> Void,
        ensureBridge: @escaping @Sendable (_ startHostIfNeeded: Bool) async throws -> TailscaleLoopbackBridge?,
        currentBridge: @escaping @Sendable () async -> TailscaleLoopbackBridge?,
        isHostUserStopped: @escaping @Sendable () async -> Bool = { false },
        fetchStatusData: (@Sendable (TailscaleLoopbackBridge) async throws -> Data)? = nil
    ) {
        self.isEnabled = isEnabled
        self.setEnabled = setEnabled
        self.signOut = signOut
        self.ensureBridge = ensureBridge
        self.currentBridge = currentBridge
        self.isHostUserStopped = isHostUserStopped
        self.fetchStatusData = fetchStatusData
    }
}

/// A Tentacle Host device discovered on the same Tailscale account.
public struct TailscalePeerDevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let hostName: String
    public let displayName: String
    public let ipv4: String?
    public let dnsName: String?
    public let os: String
    public let online: Bool
    public let active: Bool

    public init(
        id: String,
        hostName: String,
        displayName: String? = nil,
        ipv4: String?,
        dnsName: String?,
        os: String,
        online: Bool,
        active: Bool = false
    ) {
        self.id = id
        self.hostName = hostName
        self.displayName = displayName ?? Self.friendlyName(hostName: hostName, dnsName: dnsName)
        self.ipv4 = ipv4
        self.dnsName = dnsName
        self.os = os
        self.online = online
        self.active = active
    }

    public func preferredURL(port: Int = 8443) -> URL? {
        if let ipv4, !ipv4.isEmpty, let url = URL(string: "https://\(ipv4):\(port)") {
            return url
        }
        if let dnsName, !dnsName.isEmpty, let url = URL(string: "https://\(dnsName):\(port)") {
            return url
        }
        return nil
    }

    /// Displayable IP address (or fallback host address) for this controlled Tailscale peer.
    public func displayAddress(fallbackConnection: HostConnection? = nil) -> String? {
        if let ip = ipv4?.trimmingCharacters(in: .whitespacesAndNewlines), !ip.isEmpty {
            return ip
        }
        if let host = fallbackConnection?.remoteHostAddress {
            return host
        }
        if let dns = dnsName?.trimmingCharacters(in: .whitespacesAndNewlines), !dns.isEmpty {
            return dns
        }
        return nil
    }

    public func matches(connection: HostConnection) -> Bool {
        if let savedNodeID = connection.tailscaleNodeID, !savedNodeID.isEmpty {
            return savedNodeID == id
        }
        guard let host = connection.baseURL.host?.lowercased() else { return false }
        if let ipv4, !ipv4.isEmpty, host == ipv4.lowercased() { return true }
        if let dnsName, !dnsName.isEmpty, host == dnsName.lowercased() { return true }
        return false
    }

    public static func friendlyName(hostName: String, dnsName: String?) -> String {
        let trimmedHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let dnsLabel = dnsName?.split(separator: ".").first.map(String.init) ?? ""
        let base = !trimmedHost.isEmpty ? trimmedHost : dnsLabel
        let lower = base.lowercased()
        let stripped: String
        if lower.hasPrefix("tentacle-host-") {
            stripped = String(base.dropFirst("tentacle-host-".count))
        } else if lower == "tentacle-host" {
            stripped = "Mac"
        } else {
            stripped = base
        }
        let clean = stripped.trimmingCharacters(in: CharacterSet(charactersIn: "- "))
        return clean.isEmpty ? (base.isEmpty ? "Mac" : base) : clean
    }
}

/// Parsed snapshot of Tailscale `ipnstate.Status` JSON.
public struct ParsedTailscaleStatus: Equatable, Sendable {
    public let state: EmbeddedTailscaleState
    public let selfNodeID: String?
    public let accountLoginName: String?
    public let peers: [TailscalePeerDevice]
}

/// Lifecycle state of the client-side embedded Tailscale node.
public enum EmbeddedTailscaleState: Equatable, Sendable {
    case disabled
    case starting
    case needsLogin(authURL: URL?)
    case running(ipv4: String?, dnsName: String?, tailnet: String?)
    case failed(String)
}

@MainActor
final class TailscaleTransitionCoordinator {
    private var transitionTask: Task<Void, Never>?
    private var transitionID: UUID?
    private var inFlightRecoveryTask: Task<Void, Never>?
    private var inFlightRecoveryID: UUID?

    var hasInFlightRecovery: Bool { inFlightRecoveryTask != nil }
    var hasTransition: Bool { transitionTask != nil }

    @discardableResult
    func startTransition(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.transitionID == id {
                    self.transitionTask = nil
                    self.transitionID = nil
                }
            }
            await work()
        }
        transitionID = id
        transitionTask = task
        return task
    }

    func runCoalescedRecovery(_ work: @escaping @MainActor () async -> Void) async {
        if let existing = inFlightRecoveryTask {
            await existing.value
            return
        }
        let previousTransition = transitionTask
        let id = UUID()
        let recovery = Task { @MainActor [weak self] in
            defer {
                if let self {
                    if self.inFlightRecoveryID == id {
                        self.inFlightRecoveryTask = nil
                        self.inFlightRecoveryID = nil
                    }
                    if self.transitionID == id {
                        self.transitionTask = nil
                        self.transitionID = nil
                    }
                }
            }
            if let previousTransition {
                await previousTransition.value
            }
            guard !Task.isCancelled else { return }
            await work()
        }
        inFlightRecoveryID = id
        inFlightRecoveryTask = recovery
        transitionID = id
        transitionTask = recovery
        await recovery.value
    }

    func waitForPending() async {
        if let existing = inFlightRecoveryTask {
            await existing.value
        } else if let pending = transitionTask {
            await pending.value
        }
    }

    func cancelAll() {
        inFlightRecoveryTask?.cancel()
        inFlightRecoveryTask = nil
        inFlightRecoveryID = nil
        transitionTask?.cancel()
        transitionTask = nil
        transitionID = nil
    }
}

/// Manages an optional in-process userspace Tailscale node (`TailscaleKit`) on iOS and macOS clients.
///
/// When enabled, `HostClient` automatically routes Tailscale targets (`100.64.0.0/10` and `*.ts.net`)
/// through this node without requiring the user to install the Tailscale app or occupy the system VPN slot.
@MainActor
@Observable
public final class EmbeddedTailscaleManager {
    public static let shared = EmbeddedTailscaleManager()
    private static let enabledKey = "tentacle.embedded_tailscale.enabled"
    /// Notification posted on the main actor whenever the embedded Tailscale node enters `.running`
    /// (including after a foreground or network-change recycle).
    public static let didBecomeRunningNotification = Notification.Name("com.tentacle.tailscaleDidBecomeRunning")
    public static let proxyGenerationUserInfoKey = "proxyGeneration"
    /// On iOS, background intervals longer than this threshold typically result in OS suspension
    /// and expired carrier NAT / DERP / WireGuard sockets even if the local loopback socket still responds.
    public nonisolated static let iosBackgroundRecycleThreshold: TimeInterval = 12
    private static let transportFailureRecycleCooldown: TimeInterval = 15
    private static let networkChangeRecycleCooldown: TimeInterval = 4

    private nonisolated(unsafe) static var hasConfiguredExternalBackend = false
    private nonisolated static let externalAvailabilityLock = NSLock()

    public nonisolated static var isAvailable: Bool {
        externalAvailabilityLock.lock()
        let external = hasConfiguredExternalBackend
        externalAvailabilityLock.unlock()
        if external { return true }
        #if canImport(TailscaleKit)
        return true
        #else
        return false
        #endif
    }

    public var isUsingExternalBackend: Bool { externalBackend != nil }

    public private(set) var enabled: Bool
    public private(set) var state: EmbeddedTailscaleState = .disabled
    public private(set) var busy = false
    public private(set) var peers: [TailscalePeerDevice] = []
    public private(set) var accountLoginName: String?
    public private(set) var selfNodeID: String?
    /// Monotonically increases each time a fresh Tailscale loopback instance becomes `.running`.
    public private(set) var proxyGeneration: UInt64 = 0

    private let logger = Logger(subsystem: "com.tentacle", category: "tailscale")
    private var monitorTask: Task<Void, Never>?
    private let transitions = TailscaleTransitionCoordinator()
    private var externalBackend: ExternalTailscaleBackend?
    private var activeExternalBridge: TailscaleLoopbackBridge?
    private var announcedExternalBridge: TailscaleLoopbackBridge?
    private var externalStartTimestamp: Date?

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    public var loginURL: URL? {
        if case .needsLogin(let url) = state { return url }
        return nil
    }

    public var statusText: String {
        if externalBackend == nil && !Self.isAvailable {
            return L10n.string(.clientTailscaleUnavailable)
        }
        switch state {
        case .disabled:
            return L10n.string(.clientTailscaleStatusOff)
        case .starting:
            return L10n.string(.clientTailscaleStatusStarting)
        case .needsLogin(let authURL):
            return authURL == nil
                ? L10n.string(.clientTailscaleStatusStarting)
                : L10n.string(.clientTailscaleStatusNeedsLogin)
        case .running(let ipv4, let dnsName, _):
            if let ipv4, !ipv4.isEmpty {
                return L10n.string(.clientTailscaleStatusRunningIP, ipv4)
            }
            if let dnsName, !dnsName.isEmpty {
                return L10n.string(.clientTailscaleStatusRunningIP, dnsName)
            }
            return L10n.string(.clientTailscaleStatusRunning)
        case .failed(let message):
            return L10n.string(.clientTailscaleStatusFailed, message)
        }
    }

    #if canImport(TailscaleKit)
    private var node: TailscaleNode?
    private var nodeInstanceID: UUID?
    private var announcedRunningInstanceID: UUID?
    private var networkObserver: NSObjectProtocol?
    private var loginRequested = false
    private var isStartingNode = false
    private var backgroundedAt: Date?
    private var backgroundNetworkGeneration: UInt64?
    private var lastRecycleAt: Date?
    private var consecutiveTransportFailures = 0
    private var startTimestamp: Date?
    #endif

    private init() {
        enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if !Self.isAvailable {
            enabled = false
        }
        #if canImport(TailscaleKit)
        observeNetworkPathChanges()
        #endif
    }

    /// Designated initializer for isolated unit tests using a mock external backend.
    internal init(externalBackend: ExternalTailscaleBackend) {
        self.enabled = false
        self.externalBackend = externalBackend
    }

    /// Configures macOS to delegate Tailscale to `tentacle-host`'s single unified `tsnet.Server`.
    public func configureExternalBackend(_ backend: ExternalTailscaleBackend) {
        Self.externalAvailabilityLock.lock()
        Self.hasConfiguredExternalBackend = true
        Self.externalAvailabilityLock.unlock()
        externalBackend = backend
        // External backend owns persisted enabled state (tailscale-settings.json).
        enabled = false
        state = .disabled
        peers = []
        accountLoginName = nil
        selfNodeID = nil
        activeExternalBridge = nil
        announcedExternalBridge = nil
    }

    public func restoreIfEnabled() {
        NetworkPathMonitor.shared.start()
        if externalBackend != nil {
            guard !transitions.hasTransition else { return }
            transitions.startTransition { [weak self] in
                await self?.syncFromExternalBackend(startHostIfNeeded: true)
            }
            return
        }
        #if canImport(TailscaleKit)
        guard enabled, !isStartingNode, node == nil, !transitions.hasTransition else { return }
        if case .disabled = state {
            transitions.startTransition { [weak self] in
                await self?.startNode(waitForRunning: false)
            }
        }
        #endif
    }

    /// Synchronizes state with the external host Tailscale backend (e.g. after Host settings change).
    public func syncFromExternalBackend(startHostIfNeeded: Bool = false) async {
        guard let backend = externalBackend else { return }
        let shouldEnable = await backend.isEnabled()
        if !shouldEnable {
            stopExternalMonitor()
            enabled = false
            state = .disabled
            peers = []
            accountLoginName = nil
            selfNodeID = nil
            return
        }
        enabled = true
        if activeExternalBridge == nil || {
            switch state {
            case .disabled, .failed: return true
            default: return false
            }
        }() {
            await attachExternalBridge(backend: backend, startHostIfNeeded: startHostIfNeeded, waitForRunning: false)
        } else {
            await pollExternalOnce(backend: backend)
            ensureExternalMonitor(backend: backend)
        }
    }

    public func setEnabled(_ shouldEnable: Bool) async {
        guard !busy else { return }
        NetworkPathMonitor.shared.start()
        if let backend = externalBackend {
            busy = true
            defer { busy = false }
            if shouldEnable {
                enabled = true
                state = .starting
                externalStartTimestamp = Date()
                do {
                    try await backend.setEnabled(true)
                } catch {
                    enabled = await backend.isEnabled()
                    state = .failed(error.localizedDescription)
                    return
                }
                let task = transitions.startTransition { [weak self] in
                    await self?.attachExternalBridge(backend: backend, startHostIfNeeded: true, waitForRunning: false)
                }
                await task.value
            } else {
                transitions.cancelAll()
                stopExternalMonitor()
                do {
                    try await backend.setEnabled(false)
                } catch {
                    state = .failed(error.localizedDescription)
                    return
                }
                enabled = false
                state = .disabled
                peers = []
                accountLoginName = nil
                selfNodeID = nil
            }
            return
        }
        #if canImport(TailscaleKit)
        busy = true
        defer { busy = false }
        enabled = shouldEnable
        UserDefaults.standard.set(shouldEnable, forKey: Self.enabledKey)
        if shouldEnable {
            let task = transitions.startTransition { [weak self] in
                await self?.startNode(waitForRunning: false)
            }
            await task.value
        } else {
            transitions.cancelAll()
            await stopNode()
            state = .disabled
            peers = []
            accountLoginName = nil
            selfNodeID = nil
            consecutiveTransportFailures = 0
        }
        #else
        enabled = false
        state = .failed(L10n.string(.clientTailscaleUnavailable))
        #endif
    }

    public func handleDidEnterBackground() {
        guard externalBackend == nil else { return }
        #if canImport(TailscaleKit)
        if backgroundedAt == nil {
            backgroundedAt = Date()
            backgroundNetworkGeneration = NetworkPathMonitor.shared.generation
        }
        #endif
    }

    /// Pure policy helper deciding whether the embedded Tailscale node should be recycled on foreground resume.
    /// When `probeHealthy` is true (a fast live probe succeeded after resuming), recycling is skipped even past
    /// the 12s background threshold to avoid unnecessary reconnect latency.
    public nonisolated static func shouldRecycleOnForegroundResume(
        isIOS: Bool,
        wasBackgrounded: Bool,
        backgroundDuration: TimeInterval,
        networkChanged: Bool,
        loopbackHealthy: Bool,
        state: EmbeddedTailscaleState,
        probeHealthy: Bool = false
    ) -> Bool {
        if case .failed = state { return true }
        guard wasBackgrounded else { return false }
        if !loopbackHealthy { return true }
        if isIOS && networkChanged { return true }
        if isIOS && backgroundDuration >= iosBackgroundRecycleThreshold {
            return !probeHealthy
        }
        return false
    }

    public func handleForegroundResume() async {
        NetworkPathMonitor.shared.start()
        if externalBackend != nil {
            await syncFromExternalBackend(startHostIfNeeded: false)
            return
        }
        guard enabled, Self.isAvailable else { return }
        #if canImport(TailscaleKit)
        if transitions.hasInFlightRecovery {
            await transitions.waitForPending()
            return
        }
        let enteredBackgroundAt = backgroundedAt
        let bgNetGen = backgroundNetworkGeneration
        backgroundedAt = nil
        backgroundNetworkGeneration = nil

        await transitions.runCoalescedRecovery { [weak self] in
            guard let self, self.enabled else { return }
            guard let node = self.node else {
                await self.startNode(waitForRunning: true)
                return
            }
            let wasBackgrounded = enteredBackgroundAt != nil
            let bgDuration = enteredBackgroundAt.map { Date().timeIntervalSince($0) } ?? 0
            let networkChanged = bgNetGen != nil && bgNetGen != NetworkPathMonitor.shared.generation
            let loopbackHealthy = wasBackgrounded ? await self.isLoopbackHealthy(node: node) : true
            #if os(iOS)
            let isIOS = true
            #else
            let isIOS = false
            #endif
            var probeHealthy = false
            if isIOS && wasBackgrounded && !networkChanged && loopbackHealthy && bgDuration >= Self.iosBackgroundRecycleThreshold {
                // Fast probe before tearing down the embedded TailscaleNode: if the daemon
                // status refreshes cleanly within a short window, skip expensive full recycle.
                await self.pollOnce(node: node)
                if case .running = self.state {
                    probeHealthy = await self.isLoopbackHealthy(node: node)
                }
            }
            if Self.shouldRecycleOnForegroundResume(
                isIOS: isIOS,
                wasBackgrounded: wasBackgrounded,
                backgroundDuration: bgDuration,
                networkChanged: networkChanged,
                loopbackHealthy: loopbackHealthy,
                state: self.state,
                probeHealthy: probeHealthy
            ) {
                await self.recycleNode(reason: networkChanged ? "bg_network_change" : "bg_resume")
            } else {
                await self.pollOnce(node: node)
                if case .starting = self.state {
                    await self.waitForRunning(node: node, timeout: .seconds(10))
                }
            }
        }
        #endif
    }

    public func refreshPeers() async {
        if externalBackend != nil {
            await transitions.waitForPending()
            await syncFromExternalBackend(startHostIfNeeded: false)
            return
        }
        guard enabled, Self.isAvailable else { return }
        #if canImport(TailscaleKit)
        await transitions.waitForPending()
        guard enabled else { return }
        guard let node else {
            await startNode(waitForRunning: false)
            return
        }
        await pollOnce(node: node)
        #endif
    }

    /// Record a successful request or terminal handshake over a Tailscale address.
    public func reportTransportSuccess(for url: URL) {
        #if canImport(TailscaleKit)
        guard HostEndpoints.isTailscaleAddress(url) else { return }
        consecutiveTransportFailures = 0
        #endif
    }

    /// Report a network/timeout failure on a Tailscale-routed request so a wedged userspace
    /// DERP/WireGuard tunnel or reclaimed loopback proxy self-heals promptly.
    public func reportTransportFailure(for url: URL, timedOut: Bool = false) async {
        if externalBackend != nil {
            guard enabled, HostEndpoints.isTailscaleAddress(url) else { return }
            await syncFromExternalBackend(startHostIfNeeded: false)
            return
        }
        guard enabled, Self.isAvailable, HostEndpoints.isTailscaleAddress(url) else { return }
        #if canImport(TailscaleKit)
        guard backgroundedAt == nil else { return }
        guard NetworkPathMonitor.shared.isOnline else { return }
        if transitions.hasInFlightRecovery {
            await transitions.waitForPending()
            return
        }
        consecutiveTransportFailures += 1
        let now = Date()
        let cooldownElapsed = lastRecycleAt.map { now.timeIntervalSince($0) >= Self.transportFailureRecycleCooldown } ?? true

        let needsRecycle: Bool
        if node == nil {
            needsRecycle = true
        } else if case .failed = state {
            needsRecycle = true
        } else if let active = node, !(await isLoopbackHealthy(node: active)) {
            needsRecycle = true
        } else if (timedOut || consecutiveTransportFailures >= 2) && cooldownElapsed {
            needsRecycle = true
        } else {
            needsRecycle = false
        }
        guard needsRecycle else { return }
        guard enabled, backgroundedAt == nil else { return }

        await transitions.runCoalescedRecovery { [weak self] in
            guard let self, self.enabled else { return }
            await self.recycleNode(reason: timedOut ? "transport_timeout" : "transport_failure")
        }
        #endif
    }

    public func signOut() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if let backend = externalBackend {
            transitions.cancelAll()
            stopExternalMonitor()
            try? await backend.signOut()
            if let dir = try? stateDirectoryURL(createIfNeeded: false) {
                try? FileManager.default.removeItem(at: dir)
            }
            enabled = false
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            state = .disabled
            peers = []
            accountLoginName = nil
            selfNodeID = nil
            return
        }
        #if canImport(TailscaleKit)
        monitorTask?.cancel()
        monitorTask = nil
        transitions.cancelAll()
        if let active = node {
            await requestLogout(node: active)
            await Task.detached { try? await active.close() }.value
            node = nil
            nodeInstanceID = nil
            announcedRunningInstanceID = nil
        }
        loginRequested = false
        consecutiveTransportFailures = 0
        #endif
        if let dir = try? stateDirectoryURL(createIfNeeded: false) {
            try? FileManager.default.removeItem(at: dir)
        }
        enabled = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        state = .disabled
        peers = []
        accountLoginName = nil
        selfNodeID = nil
    }

    /// Resolve saved addresses against the current same-account peer list.
    /// Keep the original request path, port, credentials and certificate pin.
    func routedURL(_ url: URL, nodeID: String) throws -> URL {
        guard isRunning, !nodeID.isEmpty, HostEndpoints.isTailscaleAddress(url) else { return url }
        guard let peer = peers.first(where: { $0.id == nodeID }),
              let host = peer.preferredURL()?.host, HostEndpoints.isTailscaleHost(host) else {
            // A different node may have taken the old address.
            throw ServiceError(L10n.string(.errorTailscalePeerUnavailable), retryable: true)
        }
        if url.host == host || url.host?.lowercased() == peer.dnsName?.lowercased() { return url }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.host = host
        guard let resolved = parts?.url else { throw URLError(.badURL) }
        return resolved
    }

    public func activeLoopbackProxy() async throws -> TailscaleProxyEndpoint? {
        if let backend = externalBackend {
            await transitions.waitForPending()
            try Task.checkCancellation()
            if !enabled {
                let backendEnabled = await backend.isEnabled()
                guard backendEnabled else { return nil }
                enabled = true
            }

            if activeExternalBridge == nil || {
                if case .failed = state { return true }
                return false
            }() {
                let stopped = await backend.isHostUserStopped()
                if stopped {
                    throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: false)
                }
                await attachExternalBridge(backend: backend, startHostIfNeeded: true, waitForRunning: true)
            } else if let latest = await backend.currentBridge(), latest != activeExternalBridge {
                activeExternalBridge = latest
                announcedExternalBridge = nil
                await pollExternalOnce(backend: backend)
            }
            try Task.checkCancellation()

            if case .starting = state {
                await waitForExternalRunning(backend: backend, timeout: .seconds(15))
            }
            try Task.checkCancellation()

            switch state {
            case .needsLogin:
                throw ServiceError(L10n.string(.clientTailscaleStatusNeedsLogin), retryable: false)
            case .running:
                break
            case .failed(let message):
                throw ServiceError(message.isEmpty ? L10n.string(.errorTailscaleNotReady) : message, retryable: true)
            case .starting, .disabled:
                throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
            }

            if let latest = await backend.currentBridge() {
                if latest != activeExternalBridge {
                    activeExternalBridge = latest
                }
                return latest.proxy
            }
            guard let activeExternalBridge else {
                throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
            }
            return activeExternalBridge.proxy
        }
        guard enabled, Self.isAvailable else { return nil }
        #if canImport(TailscaleKit)
        await transitions.waitForPending()
        try Task.checkCancellation()
        guard enabled else { return nil }

        if node == nil || {
            if case .failed = state { return true }
            return false
        }() {
            await startNode(waitForRunning: true)
        }
        try Task.checkCancellation()

        // Wait for the node to complete its control plane sync on high-latency public networks.
        if let active = node, case .starting = state {
            await waitForRunning(node: active, timeout: .seconds(15))
        }
        try Task.checkCancellation()

        switch state {
        case .needsLogin:
            throw ServiceError(L10n.string(.clientTailscaleStatusNeedsLogin), retryable: false)
        case .running:
            break
        case .failed(let message):
            throw ServiceError(message.isEmpty ? L10n.string(.errorTailscaleNotReady) : message, retryable: true)
        case .starting, .disabled:
            throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
        }

        guard let node else {
            throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
        }
        let config: TailscaleNode.LoopbackConfig
        do {
            config = try await node.loopback()
        } catch {
            throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
        }
        guard let host = config.ip, let portInt = config.port, let port = UInt16(exactly: portInt) else {
            throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
        }
        return TailscaleProxyEndpoint(
            host: host,
            port: port,
            username: "tsnet",
            password: config.proxyCredential
        )
        #else
        return nil
        #endif
    }

    // MARK: - External Host Backend

    private func stopExternalMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
        activeExternalBridge = nil
        announcedExternalBridge = nil
        externalStartTimestamp = nil
    }

    private func ensureExternalMonitor(backend: ExternalTailscaleBackend) {
        guard monitorTask == nil else { return }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.externalBackend != nil, self.enabled else { return }
                let interval: Duration = self.isRunning ? .seconds(6) : .milliseconds(1000)
                do { try await Task.sleep(for: interval) } catch { return }
                await self.pollExternalOnce(backend: backend)
            }
        }
    }

    private func attachExternalBridge(
        backend: ExternalTailscaleBackend,
        startHostIfNeeded: Bool,
        waitForRunning shouldWait: Bool
    ) async {
        externalStartTimestamp = Date()
        if case .disabled = state {
            state = .starting
        }
        do {
            if let bridge = try await backend.ensureBridge(startHostIfNeeded) {
                guard enabled else { return }
                if activeExternalBridge != bridge {
                    activeExternalBridge = bridge
                    announcedExternalBridge = nil
                }
                await pollExternalOnce(backend: backend)
            } else {
                guard enabled else { return }
                if await backend.isHostUserStopped() {
                    state = .failed(L10n.string(.errorTailscaleNotReady))
                } else {
                    state = .starting
                }
            }
            if shouldWait, case .starting = state, enabled {
                await waitForExternalRunning(backend: backend, timeout: .seconds(12))
            }
            guard enabled else { return }
            ensureExternalMonitor(backend: backend)
        } catch {
            guard enabled else { return }
            state = .failed(error.localizedDescription)
        }
    }

    private func waitForExternalRunning(backend: ExternalTailscaleBackend, timeout: Duration) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            guard enabled else { return }
            await pollExternalOnce(backend: backend)
            if isRunning { return }
            if case .starting = state {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            } else {
                return
            }
        }
    }

    private func pollExternalOnce(backend: ExternalTailscaleBackend) async {
        guard enabled else { return }
        guard let bridge = await backend.currentBridge() else {
            let stillEnabled = await backend.isEnabled()
            if !stillEnabled {
                stopExternalMonitor()
                enabled = false
                state = .disabled
                peers = []
                accountLoginName = nil
                selfNodeID = nil
                return
            }
            activeExternalBridge = nil
            announcedExternalBridge = nil
            if await backend.isHostUserStopped() {
                state = .failed(L10n.string(.errorTailscaleNotReady))
                return
            }
            let elapsed = Date().timeIntervalSince(externalStartTimestamp ?? .distantPast)
            if elapsed < 12 {
                state = .starting
            } else {
                state = .failed(L10n.string(.errorTailscaleNotReady))
            }
            return
        }

        if activeExternalBridge != bridge {
            activeExternalBridge = bridge
            announcedExternalBridge = nil
        }

        do {
            let data: Data
            if let customFetch = backend.fetchStatusData {
                data = try await customFetch(bridge)
            } else {
                data = try await Self.fetchLocalAPIStatusData(bridge: bridge)
            }
            guard enabled else { return }
            let snapshot = try Self.parseStatusSnapshot(from: data)
            selfNodeID = snapshot.selfNodeID
            accountLoginName = snapshot.accountLoginName
            if peers != snapshot.peers {
                peers = snapshot.peers
            }
            let wasRunning = isRunning
            state = snapshot.state
            if case .running = snapshot.state {
                let isNewBridge = announcedExternalBridge != bridge
                if !wasRunning || isNewBridge {
                    announcedExternalBridge = bridge
                    proxyGeneration &+= 1
                    NotificationCenter.default.post(
                        name: Self.didBecomeRunningNotification,
                        object: self,
                        userInfo: [Self.proxyGenerationUserInfoKey: proxyGeneration]
                    )
                }
            }
        } catch {
            guard enabled else { return }
            // Host may have just restarted and rotated loopback port; re-check once on next tick.
            if let fresh = await backend.currentBridge(), fresh != bridge {
                activeExternalBridge = fresh
                announcedExternalBridge = nil
                return
            }
            if await backend.isHostUserStopped() {
                state = .failed(L10n.string(.errorTailscaleNotReady))
                return
            }
            let elapsed = Date().timeIntervalSince(externalStartTimestamp ?? .distantPast)
            if elapsed < 8 {
                state = .starting
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private nonisolated static func fetchLocalAPIStatusData(bridge: TailscaleLoopbackBridge) async throws -> Data {
        guard let url = URL(string: "http://\(bridge.proxy.host):\(bridge.proxy.port)/localapi/v0/status") else {
            throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let creds = Data("tsnet:\(bridge.localAPIKey)".utf8).base64EncodedString()
        request.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        request.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ServiceError(L10n.string(.errorTailscaleNotReady), retryable: true)
        }
        return data
    }

    // MARK: - Helpers

    public nonisolated static func sanitizeHostname(_ raw: String, prefix: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stripped = lower.hasSuffix(".local") ? String(lower.dropLast(".local".count)) : lower
        var out = ""
        var lastDash = false
        for ch in "\(prefix)-\(stripped)" {
            if (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") {
                out.append(ch)
                lastDash = false
            } else if ch == "-" || ch == "_" || ch == " " || ch == "." {
                if !out.isEmpty && !lastDash {
                    out.append("-")
                    lastDash = true
                }
            }
            if out.count >= 63 { break }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? prefix : trimmed
    }

    public nonisolated static func parseStatusSnapshot(from data: Data) throws -> ParsedTailscaleStatus {
        let parsed = try JSONDecoder().decode(IPNStatusPayload.self, from: data)
        let ipv4 = parsed.tailscaleIPs?.first { $0.contains(".") }
        let dnsName = parsed.selfNode?.dnsName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let tailnet = parsed.currentTailnet?.name
        let selfID = parsed.selfNode?.id
        let selfUserID = parsed.selfNode?.userID
        let loginName: String? = selfUserID.flatMap { uid in
            parsed.user?[String(uid)]?.loginName
        }

        let state: EmbeddedTailscaleState
        switch parsed.backendState {
        case "Running":
            state = .running(
                ipv4: ipv4,
                dnsName: (dnsName?.isEmpty == false) ? dnsName : nil,
                tailnet: (tailnet?.isEmpty == false) ? tailnet : nil
            )
        case "NeedsLogin", "NeedsMachineAuth":
            let authURL = parsed.authURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            state = .needsLogin(authURL: authURL)
        default:
            state = .starting
        }

        var discovered: [TailscalePeerDevice] = []
        if let selfUserID, selfUserID != 0, let peerMap = parsed.peer {
            for peer in peerMap.values {
                guard let peerID = peer.id, !peerID.isEmpty, peerID != selfID else { continue }
                guard peer.userID == selfUserID else { continue }
                if let tags = peer.tags, !tags.isEmpty { continue }

                let hostName = peer.hostName ?? ""
                let cleanDNS = peer.dnsName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let hostLower = hostName.lowercased()
                let dnsLabel = cleanDNS?.split(separator: ".").first?.lowercased() ?? ""
                let isTentacleHost = hostLower == "tentacle-host"
                    || hostLower.hasPrefix("tentacle-host-")
                    || dnsLabel == "tentacle-host"
                    || dnsLabel.hasPrefix("tentacle-host-")
                guard isTentacleHost else { continue }

                let peerIPv4 = peer.tailscaleIPs?.first { $0.contains(".") }
                guard (peerIPv4?.isEmpty == false) || (cleanDNS?.isEmpty == false) else { continue }

                discovered.append(TailscalePeerDevice(
                    id: peerID,
                    hostName: hostName,
                    ipv4: peerIPv4,
                    dnsName: (cleanDNS?.isEmpty == false) ? cleanDNS : nil,
                    os: peer.os ?? "macOS",
                    online: peer.online ?? false,
                    active: peer.active ?? false
                ))
            }
        }
        discovered.sort { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online && !rhs.online }
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        return ParsedTailscaleStatus(
            state: state,
            selfNodeID: (selfID?.isEmpty == false) ? selfID : nil,
            accountLoginName: (loginName?.isEmpty == false) ? loginName : nil,
            peers: discovered
        )
    }

    private func defaultClientHostname() -> String {
        #if os(iOS)
        return Self.sanitizeHostname(UIDevice.current.name, prefix: "tentacle-ios")
        #else
        return Self.sanitizeHostname(DevicePlatform.localComputerName, prefix: "tentacle-client")
        #endif
    }

    private func stateDirectoryURL(createIfNeeded: Bool) throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw ServiceError(L10n.string(.errorTailscaleStorageUnavailable))
        }
        var dir = appSupport.appending(path: "Tentacle/TailscaleClient", directoryHint: .isDirectory)
        if createIfNeeded {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    #if canImport(TailscaleKit)
    private func observeNetworkPathChanges() {
        #if os(iOS)
        networkObserver = NotificationCenter.default.addObserver(
            forName: NetworkPathMonitor.pathDidChangeNotification,
            object: NetworkPathMonitor.shared,
            queue: .main
        ) { [weak self] note in
            let isOnline = note.userInfo?[NetworkPathMonitor.isOnlineUserInfoKey] as? Bool ?? false
            let requiresRecovery = note.userInfo?[NetworkPathMonitor.requiresRecoveryUserInfoKey] as? Bool ?? false
            guard isOnline, requiresRecovery else { return }
            Task { @MainActor [weak self] in
                await self?.handleForegroundNetworkPathChanged()
            }
        }
        #endif
    }

    private func handleForegroundNetworkPathChanged() async {
        guard enabled, Self.isAvailable, backgroundedAt == nil else { return }
        if transitions.hasInFlightRecovery {
            await transitions.waitForPending()
            return
        }
        let now = Date()
        if let lastRecycleAt, now.timeIntervalSince(lastRecycleAt) < Self.networkChangeRecycleCooldown {
            if let active = node {
                await pollOnce(node: active)
            }
            return
        }
        await transitions.runCoalescedRecovery { [weak self] in
            guard let self, self.enabled, self.backgroundedAt == nil else { return }
            await self.recycleNode(reason: "network_path_changed")
        }
    }

    private func recycleNode(reason: String) async {
        guard enabled else { return }
        logger.info("Recycling embedded Tailscale node (reason=\(reason, privacy: .public))")
        lastRecycleAt = Date()
        consecutiveTransportFailures = 0
        await stopNode()
        await startNode(waitForRunning: true)
    }

    private func startNode(waitForRunning shouldWait: Bool) async {
        guard !isStartingNode else { return }
        isStartingNode = true
        defer { isStartingNode = false }
        await stopNode()
        state = .starting
        loginRequested = false
        startTimestamp = Date()
        do {
            let dir = try stateDirectoryURL(createIfNeeded: true)
            let config = Configuration(
                hostName: defaultClientHostname(),
                path: dir.path,
                authKey: nil,
                controlURL: kDefaultControlURL,
                ephemeral: false
            )
            let created = try await Task.detached {
                try TailscaleNode(config: config, logger: nil)
            }.value
            guard enabled else {
                await Task.detached { try? await created.close() }.value
                return
            }
            let instanceID = UUID()
            self.node = created
            self.nodeInstanceID = instanceID
            self.announcedRunningInstanceID = nil
            await pollOnce(node: created, instanceID: instanceID)
            if shouldWait, case .starting = state, enabled, self.nodeInstanceID == instanceID {
                await waitForRunning(node: created, timeout: .seconds(12))
            }
            guard enabled, self.nodeInstanceID == instanceID else { return }
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, let active = self.node, self.nodeInstanceID == instanceID, self.enabled else { return }
                    let interval: Duration = self.isRunning ? .seconds(8) : .milliseconds(1000)
                    do { try await Task.sleep(for: interval) } catch { return }
                    await self.pollOnce(node: active, instanceID: instanceID)
                }
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func waitForRunning(node: TailscaleNode, timeout: Duration) async {
        let instanceID = nodeInstanceID
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            guard enabled, self.nodeInstanceID == instanceID else { return }
            await pollOnce(node: node, instanceID: instanceID)
            if isRunning { return }
            if case .starting = state {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            } else {
                return
            }
        }
    }

    private func stopNode() async {
        monitorTask?.cancel()
        monitorTask = nil
        loginRequested = false
        startTimestamp = nil
        nodeInstanceID = nil
        announcedRunningInstanceID = nil
        if let active = node {
            node = nil
            await Task.detached { try? await active.close() }.value
        }
    }

    private func pollOnce(node: TailscaleNode, instanceID: UUID? = nil) async {
        let targetID = instanceID ?? nodeInstanceID
        do {
            let data = try await node.statusJSON()
            guard targetID == nil || targetID == nodeInstanceID else { return }
            let snapshot = try Self.parseStatusSnapshot(from: data)
            selfNodeID = snapshot.selfNodeID
            accountLoginName = snapshot.accountLoginName
            if peers != snapshot.peers {
                peers = snapshot.peers
            }
            let wasRunning = isRunning
            state = snapshot.state
            if case .running = snapshot.state {
                consecutiveTransportFailures = 0
                let isNewRunningInstance = targetID != nil && announcedRunningInstanceID != targetID
                if !wasRunning || isNewRunningInstance {
                    announcedRunningInstanceID = targetID
                    proxyGeneration &+= 1
                    NotificationCenter.default.post(
                        name: Self.didBecomeRunningNotification,
                        object: self,
                        userInfo: [Self.proxyGenerationUserInfoKey: proxyGeneration]
                    )
                }
            } else if case .needsLogin(let authURL) = snapshot.state {
                let elapsed = Date().timeIntervalSince(startTimestamp ?? .distantPast)
                if authURL == nil && !loginRequested && elapsed >= 2.5 {
                    loginRequested = true
                    Task {
                        let api = LocalAPIClient(localNode: node, logger: nil)
                        try? await api.startLoginInteractive()
                    }
                }
            }
        } catch {
            guard targetID == nil || targetID == nodeInstanceID else { return }
            if enabled {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private func isLoopbackHealthy(node: TailscaleNode) async -> Bool {
        guard let cfg = try? await node.loopback(),
              let ip = cfg.ip,
              let port = cfg.port,
              let url = URL(string: "http://\(ip):\(port)/localapi/v0/status") else {
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let creds = Data("tsnet:\(cfg.localAPIKey)".utf8).base64EncodedString()
        request.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        request.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        let probe = URLSession(configuration: config)
        defer { probe.invalidateAndCancel() }
        do {
            let (_, response) = try await probe.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private func requestLogout(node: TailscaleNode) async {
        guard let cfg = try? await node.loopback(),
              let ip = cfg.ip,
              let port = cfg.port,
              let url = URL(string: "http://\(ip):\(port)/localapi/v0/logout") else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 4
        let creds = Data("tsnet:\(cfg.localAPIKey)".utf8).base64EncodedString()
        request.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        request.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        _ = try? await session.data(for: request)
    }
    #endif
}

private struct IPNStatusPayload: Decodable {
    struct PeerNode: Decodable {
        let id: String?
        let hostName: String?
        let dnsName: String?
        let os: String?
        let userID: Int64?
        let tailscaleIPs: [String]?
        let online: Bool?
        let active: Bool?
        let tags: [String]?

        private enum CodingKeys: String, CodingKey {
            case id = "ID"
            case hostName = "HostName"
            case dnsName = "DNSName"
            case os = "OS"
            case userID = "UserID"
            case tailscaleIPs = "TailscaleIPs"
            case online = "Online"
            case active = "Active"
            case tags = "Tags"
        }
    }
    struct UserProfile: Decodable {
        let loginName: String?
        let displayName: String?
        private enum CodingKeys: String, CodingKey {
            case loginName = "LoginName"
            case displayName = "DisplayName"
        }
    }
    struct Tailnet: Decodable {
        let name: String?
        private enum CodingKeys: String, CodingKey { case name = "Name" }
    }
    let backendState: String?
    let authURL: String?
    let tailscaleIPs: [String]?
    let selfNode: PeerNode?
    let peer: [String: PeerNode]?
    let user: [String: UserProfile]?
    let currentTailnet: Tailnet?

    private enum CodingKeys: String, CodingKey {
        case backendState = "BackendState"
        case authURL = "AuthURL"
        case tailscaleIPs = "TailscaleIPs"
        case selfNode = "Self"
        case peer = "Peer"
        case user = "User"
        case currentTailnet = "CurrentTailnet"
    }
}
