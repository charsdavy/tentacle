import Testing
import Foundation
@testable import MultiPlatformKit

@MainActor struct CommandRegistryTests {
    @Test func assignmentsStayLocalAndDetectConflicts() throws {
        let id = UUID().uuidString
        let store = try #require(UserDefaults(suiteName: id))
        defer { store.removePersistentDomain(forName: id) }
        let registry = CommandRegistry(store: store, mobile: false)
        #expect(!registry.assign(CommandKey("v"), to: .compose))
        #expect(!registry.assign(CommandKey("d"), to: .compose))
        #expect(registry.assign(CommandKey("k", shift: true), to: .compose))
        #expect(CommandRegistry(store: store, mobile: false).binding(.compose)?.key == "k")
        #expect(CommandRegistry(store: store, mobile: true).binding(.compose)?.key == "e")
        #expect(registry.assign(nil, to: .compose))
        #expect(registry.binding(.compose) == nil)
        registry.reset()
        #expect(registry.binding(.compose)?.label == "⇧⌘E")
    }

    @Test func scopesAndFuzzyResults() {
        let items = ["cmd/Compose", "ws/中文", "host/Cloud", "session/Coffee", "attention/Codex"]
        for (text, name) in [(">cmp", "cmd/Compose"), ("》cmp", "cmd/Compose"), ("#中文", "ws/中文"), ("@cld", "host/Cloud"), ("!", "attention/Codex")] {
            #expect(PaletteQuery(text).rank(items, id: { $0 }, title: { $0 }, detail: { _ in "" }) == [name])
        }
    }
}

@MainActor struct WorkbenchFocusTests {
    @Test func focusRoutesToOriginatingHostOnly() {
        let relay = SessionRelayStore()
        var received = [String]()
        relay.onFocusRequested = { received.append($0 + "/" + $1) }
        relay.handleBusFrame(Data(#"{"type":"session.focus_requested","sessionId":"s"}"#.utf8), hostID: "h")
        relay.handleBusFrame(Data(#"{"type":"session.focus_requested","sessionId":""}"#.utf8), hostID: "h")
        #expect(received == ["h/s"])
    }
}
