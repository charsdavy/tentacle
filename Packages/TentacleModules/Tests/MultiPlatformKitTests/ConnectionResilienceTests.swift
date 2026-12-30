import Foundation
import Testing
@testable import ConnectAPI
@testable import TerminalAPI
@testable import MultiPlatformKit

@MainActor
struct ConnectionResilienceTests {
    @Test func networkPathMonitorDetectsInterfaceSwitchAndOfflineRecovery() {
        let monitor = NetworkPathMonitor()
        let wifi = NetworkPathSnapshot(
            isSatisfied: true,
            interfaces: ["wifi:en0"],
            isExpensive: false,
            supportsIPv4: true,
            supportsIPv6: true
        )
        let cellular = NetworkPathSnapshot(
            isSatisfied: true,
            interfaces: ["cellular:pdp_ip0"],
            isExpensive: true,
            supportsIPv4: true,
            supportsIPv6: true
        )
        let offline = NetworkPathSnapshot(
            isSatisfied: false,
            interfaces: [],
            isExpensive: false,
            supportsIPv4: false,
            supportsIPv6: false
        )

        // Baseline snapshot must not trigger spurious recovery.
        monitor.applySnapshot(wifi)
        #expect(monitor.generation == 0)
        #expect(monitor.isOnline == true)

        // Identical snapshot is a no-op.
        monitor.applySnapshot(wifi)
        #expect(monitor.generation == 0)

        // Wi-Fi -> 5G transition triggers recovery.
        monitor.applySnapshot(cellular)
        #expect(monitor.generation == 1)
        #expect(monitor.isOnline == true)
        #expect(monitor.isExpensive == true)
        #expect(cellular.requiresConnectionRecovery(from: wifi))

        // Going offline updates online state and generation.
        monitor.applySnapshot(offline)
        #expect(monitor.generation == 2)
        #expect(monitor.isOnline == false)
        #expect(!offline.requiresConnectionRecovery(from: cellular))

        // Coming back online triggers recovery.
        monitor.applySnapshot(wifi)
        #expect(monitor.generation == 3)
        #expect(monitor.isOnline == true)
        #expect(wifi.requiresConnectionRecovery(from: offline))
    }

    @Test func tailscaleForegroundRecyclePolicyBalancesSpeedAndWANReliability() {
        let running = EmbeddedTailscaleState.running(ipv4: "100.80.0.1", dnsName: nil, tailnet: nil)

        // Quick iOS app switch (< 12s) with unchanged network & healthy loopback keeps warm tunnel.
        #expect(!EmbeddedTailscaleManager.shouldRecycleOnForegroundResume(
            isIOS: true,
            wasBackgrounded: true,
            backgroundDuration: 4,
            networkChanged: false,
            loopbackHealthy: true,
            state: running
        ))

        // Longer iOS background (>= 12s) recycles even if localhost still answers, avoiding dead NAT/DERP sockets.
        #expect(EmbeddedTailscaleManager.shouldRecycleOnForegroundResume(
            isIOS: true,
            wasBackgrounded: true,
            backgroundDuration: 15,
            networkChanged: false,
            loopbackHealthy: true,
            state: running
        ))

        // Any network switch while backgrounded on iOS recycles immediately even on a 2s switch.
        #expect(EmbeddedTailscaleManager.shouldRecycleOnForegroundResume(
            isIOS: true,
            wasBackgrounded: true,
            backgroundDuration: 2,
            networkChanged: true,
            loopbackHealthy: true,
            state: running
        ))

        // Reclaimed loopback always recycles on both platforms.
        #expect(EmbeddedTailscaleManager.shouldRecycleOnForegroundResume(
            isIOS: false,
            wasBackgrounded: true,
            backgroundDuration: 2,
            networkChanged: false,
            loopbackHealthy: false,
            state: running
        ))

        // Failed state always recycles.
        #expect(EmbeddedTailscaleManager.shouldRecycleOnForegroundResume(
            isIOS: true,
            wasBackgrounded: false,
            backgroundDuration: 0,
            networkChanged: false,
            loopbackHealthy: true,
            state: .failed("boom")
        ))

        // macOS doesn't force recycle on background duration alone when loopback is healthy.
        #expect(!EmbeddedTailscaleManager.shouldRecycleOnForegroundResume(
            isIOS: false,
            wasBackgrounded: true,
            backgroundDuration: 120,
            networkChanged: false,
            loopbackHealthy: true,
            state: running
        ))
    }

    @Test func tailscaleProxyRefusalDoesNotStopTerminalReconnect() {
        let refused = HostClient.transportError(URLError(.badURL), viaTailscaleProxy: true)
        #expect((refused as? URLError)?.code == .cannotConnectToHost)
        #expect(!TerminalModel.requiresUserAction(refused))
        let direct = HostClient.transportError(URLError(.badURL), viaTailscaleProxy: false)
        #expect(TerminalModel.requiresUserAction(direct))
        for error in [URLError(.serverCertificateUntrusted), URLError(.unsupportedURL)] {
            let mapped = HostClient.transportError(error, viaTailscaleProxy: true)
            #expect(TerminalModel.requiresUserAction(mapped))
        }
    }

    @Test func terminalModelRetriesTransientTLSErrorsAndFastBackoff() {
        // Transient cellular/DERP TLS drop must retry automatically.
        #expect(!TerminalModel.requiresUserAction(URLError(.secureConnectionFailed)))
        #expect(!TerminalModel.requiresUserAction(URLError(.timedOut)))
        #expect(!TerminalModel.requiresUserAction(URLError(.networkConnectionLost)))
        #expect(!TerminalModel.requiresUserAction(ServiceError("Tailscale starting", retryable: true)))

        // Permanent cert/auth/identity errors stop retrying and require user action.
        #expect(TerminalModel.requiresUserAction(URLError(.serverCertificateUntrusted)))
        #expect(TerminalModel.requiresUserAction(ServiceError("Pin mismatch", retryable: false)))

        // Fast first retry after healthy session, smooth cap at 15s.
        #expect(TerminalModel.backoffSeconds(failures: 1, wasHealthy: true) == 0.5)
        #expect(TerminalModel.backoffSeconds(failures: 1, wasHealthy: false) == 1.0)
        #expect(TerminalModel.backoffSeconds(failures: 2, wasHealthy: false) == 2.0)
        #expect(TerminalModel.backoffSeconds(failures: 3, wasHealthy: false) == 4.0)
        #expect(TerminalModel.backoffSeconds(failures: 4, wasHealthy: false) == 8.0)
        #expect(TerminalModel.backoffSeconds(failures: 5, wasHealthy: false) == 15.0)
        #expect(TerminalModel.backoffSeconds(failures: 9, wasHealthy: false) == 15.0)

        // Error status also exposes reconnect action so user is never stranded.
        #expect(TerminalStatus.error("disconnected").needsReconnect)

        // Permanently lost sessions (HTTP 410 / SESSION_LOST) must not offer reconnect.
        let lostError = ServiceError("Session gone", retryable: false, httpStatus: 410, code: "SESSION_LOST")
        #expect(TerminalModel.isSessionLost(lostError))
        #expect(TerminalModel.isSessionLost(ServiceError("gone", retryable: false, httpStatus: 410)))
        #expect(TerminalModel.isSessionLost(ServiceError("gone", retryable: false, code: "SESSION_LOST")))
        #expect(!TerminalModel.isSessionLost(ServiceError("unauthorized", retryable: false, httpStatus: 401)))
        #expect(!TerminalModel.isSessionLost(URLError(.timedOut)))
        #expect(TerminalStatus.lost("gone").isLost)
        #expect(TerminalStatus.lost("gone").isFailure)
        #expect(!TerminalStatus.lost("gone").isConnected)
        #expect(!TerminalStatus.lost("gone").needsReconnect)
    }

    @Test func tailscaleTransitionCoordinatorDoesNotDeadlockWhenRecoveryFollowsStartup() async {
        @MainActor final class Log {
            var events: [String] = []
            func append(_ event: String) { events.append(event) }
        }
        let coordinator = TailscaleTransitionCoordinator()
        let log = Log()

        // Simulate SceneDelegate.willConnectTo -> restoreIfEnabled() starting node asynchronously.
        coordinator.startTransition {
            log.append("startup.begin")
            try? await Task.sleep(for: .milliseconds(30))
            log.append("startup.end")
        }

        // Simulate SceneDelegate.sceneWillEnterForeground -> handleForegroundResume() running immediately,
        // alongside DeviceDirectoryViewController.viewWillAppear -> refreshPeers()/activeLoopbackProxy().
        let resume = Task { @MainActor in
            await coordinator.runCoalescedRecovery {
                log.append("recovery.begin")
                try? await Task.sleep(for: .milliseconds(20))
                log.append("recovery.end")
            }
        }
        let concurrentResume = Task { @MainActor in
            await coordinator.runCoalescedRecovery {
                log.append("recovery.duplicate")
            }
        }
        let refreshWaiter = Task { @MainActor in
            await coordinator.waitForPending()
            log.append("waiter.done")
        }

        _ = await (resume.value, concurrentResume.value, refreshWaiter.value)

        #expect(log.events == ["startup.begin", "startup.end", "recovery.begin", "recovery.end", "waiter.done"])
        #expect(!coordinator.hasInFlightRecovery)
        #expect(!coordinator.hasTransition)
    }
}
