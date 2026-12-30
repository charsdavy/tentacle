import Foundation
import ConnectAPI
import TentacleKit
import Testing
import UserNotifications
@testable import MultiPlatformKit

@MainActor struct ProgramActivityTests {
    @Test func notificationResponseCompletesOnMainThreadEvenWhenIgnored() async {
        let router = TerminalNotificationRouter()
        for action in [UNNotificationDefaultActionIdentifier, UNNotificationDismissActionIdentifier] {
            await Task.detached {
                await withCheckedContinuation { continuation in
                    router.handleResponse(action: action, host: "a", session: "s", activityUpdatedAt: "first") {
                        #expect(Thread.isMainThread)
                        continuation.resume()
                    }
                }
            }.value
            #expect(router.pending?.activityUpdatedAt == (action == UNNotificationDefaultActionIdentifier ? "first" : nil))
            router.consume()
        }
    }

    @Test func notificationCarriesTheClickedActivityVersionBeforeRelayIsReady() throws {
        let router = TerminalNotificationRouter()
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "a", session: "s", activityUpdatedAt: "first")
        let first = try #require(router.pending)
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "a", session: "s", activityUpdatedAt: "second")
        #expect(!router.consume(first))
        #expect(router.pending?.activityUpdatedAt == "second")
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "a", session: "s")
        #expect(router.pending?.activityUpdatedAt == nil)
    }

    @Test func rapidClicksIgnoreLateRefreshesEvenWhenReturningToTheSameAgent() throws {
        let router = TerminalNotificationRouter()
        let agents = [("local", "codex"), ("remote", "claude"), ("remote", "codex")]
        var loading: [TerminalNotificationRouter.Target] = []

        // No suspension between clicks. Simulate both delayed catalog loads
        // and a second click on the original host/session before they finish.
        for index in 0..<100 {
            let (host, session) = agents[index % agents.count]
            router.receive(action: UNNotificationDefaultActionIdentifier, host: host, session: session)
            let target = try #require(router.pending)
            #expect(target.host == host && target.session == session)
            loading.append(target)
        }
        let latest = try #require(loading.last)
        #expect(latest.host == loading.first?.host && latest.session == loading.first?.session)
        for stale in loading.dropLast().reversed() {
            #expect(!router.consume(stale))
        }
        #expect(router.consume(latest))
        #expect(router.pending == nil)
    }

    @Test func onlyDefaultClicksReplacePendingNotification() throws {
        let router = TerminalNotificationRouter()
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "a", session: "one")
        let first = try #require(router.pending)
        router.receive(action: UNNotificationDismissActionIdentifier, host: "b", session: "two")
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "", session: "two")
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "b", session: nil)
        #expect(router.pending?.id == first.id)

        // The first host may still be loading when another notification opens.
        router.receive(action: UNNotificationDefaultActionIdentifier, host: "b", session: "two")
        #expect(!router.consume(first))
        let latest = try #require(router.pending)
        #expect(latest.host == "b" && latest.session == "two")
        #expect(router.consume(latest))
        #expect(!router.consume(latest))
        #expect(router.pending == nil)
    }

    @Test func shortTurnsKeepDistinctAlertsWithoutRepeatingBells() {
        var throttle = TerminalAlertThrottle()
        let now = Date()
        func allow(_ kind: String, _ activity: ProgramState? = nil, host: String = "a", session: String = "s", after seconds: TimeInterval = 0) -> Bool {
            throttle.accept(host: host, session: session, kind: kind, activity: activity, now: now.addingTimeInterval(seconds))
        }
        #expect(allow("bell"))
        #expect(!allow("bell"))
        #expect(allow("activity", .blocked))
        #expect(allow("activity", .done))
        #expect(!allow("activity", .done))
        #expect(allow("activity", .done, host: "b"))
        #expect(allow("activity", .done, session: "t"))
        #expect(allow("attention"))
        #expect(allow("bell", after: 2))
    }

    @Test func pendingActivityTracksOpenRequestsAndUnacknowledgedProgramsAcrossHosts() {
        let store = SessionRelayStore()
        let hosts = ["a", "b"].map { HostConnection(hostId: $0, baseURL: URL(string: "https://example.org")!, token: "") }
        #expect(!store.hasPendingActivity(in: hosts))

        func request(_ status: String) {
            let frame = #"{"type":"bus.ready","attention":[{"id":"r","kind":"approval","status":"\#(status)","priority":"high","title":"Review","createdAt":"1"}]}"#
            store.handleBusFrame(Data(frame.utf8), hostID: "b")
        }
        func program(_ state: String, acknowledged: Bool = false) {
            let frame = #"{"type":"bus.ready","tabs":[{"sessionId":"s","title":"Test","cwd":"/","state":"running","activityState":"agent_busy","program":{"state":"\#(state)","acknowledged":\#(acknowledged),"source":"hook","updatedAt":"1"}}]}"#
            store.handleBusFrame(Data(frame.utf8), hostID: "a")
        }

        program("working")
        #expect(!store.hasPendingActivity(in: hosts))
        request("open")
        #expect(store.hasPendingActivity(in: hosts))
        #expect(!store.hasPendingActivity(in: [hosts[0]]))
        program("blocked")
        request("resolved")
        #expect(store.hasPendingActivity(in: hosts))
        program("blocked", acknowledged: true)
        #expect(!store.hasPendingActivity(in: hosts))
        program("error")
        #expect(store.hasPendingActivity(in: hosts))
        program("done")
        #expect(!store.hasPendingActivity(in: hosts))
    }

    @Test func groupsAcrossHostsAndPreservesProgramThroughLegacyEvents() {
        let store = SessionRelayStore()
        let hosts = ["a", "b"].map { HostConnection(hostId: $0, baseURL: URL(string: "https://example.org")!, token: "") }
        for host in hosts {
            store.handleBusFrame(Data(#"{"type":"bus.ready","tabs":[{"sessionId":"s","title":"Test","cwd":"/","state":"running","activityState":"agent_busy"}]}"#.utf8), hostID: host.id)
        }
        store.handleBusFrame(Data(#"{"type":"program.changed","payload":{"sessionId":"s","program":{"state":"error","acknowledged":true,"source":"hook","updatedAt":"1"}}}"#.utf8), hostID: "b")
        store.handleBusFrame(Data(#"{"type":"session.activity_changed","payload":{"sessionId":"s","activityState":"agent_waiting_input"}}"#.utf8), hostID: "b")
        #expect(store.activitySections(hosts, byHost: false).map(\.id) == ["error","working"])
        #expect(store.activitySections(hosts, byHost: true).map(\.id) == ["a","b"])
        #expect(store.state(for: "b").tabs.first?.program?.acknowledged == true)
        store.handleBusFrame(Data(#"{"type":"program.changed","payload":{"sessionId":"s","program":{"state":"blocked","source":"hook","updatedAt":"2"}}}"#.utf8), hostID: "a")
        let sections = store.activitySections(hosts, byHost: false)
        let a = HomeSessionKey(hostID: "a", sessionID: "s")
        let b = HomeSessionKey(hostID: "b", sessionID: "s")
        #expect(HomeDirectorySectionBuilder.pendingActivity(sections, eligible: [b]).isEmpty)
        #expect(HomeDirectorySectionBuilder.pendingActivity(sections, eligible: [a, b]).map(\.hostID) == ["a"])
    }
}
