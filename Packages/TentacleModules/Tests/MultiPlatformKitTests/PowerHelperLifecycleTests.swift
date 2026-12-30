import Foundation
import Testing
import TentacleKit

private final class FakePowerService: @unchecked Sendable {
    var status: PowerHelperServiceStatus
    var events: [String] = []
    var sleeps: [Duration] = []
    var registerHandler: ((Int, FakePowerService) throws -> Void)?
    var unregisterHandler: ((FakePowerService) async throws -> Void)?
    private var registerCalls = 0

    init(status: PowerHelperServiceStatus) {
        self.status = status
    }

    func makeClient() -> PowerHelperLifecycle.ServiceClient {
        PowerHelperLifecycle.ServiceClient(
            status: { [self] in self.status },
            register: { [self] in
                self.registerCalls += 1
                self.events.append("register#\(self.registerCalls)")
                if let handler = self.registerHandler {
                    try handler(self.registerCalls, self)
                } else {
                    self.status = .enabled
                }
            },
            unregister: { [self] in
                self.events.append("unregister")
                if let handler = self.unregisterHandler {
                    try await handler(self)
                } else {
                    self.status = .notRegistered
                }
            },
            sleep: { [self] duration in
                self.sleeps.append(duration)
                self.events.append("sleep")
            }
        )
    }
}

struct PowerHelperLifecycleTests {
    @Test func launchDoesNotRegisterWhenClosedDisplayIsDisabled() async throws {
        let fake = FakePowerService(status: .notRegistered)
        let outcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: false,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: nil,
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .notRegistered, plistDigestToPersist: nil, didUnregister: false, registerAttempts: 0))
        #expect(fake.events.isEmpty)
    }

    @Test func launchSelfHealsNotRegisteredDaemonWhenClosedDisplayIsEnabled() async throws {
        let fake = FakePowerService(status: .notRegistered)
        let outcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: true,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: nil,
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", didUnregister: false, registerAttempts: 1))
        #expect(fake.events == ["register#1"])
    }

    @Test func launchDoesNotUnregisterEnabledDaemonWhenPlistAndHelperAreUnchanged() async throws {
        let fake = FakePowerService(status: .enabled)
        // First run after migration (recordedPlistDigest == nil) records plist digest without unregistering.
        let migrationOutcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: true,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: nil,
            currentHelperDigest: "helper-v1",
            recordedHelperDigest: "helper-v1",
            client: fake.makeClient()
        )
        #expect(migrationOutcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", helperDigestToPersist: "helper-v1", didUnregister: false, registerAttempts: 0))
        #expect(fake.events.isEmpty)

        // Subsequent app launch with identical plist and helper never unregisters.
        let rebuildOutcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: true,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: "plist-v1",
            currentHelperDigest: "helper-v1",
            recordedHelperDigest: "helper-v1",
            client: fake.makeClient()
        )
        #expect(rebuildOutcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", helperDigestToPersist: "helper-v1", didUnregister: false, registerAttempts: 0))
        #expect(fake.events.isEmpty)
    }

    @Test func launchReregistersEnabledDaemonWhenHelperBinaryChanges() async throws {
        let fake = FakePowerService(status: .enabled)
        let outcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: true,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: "plist-v1",
            currentHelperDigest: "helper-v2",
            recordedHelperDigest: "helper-v1",
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", helperDigestToPersist: "helper-v2", didUnregister: true, registerAttempts: 1))
        #expect(fake.events == ["unregister", "sleep", "register#1"])
    }

    @Test func launchReregistersEnabledDaemonWhenHelperDigestWasNeverRecorded() async throws {
        let fake = FakePowerService(status: .enabled)
        let outcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: true,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: "plist-v1",
            currentHelperDigest: "helper-v1",
            recordedHelperDigest: nil,
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", helperDigestToPersist: "helper-v1", didUnregister: true, registerAttempts: 1))
        #expect(fake.events == ["unregister", "sleep", "register#1"])
    }

    @Test func launchWaitsForBTMSettleAndRetriesEPERMWhenPlistChanges() async throws {
        let fake = FakePowerService(status: .enabled)
        fake.registerHandler = { attempt, service in
            if attempt < 3 {
                // Simulate BTM rejecting bootstrap with EPERM while still settling in `.notRegistered`.
                service.status = .notRegistered
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            }
            service.status = .enabled
        }

        let outcome = try await PowerHelperLifecycle.reconcileOnLaunch(
            closedDisplayEnabled: true,
            currentPlistDigest: "plist-v2",
            recordedPlistDigest: "plist-v1",
            client: fake.makeClient(),
            unregisterSettleDelay: .milliseconds(700),
            registerRetryDelays: [.milliseconds(400), .milliseconds(800), .milliseconds(1200)]
        )

        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v2", didUnregister: true, registerAttempts: 3))
        #expect(fake.events == ["unregister", "sleep", "register#1", "sleep", "register#2", "sleep", "register#3"])
        #expect(fake.sleeps == [.milliseconds(700), .milliseconds(400), .milliseconds(800)])
    }

    @Test func registerStopsImmediatelyWhenApprovalIsRequired() async throws {
        let fake = FakePowerService(status: .notRegistered)
        fake.registerHandler = { _, service in
            service.status = .requiresApproval
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        }

        let outcome = try await PowerHelperLifecycle.ensureRegisteredForEnable(
            closedDisplayState: nil,
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: nil,
            client: fake.makeClient()
        )

        #expect(outcome == .init(finalStatus: .requiresApproval, plistDigestToPersist: nil, didUnregister: false, registerAttempts: 1))
        #expect(fake.events == ["register#1"])
        #expect(fake.sleeps.isEmpty)
    }

    @Test func enableRepairsUnhealthyEnabledDaemonWithSafeReregistration() async throws {
        let fake = FakePowerService(status: .enabled)
        let outcome = try await PowerHelperLifecycle.ensureRegisteredForEnable(
            closedDisplayState: "error",
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: "plist-v1",
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", didUnregister: true, registerAttempts: 1))
        #expect(fake.events == ["unregister", "sleep", "register#1"])
    }

    @Test func enableReregistersWhenHelperBinaryChanges() async throws {
        let fake = FakePowerService(status: .enabled)
        let outcome = try await PowerHelperLifecycle.ensureRegisteredForEnable(
            closedDisplayState: "active",
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: "plist-v1",
            currentHelperDigest: "helper-v2",
            recordedHelperDigest: "helper-v1",
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", helperDigestToPersist: "helper-v2", didUnregister: true, registerAttempts: 1))
        #expect(fake.events == ["unregister", "sleep", "register#1"])
    }

    @Test func enableDoesNotTouchHealthyEnabledDaemon() async throws {
        let fake = FakePowerService(status: .enabled)
        let outcome = try await PowerHelperLifecycle.ensureRegisteredForEnable(
            closedDisplayState: "active",
            currentPlistDigest: "plist-v1",
            recordedPlistDigest: "plist-v1",
            client: fake.makeClient()
        )
        #expect(outcome == .init(finalStatus: .enabled, plistDigestToPersist: "plist-v1", didUnregister: false, registerAttempts: 0))
        #expect(fake.events.isEmpty)
    }

    @Test func statusMappingDistinguishesNotRegisteredFromNeedsApproval() {
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: false,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .notRegistered,
                runtimeClosedDisplayState: "off"
            ) == .hostClosedDisabled
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .notRegistered,
                runtimeClosedDisplayState: "needsApproval"
            ) == .hostClosedNotRegistered
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .requiresApproval,
                runtimeClosedDisplayState: "needsApproval"
            ) == .hostClosedApproval
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "active"
            ) == .hostClosedActive
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "lowBattery"
            ) == .hostClosedLowBattery
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "unavailable"
            ) == .hostClosedHelperUnavailable
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "needsApproval"
            ) == .hostClosedHelperUnavailable
        )
        #expect(
            PowerHelperLifecycle.shouldOfferReregister(
                closedDisplayEnabled: true,
                serviceStatus: .notRegistered,
                runtimeClosedDisplayState: "unavailable"
            )
        )
        #expect(
            PowerHelperLifecycle.shouldOfferReregister(
                closedDisplayEnabled: true,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "unavailable"
            )
        )
        #expect(
            !PowerHelperLifecycle.shouldOfferReregister(
                closedDisplayEnabled: true,
                serviceStatus: .requiresApproval,
                runtimeClosedDisplayState: "unavailable"
            )
        )
        #expect(
            !PowerHelperLifecycle.shouldOfferReregister(
                closedDisplayEnabled: true,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "active"
            )
        )
        #expect(
            PowerHelperLifecycle.closedDisplayStatusKey(
                closedDisplayEnabled: true,
                hostRunning: true,
                powerModeIsOff: false,
                serviceStatus: .enabled,
                runtimeClosedDisplayState: "error"
            ) == .hostClosedFailed
        )
    }
}
