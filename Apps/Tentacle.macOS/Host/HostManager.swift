import AppKit
import TentacleKit
import ConnectAPI
import Darwin
import Foundation
import Observation
import ServiceManagement
import OSLog
import CryptoKit
import Security

struct HostRuntime: Decodable, Sendable {
    let pid: Int32?
    let processStart: String?
    let executableHash: String?
    let running: Bool
    let hostId: String?
    let baseURL: String?
    let certificateSHA256: String?
    let power: HostPowerStatus?
    let tailscale: HostTailscaleStatus?
    let screenSharing: HostScreenSharingSettings?
}

struct HostScreenSharingSettings: Decodable, Equatable, Sendable {
    let enabled: Bool
    let lockOnDisconnect: Bool
}

struct HostScreenSharingStatus: Decodable, Equatable, Sendable {
    let enabled: Bool
    let lockOnDisconnect: Bool
    let systemListening: Bool
    let remoteManagementEnabled: Bool
    let systemUsername: String?
    let activeConnections: Int?
}

struct HostTailscaleStatus: Decodable, Equatable, Sendable {
    let enabled: Bool
    let acceptIncoming: Bool?
    let listening: Bool?
    let state: String
    let nodeId: String?
    let hostname: String?
    let accountLoginName: String?
    let authURL: String?
    let ipv4: String?
    let dnsName: String?
    let tailnet: String?
    let error: String?
}

private struct HostTailscaleSettings: Decodable {
    let enabled: Bool
    let acceptIncoming: Bool?
    let hostname: String?
}

private struct HostTailscaleClientBridge: Decodable {
    let pid: Int32
    let processStart: String
    let generation: UInt64
    let proxyHost: String
    let proxyPort: Int
    let proxyUser: String
    let proxyPass: String
    let localAPIPass: String
}

struct HostPowerStatus: Decodable, Sendable {
    let mode: String
    let state: String
    let error: String?
    let closedDisplayState: String?
    let closedDisplayError: String?
}

private struct HostPowerSettings: Decodable {
    let mode: HostPowerMode
    let closedDisplay: Bool?
}

enum HostPowerMode: String, Decodable, CaseIterable, Sendable {
    case off, ac, always

    var title: L10nKey {
        switch self {
        case .off: .hostPowerOff
        case .ac: .hostPowerAC
        case .always: .hostPowerAlways
        }
    }
}

struct HostAccess: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let clientId: String
    let name: String
    let deviceModel: String?
    let platform: String?
    let lastConnectedAt: Date?
    let status: String
}

enum HostAccessDateParser {
    static func parse(_ value: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
            return date
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(value)
    }
}

@MainActor
@Observable
final class HostManager {
    // Windows and Settings have independent managers but share the local helper.
    private static var quitting = false
    private static var activeLifecycleCount = 0
    static var isAnyBusy: Bool { activeLifecycleCount > 0 || quitting }
    /// Whether the user explicitly stopped the local host; crash recovery must not
    /// restart a host that was turned off on purpose.
    static var isLocalHostUserStopped: Bool { HostProcess.isUserStopped }
    private static var didRefreshPowerHelper = false
    private static let powerServicePlistName = "cn.charsdavy.tentacle.power.plist"
    private static let powerHelperPlistDigestDefaultsKey = "tentacle.powerHelperPlistDigest"
    private static let powerHelperBinaryDigestDefaultsKey = "tentacle.powerHelperBinaryDigest"
    private static let activeOperations = DispatchGroup()
    private(set) var runtime: HostRuntime?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var message: String?
    private(set) var pairingJSON = ""
    private(set) var requests: [HostAccess] = []
    private(set) var clients: [HostAccess] = []
    private var autoStartStatusKey: L10nKey = .hostAutoStartNotRegistered
    var autoStartStatus: String { L10n.string(autoStartStatusKey) }
    private(set) var autoStartEnabled = false
    private(set) var powerMode: HostPowerMode = .ac
    private(set) var closedDisplayEnabled = false
    private(set) var powerError: String?
    private(set) var powerHelperStatus: PowerHelperServiceStatus = .notRegistered
    var powerHelperNeedsApproval: Bool { powerHelperStatus == .requiresApproval }
    var powerHelperNotRegistered: Bool { powerHelperStatus == .notRegistered || powerHelperStatus == .notFound }
    var powerHelperNeedsReregister: Bool {
        PowerHelperLifecycle.shouldOfferReregister(
            closedDisplayEnabled: closedDisplayEnabled,
            serviceStatus: powerHelperStatus,
            runtimeClosedDisplayState: runtime?.power?.closedDisplayState
        )
    }
    private let powerService = SMAppService.daemon(plistName: HostManager.powerServicePlistName)
    var closedDisplayStatusKey: L10nKey {
        PowerHelperLifecycle.closedDisplayStatusKey(
            closedDisplayEnabled: closedDisplayEnabled,
            hostRunning: runtime?.running == true,
            powerModeIsOff: powerMode == .off,
            serviceStatus: powerHelperStatus,
            runtimeClosedDisplayState: runtime?.power?.closedDisplayState
        )
    }
    var powerStatusKey: L10nKey {
        guard powerMode != .off else { return .hostPowerDisabled }
        guard runtime?.running == true else { return .hostPowerStopped }
        switch runtime?.power?.state {
        case "active": return .hostPowerActive
        case "waitingForPower": return .hostPowerWaiting
        case "localOnly": return .hostPowerLocalOnly
        case "off": return .hostPowerDisabled
        case "error": return .hostPowerFailed
        default: return .hostPowerUnavailable
        }
    }
    private(set) var tailscaleEnabled = false
    private(set) var tailscaleAcceptIncoming = false
    private(set) var tailscaleError: String?
    private(set) var screenSharingEnabled = false
    private(set) var screenSharingLockOnDisconnect = true
    private(set) var screenSharingSystemListening = false
    private(set) var screenSharingRemoteManagementEnabled = false
    private(set) var screenSharingError: String?
    private var didProbeScreenSharing = false
    var tailscaleStatus: HostTailscaleStatus? { runtime?.tailscale }
    var isEmbeddedTailscaleRunning: Bool {
        runtime?.running == true && runtime?.tailscale?.enabled == true && runtime?.tailscale?.state == "running"
    }
    var isEmbeddedTailscaleSharing: Bool {
        isEmbeddedTailscaleRunning
            && (runtime?.tailscale?.acceptIncoming ?? false)
            && (runtime?.tailscale?.listening ?? false)
    }
    var isEmbeddedTailscalePending: Bool {
        guard runtime?.running == true, let ts = runtime?.tailscale, ts.enabled else { return false }
        return ts.state == "starting" || ts.state == "needsLogin"
    }
    var embeddedTailscaleEndpoints: [DiscoveredEndpoint] {
        guard isEmbeddedTailscaleSharing, let ts = runtime?.tailscale else { return [] }
        let port = HostEndpoints.listenPort(of: runtime?.baseURL)
        var items: [DiscoveredEndpoint] = []
        if let ip = ts.ipv4, !ip.isEmpty {
            items.append(DiscoveredEndpoint(url: "https://\(ip):\(port)", kind: .tailscale))
        }
        if let dns = ts.dnsName, !dns.isEmpty {
            items.append(DiscoveredEndpoint(url: "https://\(dns):\(port)", kind: .tailscale))
        }
        return HostEndpoints.mergeEndpoints([items])
    }
    private(set) var detectedEndpointDetails: [DiscoveredEndpoint] = []
    var detectedEndpoints: [String] { detectedEndpointDetails.map(\.url) }
    private var didLoadServiceSettings = false
    private let loginService = SMAppService.agent(plistName: "com.tentacle.host.plist")
    private let interactionLog = Logger(subsystem: "com.tentacle", category: "interaction")
    private(set) var allowLAN = false
    var isLANSharing: Bool {
        guard let runtime, runtime.running, let baseURL = runtime.baseURL else { return false }
        return !HostEndpoints.isLoopbackListenAddress(baseURL)
    }
    // Keep the master switch on until the running Host has confirmed shutdown.
    var isSharingEnabled: Bool {
        HostEndpoints.isSharingEnabled(
            direct: isLANSharing || (runtime?.running != true && allowLAN),
            tailscaleRequested: tailscaleAcceptIncoming || runtime?.tailscale?.acceptIncoming == true,
            tailscaleListening: runtime?.tailscale?.listening == true
        )
    }
    var canGeneratePairingInvitation: Bool {
        isLANSharing || isEmbeddedTailscaleSharing
    }
    var listeningMode: HostListeningMode {
        HostEndpoints.listeningMode(
            baseURL: runtime?.baseURL,
            running: runtime?.running == true,
            detectedEndpoints: detectedEndpointDetails
        )
    }
    var pairingEndpoint: String = ""

    private var configuration: HostProcess.Configuration {
        Self.defaultConfiguration()
    }

    private nonisolated static var testHostStateDirectory: URL? {
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_HOST_STATE"], fixture.hasPrefix("/") {
            return URL(fileURLWithPath: fixture, isDirectory: true)
        }
        #endif
        return nil
    }

    nonisolated static func defaultHostStateDirectory() -> URL {
        testHostStateDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Tentacle/Host")
    }

    private nonisolated static func defaultConfiguration() -> HostProcess.Configuration {
        let helpers = Bundle.main.bundleURL.appending(path: "Contents/Helpers")
        return .init(
            executable: helpers.appending(path: "tentacle-host"),
            ptyHost: helpers.appending(path: "tentacle-pty-host"),
            state: defaultHostStateDirectory(),
            listenPort: testHostStateDirectory == nil ? 8443 : 0,
            ephemeral: testHostStateDirectory != nil
        )
    }

    private nonisolated static func isLocalSharingActive(stateDir: URL) -> Bool {
        let runtimeFile = stateDir.appending(path: "runtime.json")
        if let data = try? Data(contentsOf: runtimeFile),
           let runtime = try? JSONDecoder().decode(HostRuntime.self, from: data),
           runtime.running {
            if let baseURL = runtime.baseURL, !HostEndpoints.isLoopbackListenAddress(baseURL) {
                return true
            }
            if runtime.tailscale?.acceptIncoming == true || runtime.tailscale?.listening == true {
                return true
            }
            return false
        }
        if persistedAllowLAN(stateDir: stateDir) {
            return true
        }
        let tsFile = stateDir.appending(path: "tailscale-settings.json")
        if let data = try? Data(contentsOf: tsFile),
           let ts = try? JSONDecoder().decode(HostTailscaleSettings.self, from: data),
           ts.enabled && (ts.acceptIncoming ?? false) {
            return true
        }
        return false
    }

    /// Fast on-disk count of unclosed local sessions for the explicit
    /// "Quit and End All Terminals" confirmation prompt.
    nonisolated static func savedLocalSessionCount() -> Int {
        struct PersistedSession: Decodable { let state: String? }
        struct PersistedState: Decodable { let sessions: [String: PersistedSession]? }
        let file = defaultHostStateDirectory().appending(path: "state.json")
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data),
              let sessions = state.sessions else {
            return 0
        }
        return sessions.values.filter { ($0.state ?? "").lowercased() != "lost" }.count
    }

    private nonisolated static func persistedAllowLAN(stateDir: URL) -> Bool {
        let file = stateDir.appending(path: "service-settings.json")
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode([String: String].self, from: data) else {
            return false
        }
        return settings["listen"] == "0.0.0.0:8443"
    }

    private nonisolated static func readCurrentTailscaleBridge(stateDir: URL) -> TailscaleLoopbackBridge? {
        let bridgeFile = stateDir.appending(path: "tailscale-client.json")
        guard let data = try? Data(contentsOf: bridgeFile),
              let bridge = try? JSONDecoder().decode(HostTailscaleClientBridge.self, from: data),
              bridge.pid > 0,
              let port = UInt16(exactly: bridge.proxyPort),
              !bridge.proxyHost.isEmpty,
              !bridge.proxyPass.isEmpty,
              !bridge.localAPIPass.isEmpty else {
            return nil
        }
        let runtimeFile = stateDir.appending(path: "runtime.json")
        if let runtimeData = try? Data(contentsOf: runtimeFile),
           let runtime = try? JSONDecoder().decode(HostRuntime.self, from: runtimeData) {
            if let rPID = runtime.pid, rPID != bridge.pid {
                return nil
            }
            if let rStart = runtime.processStart, !rStart.isEmpty, !bridge.processStart.isEmpty, rStart != bridge.processStart {
                return nil
            }
        }
        guard kill(bridge.pid, 0) == 0 || errno == EPERM else {
            return nil
        }
        return TailscaleLoopbackBridge(
            generation: bridge.generation,
            proxy: TailscaleProxyEndpoint(
                host: bridge.proxyHost,
                port: port,
                username: bridge.proxyUser.isEmpty ? "tsnet" : bridge.proxyUser,
                password: bridge.proxyPass
            ),
            localAPIKey: bridge.localAPIPass
        )
    }

    /// One-time seamless migration for macOS users who previously signed into the separate
    /// client-side `TailscaleClient` node without having signed into `Host/tsnet`.
    private nonisolated static func migrateLegacyClientTailscaleStateIfNeeded(stateDir: URL) {
        let migrationKey = "tentacle.tailscale.migrated_client_to_host_v1"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        defer { UserDefaults.standard.set(true, forKey: migrationKey) }

        #if DEBUG
        if testHostStateDirectory != nil { return }
        #endif

        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let legacyDir = appSupport.appending(path: "Tentacle/TailscaleClient", directoryHint: .isDirectory)
        let legacyStateFile = legacyDir.appending(path: "tailscaled.state")
        guard fm.fileExists(atPath: legacyStateFile.path) else { return }

        let hostTSDir = stateDir.appending(path: "tsnet", directoryHint: .isDirectory)
        let hostStateFile = hostTSDir.appending(path: "tailscaled.state")
        if fm.fileExists(atPath: hostStateFile.path) {
            // Host already has its own Tailscale node state; keep it as canonical.
            return
        }

        do {
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: hostTSDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let entries = try fm.contentsOfDirectory(at: legacyDir, includingPropertiesForKeys: nil)
            for src in entries {
                let dst = hostTSDir.appending(path: src.lastPathComponent)
                if !fm.fileExists(atPath: dst.path) {
                    try fm.copyItem(at: src, to: dst)
                }
            }
            let settingsFile = stateDir.appending(path: "tailscale-settings.json")
            let legacyClientEnabled = UserDefaults.standard.bool(forKey: "tentacle.embedded_tailscale.enabled")
            if !fm.fileExists(atPath: settingsFile.path), legacyClientEnabled {
                let payload: [String: Any] = ["enabled": true, "acceptIncoming": false]
                let data = try JSONSerialization.data(withJSONObject: payload)
                try data.write(to: settingsFile, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsFile.path)
            }
        } catch {
            Logger(subsystem: "com.tentacle", category: "tailscale")
                .error("Legacy Tailscale state migration skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Creates the unified macOS `ExternalTailscaleBackend` backed by `tentacle-host`'s single `tsnet.Server`.
    static func makeExternalTailscaleBackend() -> ExternalTailscaleBackend {
        ExternalTailscaleBackend(
            isEnabled: {
                let config = defaultConfiguration()
                migrateLegacyClientTailscaleStateIfNeeded(stateDir: config.state)
                let file = config.state.appending(path: "tailscale-settings.json")
                if let data = try? Data(contentsOf: file),
                   let settings = try? JSONDecoder().decode(HostTailscaleSettings.self, from: data) {
                    return settings.enabled
                }
                return false
            },
            setEnabled: { shouldEnable in
                let config = defaultConfiguration()
                migrateLegacyClientTailscaleStateIfNeeded(stateDir: config.state)
                _ = try await HostProcess.command(config, arguments: ["tailscale-settings", "--enabled", shouldEnable ? "true" : "false"])
                if shouldEnable {
                    let current = try await HostProcess.status(config)
                    if !current.running {
                        let allowLAN = persistedAllowLAN(stateDir: config.state)
                        _ = try await HostProcess.start(config, allowLAN: allowLAN)
                    }
                }
            },
            signOut: {
                let config = defaultConfiguration()
                _ = try await HostProcess.command(config, arguments: ["tailscale-logout"])
            },
            ensureBridge: { startHostIfNeeded in
                let config = defaultConfiguration()
                migrateLegacyClientTailscaleStateIfNeeded(stateDir: config.state)
                if let existing = readCurrentTailscaleBridge(stateDir: config.state) {
                    return existing
                }
                if startHostIfNeeded && !HostProcess.isUserStopped {
                    let current = try await HostProcess.status(config)
                    if !current.running {
                        let allowLAN = persistedAllowLAN(stateDir: config.state)
                        _ = try await HostProcess.start(config, allowLAN: allowLAN)
                    }
                }
                for _ in 0..<30 {
                    try Task.checkCancellation()
                    if let bridge = readCurrentTailscaleBridge(stateDir: config.state) {
                        return bridge
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
                return readCurrentTailscaleBridge(stateDir: config.state)
            },
            currentBridge: {
                readCurrentTailscaleBridge(stateDir: defaultConfiguration().state)
            },
            isHostUserStopped: {
                HostProcess.isUserStopped
            }
        )
    }

    private static var cachedRuntimeTailscale: (mtime: Date?, status: HostTailscaleStatus?)?

    /// Returns `true` if a discovered Tailscale peer is this Mac's own local `tentacle-host` node.
    static func isLocalTailscalePeer(_ peer: TailscalePeerDevice) -> Bool {
        let runtimeFile = defaultHostStateDirectory().appending(path: "runtime.json")
        let mtime = (try? FileManager.default.attributesOfItem(atPath: runtimeFile.path)[.modificationDate]) as? Date
        let ts: HostTailscaleStatus?
        if let cached = cachedRuntimeTailscale, cached.mtime == mtime {
            ts = cached.status
        } else {
            let loaded: HostTailscaleStatus?
            if let data = try? Data(contentsOf: runtimeFile),
               let runtime = try? JSONDecoder().decode(HostRuntime.self, from: data) {
                loaded = runtime.tailscale
            } else {
                loaded = nil
            }
            cachedRuntimeTailscale = (mtime, loaded)
            ts = loaded
        }
        guard let ts else { return false }
        if let nodeID = ts.nodeId, !nodeID.isEmpty, nodeID == peer.id {
            return true
        }
        if let ip = ts.ipv4, !ip.isEmpty, let peerIP = peer.ipv4, ip.lowercased() == peerIP.lowercased() {
            return true
        }
        if let dns = ts.dnsName, !dns.isEmpty, let peerDNS = peer.dnsName, dns.lowercased() == peerDNS.lowercased() {
            return true
        }
        return false
    }

    /// Fast, non-blocking check of whether the local `tentacle-host` helper needs to be started or upgraded.
    func needsLocalBootstrap() -> Bool {
        HostProcess.needsStartOrUpgrade(configuration)
    }

    /// Fast, non-blocking check that the recorded local host process has disappeared
    /// (crash, code-signing kill, or shutdown) without considering binary upgrades.
    func isLocalHostStopped() -> Bool {
        HostProcess.isStopped(configuration)
    }

    func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if !didLoadServiceSettings {
                let file = configuration.state.appending(path: "service-settings.json")
                if FileManager.default.fileExists(atPath: file.path) {
                    let settings = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
                    if let listen = settings["listen"] {
                        guard ["127.0.0.1:8443", "0.0.0.0:8443"].contains(listen) else { throw HostProcess.Failure(L10n.string(.errorHostInvalidListenSettings)) }
                        allowLAN = listen == "0.0.0.0:8443"
                    }
                }
                didLoadServiceSettings = true
            }
            runtime = try await HostProcess.status(configuration)
            let power = try JSONDecoder().decode(HostPowerSettings.self, from: await HostProcess.command(configuration, arguments: ["power-settings"]))
            powerMode = power.mode
            closedDisplayEnabled = power.closedDisplay ?? false
            powerHelperStatus = Self.mapPowerServiceStatus(powerService.status)
            if let tsData = try? await HostProcess.command(configuration, arguments: ["tailscale-settings"]),
               let tsSettings = try? JSONDecoder().decode(HostTailscaleSettings.self, from: tsData) {
                tailscaleEnabled = tsSettings.enabled
                tailscaleAcceptIncoming = tsSettings.enabled && (tsSettings.acceptIncoming ?? tsSettings.enabled)
            } else if let ts = runtime?.tailscale {
                tailscaleEnabled = ts.enabled
                tailscaleAcceptIncoming = ts.enabled && (ts.acceptIncoming ?? ts.enabled)
            }
            if !didProbeScreenSharing {
                if let ssData = try? await HostProcess.command(configuration, arguments: ["screen-sharing-settings"]),
                   let ssStatus = try? JSONDecoder().decode(HostScreenSharingStatus.self, from: ssData) {
                    screenSharingEnabled = ssStatus.enabled
                    screenSharingLockOnDisconnect = ssStatus.lockOnDisconnect
                    screenSharingSystemListening = ssStatus.systemListening
                    screenSharingRemoteManagementEnabled = ssStatus.remoteManagementEnabled
                    didProbeScreenSharing = true
                }
            } else if let ss = runtime?.screenSharing {
                screenSharingEnabled = ss.enabled
                screenSharingLockOnDisconnect = ss.lockOnDisconnect
            }
            try await loadAccess()
            updateAutoStartStatus()
            if let baseURL = runtime?.baseURL, runtime?.running == true { allowLAN = !HostEndpoints.isLoopbackListenAddress(baseURL) }
            refreshDetectedEndpoints()
            if pairingEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || HostEndpoints.isLoopbackEndpoint(pairingEndpoint)
                || (!isLANSharing && isEmbeddedTailscaleSharing && !detectedEndpoints.contains(pairingEndpoint)),
               let preferred = detectedEndpoints.first {
                pairingEndpoint = preferred
            }
        }
        catch { self.error = error.localizedDescription }
    }

    private func refreshDetectedEndpoints() {
        let port = HostEndpoints.listenPort(of: runtime?.baseURL)
        let embedded = embeddedTailscaleEndpoints
        if isLANSharing {
            let discovered = HostEndpoints.discoverReachableEndpointDetails(port: port)
            detectedEndpointDetails = HostEndpoints.mergeEndpoints([embedded, discovered])
        } else if !embedded.isEmpty {
            detectedEndpointDetails = embedded
        } else {
            detectedEndpointDetails = HostEndpoints.discoverReachableEndpointDetails(port: port)
        }
    }

    func setTailscaleEnabled(_ enabled: Bool) async {
        tailscaleError = nil
        await perform {
            _ = try await HostProcess.command(self.configuration, arguments: ["tailscale-settings", "--enabled", enabled ? "true" : "false"])
            self.tailscaleEnabled = enabled
            if !enabled {
                self.tailscaleAcceptIncoming = false
                if !self.isLANSharing {
                    self.hidePairing()
                }
            }
            if enabled {
                let current = try await HostProcess.status(self.configuration)
                if !current.running {
                    self.runtime = try await HostProcess.start(self.configuration, allowLAN: self.allowLAN)
                } else {
                    self.runtime = current
                }
            }
            for _ in 0..<25 {
                self.runtime = try await HostProcess.status(self.configuration)
                guard self.runtime?.running == true else { break }
                let state = self.runtime?.tailscale?.state
                if enabled {
                    if state == "running" || state == "error" { break }
                    if state == "needsLogin", let url = self.runtime?.tailscale?.authURL, !url.isEmpty { break }
                } else if state == "off" || state == nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            self.refreshDetectedEndpoints()
            if self.isEmbeddedTailscaleSharing, let preferred = self.embeddedTailscaleEndpoints.first?.url {
                self.pairingEndpoint = preferred
            }
        }
        tailscaleError = error
        await EmbeddedTailscaleManager.shared.syncFromExternalBackend(startHostIfNeeded: false)
    }

    func setTailscaleAcceptIncoming(_ acceptIncoming: Bool) async {
        tailscaleError = nil
        await perform {
            var args = ["tailscale-settings", "--accept-incoming", acceptIncoming ? "true" : "false"]
            if acceptIncoming {
                args.append(contentsOf: ["--enabled", "true"])
            }
            _ = try await HostProcess.command(self.configuration, arguments: args)
            if acceptIncoming {
                self.tailscaleEnabled = true
            }
            self.tailscaleAcceptIncoming = acceptIncoming
            if !acceptIncoming && !self.isLANSharing {
                self.hidePairing()
            }
            if acceptIncoming {
                let current = try await HostProcess.status(self.configuration)
                if !current.running {
                    self.runtime = try await HostProcess.start(self.configuration, allowLAN: self.allowLAN)
                } else {
                    self.runtime = current
                }
                for _ in 0..<25 {
                    self.runtime = try await HostProcess.status(self.configuration)
                    guard self.runtime?.running == true else { break }
                    let ts = self.runtime?.tailscale
                    if ts?.state == "running" && ts?.listening == true { break }
                    if ts?.state == "error" { break }
                    if ts?.state == "needsLogin", let url = ts?.authURL, !url.isEmpty { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } else {
                try await self.waitForTailscaleInboundStop()
            }
            self.refreshDetectedEndpoints()
            if self.isEmbeddedTailscaleSharing, let preferred = self.embeddedTailscaleEndpoints.first?.url {
                self.pairingEndpoint = preferred
            }
        }
        tailscaleError = error
        await EmbeddedTailscaleManager.shared.syncFromExternalBackend(startHostIfNeeded: false)
    }

    func logoutTailscale() async {
        tailscaleError = nil
        await perform {
            _ = try await HostProcess.command(self.configuration, arguments: ["tailscale-logout"])
            self.tailscaleEnabled = false
            self.tailscaleAcceptIncoming = false
            if !self.isLANSharing {
                self.hidePairing()
            }
            self.runtime = try await HostProcess.status(self.configuration)
            self.refreshDetectedEndpoints()
        }
        tailscaleError = error
        await EmbeddedTailscaleManager.shared.syncFromExternalBackend(startHostIfNeeded: false)
    }

    func setScreenSharingEnabled(_ enabled: Bool) async {
        screenSharingError = nil
        await perform {
            let data = try await HostProcess.command(
                self.configuration,
                arguments: ["screen-sharing-settings", "--enabled", enabled ? "true" : "false"]
            )
            if let status = try? JSONDecoder().decode(HostScreenSharingStatus.self, from: data) {
                self.screenSharingEnabled = status.enabled
                self.screenSharingLockOnDisconnect = status.lockOnDisconnect
                self.screenSharingSystemListening = status.systemListening
                self.screenSharingRemoteManagementEnabled = status.remoteManagementEnabled
            } else {
                self.screenSharingEnabled = enabled
            }
            self.runtime = try await HostProcess.status(self.configuration)
        }
        screenSharingError = error
    }

    func setScreenSharingLockOnDisconnect(_ enabled: Bool) async {
        screenSharingError = nil
        await perform {
            let data = try await HostProcess.command(
                self.configuration,
                arguments: ["screen-sharing-settings", "--lock-on-disconnect", enabled ? "true" : "false"]
            )
            if let status = try? JSONDecoder().decode(HostScreenSharingStatus.self, from: data) {
                self.screenSharingEnabled = status.enabled
                self.screenSharingLockOnDisconnect = status.lockOnDisconnect
                self.screenSharingSystemListening = status.systemListening
                self.screenSharingRemoteManagementEnabled = status.remoteManagementEnabled
            } else {
                self.screenSharingLockOnDisconnect = enabled
            }
            self.runtime = try await HostProcess.status(self.configuration)
        }
        screenSharingError = error
    }

    func refreshScreenSharingStatus() async {
        screenSharingError = nil
        do {
            let data = try await HostProcess.command(configuration, arguments: ["screen-sharing-settings"])
            let status = try JSONDecoder().decode(HostScreenSharingStatus.self, from: data)
            screenSharingEnabled = status.enabled
            screenSharingLockOnDisconnect = status.lockOnDisconnect
            screenSharingSystemListening = status.systemListening
            screenSharingRemoteManagementEnabled = status.remoteManagementEnabled
        } catch {
            screenSharingError = error.localizedDescription
        }
    }

    func openSystemSharingSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Sharing-Settings.extension",
            "x-apple.systempreferences:com.apple.preferences.sharing",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func waitForTailscaleInboundStop() async throws {
        for _ in 0..<25 {
            runtime = try await HostProcess.status(configuration)
            guard runtime?.running == true, let ts = runtime?.tailscale,
                  ts.listening == true || ts.acceptIncoming == true else { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw HostProcess.Failure(L10n.string(.hostSharingStopFailed))
    }

    func setSharingEnabled(_ enabled: Bool, lanOnly: Bool = false) async {
        await perform {
            self.runtime = try await HostProcess.status(self.configuration)
            // Persist before restarting, including when a login item awaits approval.
            try self.saveServiceSettings(allowLAN: enabled)
            self.allowLAN = enabled
            self.didLoadServiceSettings = true
            if !enabled && !lanOnly {
                _ = try await HostProcess.command(self.configuration, arguments: ["tailscale-settings", "--accept-incoming", "false"])
                self.tailscaleAcceptIncoming = false
                self.hidePairing()
            } else if !enabled && !self.isEmbeddedTailscaleSharing {
                self.hidePairing()
            }
            if self.isLANSharing != enabled {
                if self.loginService.status == .enabled {
                    try await self.loginService.unregister()
                    self.runtime = try await HostProcess.stop(self.configuration)
                    try self.loginService.register()
                    self.runtime = try await self.waitForManagedStart()
                } else {
                    if self.runtime?.running == true {
                        self.runtime = try await HostProcess.stop(self.configuration)
                    }
                    // Keep local terminals available when network sharing is off.
                    self.runtime = try await HostProcess.start(self.configuration, allowLAN: enabled)
                }
            }
            if !enabled && !lanOnly {
                try await self.waitForTailscaleInboundStop()
                guard !self.isSharingEnabled else { throw HostProcess.Failure(L10n.string(.hostSharingStopFailed)) }
            }
            self.refreshDetectedEndpoints()
            if (enabled || self.isEmbeddedTailscaleSharing), let preferred = self.detectedEndpoints.first,
               self.pairingEndpoint.isEmpty || HostEndpoints.isLoopbackEndpoint(self.pairingEndpoint) || !self.detectedEndpoints.contains(self.pairingEndpoint) {
                self.pairingEndpoint = preferred
            }
            self.message = !enabled && lanOnly ? nil : L10n.string(enabled ? .hostMessageAllowLANEnabled : .hostMessageAllowLANDisabled)
            HostProcess.setUserStopped(false)
        }
        await EmbeddedTailscaleManager.shared.syncFromExternalBackend(startHostIfNeeded: false)
    }

    func start() async {
        await perform {
            if self.loginService.status == .enabled {
                try self.saveServiceSettings()
                try await self.loginService.unregister()
                try self.loginService.register()
                self.runtime = try await self.waitForManagedStart()
            } else { self.runtime = try await HostProcess.start(self.configuration, allowLAN: self.allowLAN) }
            self.refreshDetectedEndpoints()
            if (self.allowLAN || self.isEmbeddedTailscaleSharing), let preferred = self.detectedEndpoints.first {
                self.pairingEndpoint = preferred
            }
            self.message = L10n.string(.hostMessageStarted)
            HostProcess.setUserStopped(false)
        }
        await EmbeddedTailscaleManager.shared.syncFromExternalBackend(startHostIfNeeded: false)
    }

    func stop() async {
        guard !busy, !Self.quitting else { return }
        // Claim the intent before the host disappears so another window's
        // recovery watcher cannot restart it mid-stop.
        HostProcess.setUserStopped(true)
        await perform {
            // Unregister first so launchd cannot restart a service the user stopped.
            if self.loginService.status == .enabled || self.loginService.status == .requiresApproval {
                try await self.loginService.unregister()
            }
            self.runtime = try await HostProcess.stop(self.configuration)
            self.hidePairing()
            self.message = L10n.string(.hostMessageStopped)
        }
        // A failed stop leaves the host running; don't suppress later recovery.
        if error != nil, runtime?.running == true {
            HostProcess.setUserStopped(false)
        }
        await EmbeddedTailscaleManager.shared.syncFromExternalBackend(startHostIfNeeded: false)
    }

    func pair() async {
        await perform {
            self.runtime = try await HostProcess.status(self.configuration)
            guard self.canGeneratePairingInvitation else {
                throw HostProcess.Failure(L10n.string(.hostSharingEnableToPair))
            }
            self.refreshDetectedEndpoints()
            if self.pairingEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || HostEndpoints.isLoopbackEndpoint(self.pairingEndpoint) {
                guard let preferred = self.detectedEndpoints.first else {
                    throw HostProcess.Failure(L10n.string(.errorHostNoLANIP))
                }
                self.pairingEndpoint = preferred
            }

            let data = try await HostProcess.command(self.configuration, arguments: ["pair-invite", "--base-url", self.pairingEndpoint])
            let value = try JSONSerialization.jsonObject(with: data)
            let pretty = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            self.pairingJSON = String(decoding: pretty, as: UTF8.self)
            self.message = L10n.string(.hostMessagePairGenerated, self.pairingEndpoint)
        }
    }

    func localConnection(existingLocal: HostConnection? = nil) async throws -> HostConnection {
        guard !Self.quitting else { throw CancellationError() }
        Self.activeLifecycleCount += 1
        Self.activeOperations.enter()
        defer {
            Self.activeLifecycleCount = max(0, Self.activeLifecycleCount - 1)
            Self.activeOperations.leave()
        }
        // Respect launchd Login Item ownership: when Start at Login is enabled
        // and the helper is stopped or needs a binary upgrade, restart via
        // loginService instead of spawning an app-bound --parent-pid helper.
        let running: HostRuntime
        if loginService.status == .enabled, HostProcess.needsStartOrUpgrade(configuration) {
            HostProcess.setUserStopped(false)
            try? saveServiceSettings()
            try await loginService.unregister()
            _ = try await HostProcess.stop(configuration)
            try loginService.register()
            running = try await waitForManagedStart()
        } else {
            // Starting a local terminal never opts into LAN listening or network sharing.
            running = try await HostProcess.start(configuration, allowLAN: false)
        }
        runtime = running
        guard let hostID = running.hostId else { throw HostProcess.Failure(L10n.string(.errorHostNoLocalIdentity)) }
        let stored: HostConnection?
        if let existingLocal, existingLocal.hostId == hostID, existingLocal.isLocal {
            stored = existingLocal
        } else if Self.testHostStateDirectory != nil {
            stored = nil
        } else {
            // Keychain access can wait on user interaction. Keep the main
            // thread responsive and preserve the existing local credentials.
            stored = await Task.detached(priority: .userInitiated) {
                (try? ConnectionVault.load())?.first { $0.hostId == hostID && $0.isLocal }
            }.value
            try Task.checkCancellation()
            guard !Self.quitting else { throw CancellationError() }
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw HostProcess.Failure(L10n.string(.errorHostGenerateLocalTokenFailed)) }
        let token = stored?.token ?? Data(bytes).base64EncodedString()
        let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let input = try JSONEncoder().encode([
            "tokenSHA256": digest,
            "name": DevicePlatform.localComputerName,
            "deviceModel": DevicePlatform.localDeviceModel,
            "platform": DevicePlatform.current.rawValue,
        ])
        struct Result: Decodable { let hostId: String; let baseURL: URL; let certificateSHA256: String }
        let result = try JSONDecoder().decode(Result.self, from: await HostProcess.command(configuration, arguments: ["local-authorize"], input: input))
        return HostConnection(hostId: result.hostId, baseURL: result.baseURL, token: token,
                              certificateSHA256: result.certificateSHA256, displayName: L10n.localHostLabel(hostName: DevicePlatform.localComputerName))
    }

    func hidePairing() { pairingJSON = "" }

    func setPowerMode(_ mode: HostPowerMode) async {
        powerError = nil
        await perform {
            _ = try await HostProcess.command(self.configuration, arguments: ["power-settings", "--mode", mode.rawValue])
            self.powerMode = mode
            // The Host applies changes without restarting or disconnecting terminals.
            for _ in 0..<25 {
                self.runtime = try await HostProcess.status(self.configuration)
                if self.runtime?.running != true || self.runtime?.power?.mode == mode.rawValue { break }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        powerError = error
    }

    private static func isTeamSignedBuild() -> Bool {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] is String else {
            return false
        }
        return true
    }

    nonisolated private static func mapPowerServiceStatus(_ status: SMAppService.Status) -> PowerHelperServiceStatus {
        switch status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        case .notRegistered: .notRegistered
        @unknown default: .notRegistered
        }
    }

    private static func makePowerServiceClient() -> PowerHelperLifecycle.ServiceClient {
        let plistName = powerServicePlistName
        return PowerHelperLifecycle.ServiceClient(
            status: {
                mapPowerServiceStatus(SMAppService.daemon(plistName: plistName).status)
            },
            register: {
                try SMAppService.daemon(plistName: plistName).register()
            },
            unregister: {
                try await SMAppService.daemon(plistName: plistName).unregister()
            }
        )
    }

    private static func powerHelperPlistDigest() -> String? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Library/LaunchDaemons/\(powerServicePlistName)")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func powerHelperBinaryDigest() -> String? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/tentacle-power")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func persistedClosedDisplayEnabled() -> Bool {
        let file = defaultHostStateDirectory().appending(path: "power-settings.json")
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode(HostPowerSettings.self, from: data) else {
            return false
        }
        return settings.closedDisplay ?? false
    }

    /// Reconciles the bundled `tentacle-power` LaunchDaemon on app launch:
    /// self-heals when closed-display is enabled in `power-settings.json` but the daemon became
    /// `.notRegistered`, and only re-registers an already-enabled daemon if the plist itself changed.
    /// Binary updates are handled in-place by `tentacle-power`'s `EVFILT_VNODE` bundle watcher and
    /// `launchd` `KeepAlive`, avoiding unnecessary `unregister()` / BTM races.
    static func refreshPowerHelperIfNeeded() async {
        guard !didRefreshPowerHelper, !quitting else { return }
        didRefreshPowerHelper = true
        #if DEBUG
        guard testHostStateDirectory == nil else { return }
        #endif
        guard isTeamSignedBuild() else { return }
        let plistDigest = powerHelperPlistDigest()
        let recordedDigest = UserDefaults.standard.string(forKey: powerHelperPlistDigestDefaultsKey)
        let helperDigest = powerHelperBinaryDigest()
        let recordedHelperDigest = UserDefaults.standard.string(forKey: powerHelperBinaryDigestDefaultsKey)
        let closedDisplayEnabled = persistedClosedDisplayEnabled()
        activeOperations.enter()
        defer { activeOperations.leave() }
        do {
            let outcome = try await PowerHelperLifecycle.reconcileOnLaunch(
                closedDisplayEnabled: closedDisplayEnabled,
                currentPlistDigest: plistDigest,
                recordedPlistDigest: recordedDigest,
                currentHelperDigest: helperDigest,
                recordedHelperDigest: recordedHelperDigest,
                client: makePowerServiceClient()
            )
            if let digestToPersist = outcome.plistDigestToPersist {
                UserDefaults.standard.set(digestToPersist, forKey: powerHelperPlistDigestDefaultsKey)
            }
            if let digestToPersist = outcome.helperDigestToPersist {
                UserDefaults.standard.set(digestToPersist, forKey: powerHelperBinaryDigestDefaultsKey)
            }
        } catch {
            Logger(subsystem: "com.tentacle", category: "power")
                .error("Failed to reconcile tentacle-power helper on launch: \(error.localizedDescription, privacy: .public)")
        }
    }

    func setClosedDisplay(_ enabled: Bool) async {
        powerError = nil
        await perform {
            defer { self.powerHelperStatus = Self.mapPowerServiceStatus(self.powerService.status) }
            if enabled {
                #if DEBUG
                guard ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_HOST_STATE"] == nil else {
                    throw HostProcess.Failure(L10n.string(.hostClosedIsolated))
                }
                #endif
                guard Self.isTeamSignedBuild() else {
                    throw HostProcess.Failure(L10n.string(.hostClosedSigningRequired))
                }
                let plistDigest = Self.powerHelperPlistDigest()
                let recordedDigest = UserDefaults.standard.string(forKey: Self.powerHelperPlistDigestDefaultsKey)
                let helperDigest = Self.powerHelperBinaryDigest()
                let recordedHelperDigest = UserDefaults.standard.string(forKey: Self.powerHelperBinaryDigestDefaultsKey)
                let outcome = try await PowerHelperLifecycle.ensureRegisteredForEnable(
                    closedDisplayState: self.runtime?.power?.closedDisplayState,
                    currentPlistDigest: plistDigest,
                    recordedPlistDigest: recordedDigest,
                    currentHelperDigest: helperDigest,
                    recordedHelperDigest: recordedHelperDigest,
                    client: Self.makePowerServiceClient()
                )
                self.powerHelperStatus = outcome.finalStatus
                if let digestToPersist = outcome.plistDigestToPersist {
                    UserDefaults.standard.set(digestToPersist, forKey: Self.powerHelperPlistDigestDefaultsKey)
                }
                if let digestToPersist = outcome.helperDigestToPersist {
                    UserDefaults.standard.set(digestToPersist, forKey: Self.powerHelperBinaryDigestDefaultsKey)
                }
            }
            _ = try await HostProcess.command(self.configuration, arguments: ["power-settings", "--closed-display", enabled ? "true" : "false"])
            self.closedDisplayEnabled = enabled
            self.powerHelperStatus = Self.mapPowerServiceStatus(self.powerService.status)
            for _ in 0..<25 {
                self.runtime = try await HostProcess.status(self.configuration)
                if self.runtime?.running != true { break }
                let state = self.runtime?.power?.closedDisplayState
                if enabled ? (state != nil && state != "off") : state == "off" { break }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        powerError = error
    }

    private func loadAccess() async throws {
        struct Result: Decodable, Sendable { let requests: [HostAccess]; let clients: [HostAccess] }
        let data = try await HostProcess.command(configuration, arguments: ["access-list"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = HostAccessDateParser.parse(raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(raw)")
            }
            return date
        }
        let result = try decoder.decode(Result.self, from: data)
        requests = result.requests.filter { $0.status == "pending" }; clients = result.clients
    }
    func decide(_ request: HostAccess, approve: Bool) async {
        interactionLog.info("[INTERACTION] host_approval.triggered")
        await perform {
            _ = try await HostProcess.command(self.configuration, arguments: [approve ? "access-approve" : "access-reject", "--request-id", request.id])
            try await self.loadAccess()
            self.interactionLog.info("[INTERACTION] host_approval.success")
        }
        if error != nil { interactionLog.error("[INTERACTION] host_approval.failed") }
    }
    func revoke(_ client: HostAccess) async {
        await perform {
            _ = try await HostProcess.command(self.configuration, arguments: ["access-revoke", "--client-id", client.clientId])
            try await self.loadAccess()
            self.message = L10n.string(.hostMessageRevokedClient)
        }
    }
    func setAutoStart(_ enabled: Bool) async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_HOST_STATE"] != nil { error = L10n.string(.errorHostAutoStartIsolatedEnv); return }
        #endif
        interactionLog.info("[INTERACTION] host_autostart.triggered")
        await perform {
            if enabled {
                let wasRunning = self.runtime?.running == true
                try self.saveServiceSettings()
                if wasRunning { _ = try await HostProcess.stop(self.configuration) }
                do {
                    try self.loginService.register()
                    if self.loginService.status == .enabled { self.runtime = try await self.waitForManagedStart() }
                } catch {
                    // Restore the previously reachable host if system registration fails.
                    try? await self.loginService.unregister()
                    if wasRunning { self.runtime = try? await HostProcess.start(self.configuration, allowLAN: self.allowLAN) }
                    throw error
                }
            } else { try await self.loginService.unregister() }
            self.updateAutoStartStatus()
            self.runtime = try await HostProcess.status(self.configuration)
            if enabled { HostProcess.setUserStopped(false) }
            self.interactionLog.info("[INTERACTION] host_autostart.success")
        }
        updateAutoStartStatus()
        if error != nil { interactionLog.error("[INTERACTION] host_autostart.failed") }
    }
    private func saveServiceSettings(allowLAN: Bool? = nil) throws {
        let state = configuration.state
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = state.appending(path: "service-settings.json")
        let data = try JSONSerialization.data(withJSONObject: ["listen": (allowLAN ?? self.allowLAN) ? "0.0.0.0:8443" : "127.0.0.1:8443"])
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    private func waitForManagedStart() async throws -> HostRuntime {
        for _ in 0..<50 {
            let value = try await HostProcess.status(configuration)
            if value.running { return value }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw HostProcess.Failure(L10n.string(.errorHostManagedStartFailed))
    }
    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }
    private func updateAutoStartStatus() {
        autoStartEnabled = loginService.status == .enabled || loginService.status == .requiresApproval
        switch loginService.status {
        case .enabled: autoStartStatusKey = .hostAutoStartEnabled
        case .requiresApproval: autoStartStatusKey = .hostAutoStartRequiresApproval
        case .notRegistered: autoStartStatusKey = .hostAutoStartNotRegistered
        case .notFound: autoStartStatusKey = .hostAutoStartNotFound
        @unknown default: autoStartStatusKey = .hostAutoStartUnknown
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !busy, !Self.quitting else { return }
        Self.activeLifecycleCount += 1
        Self.activeOperations.enter()
        defer {
            Self.activeLifecycleCount = max(0, Self.activeLifecycleCount - 1)
            Self.activeOperations.leave()
        }
        busy = true; error = nil; message = nil
        defer { busy = false }
        do { try await action() }
        catch {
            self.error = error.localizedDescription
            // A restart may have partially completed; display the actual listener state.
            if let current = try? await HostProcess.status(configuration) { runtime = current }
        }
        updateAutoStartStatus()
    }

    static func quit(
        policy: LocalSessionQuitPolicy = LocalSessionQuitPolicy.current(),
        forceCloseAll: Bool = false
    ) async throws {
        quitting = true
        await withCheckedContinuation { continuation in
            activeOperations.notify(queue: .main) { continuation.resume() }
        }
        do {
            let manager = HostManager()
            let config = manager.configuration
            guard FileManager.default.fileExists(atPath: config.state.appending(path: "service.lock").path) else {
                return
            }
            if config.ephemeral {
                _ = try await HostProcess.command(
                    config,
                    arguments: ["quit", "--mode", "kill", "--parent-pid", String(getpid())]
                )
                return
            }
            if forceCloseAll {
                _ = try await HostProcess.command(config, arguments: ["quit", "--mode", "kill"])
                return
            }
            let keepHostRunning = manager.loginService.status == .enabled
                || isLocalSharingActive(stateDir: config.state)
            if keepHostRunning {
                return
            }
            let modeArg: String = switch policy {
            case .keepAlive: "detach"
            case .preserveHistory: "preserve"
            case .closeAll: "kill"
            }
            _ = try await HostProcess.command(config, arguments: ["quit", "--mode", modeArg])
        } catch {
            quitting = false
            throw error
        }
    }
}

private enum HostProcess {
    struct Configuration: Sendable {
        let executable: URL
        let ptyHost: URL
        let state: URL
        let listenPort: Int
        let ephemeral: Bool
    }
    struct Failure: LocalizedError, Sendable { let errorDescription: String?; init(_ message: String) { errorDescription = message } }

    private static let userStoppedDefaultsKey = "tentacle.localHost.userStopped"

    /// `true` after the user explicitly stops the local host. Automatic crash
    /// recovery honors this so a deliberate Stop is not undone seconds later.
    static var isUserStopped: Bool {
        UserDefaults.standard.bool(forKey: userStoppedDefaultsKey)
    }

    static func setUserStopped(_ stopped: Bool) {
        UserDefaults.standard.set(stopped, forKey: userStoppedDefaultsKey)
    }

    static func command(_ configuration: Configuration, arguments: [String], input: Data? = nil) async throws -> Data {
        try await Task.detached {
            let process = try makeProcess(configuration, arguments: arguments)
            let output = Pipe(); let errors = Pipe()
            process.standardOutput = output; process.standardError = errors
            let stdin = Pipe(); process.standardInput = stdin
            try process.run()
            if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
            try stdin.fileHandleForWriting.close()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure(String(data: diagnostic.prefix(4096), encoding: .utf8) ?? L10n.string(.errorHostOperationFailed))
            }
            return result
        }.value
    }

    static func status(_ configuration: Configuration) async throws -> HostRuntime {
        try await JSONDecoder().decode(HostRuntime.self, from: command(configuration, arguments: ["status"]))
    }

    static func start(_ configuration: Configuration, allowLAN: Bool) async throws -> HostRuntime {
        // Any explicit start supersedes a previous user-initiated Stop.
        setUserStopped(false)
        let existing = try await status(configuration)
        if existing.running {
            if isExecutableNewerThanRuntime(configuration) {
                let keepLAN = existing.baseURL.map { !HostEndpoints.isLoopbackListenAddress($0) } ?? allowLAN
                _ = try await stop(configuration)
                return try await launchFresh(configuration, allowLAN: allowLAN || keepLAN, previousPID: existing.pid)
            }
            return existing
        }
        // Opening a local terminal does not opt into network sharing, but a fresh
        // launch must not silently downgrade a host the user already shares.
        let persistedLAN = configuration.listenPort != 0 && persistedAllowLAN(configuration)
        return try await launchFresh(configuration, allowLAN: allowLAN || persistedLAN, previousPID: existing.pid)
    }

    /// True when the recorded host process is no longer alive (crashed, killed,
    /// zombie, reused by another binary/UID, or never started).
    static func isStopped(_ configuration: Configuration) -> Bool {
        let runtimeFile = configuration.state.appending(path: "runtime.json")
        guard let data = try? Data(contentsOf: runtimeFile),
              let runtime = try? JSONDecoder().decode(HostRuntime.self, from: data),
              let pid = runtime.pid, pid > 0 else {
            return true
        }
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == Int32(size) else {
            return true
        }
        // Reject other-user processes (PID reuse) and zombies (SZOMB == 5).
        guard info.pbi_uid == getuid(), info.pbi_status != 5 else {
            return true
        }
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if pathLen > 0 {
            let execPath = String(cString: pathBuffer)
            if !execPath.hasSuffix("/tentacle-host") && execPath != "tentacle-host" {
                return true
            }
        }
        return false
    }

    static func needsStartOrUpgrade(_ configuration: Configuration) -> Bool {
        isStopped(configuration) || isExecutableNewerThanRuntime(configuration)
    }

    private static func persistedAllowLAN(_ configuration: Configuration) -> Bool {
        let file = configuration.state.appending(path: "service-settings.json")
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode([String: String].self, from: data) else {
            return false
        }
        return settings["listen"] == "0.0.0.0:8443"
    }

    private final class ExecutableDigestCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (path: String, mtime: Date, size: UInt64, digest: String)?

        func digest(for url: URL) -> String? {
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value else {
                return nil
            }
            lock.lock()
            if let entry, entry.path == url.path, entry.mtime == mtime, entry.size == size {
                let cached = entry.digest
                lock.unlock()
                return cached
            }
            lock.unlock()

            guard let data = try? Data(contentsOf: url) else { return nil }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            lock.lock()
            entry = (url.path, mtime, size, digest)
            lock.unlock()
            return digest
        }
    }

    private static let executableDigestCache = ExecutableDigestCache()

    private static func isExecutableNewerThanRuntime(_ configuration: Configuration) -> Bool {
        let fm = FileManager.default
        let runtimeFile = configuration.state.appending(path: "runtime.json")
        if let data = try? Data(contentsOf: runtimeFile),
           let runtime = try? JSONDecoder().decode(HostRuntime.self, from: data) {
            // Prefer exact executable SHA-256 comparison so release DMGs (whose
            // build-time mtime predates the running helper's start time) still
            // reliably trigger an upgrade.
            if let runningHash = runtime.executableHash, !runningHash.isEmpty,
               let bundledHash = executableDigestCache.digest(for: configuration.executable) {
                return bundledHash != runningHash
            }
            // Fallback for older running helpers that didn't write executableHash yet.
            if let execDate = (try? fm.attributesOfItem(atPath: configuration.executable.path)[.modificationDate]) as? Date,
               let pid = runtime.pid, pid > 0,
               let startDate = processStartDate(pid: pid) {
                return execDate > startDate
            }
        }
        guard let execDate = (try? fm.attributesOfItem(atPath: configuration.executable.path)[.modificationDate]) as? Date,
              let runDate = (try? fm.attributesOfItem(atPath: runtimeFile.path)[.modificationDate]) as? Date else {
            return false
        }
        return execDate > runDate
    }

    /// Kernel start time of a live process. Unlike `runtime.json` this cannot be
    /// refreshed by status syncs, so it reliably tells whether the helper binary
    /// was replaced after the host started.
    private static func processStartDate(pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == Int32(size),
              info.pbi_uid == getuid(),
              info.pbi_status != 5,
              info.pbi_start_tvsec > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }

    private static func launchFresh(_ configuration: Configuration, allowLAN: Bool, previousPID: Int32? = nil) async throws -> HostRuntime {
        let runtimeFile = configuration.state.appending(path: "runtime.json")
        let launchedPID: Int32 = try await Task.detached {
            guard FileManager.default.isExecutableFile(atPath: configuration.ptyHost.path) else { throw Failure(L10n.string(.errorHostMissingPtyHost)) }
            try FileManager.default.createDirectory(at: configuration.state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let address = allowLAN ? "0.0.0.0" : "127.0.0.1"
            var serveArgs = [
                "serve",
                "--pty-host", configuration.ptyHost.path,
                "--listen", "\(address):\(configuration.listenPort)",
            ]
            if configuration.ephemeral {
                serveArgs.append(contentsOf: ["--ephemeral", "--parent-pid", String(getpid())])
            }
            let process = try makeProcess(configuration, arguments: serveArgs)
            process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
            let log = configuration.state.appending(path: "service.log")
            if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd(); process.standardError = handle
            try process.run(); try handle.close()
            return process.processIdentifier
        }.value
        for _ in 0..<130 {
            try await Task.sleep(for: .milliseconds(30))
            guard FileManager.default.fileExists(atPath: runtimeFile.path) else { continue }
            let state = try await status(configuration)
            if state.running {
                if let previousPID, state.pid == previousPID, state.pid != launchedPID {
                    continue
                }
                return state
            }
        }
        throw Failure(L10n.string(.errorHostLaunchFailed))
    }

    static func stop(_ configuration: Configuration) async throws -> HostRuntime {
        let current = try await status(configuration)
        guard current.running else { return current }
        do {
            _ = try await command(configuration, arguments: ["stop"])
        } catch {
            // Unregistering a login item can finish stopping the process concurrently.
            let current = try await status(configuration)
            guard !current.running else { throw error }
            return current
        }
        for _ in 0..<120 {
            try await Task.sleep(for: .milliseconds(50))
            let state = try await status(configuration)
            if !state.running { return state }
        }
        throw Failure(L10n.string(.errorHostStillStopping))
    }

    private static func makeProcess(_ configuration: Configuration, arguments: [String]) throws -> Process {
        guard FileManager.default.isExecutableFile(atPath: configuration.executable.path) else { throw Failure(L10n.string(.errorHostMissingBinary)) }
        let process = Process()
        process.executableURL = configuration.executable
        process.arguments = arguments + ["--state-dir", configuration.state.path]
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("DYLD_")
                && !key.hasPrefix("__XPC_DYLD_")
                && !key.hasPrefix("MTL_")
                && !key.hasPrefix("METAL_")
                && !key.hasPrefix("GPUTOOLS_")
                && !key.hasPrefix("DYMTL_")
                && key != "SWIFTUI_VIEW_DEBUG"
                && key != "TERM"
        }
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        if environment["LC_CTYPE"] == nil { environment["LC_CTYPE"] = "UTF-8" }
        process.environment = environment
        return process
    }
}
