import Testing
@testable import MultiPlatformKit

@Suite
struct TerminalConnectionBannerStateTests {
    @Test func connectedHidesBanner() {
        #expect(TerminalConnectionBannerState.resolve(.connected, hasEverConnected: true) == .hidden)
        #expect(TerminalConnectionBannerState.resolve(.connected, hasEverConnected: false) == .hidden)
    }

    @Test func connectingDistinguishesInitialConnectionFromRetry() {
        #expect(TerminalConnectionBannerState.resolve(.connecting, hasEverConnected: false) == .connecting(isRetry: false))
        #expect(TerminalConnectionBannerState.resolve(.connecting, hasEverConnected: true) == .connecting(isRetry: true))
    }

    @Test func interruptedConnectionShowsAutomaticRetry() {
        #expect(TerminalConnectionBannerState.resolve(.interrupted("offline"), hasEverConnected: true) == .reconnecting(detail: "offline"))
    }

    @Test func unrecoverableErrorRequiresManualRetry() {
        #expect(TerminalConnectionBannerState.resolve(.error("certificate changed"), hasEverConnected: true) == .failed(detail: "certificate changed"))
    }

    @Test func detachedAndInitialDisconnectedStatesOfferReconnect() {
        #expect(TerminalConnectionBannerState.resolve(.detached, hasEverConnected: true) == .disconnected)
        #expect(TerminalConnectionBannerState.resolve(.disconnected, hasEverConnected: false) == .disconnected)
    }

    @Test func lostSessionEndsInsteadOfRetrying() {
        #expect(TerminalConnectionBannerState.resolve(.lost("gone"), hasEverConnected: true) == .sessionEnded(detail: "gone"))
    }

    @Test func exitedProcessIsNotPresentedAsConnectionFailure() {
        #expect(TerminalConnectionBannerState.resolve(.exited(7), hasEverConnected: true) == .processExited(code: 7))
    }

    @Test func visibilityMatchesHiddenState() {
        #expect(TerminalConnectionBannerState.hidden.isVisible == false)
        #expect(TerminalConnectionBannerState.disconnected.isVisible)
        #expect(TerminalConnectionBannerState.connecting(isRetry: false).isVisible)
    }
}
