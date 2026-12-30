import Foundation
import Observation
import OSLog
import TentacleKit
import ConnectAPI
import TerminalAPI
#if os(iOS)
import UIKit
#endif

public enum TerminalStatus: Sendable, Equatable {
    case disconnected
    case connecting
    case detached
    case connected
    case exited(Int)
    case lost(String)
    case interrupted(String)
    case error(String)

    public var localizedDescription: String {
        switch self {
        case .disconnected: L10n.string(.terminalStatusDisconnected)
        case .connecting: L10n.string(.terminalStatusConnecting)
        case .detached: L10n.string(.terminalStatusDetached)
        case .connected: L10n.string(.sidebarStatusConnected)
        case .exited(let code): L10n.string(.terminalStatusExited, Int64(code))
        case .lost(let detail): detail.isEmpty ? L10n.string(.errorTerminalSessionGone) : detail
        case .interrupted(let detail): L10n.string(.terminalStatusInterrupted, detail)
        case .error(let detail): detail.isEmpty ? L10n.string(.terminalStatusError) : detail
        }
    }

    public var isConnected: Bool {
        self == .connected
    }

    public var isLost: Bool {
        if case .lost = self { return true }
        return false
    }

    public var needsReconnect: Bool {
        switch self {
        case .interrupted, .detached, .error: true
        default: false
        }
    }

    public var isFailure: Bool {
        switch self {
        case .interrupted, .exited, .lost, .error: true
        default: false
        }
    }
}

public struct TerminalScrollbackFrame: Sendable, Equatable {
    public let data: Data
    public let alternate: Bool
    public let cols: Int?
    public let rows: Int?

    public init(data: Data, alternate: Bool, cols: Int?, rows: Int?) {
        self.data = data
        self.alternate = alternate
        self.cols = cols
        self.rows = rows
    }
}

@MainActor @Observable public final class TerminalModel {
    private static let maxPendingInputBytes = 256 * 1024

    public private(set) var statusKind: TerminalStatus = .disconnected
    public var status: String { statusKind.localizedDescription }
    public var isConnected: Bool { statusKind.isConnected }
    public private(set) var resumeAgent: String?
    private var resumeNonce: String?
    private var pendingResume: Bool?
    #if os(macOS)
    public static func autoResumeKey(_ agent: String) -> String { "terminal.autoResume." + agent }
    #endif

    public var resumeAgentName: String? {
        switch resumeAgent {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "agy": "Antigravity"
        default: nil
        }
    }

    public func resolveResume(continueAgent: Bool) {
        guard isConnected, resumeAgentName != nil, let resumeNonce else { return }
        guard isWriter, let lease else {
            pendingResume = continueAgent
            acquireInFlight = true
            acquire(takeover: true)
            return
        }
        var command = TerminalCommand(type: continueAgent ? "agent.resume" : "agent.dismiss", leaseEpoch: lease)
        command.nonce = resumeNonce
        pendingResume = nil
        send(command)
    }

    private func resetResume() {
        resumeAgent = nil
        resumeNonce = nil
        pendingResume = nil
    }

    public private(set) var isWriter = false
    public private(set) var hasActiveWriter = false
    public private(set) var desktopAttached = false
    public private(set) var layoutDriver: TerminalLayoutDriver = .desktop
    public var isParkedForMobile: Bool {
        #if os(macOS)
        return layoutDriver.isMobile
        #else
        return false
        #endif
    }
    public var mobileDriverDeviceName: String {
        layoutDriver.mobileDeviceName ?? "iPhone"
    }
    public private(set) var flowControlNegotiated = false
    public private(set) var historyRestored = false
    public private(set) var scrollbackTruncated = false
    public private(set) var streamToken: String?
    public private(set) var remoteSize: (cols: Int, rows: Int)?
    /// Width to restore when the user turns mobile fit back off: fitting the
    /// remote pane to the phone is destructive (the Host overwrites the
    /// session width), so keep the wider desktop size for a later restore.
    private var preFitRemoteSize: (cols: Int, rows: Int)?
    private var desktopRemoteSize: (cols: Int, rows: Int)?
    private var pendingRestoreSize: (cols: Int, rows: Int)?
    public private(set) var isAlternateScreenActive = false
    public private(set) var isMouseTrackingActive = false
    #if os(iOS)
    // Keep the outer iOS terminal strictly fitted to the phone screen width by default
    // (zero whole-screen horizontal scrolling). Wide diff content is presented in a
    // dedicated horizontally-scrollable diff viewer instead of widening the whole canvas.
    public var preferMobileFit = true {
        didSet {
            guard preferMobileFit != oldValue else { return }
            if preferMobileFit {
                pendingRestoreSize = nil
                if preFitRemoteSize == nil { preFitRemoteSize = desktopRemoteSize ?? remoteSize }
                sendCurrentResize(force: true)
                if socket != nil, statusKind.isConnected, !isWriter, !acquireInFlight {
                    acquireInFlight = true
                    acquire(takeover: hasActiveWriter)
                }
            } else {
                if let previous = preFitRemoteSize ?? desktopRemoteSize,
                   previous.cols > (remoteSize?.cols ?? 0) {
                    restoreRemoteSize((cols: previous.cols, rows: size?.rows ?? previous.rows))
                } else {
                    sendCurrentResize(force: false)
                }
                preFitRemoteSize = nil
            }
        }
    }
    #else
    public var preferMobileFit = false {
        didSet {
            guard preferMobileFit != oldValue else { return }
            sendCurrentResize(force: preferMobileFit)
        }
    }
    #endif
    public var isFocused = true {
        didSet {
            guard isFocused != oldValue else { return }
            focusRevision &+= 1
            sendCadence(isFocused ? .focused : .background)
            #if os(iOS)
            if !isFocused {
                yieldMobileControl()
            } else if isConnected {
                sendCurrentResize(force: preferMobileFit)
            }
            #endif
            guard isFocused, socket != nil, !isWriter, !hasActiveWriter, !acquireInFlight else { return }
            acquireInFlight = true
            acquire(takeover: false)
        }
    }
    public var title = ""
    public var currentDirectory = ""
    public var gitBranch = ""
    public var activeAgent = ""
    public var tokenUsage: RemoteSessionTokenUsage?
    public var isLocalHost: Bool { client.connection.isLocal }
    public var onMetadataChanged: ((String, String?, String?) -> Void)?
    public var onTokenUsageChanged: ((RemoteSessionTokenUsage?) -> Void)?
    public var onInputRejected: ((String) -> Void)?
    public var onSessionAlert: ((String, String?, String?) -> Void)?
    public var search: ((String, Bool) -> Bool)?
    public var output: ((Data) -> Void)?
    public var scrollbackSnapshot: ((Data) -> Void)?
    public var scrollbackFrame: ((TerminalScrollbackFrame) -> Void)?
    public var reset: (() -> Void)?
    public var onReady: (() -> Void)?
    public var isUserScrolling: (() -> Bool)?
    public var onHistoryRestored: (() -> Void)?
    private let client: HostClient
    private let sessionID: String
    let automaticallyAcquireInput: Bool
    private var resolvedTerminalRepliesSupport: Bool?
    private let sendQueue = TerminalSendQueue()
    private var socket: TerminalTransport?
    private var loop: Task<Void, Never>?
    private var backoffSleepTask: Task<Void, Never>?
    private var resetFailuresOnNextWake = false
    private var renewal: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var lease: Int?
    private var attachmentID: String?
    private var supportsTerminalReplies = false
    private var scrollbackBytes = Data()
    private var scrollbackAlternate = false
    private var scrollbackCols: Int?
    private var scrollbackRows: Int?
    internal private(set) var hasDeferredScrollbackSync = false
    private var cursor = TerminalOutputCursor()
    private var lastAppliedSequence: UInt64 = 0
    private var lastAppliedCoverageEpoch: UInt64 = 0
    private var lastAppliedGridSize: (cols: Int, rows: Int)?
    private var viewportRefitPolicy = TerminalViewportRefitPolicy()
    private var hasEverCompletedHandshake = false
    private var unackedOutputBytes = 0
    private var ackFlushTask: Task<Void, Never>?
    private var appliedScrollbackGeneration = 0
    private var pendingScrollbackGeneration = 0
    private var hasAttachedSurface = false
    private var size: (cols: Int, rows: Int)?
    private var pendingInput = Data()
    private var acquireInFlight = false
    private var becameReadyAt: ContinuousClock.Instant?
    private var connectedTailscaleGeneration: UInt64 = 0
    private var verifyTask: Task<Void, Never>?
    private nonisolated(unsafe) var networkObserver: NSObjectProtocol?
    private nonisolated(unsafe) var tailscaleObserver: NSObjectProtocol?
    private static var deviceRole: String {
        #if os(iOS)
        return "ios"
        #else
        return "macos"
        #endif
    }
    public init(connection: HostConnection, sessionID: String, automaticallyAcquireInput: Bool = false, supportsTerminalReplies: Bool? = nil) {
        client = HostClient(connection: connection)
        self.sessionID = sessionID
        self.automaticallyAcquireInput = automaticallyAcquireInput
            || TerminalCreationStore().contains(hostID: connection.hostId, sessionID: sessionID)
        self.resolvedTerminalRepliesSupport = supportsTerminalReplies
        observeConnectivityRecovery()
    }
    /// A new terminal surface cannot resume bytes into a buffer it never had.
    /// Reconnecting after the view was recreated must request a fresh snapshot.
    public func attachSurface() {
        if hasAttachedSurface {
            streamToken = nil
            lastAppliedSequence = 0
            lastAppliedCoverageEpoch = 0
            lastAppliedGridSize = nil
            appliedScrollbackGeneration = 0
            pendingScrollbackGeneration = 0
        }
        hasAttachedSurface = true
    }
    isolated deinit {
        loop?.cancel()
        backoffSleepTask?.cancel()
        verifyTask?.cancel()
        cancelTransportTasks()
        draftAttachments.forEach { $0.clean() }
        if let networkObserver {
            NotificationCenter.default.removeObserver(networkObserver)
        }
        if let tailscaleObserver {
            NotificationCenter.default.removeObserver(tailscaleObserver)
        }
    }
    private func observeConnectivityRecovery() {
        let isTailscaleTarget = HostEndpoints.isTailscaleAddress(client.connection.baseURL)
        networkObserver = NotificationCenter.default.addObserver(
            forName: NetworkPathMonitor.pathDidChangeNotification,
            object: NetworkPathMonitor.shared,
            queue: .main
        ) { [weak self] note in
            let isOnline = note.userInfo?[NetworkPathMonitor.isOnlineUserInfoKey] as? Bool ?? false
            let requiresRecovery = note.userInfo?[NetworkPathMonitor.requiresRecoveryUserInfoKey] as? Bool ?? false
            guard isOnline, requiresRecovery else { return }
            Task { @MainActor [weak self] in
                self?.handleNetworkRecovered()
            }
        }
        if isTailscaleTarget {
            tailscaleObserver = NotificationCenter.default.addObserver(
                forName: EmbeddedTailscaleManager.didBecomeRunningNotification,
                object: EmbeddedTailscaleManager.shared,
                queue: .main
            ) { [weak self] note in
                let newGen = note.userInfo?[EmbeddedTailscaleManager.proxyGenerationUserInfoKey] as? UInt64
                Task { @MainActor [weak self] in
                    self?.handleTailscaleBecameRunning(generation: newGen)
                }
            }
        }
    }
    private func handleNetworkRecovered() {
        guard loop != nil else { return }
        if backoffSleepTask != nil {
            wakeFromBackoff(resetFailures: true)
            return
        }
        if statusKind == .connected {
            verifyTask?.cancel()
            verifyTask = Task { @MainActor [weak self] in
                await self?.verifyOrReconnect()
            }
        }
    }
    private func handleTailscaleBecameRunning(generation: UInt64?) {
        guard loop != nil else { return }
        if backoffSleepTask != nil {
            wakeFromBackoff(resetFailures: true)
            return
        }
        let currentGen = generation ?? EmbeddedTailscaleManager.shared.proxyGeneration
        if (statusKind == .connected || statusKind == .connecting),
           connectedTailscaleGeneration != 0,
           currentGen != connectedTailscaleGeneration {
            connect()
        }
    }
    private func wakeFromBackoff(resetFailures: Bool) {
        if resetFailures {
            resetFailuresOnNextWake = true
        }
        backoffSleepTask?.cancel()
        backoffSleepTask = nil
    }
    /// Connects only if not already connected or actively connecting.
    /// Avoids tearing down a healthy terminal on modal dismiss or cancelled swipe-back.
    public func ensureConnected() {
        if statusKind.isLost { return }
        if loop != nil && (statusKind == .connected || statusKind == .connecting) {
            return
        }
        connect()
    }
    /// Verifies an existing connection with a fast ping (e.g. after a brief iOS background switch)
    /// and immediately reconnects only if the underlying path or Tailscale proxy died.
    public func verifyOrReconnect() async {
        if statusKind.isLost { return }
        let isTailscaleTarget = HostEndpoints.isTailscaleAddress(client.connection.baseURL)
        if isTailscaleTarget,
           EmbeddedTailscaleManager.shared.enabled,
           connectedTailscaleGeneration != 0,
           EmbeddedTailscaleManager.shared.proxyGeneration != connectedTailscaleGeneration {
            connect()
            return
        }
        if statusKind == .connected, let activeSocket = socket {
            let alive = await activeSocket.probe(timeout: .seconds(2.5))
            guard socket === activeSocket else { return }
            if alive {
                return
            }
            connect()
            return
        }
        if loop != nil && backoffSleepTask != nil {
            wakeFromBackoff(resetFailures: true)
            return
        }
        if loop != nil && statusKind == .connecting {
            return
        }
        connect()
    }
    public func connect() {
        Logger(subsystem: "com.tentacle", category: "terminal").info("[INTERACTION] terminal_reconnect")
        disconnect()
        statusKind = .connecting
        sendQueue.onFailure = { [weak self] error in
            self?.statusKind = .error(error.localizedDescription)
            self?.socket?.close()
        }
        // Never hold the owner across an idle receive or a retry delay.
        loop = Task { [weak self, client] in
            var failures = 0
            let isTailscaleTarget = HostEndpoints.isTailscaleAddress(client.connection.baseURL)
            while !Task.isCancelled {
                let sleepTask: Task<Void, Never>
                do {
                    guard let transport = try await self?.openTransport(isTailscaleTarget: isTailscaleTarget) else { return }
                    while true {
                        let event = try await transport.receive(timeout: self?.becameReadyAt == nil ? .seconds(12) : nil)
                        guard let self, !Task.isCancelled else { return }
                        try handle(event)
                        try Task.checkCancellation()
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    if isTailscaleTarget, let urlError = error as? URLError,
                       [.timedOut, .cannotConnectToHost, .networkConnectionLost, .secureConnectionFailed].contains(urlError.code) {
                        await EmbeddedTailscaleManager.shared.reportTransportFailure(
                            for: client.connection.baseURL,
                            timedOut: urlError.code == .timedOut
                        )
                    }
                    guard let self, !Task.isCancelled else { return }
                    let wasHealthy = becameReadyAt.map { $0.duration(to: .now) >= .seconds(15) } ?? false
                    endTransport()
                    let lost = Self.isSessionLost(error)
                    if lost || Self.requiresUserAction(error) {
                        statusKind = lost ? .lost(error.localizedDescription) : .error(error.localizedDescription)
                        streamToken = nil
                        lastAppliedSequence = 0
                        lastAppliedCoverageEpoch = 0
                        lastAppliedGridSize = nil
                        isAlternateScreenActive = false
                        isMouseTrackingActive = false
                        return
                    }
                    statusKind = .interrupted(error.localizedDescription)
                    failures = wasHealthy ? 1 : failures + 1
                    let delay = Self.backoffSeconds(failures: failures, wasHealthy: wasHealthy) * Double.random(in: 0.85...1.15)
                    sleepTask = Task { try? await Task.sleep(for: .seconds(delay)) }
                    backoffSleepTask = sleepTask
                }
                await sleepTask.value
                guard let self, !Task.isCancelled else { return }
                if backoffSleepTask == sleepTask {
                    backoffSleepTask = nil
                }
                if resetFailuresOnNextWake {
                    resetFailuresOnNextWake = false
                    failures = 0
                }
            }
        }
    }

    private func openTransport(isTailscaleTarget: Bool) async throws -> TerminalTransport {
        becameReadyAt = nil
        statusKind = .connecting
        if let known = resolvedTerminalRepliesSupport {
            supportsTerminalReplies = known
        } else {
            let info = try await client.info()
            try Task.checkCancellation()
            let supported = info.capabilities?.contains("terminalReplies") == true
            resolvedTerminalRepliesSupport = supported
            supportsTerminalReplies = supported
        }
        try Task.checkCancellation()
        if isTailscaleTarget {
            connectedTailscaleGeneration = EmbeddedTailscaleManager.shared.proxyGeneration
        }
        let transport = try await TerminalTransport(
            client: client,
            sessionId: sessionID,
            clientId: Self.installationID,
            device: Self.deviceRole,
            deviceName: Self.deviceDisplayName,
            cols: size?.cols,
            rows: size?.rows,
            fit: Self.deviceRole == "ios" ? (isFocused && preferMobileFit) : nil,
            intent: hasEverCompletedHandshake ? "reconnect" : "user",
            binary: true,
            flow: true,
            resumeToken: streamToken,
            resumeSequence: lastAppliedSequence > 0 ? lastAppliedSequence : nil,
            resumeEpoch: lastAppliedCoverageEpoch > 0 ? lastAppliedCoverageEpoch : nil,
            resumeCols: lastAppliedGridSize?.cols,
            resumeRows: lastAppliedGridSize?.rows
        )
        try Task.checkCancellation()
        socket = transport
        sendQueue.reset(sender: { try await transport.send($0) })
        return transport
    }

    private func cancelTransportTasks() {
        socket?.close()
        sendQueue.reset()
        renewal?.cancel()
        resizeTask?.cancel()
        ackFlushTask?.cancel()
    }

    private func endTransport() {
        cancelTransportTasks()
        socket = nil
        renewal = nil
        resizeTask = nil
        ackFlushTask = nil
        unackedOutputBytes = 0
        flowControlNegotiated = false
        lease = nil
        isWriter = false
        hasActiveWriter = false
        acquireInFlight = false
        pendingRestoreSize = nil
        hasDeferredScrollbackSync = false
        pendingInput.removeAll()
        scrollbackBytes.removeAll()
        pendingScrollbackGeneration = 0
    }

    /// Wakes a scheduled retry without restarting an in-flight connection.
    public func retryNow() {
        guard statusKind != .connecting, !statusKind.isConnected else { return }
        Logger(subsystem: "com.tentacle", category: "terminal").info("[INTERACTION] terminal_reconnect")
        if backoffSleepTask != nil {
            wakeFromBackoff(resetFailures: true)
        } else {
            connect()
        }
    }
    /// Stops the automatic reconnect loop and leaves the terminal detached.
    public func stopReconnecting() {
        guard loop != nil, !statusKind.isConnected else { return }
        Logger(subsystem: "com.tentacle", category: "terminal").info("[INTERACTION] terminal_reconnect_stop")
        disconnect()
    }
    public func disconnect() {
        resetResume()
        verifyTask?.cancel(); verifyTask = nil
        backoffSleepTask?.cancel(); backoffSleepTask = nil
        resetFailuresOnNextWake = false
        loop?.cancel()
        loop = nil
        endTransport()
        historyRestored = false
        isAlternateScreenActive = false
        isMouseTrackingActive = false
        supportsTerminalReplies = false
        becameReadyAt = nil
        statusKind = .detached
    }
    public func markLost(_ detail: String = L10n.string(.errorTerminalSessionGone)) {
        disconnect()
        streamToken = nil
        lastAppliedSequence = 0
        lastAppliedCoverageEpoch = 0
        lastAppliedGridSize = nil
        statusKind = .lost(detail)
    }
    public func acquire(takeover: Bool = false) { Logger(subsystem: "com.tentacle", category: "terminal").info("[INTERACTION] terminal_control"); send(TerminalCommand(type: "writer.acquire", takeover: takeover)) }
    public func release() { if let lease { send(TerminalCommand(type: "writer.release", leaseEpoch: lease)) } }
    /// Quietly ensure this attachment owns input when the user interacts with the terminal.
    public func prepareForInput() {
        guard socket != nil, statusKind.isConnected, Self.deviceRole != "ios" || isFocused else { return }
        if !isWriter && !acquireInFlight {
            acquireInFlight = true
            acquire(takeover: true)
        } else if let size, remoteSize?.cols != size.cols || remoteSize?.rows != size.rows {
            if Self.deviceRole == "macos" || shouldFitPhone {
                sendCurrentResize(force: true)
            }
        }
    }
    /// Re-asserts this client's viewport dimensions on the host when returning to the app/session.
    public func reclaimViewport() {
        guard isFocused, socket != nil, statusKind.isConnected else { return }
        let sizeMismatch = size.map { remoteSize?.cols != $0.cols || remoteSize?.rows != $0.rows } ?? false
        if Self.deviceRole == "macos" {
            if sizeMismatch {
                sendCurrentResize(force: true)
            }
            if !isWriter && !acquireInFlight {
                acquireInFlight = true
                acquire(takeover: true)
            }
        } else if shouldFitPhone && sizeMismatch {
            sendCurrentResize(force: true)
            if !isWriter && !hasActiveWriter && !acquireInFlight {
                acquireInFlight = true
                acquire(takeover: hasActiveWriter)
            }
        }
    }
    #if os(iOS)
    // Queue the release behind accepted input. Retain the socket and scrollback,
    // but stop advertising this pooled view as the grid owner.
    private func yieldMobileControl() {
        resizeTask?.cancel()
        pendingRestoreSize = nil
        guard isConnected else { return }
        if let size = size ?? remoteSize {
            send(TerminalCommand(type: "viewport", cols: size.cols, rows: size.rows, intent: "background"))
        }
        if isWriter {
            release()
            renewal?.cancel()
            renewal = nil
            lease = nil
            isWriter = false
        }
    }
    #endif

    public var composeDraft = ""
    public var draftAttachments: [TerminalAttachment] = []
    public var reviewPastes: Bool {
        get { UserDefaults.standard.bool(forKey: "paste.review." + client.connection.hostId) }
        set { UserDefaults.standard.set(newValue, forKey: "paste.review." + client.connection.hostId) }
    }
    public var sessionLabel = ""
    public var inputDestination: String {
        let label = sessionLabel.isEmpty ? title : sessionLabel
        return client.connection.displayLabel + " · " + (label.isEmpty ? String(sessionID.prefix(8)) : label)
    }
    public func submitPaste(_ data: Data, target: InputTarget) async -> Bool {
        guard insert(data, into: target) else { return false }
        await sendQueue.waitUntilIdle()
        return isConnected && inputTarget == target
    }
    private var focusRevision: UInt64 = 0
    public struct InputTarget: Equatable, Sendable {
        let host, session: String
        let stream, attachment: String?
        let lease: Int?
        let revision: UInt64
    }

    public var inputTarget: InputTarget {
        InputTarget(host: client.connection.hostId, session: sessionID, stream: streamToken,
                    attachment: attachmentID, lease: lease, revision: focusRevision)
    }

    public func resolveAttachment(_ file: TerminalAttachment) async throws -> String {
        try await file.resolve(client: client, session: sessionID)
    }

    public func insert(_ bytes: Data, into target: InputTarget) -> Bool {
        guard !bytes.isEmpty, isFocused, isConnected, isWriter, let lease, target == inputTarget else { return false }
        guard sendQueue.enqueue(TerminalCommand(type: "input", leaseEpoch: lease, rawData: bytes)) else {
            onInputRejected?(L10n.string(.errorTerminalInputQueueFull))
            return false
        }
        pendingResume = nil
        return true
    }

    public func input(_ bytes: Data) {
        guard !bytes.isEmpty, Self.deviceRole != "ios" || isFocused else { return }
        pendingResume = nil
        if isWriter, let lease {
            sendInputBytes(bytes, lease: lease)
            return
        }
        guard statusKind == .connecting || (socket != nil && statusKind.isConnected) else { return }
        guard pendingInput.count + bytes.count <= Self.maxPendingInputBytes else {
            onInputRejected?(L10n.string(.errorTerminalInputQueueFull))
            return
        }
        pendingInput.append(bytes)
        if socket != nil && statusKind.isConnected && !acquireInFlight {
            acquireInFlight = true
            acquire(takeover: true)
        }
    }
    private func sendInputBytes(_ bytes: Data, lease: Int) {
        if !sendQueue.enqueue(TerminalCommand(type: "input", leaseEpoch: lease, rawData: bytes)) {
            onInputRejected?(L10n.string(.errorTerminalInputQueueFull))
        }
    }
    public func protocolReply(_ bytes: Data) {
        guard supportsTerminalReplies, socket != nil, !bytes.isEmpty, bytes.count <= 4096 else { return }
        send(TerminalCommand(type: "terminal.reply", rawData: bytes))
    }
    public func reportDesktopBaseline(cols: Int, rows: Int) {
        let clamped = (cols: max(1, min(500, cols)), rows: max(1, min(300, rows)))
        size = clamped
        guard socket != nil, statusKind.isConnected else { return }
        send(TerminalCommand(type: "desktop.baseline", cols: clamped.cols, rows: clamped.rows))
    }
    public func sendCadence(_ mode: TerminalCadence) {
        guard socket != nil, statusKind.isConnected else { return }
        send(TerminalCommand(type: "cadence", mode: mode.rawValue))
    }
    private func recordConsumedBytes(_ count: Int) {
        guard flowControlNegotiated, count > 0, socket != nil else { return }
        unackedOutputBytes += count
        if unackedOutputBytes >= 128 * 1024 {
            flushAckNow()
            return
        }
        guard ackFlushTask == nil else { return }
        ackFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self else { return }
            self.flushAckNow()
        }
    }
    private func flushAckNow() {
        ackFlushTask?.cancel()
        ackFlushTask = nil
        guard flowControlNegotiated, unackedOutputBytes > 0, socket != nil else {
            unackedOutputBytes = 0
            return
        }
        let ackBytes = unackedOutputBytes
        unackedOutputBytes = 0
        send(TerminalCommand(type: "ack", bytes: ackBytes, sequence: lastAppliedSequence))
    }
    public func setSoftKeyboardVisible(_ visible: Bool) {
        let shouldFlushDeferred = viewportRefitPolicy.setSoftKeyboardVisible(visible)
        guard shouldFlushDeferred, socket != nil, statusKind.isConnected else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.sendCurrentResize(force: self.preferMobileFit)
        }
    }

    public func resize(cols: Int, rows: Int) {
        let clamped = (cols: max(1, min(500, cols)), rows: max(1, min(300, rows)))
        if size?.cols == clamped.cols && size?.rows == clamped.rows { return }
        size = clamped
        guard socket != nil else { return }
        #if os(iOS)
        let reportedCols = reportedViewportCols(for: clamped)
        if viewportRefitPolicy.evaluateResize(
            cols: reportedCols,
            rows: clamped.rows,
            isAlternateScreen: isAlternateScreenActive
        ) == .deferUntilKeyboardHide {
            resizeTask?.cancel()
            resizeTask = nil
            return
        }
        #endif
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, let self else { return }
            self.sendCurrentResize(force: self.preferMobileFit)
        }
    }
    public func requestScrollbackSync(force: Bool = false) {
        guard socket != nil else { return }
        hasDeferredScrollbackSync = false
        send(TerminalCommand(type: "scrollback.sync", force: force ? true : nil))
    }
    public func flushDeferredScrollbackSyncIfNeeded() {
        guard hasDeferredScrollbackSync, socket != nil, statusKind.isConnected else { return }
        requestScrollbackSync(force: true)
    }
    /// A prepared display frame resets scrollback. While the reader is off the
    /// bottom, keep the lines they are looking at and refresh once they return.
    public func deferAuthoritativeDisplay() {
        hasDeferredScrollbackSync = true
    }
    private func sendCurrentResize(force: Bool, intent: String? = "user") {
        guard let size, socket != nil, Self.deviceRole != "ios" || isFocused else { return }
        let cols = reportedViewportCols(for: size)
        viewportRefitPolicy.recordReported(cols: cols, rows: size.rows)
        if isWriter, let lease {
            send(TerminalCommand(type: "resize", force: force ? true : nil, leaseEpoch: lease, cols: cols, rows: size.rows, intent: intent))
        } else {
            send(TerminalCommand(type: "viewport", force: force ? true : nil, cols: cols, rows: size.rows, intent: intent))
        }
    }
    /// With mobile-fit off, never report the phone viewport as narrower than
    /// the remote pane or the Host would shrink the shared tmux window and
    /// truncate full-screen output before the client can scroll to it.
    private func reportedViewportCols(for size: (cols: Int, rows: Int)) -> Int {
        guard Self.deviceRole == "ios", !preferMobileFit else { return size.cols }
        return max(size.cols, remoteSize?.cols ?? 0)
    }
    private func restoreRemoteSize(_ target: (cols: Int, rows: Int)) {
        guard socket != nil else { return }
        if isWriter, let lease {
            send(TerminalCommand(type: "resize", force: nil, leaseEpoch: lease, cols: target.cols, rows: target.rows))
            return
        }
        pendingRestoreSize = target
        if !acquireInFlight {
            acquireInFlight = true
            acquire(takeover: hasActiveWriter)
        }
    }
    /// Seeds the pre-fit desktop width from session metadata, because the
    /// Host applies the mobile-fit resize before sending the ready event.
    public func rememberDesktopSize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        if let current = desktopRemoteSize, current.cols >= cols { return }
        desktopRemoteSize = (cols, rows)
    }
    #if os(iOS)
    public func setAlternateScreenActive(_ active: Bool, mouseTracking: Bool? = nil) {
        if isAlternateScreenActive != active {
            isAlternateScreenActive = active
        }
        if let mouseTracking, isMouseTrackingActive != mouseTracking {
            isMouseTrackingActive = mouseTracking
        } else if !active, isMouseTrackingActive {
            isMouseTrackingActive = false
        }
    }
    #else
    public func setAlternateScreenActive(_ active: Bool, mouseTracking: Bool? = nil) {}
    #endif
    private var shouldFitPhone: Bool { preferMobileFit }
    public func updateCurrentDirectory(_ path: String) {
        guard !path.isEmpty, currentDirectory != path else { return }
        currentDirectory = path
        onMetadataChanged?(path, nil, nil)
    }
    public func history() async throws -> String { try await client.history(sessionID) }
    public func sessionDiff() async throws -> RemoteSessionDiff {
        try await client.sessionDiff(sessionID: sessionID)
    }
    public func submitDiffComments(_ payload: DiffCommentsPayload) async throws -> DiffCommentsResponse {
        try await client.submitDiffComments(sessionID: sessionID, payload: payload)
    }
    public func sessionTranscript(turns: Int = 0, before: Int? = nil) async throws -> RemoteSessionTranscript {
        try await client.sessionTranscript(sessionID: sessionID, turns: turns, before: before)
    }

    public func previewFile(path: String) async throws -> RemoteFilePreview {
        try await client.previewFile(sessionID: sessionID, path: path)
    }
    public func downloadFile(path: String) async throws -> RemoteFileDownload {
        try await client.downloadFile(sessionID: sessionID, path: path)
    }
    public func downloadThumbnail(path: String, maxDimension: Int = 2048) async throws -> RemoteFileDownload {
        try await client.downloadThumbnail(sessionID: sessionID, path: path, maxDimension: maxDimension)
    }
    public func resolveFiles(paths: [String]) async throws -> [RemoteFileMetadata] {
        try await client.resolveFiles(sessionID: sessionID, paths: paths)
    }
    public func fetchURLPreview(_ url: URL) async throws -> RemoteFilePreview {
        try await client.fetchURLPreview(sessionID: sessionID, url: url)
    }
    public func proxyRequest(_ request: RemoteProxyRequest) async throws -> RemoteProxyResponse {
        try await client.proxyRequest(sessionID: sessionID, request: request)
    }
    private func send(_ command: TerminalCommand) {
        sendQueue.enqueue(command)
    }
    func handle(_ event: TerminalEvent) throws {
        switch event.type {
        case "agent.cleared":
            resetResume()
        case "ready":
            resetResume()
            if let nonce = event.resumeNonce, !nonce.isEmpty {
                resumeNonce = nonce
                resumeAgent = event.resumeAgent
            }
            guard let attachment = event.attachmentId, !attachment.isEmpty, let epoch = event.epoch, !epoch.isEmpty else { throw ServiceError(L10n.string(.errorTerminalInvalidHandshake)) }
            let resumed = event.resumed == true
            let startSequence = max(0, event.sequence ?? 0)
            attachmentID = attachment
            cursor.reset(epoch: epoch, sequence: startSequence)
            lastAppliedSequence = UInt64(startSequence)
            if let token = event.streamToken, !token.isEmpty {
                streamToken = token
            }
            if let coverage = event.coverageEpoch, coverage > 0 {
                lastAppliedCoverageEpoch = UInt64(coverage)
            }
            // A reconnect invalidates any partially received snapshot. Resume
            // continues output; a fresh ready follows with a complete snapshot.
            scrollbackBytes.removeAll()
            pendingScrollbackGeneration = 0
            if !resumed {
                pendingRestoreSize = nil
                hasDeferredScrollbackSync = false
                historyRestored = false
                scrollbackTruncated = false
                appliedScrollbackGeneration = max(0, event.generation ?? 0)
            }
            if let cols = event.cols, let rows = event.rows {
                remoteSize = (cols, rows)
                lastAppliedGridSize = (cols, rows)
                #if os(iOS)
                // Remember the pre-fit pane width so turning mobile fit off
                // later can restore the desktop layout for reading a diff.
                if cols > (desktopRemoteSize?.cols ?? 0) && (size == nil || cols > (size?.cols ?? 0)) {
                    desktopRemoteSize = (cols, rows)
                }
                #endif
            }
            if let desktop = event.desktopAttached { desktopAttached = desktop }
            if event.layoutDriver != nil || event.driverDevice != nil {
                layoutDriver = TerminalLayoutDriver.parse(driver: event.layoutDriver, device: event.driverDevice)
            }
            flowControlNegotiated = event.flow == true
            unackedOutputBytes = 0
            ackFlushTask?.cancel()
            ackFlushTask = nil
            hasEverCompletedHandshake = true
            var metadataUpdated = false
            if let cwd = event.cwd, !cwd.isEmpty {
                currentDirectory = cwd
                metadataUpdated = true
            }
            if let branch = event.gitBranch {
                gitBranch = branch
                metadataUpdated = true
            }
            if let agent = event.agent {
                activeAgent = agent
                metadataUpdated = true
            }
            if event.tokenUsage != tokenUsage {
                tokenUsage = event.tokenUsage
                onTokenUsageChanged?(event.tokenUsage)
            }
            if metadataUpdated {
                onMetadataChanged?(currentDirectory, event.gitBranch, event.agent)
            }
            hasActiveWriter = event.writer != nil
            lease = nil; isWriter = false; acquireInFlight = false
            if !resumed { reset?() }
            becameReadyAt = .now
            EmbeddedTailscaleManager.shared.reportTransportSuccess(for: client.connection.baseURL)
            statusKind = .connected
            onReady?()
            #if os(iOS)
            isAlternateScreenActive = event.alternate == true
            isMouseTrackingActive = event.mouseTracking ?? (event.alternate == true)
            #endif
            if let size {
                let cols = reportedViewportCols(for: size)
                viewportRefitPolicy.recordReported(cols: cols, rows: size.rows)
                let shouldSendInitialViewport = !(Self.deviceRole == "macos" && layoutDriver.isMobile)
                if shouldSendInitialViewport && (Self.deviceRole != "ios" || isFocused) {
                    send(TerminalCommand(
                        type: "viewport",
                        force: (Self.deviceRole == "ios" && shouldFitPhone) ? true : nil,
                        cols: cols,
                        rows: size.rows,
                        intent: resumed ? "reconnect" : "user"
                    ))
                } else if Self.deviceRole == "macos" {
                    send(TerminalCommand(type: "desktop.baseline", cols: cols, rows: size.rows))
                }
            }
            if !isFocused {
                sendCadence(.background)
                #if os(iOS)
                yieldMobileControl()
                #endif
            }
            let needsMobileFitTakeover = Self.deviceRole == "ios" && isFocused
                && shouldFitPhone
                && size.map { remoteSize?.cols != $0.cols || remoteSize?.rows != $0.rows } == true
            if !pendingInput.isEmpty {
                acquireInFlight = true
                acquire(takeover: hasActiveWriter)
            } else if needsMobileFitTakeover && !hasActiveWriter {
                // Fallback for older hosts that ignore ?fit=1 and viewport(force:true):
                // acquire writer so resize(force:true) still adapts tmux to mobile width.
                acquireInFlight = true
                acquire(takeover: hasActiveWriter)
            } else if isFocused && !acquireInFlight && (!hasActiveWriter || automaticallyAcquireInput) {
                acquireInFlight = true
                acquire(takeover: false)
            }
        case "session.alternate":
            if let alternate = event.alternate {
                setAlternateScreenActive(alternate, mouseTracking: event.mouseTracking)
            }
        case "session.history":
            historyRestored = event.source == "transcript"
            if historyRestored {
                onHistoryRestored?()
            }
        case "session.metadata":
            let nextCwd = (event.cwd?.isEmpty == false) ? event.cwd! : currentDirectory
            let nextBranch = event.gitBranch ?? ""
            let nextAgent = event.agent ?? activeAgent
            let agentChanged = event.agent != nil && nextAgent != activeAgent
            let changed = nextCwd != currentDirectory || nextBranch != gitBranch || agentChanged
            currentDirectory = nextCwd
            gitBranch = nextBranch
            if let eventAgent = event.agent {
                activeAgent = eventAgent
            }
            let nextTokenUsage: RemoteSessionTokenUsage?
            if let usage = event.tokenUsage {
                nextTokenUsage = usage
            } else if nextAgent.isEmpty || agentChanged {
                nextTokenUsage = nil
            } else {
                nextTokenUsage = tokenUsage
            }
            if nextTokenUsage != tokenUsage {
                tokenUsage = nextTokenUsage
                onTokenUsageChanged?(nextTokenUsage)
            }
            if changed {
                onMetadataChanged?(nextCwd, nextBranch, event.agent)
            }
        case "output":
            if let data = try cursor.consume(event) {
                lastAppliedSequence = UInt64(cursor.sequence)
                recordConsumedBytes(data.count)
                output?(data)
            }
        case "scrollback":
            let data: Data
            if let raw = event.rawData {
                data = raw
            } else if let encoded = event.data, let decoded = Data(base64Encoded: encoded) {
                data = decoded
            } else {
                scrollbackBytes.removeAll()
                throw ServiceError(L10n.string(.errorTerminalOutputFormat))
            }
            guard scrollbackBytes.count + data.count <= 16 * 1024 * 1024 else {
                scrollbackBytes.removeAll()
                throw ServiceError(L10n.string(.errorTerminalOutputFormat))
            }
            if let generation = event.generation, generation > 0 {
                pendingScrollbackGeneration = max(pendingScrollbackGeneration, generation)
            }
            scrollbackAlternate = event.alternate == true
            if let cols = event.snapshotCols, let rows = event.snapshotRows, cols > 0, rows > 0 {
                scrollbackCols = cols
                scrollbackRows = rows
            } else {
                scrollbackCols = nil
                scrollbackRows = nil
            }
            scrollbackBytes.append(data)
            if event.more != true {
                scrollbackTruncated = event.truncated == true
                let generation = pendingScrollbackGeneration
                pendingScrollbackGeneration = 0
                guard generation == 0
                    || appliedScrollbackGeneration == 0
                    || generation >= appliedScrollbackGeneration else {
                    scrollbackBytes.removeAll()
                    return
                }
                if isUserScrolling?() != true {
                    hasDeferredScrollbackSync = false
                    if generation > 0 {
                        appliedScrollbackGeneration = generation
                    }
                    if let scrollbackFrame {
                        scrollbackFrame(TerminalScrollbackFrame(
                            data: scrollbackBytes,
                            alternate: scrollbackAlternate,
                            cols: scrollbackCols,
                            rows: scrollbackRows
                        ))
                    } else {
                        scrollbackSnapshot?(scrollbackBytes)
                    }
                } else {
                    hasDeferredScrollbackSync = true
                }
                scrollbackBytes.removeAll()
                scrollbackAlternate = false
                scrollbackCols = nil
                scrollbackRows = nil
            }
        case "resized", "session.layout":
            if let cols = event.cols, let rows = event.rows {
                remoteSize = (cols, rows)
                lastAppliedGridSize = (cols, rows)
                #if os(iOS)
                if let size, cols > size.cols, cols > (desktopRemoteSize?.cols ?? 0) {
                    desktopRemoteSize = (cols, rows)
                }
                #endif
            }
            if event.layoutDriver != nil || event.driverDevice != nil {
                layoutDriver = TerminalLayoutDriver.parse(driver: event.layoutDriver, device: event.driverDevice)
            }
            if let desktop = event.desktopAttached {
                let wasDesktop = desktopAttached
                desktopAttached = desktop
                // If desktop disconnected while iPhone is the active writer, seamlessly adapt tmux to iPhone.
                if wasDesktop && !desktop && isWriter {
                    sendCurrentResize(force: shouldFitPhone)
                }
            }
        case "session.alert":
            if let kind = event.alertKind {
                onSessionAlert?(kind, event.alertTitle, event.alertBody)
            }
        case "writer":
            if case .exited = statusKind { return }
            let wasWriter = isWriter
            let previousLease = lease
            hasActiveWriter = event.writer != nil
            isWriter = event.writer?.attachmentId == attachmentID && event.writer != nil
            lease = isWriter ? event.writer?.leaseEpoch : nil
            if !statusKind.isFailure {
                statusKind = .connected
            }
            if isWriter, let lease {
                let newlyAcquired = !wasWriter || previousLease != lease
                acquireInFlight = false
                if !pendingInput.isEmpty {
                    let buffered = pendingInput
                    pendingInput.removeAll(keepingCapacity: false)
                    sendInputBytes(buffered, lease: lease)
                }
                if let pendingResume {
                    resolveResume(continueAgent: pendingResume)
                } else if newlyAcquired && isFocused && isLocalHost && pendingInput.isEmpty {
                    #if os(macOS)
                    if let agent = resumeAgent, UserDefaults.standard.bool(forKey: Self.autoResumeKey(agent)) {
                        resolveResume(continueAgent: true)
                    }
                    #endif
                }
                #if os(iOS)
                // An acquisition may have been in flight when the user switched panes.
                if !isFocused {
                    yieldMobileControl()
                    return
                }
                #endif
                // Only resize tmux on initial lease acquisition when dimensions actually differ,
                // not on every 10-second writer.renew heartbeat or when handshake/viewport already matched.
                if newlyAcquired {
                    if let restore = pendingRestoreSize {
                        pendingRestoreSize = nil
                        send(TerminalCommand(type: "resize", force: nil, leaseEpoch: lease, cols: restore.cols, rows: restore.rows))
                    } else if let size,
                              remoteSize?.cols != reportedViewportCols(for: size) || remoteSize?.rows != size.rows {
                        sendCurrentResize(force: shouldFitPhone)
                    }
                }
                if renewal == nil || newlyAcquired {
                    renewal?.cancel()
                    renewal = Task { [weak self] in
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .seconds(10)) } catch { return }
                            guard let self, let lease = self.lease else { return }
                            self.send(TerminalCommand(type: "writer.renew", leaseEpoch: lease))
                        }
                    }
                }
            } else {
                renewal?.cancel()
                renewal = nil
                if !pendingInput.isEmpty && !acquireInFlight {
                    acquireInFlight = true
                    acquire(takeover: true)
                } else if event.writer == nil && isFocused && !acquireInFlight {
                    // Reclaim control & restore desktop dimensions once another device disconnects.
                    acquireInFlight = true
                    acquire(takeover: false)
                }
            }
        case "exit": statusKind = .exited(event.exitCode ?? -1); streamToken = nil; lastAppliedSequence = 0; lastAppliedCoverageEpoch = 0; lastAppliedGridSize = nil; isWriter = false; hasActiveWriter = false; lease = nil; acquireInFlight = false; pendingRestoreSize = nil; hasDeferredScrollbackSync = false; historyRestored = false; isAlternateScreenActive = false; isMouseTrackingActive = false; pendingInput.removeAll(keepingCapacity: false); renewal?.cancel()
        case "error":
            pendingResume = nil
            if event.code == "WRITER_CONFLICT" {
                acquireInFlight = false
                isWriter = false
                lease = nil
                if !pendingInput.isEmpty {
                    acquireInFlight = true
                    acquire(takeover: true)
                }
            } else {
                acquireInFlight = false
                pendingInput.removeAll(keepingCapacity: false)
                statusKind = .error(L10n.localizedBackendError(code: event.code, message: event.message))
            }
        default: break
        }
    }
    static func backoffSeconds(failures: Int, wasHealthy: Bool) -> Double {
        switch failures {
        case ...1: return wasHealthy ? 0.5 : 1.0
        case 2: return 2.0
        case 3: return 4.0
        case 4: return 8.0
        default: return 15.0
        }
    }
    static func isSessionLost(_ error: Error) -> Bool {
        if let error = error as? ServiceError {
            return error.httpStatus == 410 || error.code == "SESSION_LOST"
        }
        return false
    }
    static func requiresUserAction(_ error: Error) -> Bool {
        if let error = error as? ServiceError { return !error.retryable }
        if let error = error as? URLError {
            // Note: `.secureConnectionFailed` (-1200) frequently occurs on transient cellular/DERP
            // TLS handshake drops and should be retried. Genuine pin mismatches surface as a
            // non-retryable `ServiceError` from `HostClient`/`TerminalTransport`.
            return [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                    .serverCertificateNotYetValid, .userAuthenticationRequired,
                    .userCancelledAuthentication, .badURL, .unsupportedURL].contains(error.code)
        }
        return error is DecodingError
    }
    private static var deviceDisplayName: String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        return "Mac"
        #endif
    }
    private static var installationID: String {
        if let value = UserDefaults.standard.string(forKey: "terminalClientID") { return value }
        let value = UUID().uuidString; UserDefaults.standard.set(value, forKey: "terminalClientID"); return value
    }
}
