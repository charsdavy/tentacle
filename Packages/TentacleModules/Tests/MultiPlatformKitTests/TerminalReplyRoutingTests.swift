import Foundation
import Testing
import SwiftTerm
@testable import TerminalUI

private final class ReplyRecorder: TerminalDelegate {
    var input: [Data] = []
    var replies: [Data] = []
    func send(source: Terminal, data: ArraySlice<UInt8>) { input.append(Data(data)) }
    func sendResponse(source: Terminal, data: ArraySlice<UInt8>) { replies.append(Data(data)) }
}

@Suite struct TerminalReplyRoutingTests {
    @Test func queryReplyIsDistinctFromIdenticalUserPasteAndMouse() {
        let recorder = ReplyRecorder()
        let terminal = Terminal(delegate: recorder)
        terminal.feed(text: "\u{1b}]11;?\u{7}")
        #expect(recorder.input.isEmpty)
        #expect(recorder.replies.count == 1)
        guard let response = recorder.replies.first else { return }
        #expect(TerminalProtocolReply.isSupported(response))
        terminal.sendUserInput(Array(response)[...])
        #expect(recorder.input == [response])
        #expect(recorder.replies.count == 1)
        terminal.sendEvent(buttonFlags: 0, x: 2, y: 3)
        #expect(recorder.input.count == 2)
        #expect(recorder.replies.count == 1)
        #expect(!TerminalProtocolReply.isSupported(Data("echo unsafe\n".utf8)))
        #expect(!TerminalProtocolReply.isSupported(response + Data("echo unsafe\n".utf8)))
    }

    @Test func lightAndDarkThemesProduceValidProtocolReportsAndColorSchemeReplies() {
        #expect(TerminalProtocolReply.isSupported(TerminalTheme.light.oscColorReport()))
        #expect(TerminalProtocolReply.isSupported(TerminalTheme.dark.oscColorReport()))
        #expect(TerminalProtocolReply.isSupported(Data("\u{1b}[?997;1n".utf8)))
        #expect(TerminalProtocolReply.isSupported(Data("\u{1b}[?997;2n".utf8)))
        #expect(TerminalProtocolReply.isSupported(Data("\u{1b}[?2031;1$y".utf8)))
        #expect(TerminalProtocolReply.isSupported(Data("\u{1b}[?2031;2$y".utf8)))
        #expect(TerminalTheme.light.ansi.count == 16)
        #expect(TerminalTheme.dark.ansi.count == 16)

        let recorder = ReplyRecorder()
        let terminal = Terminal(delegate: recorder)
        terminal.updateColorScheme(TerminalTheme.light.colorScheme, notify: false)
        terminal.feed(text: "\u{1b}[?996n")
        #expect(recorder.replies.last == Data("\u{1b}[?997;2n".utf8))

        // Subscribing to mode 2031 emits live dark/light notifications on theme change.
        terminal.feed(text: "\u{1b}[?2031h")
        terminal.updateColorScheme(TerminalTheme.dark.colorScheme, notify: true)
        #expect(recorder.replies.last == Data("\u{1b}[?997;1n".utf8))
    }
}
