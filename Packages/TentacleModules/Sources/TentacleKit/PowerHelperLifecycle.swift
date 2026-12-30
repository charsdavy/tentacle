import Foundation

/// Platform-agnostic mirror of `SMAppService.Status` for the privileged closed-display helper.
public enum PowerHelperServiceStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

/// Outcome of reconciling or ensuring registration of the privileged closed-display LaunchDaemon.
public struct PowerHelperReconciliationOutcome: Equatable, Sendable {
    public let finalStatus: PowerHelperServiceStatus
    public let plistDigestToPersist: String?
    public let helperDigestToPersist: String?
    public let didUnregister: Bool
    public let registerAttempts: Int

    public init(
        finalStatus: PowerHelperServiceStatus,
        plistDigestToPersist: String?,
        helperDigestToPersist: String? = nil,
        didUnregister: Bool,
        registerAttempts: Int
    ) {
        self.finalStatus = finalStatus
        self.plistDigestToPersist = plistDigestToPersist
        self.helperDigestToPersist = helperDigestToPersist
        self.didUnregister = didUnregister
        self.registerAttempts = registerAttempts
    }
}

/// Coordinates `SMAppService.daemon` registration, launch self-healing, and safe re-registration
/// across macOS `backgroundtaskmanagementd` coalescing delays (~500ms).
public enum PowerHelperLifecycle {
    /// Wait strictly longer than BTM's ~500ms `userDataDidChange` coalescing window after `unregister()`.
    public static let defaultUnregisterSettleDelay: Duration = .milliseconds(700)
    /// Retry backoff schedule when `register()` hits a transient BTM race (`EPERM` while still `.notRegistered`).
    public static let defaultRegisterRetryDelays: [Duration] = [
        .milliseconds(400),
        .milliseconds(800),
        .milliseconds(1200),
    ]

    public struct ServiceClient: Sendable {
        public let status: @Sendable () -> PowerHelperServiceStatus
        public let register: @Sendable () throws -> Void
        public let unregister: @Sendable () async throws -> Void
        public let sleep: @Sendable (Duration) async throws -> Void

        public init(
            status: @escaping @Sendable () -> PowerHelperServiceStatus,
            register: @escaping @Sendable () throws -> Void,
            unregister: @escaping @Sendable () async throws -> Void,
            sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) {
            self.status = status
            self.register = register
            self.unregister = unregister
            self.sleep = sleep
        }
    }

    /// Reconciles the closed-display LaunchDaemon when Tentacle launches.
    ///
    /// - Never registers the daemon when `closedDisplayEnabled` is `false`.
    /// - Self-heals when `closedDisplayEnabled` is `true` and the daemon ended up `.notRegistered`
    ///   (for example after an interrupted refresh).
    /// - Re-registers when the LaunchDaemon plist changes or when the bundled helper binary changes.
    ///   `EWFILT_VNODE` only helps while the daemon is already running; after an app update
    ///   `launchd` can keep a stale LWCR and fail every respawn with `EX_CONFIG`.
    public static func reconcileOnLaunch(
        closedDisplayEnabled: Bool,
        currentPlistDigest: String?,
        recordedPlistDigest: String?,
        currentHelperDigest: String? = nil,
        recordedHelperDigest: String? = nil,
        client: ServiceClient,
        unregisterSettleDelay: Duration = defaultUnregisterSettleDelay,
        registerRetryDelays: [Duration] = defaultRegisterRetryDelays
    ) async throws -> PowerHelperReconciliationOutcome {
        let initialStatus = client.status()
        switch initialStatus {
        case .notRegistered, .notFound:
            guard closedDisplayEnabled else {
                return PowerHelperReconciliationOutcome(
                    finalStatus: initialStatus,
                    plistDigestToPersist: nil,
                    helperDigestToPersist: nil,
                    didUnregister: false,
                    registerAttempts: 0
                )
            }
            let attempts = try await registerWithRetry(client: client, retryDelays: registerRetryDelays)
            let finalStatus = client.status()
            return PowerHelperReconciliationOutcome(
                finalStatus: finalStatus,
                plistDigestToPersist: finalStatus == .enabled ? currentPlistDigest : nil,
                helperDigestToPersist: finalStatus == .enabled ? currentHelperDigest : nil,
                didUnregister: false,
                registerAttempts: attempts
            )

        case .enabled:
            let plistChanged = recordedPlistDigest != nil
                && currentPlistDigest != nil
                && recordedPlistDigest != currentPlistDigest
            // A nil recorded digest means this build predates helper-digest tracking (or a
            // launchd LWCR repair is needed); refresh once so the daemon starts from the
            // installed executable instead of a stale registration.
            let helperChanged = currentHelperDigest != nil && recordedHelperDigest != currentHelperDigest
            if plistChanged || helperChanged {
                let attempts = try await reregisterSafely(
                    client: client,
                    unregisterSettleDelay: unregisterSettleDelay,
                    registerRetryDelays: registerRetryDelays
                )
                let finalStatus = client.status()
                return PowerHelperReconciliationOutcome(
                    finalStatus: finalStatus,
                    plistDigestToPersist: finalStatus == .enabled ? currentPlistDigest : nil,
                    helperDigestToPersist: finalStatus == .enabled ? currentHelperDigest : nil,
                    didUnregister: true,
                    registerAttempts: attempts
                )
            }
            return PowerHelperReconciliationOutcome(
                finalStatus: .enabled,
                plistDigestToPersist: currentPlistDigest,
                helperDigestToPersist: currentHelperDigest,
                didUnregister: false,
                registerAttempts: 0
            )

        case .requiresApproval:
            return PowerHelperReconciliationOutcome(
                finalStatus: .requiresApproval,
                plistDigestToPersist: nil,
                helperDigestToPersist: nil,
                didUnregister: false,
                registerAttempts: 0
            )
        }
    }

    /// Ensures the LaunchDaemon is registered when the user enables or repairs closed-display mode.
    public static func ensureRegisteredForEnable(
        closedDisplayState: String?,
        currentPlistDigest: String?,
        recordedPlistDigest: String?,
        currentHelperDigest: String? = nil,
        recordedHelperDigest: String? = nil,
        client: ServiceClient,
        unregisterSettleDelay: Duration = defaultUnregisterSettleDelay,
        registerRetryDelays: [Duration] = defaultRegisterRetryDelays
    ) async throws -> PowerHelperReconciliationOutcome {
        let initialStatus = client.status()
        switch initialStatus {
        case .enabled:
            let plistChanged = recordedPlistDigest != nil
                && currentPlistDigest != nil
                && recordedPlistDigest != currentPlistDigest
            let helperChanged = currentHelperDigest != nil && recordedHelperDigest != currentHelperDigest
            let helperUnhealthy = closedDisplayState == "error"
                || closedDisplayState == "needsApproval"
                || closedDisplayState == "unavailable"
            if plistChanged || helperChanged || helperUnhealthy {
                let attempts = try await reregisterSafely(
                    client: client,
                    unregisterSettleDelay: unregisterSettleDelay,
                    registerRetryDelays: registerRetryDelays
                )
                let finalStatus = client.status()
                return PowerHelperReconciliationOutcome(
                    finalStatus: finalStatus,
                    plistDigestToPersist: finalStatus == .enabled ? currentPlistDigest : nil,
                    helperDigestToPersist: finalStatus == .enabled ? currentHelperDigest : nil,
                    didUnregister: true,
                    registerAttempts: attempts
                )
            }
            return PowerHelperReconciliationOutcome(
                finalStatus: .enabled,
                plistDigestToPersist: currentPlistDigest,
                helperDigestToPersist: currentHelperDigest,
                didUnregister: false,
                registerAttempts: 0
            )

        case .requiresApproval:
            return PowerHelperReconciliationOutcome(
                finalStatus: .requiresApproval,
                plistDigestToPersist: nil,
                helperDigestToPersist: nil,
                didUnregister: false,
                registerAttempts: 0
            )

        case .notRegistered, .notFound:
            let attempts = try await registerWithRetry(client: client, retryDelays: registerRetryDelays)
            let finalStatus = client.status()
            return PowerHelperReconciliationOutcome(
                finalStatus: finalStatus,
                plistDigestToPersist: finalStatus == .enabled ? currentPlistDigest : nil,
                helperDigestToPersist: finalStatus == .enabled ? currentHelperDigest : nil,
                didUnregister: false,
                registerAttempts: attempts
            )
        }
    }

    /// Maps the combination of `power-settings.json`, Host runtime status, and `SMAppService` status
    /// into the UI status key so System Settings approval is only requested when `SMAppService`
    /// actually reports `.requiresApproval`.
    public static func closedDisplayStatusKey(
        closedDisplayEnabled: Bool,
        hostRunning: Bool,
        powerModeIsOff: Bool,
        serviceStatus: PowerHelperServiceStatus,
        runtimeClosedDisplayState: String?
    ) -> L10nKey {
        guard closedDisplayEnabled else { return .hostClosedDisabled }
        if serviceStatus == .requiresApproval { return .hostClosedApproval }
        guard hostRunning, !powerModeIsOff else { return .hostClosedInactive }
        if runtimeClosedDisplayState == "active" { return .hostClosedActive }
        if runtimeClosedDisplayState == "lowBattery" { return .hostClosedLowBattery }
        if serviceStatus == .notRegistered || serviceStatus == .notFound {
            return .hostClosedNotRegistered
        }
        switch runtimeClosedDisplayState {
        case "needsApproval", "unavailable": return .hostClosedHelperUnavailable
        case "error": return .hostClosedFailed
        default: return .hostClosedInactive
        }
    }

    /// Whether the UI should offer one-click helper re-registration instead of System Settings approval.
    public static func shouldOfferReregister(
        closedDisplayEnabled: Bool,
        serviceStatus: PowerHelperServiceStatus,
        runtimeClosedDisplayState: String?
    ) -> Bool {
        guard closedDisplayEnabled else { return false }
        switch serviceStatus {
        case .notRegistered, .notFound:
            return true
        case .enabled:
            return runtimeClosedDisplayState == "needsApproval"
                || runtimeClosedDisplayState == "unavailable"
                || runtimeClosedDisplayState == "error"
        case .requiresApproval:
            return false
        }
    }

    private static func reregisterSafely(
        client: ServiceClient,
        unregisterSettleDelay: Duration,
        registerRetryDelays: [Duration]
    ) async throws -> Int {
        try await client.unregister()
        try await client.sleep(unregisterSettleDelay)
        for _ in 0..<3 where client.status() == .enabled {
            try await client.sleep(.milliseconds(250))
        }
        return try await registerWithRetry(client: client, retryDelays: registerRetryDelays)
    }

    private static func registerWithRetry(
        client: ServiceClient,
        retryDelays: [Duration]
    ) async throws -> Int {
        var attempts = 0
        while true {
            attempts += 1
            do {
                try client.register()
                return attempts
            } catch {
                let statusAfterFailure = client.status()
                // When macOS requires administrator approval on first registration, SMAppService
                // throws EPERM while transitioning the item into `.requiresApproval`. Treat that
                // as registered-awaiting-approval rather than failing the toggle.
                if statusAfterFailure == .requiresApproval {
                    return attempts
                }
                let isRetryableRace = isTransientPermissionError(error)
                    && (statusAfterFailure == .notRegistered || statusAfterFailure == .notFound)
                guard isRetryableRace, attempts - 1 < retryDelays.count else {
                    throw error
                }
                try await client.sleep(retryDelays[attempts - 1])
            }
        }
    }

    private static func isTransientPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EPERM) {
            return true
        }
        if nsError.code == Int(EPERM) && nsError.domain.localizedCaseInsensitiveContains("SMAppService") {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTransientPermissionError(underlying)
        }
        return false
    }
}
