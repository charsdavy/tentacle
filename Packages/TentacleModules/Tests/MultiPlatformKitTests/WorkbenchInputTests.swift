import Foundation
import ConnectAPI
import Testing
@testable import MultiPlatformKit

@MainActor struct WorkbenchInputTests {
    @Test func pathsAreSingleShellArguments() throws {
        #expect(try TerminalAttachment.quotedPath("/a '$(id) 🐙") == "'/a '\\''$(id) 🐙'")
        for path in ["/a\nwhoami", "/a\r", "/a\t", "../x", "/a\u{1b}[201~"] {
            #expect(throws: Error.self) { try TerminalAttachment.quotedPath(path) }
        }
    }

    @Test func targetNeverFollowsFocus() {
        let host = HostConnection(hostId: "test", baseURL: URL(string: "https://example.com")!, token: "")
        let model = TerminalModel(connection: host, sessionID: "s")
        for _ in 0..<100 {
            let target = model.inputTarget
            model.isFocused = false
            model.isFocused = true
            #expect(target != model.inputTarget)
            #expect(!model.insert(Data("a".utf8), into: target))
        }
    }
}

struct SafePasteTests {
    @Test func insertNeverRunsCommands() {
        for s in ["a\r\nb\n", "a\tb", "\u{1b}[201~\rwhoami", "\u{9b}201~", "a\u{2028}b"] {
            #expect(TerminalPaste.requiresReview(s))
            let data = TerminalPaste.encode(s, bracketed: false, send: false)
            #expect(!data.contains(where: { $0 < 32 }))
        }
        #expect(!TerminalPaste.requiresReview("你好 🐙"))
        #expect(TerminalPaste.encode("a\r\nb\n", bracketed: false, send: true) == Data("a\rb\r".utf8))
        #expect(TerminalPaste.encode("hello", bracketed: true, send: true) == Data("\u{1b}[200~hello\u{1b}[201~\r".utf8))
        #expect(TerminalPaste.encode("hello\n", bracketed: true, send: false) == Data("\u{1b}[200~hello\n\u{1b}[201~".utf8))
    }
}
