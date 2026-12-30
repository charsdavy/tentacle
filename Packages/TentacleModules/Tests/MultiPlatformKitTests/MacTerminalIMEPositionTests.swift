#if os(macOS)
import AppKit
import ConnectAPI
import Foundation
import Testing
import MultiPlatformKit
@testable import SwiftTerm
@testable import TerminalUI

@MainActor
@Suite(.serialized) struct MacTerminalIMEPositionTests {
    private func makeHostedSurface(
        width: CGFloat = 640,
        height: CGFloat = 360,
        useMetal: Bool
    ) throws -> (window: NSWindow, surface: TerminalSurface, terminal: TerminalView) {
        let connection = HostConnection(hostId: "ime-test", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "ime-test")
        let surface = TerminalSurface(model: model, theme: .dark)
        surface.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 180, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()

        let terminal = surface.terminal
        if useMetal {
            if !terminal.isUsingMetalRenderer {
                try terminal.setUseMetal(true)
            }
        } else if terminal.isUsingMetalRenderer {
            try terminal.setUseMetal(false)
        }
        return (window, surface, terminal)
    }

    private func expectedCaretOrigin(row: Int, col: Int, in terminal: TerminalView) -> CGPoint {
        let cellWidth = terminal.cellDimension.width
        let cellHeight = terminal.cellDimension.height
        return CGPoint(
            x: CGFloat(col) * cellWidth,
            y: terminal.bounds.height - CGFloat(row + 1) * cellHeight
        )
    }

    @Test func metalModePlacesPinyinOverlayAndCandidateRectAtLiveCursor() throws {
        let (window, surface, terminal) = try makeHostedSurface(useMetal: true)
        defer {
            surface.close()
            window.close()
        }

        #expect(terminal.isUsingMetalRenderer)

        // Move the cursor away from top-left: row 5 (0-based), col 10.
        terminal.feed(text: "\u{1b}[6;11H")

        let expected = expectedCaretOrigin(row: 5, col: 10, in: terminal)
        let caretFrame = terminal.caretFrame
        #expect(abs(caretFrame.origin.x - expected.x) < 0.5)
        #expect(abs(caretFrame.origin.y - expected.y) < 0.5)

        // Start Chinese Pinyin IME composition.
        terminal.setMarkedText(
            "ni hao",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        #expect(terminal.hasMarkedText())
        #expect(terminal.markedRange() == NSRange(location: 0, length: 6))
        #expect(terminal.selectedRange() == NSRange(location: 6, length: 0))

        // Verify the marked-text overlay sits on row 5 (not row 0 / top-left).
        let overlay = try #require(terminal.subviews.compactMap { $0 as? DictationOverlayTextView }.first)
        #expect(abs(overlay.frame.maxY - (expected.y + terminal.cellDimension.height)) < 0.5)
        let firstBgRect = try #require(overlay.backgroundRects.first)
        #expect(abs(overlay.frame.minX + firstBgRect.minX - expected.x) < 0.5)

        // Verify firstRect returns screen coordinates anchored at the cursor, not top-left.
        let expectedScreenStart = window.convertToScreen(
            terminal.convert(
                NSRect(origin: expected, size: CGSize(width: terminal.cellDimension.width, height: terminal.cellDimension.height)),
                to: nil
            )
        )

        let zeroRangeRect = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(abs(zeroRangeRect.minX - expectedScreenStart.minX) < 1.0)
        #expect(abs(zeroRangeRect.minY - expectedScreenStart.minY) < 1.0)

        var actualRange = NSRange(location: NSNotFound, length: 0)
        let fullRangeRect = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 6), actualRange: &actualRange)
        #expect(actualRange == NSRange(location: 0, length: 6))
        #expect(abs(fullRangeRect.minX - expectedScreenStart.minX) < 1.0)
        #expect(abs(fullRangeRect.minY - expectedScreenStart.minY) < 1.0)

        let endRangeRect = terminal.firstRect(forCharacterRange: NSRange(location: 6, length: 0), actualRange: nil)
        #expect(abs(endRangeRect.minX - (expectedScreenStart.minX + 6 * terminal.cellDimension.width)) < 1.5)
        #expect(abs(endRangeRect.minY - expectedScreenStart.minY) < 1.0)

        // Commit clears the overlay while keeping firstRect anchored at the cursor.
        terminal.unmarkText()
        #expect(!terminal.hasMarkedText())
        #expect(terminal.subviews.compactMap { $0 as? DictationOverlayTextView }.isEmpty)
        let postCommitRect = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(abs(postCommitRect.minX - expectedScreenStart.minX) < 1.0)
        #expect(abs(postCommitRect.minY - expectedScreenStart.minY) < 1.0)
    }

    @Test func alternateScrollbackReplayKeepsNormalHistoryAndAltFrame() async throws {
        let (window, surface, terminal) = try makeHostedSurface(useMetal: false)
        defer {
            surface.close()
            window.close()
        }
        let before = terminal.terminalDimensions
        let normal = (1...12).map { "normal-history-\($0)\r\n" }.joined()
        let replay = "\u{1b}[3J\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[?1049l"
            + normal
            + "\u{1b}[0m\u{1b}[?1049h\u{1b}[H\u{1b}[2J"
            + "\u{1b}[1;1HALT_FRAME"
        surface.model.scrollbackFrame?(TerminalScrollbackFrame(
            data: Data(replay.utf8),
            alternate: true,
            cols: 40,
            rows: 8
        ))
        try? await Task.sleep(for: .milliseconds(80))

        let normalBuffer = String(decoding: terminal.getBufferAsData(kind: .normal), as: UTF8.self)
        let activeBuffer = String(decoding: terminal.getBufferAsData(kind: .active), as: UTF8.self)
        #expect(normalBuffer.contains("normal-history-1"))
        #expect(normalBuffer.contains("normal-history-12"))
        #expect(activeBuffer.contains("ALT_FRAME"))
        #expect(!activeBuffer.contains("normal-history-12"))
        #expect(terminal.terminalDimensions == before)
    }

    @Test func wrappedMarkedTextReportsWrappedLineRectForLaterClause() throws {
        let (window, surface, terminal) = try makeHostedSurface(useMetal: true)
        defer {
            surface.close()
            window.close()
        }

        let cols = terminal.withTerminal { $0.cols }
        let startCol = max(0, cols - 3)
        // Row 4 (1-based 5), 3 columns before right edge.
        terminal.feed(text: "\u{1b}[5;\(startCol + 1)H")

        terminal.setMarkedText(
            "ni hao",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        // "ni " fits on row 4 (3 cells), "hao" wraps onto row 5 col 0.
        let expectedWrappedOrigin = expectedCaretOrigin(row: 5, col: 0, in: terminal)
        let expectedWrappedScreen = window.convertToScreen(
            terminal.convert(
                NSRect(origin: expectedWrappedOrigin, size: CGSize(width: terminal.cellDimension.width, height: terminal.cellDimension.height)),
                to: nil
            )
        )

        var actual = NSRange(location: NSNotFound, length: 0)
        let wrappedRect = terminal.firstRect(forCharacterRange: NSRange(location: 3, length: 3), actualRange: &actual)
        #expect(actual == NSRange(location: 3, length: 3))
        #expect(abs(wrappedRect.minX - expectedWrappedScreen.minX) < 1.0)
        #expect(abs(wrappedRect.minY - expectedWrappedScreen.minY) < 1.0)
    }

    @Test func startingIMEWhileScrolledUpBringsCursorIntoView() throws {
        let (window, surface, terminal) = try makeHostedSurface(useMetal: true)
        defer {
            surface.close()
            window.close()
        }

        let lines = (1...80).map { "line \($0)" }.joined(separator: "\r\n")
        terminal.feed(text: lines + "\r\nprompt> ")
        terminal.scroll(toPosition: 0.0)

        terminal.setMarkedText(
            "zhongwen",
            selectedRange: NSRange(location: 8, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let expectedRow = terminal.withTerminal { $0.displayBuffer.y }
        let expectedCol = terminal.withTerminal { $0.displayBuffer.x }
        #expect(expectedRow > 0)
        #expect(expectedCol == 8)

        let expectedOrigin = expectedCaretOrigin(row: expectedRow, col: expectedCol, in: terminal)
        let expectedScreen = window.convertToScreen(
            terminal.convert(
                NSRect(origin: expectedOrigin, size: CGSize(width: terminal.cellDimension.width, height: terminal.cellDimension.height)),
                to: nil
            )
        )

        let imeRect = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(abs(imeRect.minX - expectedScreen.minX) < 1.0)
        #expect(abs(imeRect.minY - expectedScreen.minY) < 1.0)
    }

    @Test func coreGraphicsModeAlsoUsesLiveCursorBeforeNextFrameTick() throws {
        let (window, surface, terminal) = try makeHostedSurface(useMetal: false)
        defer {
            surface.close()
            window.close()
        }

        #expect(!terminal.isUsingMetalRenderer)

        // Move cursor without calling updateCursorPosition() or waiting for a display-link tick.
        terminal.feed(text: "\u{1b}[8;15H")
        terminal.setMarkedText(
            "ce shi",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let expected = expectedCaretOrigin(row: 7, col: 14, in: terminal)
        let expectedScreen = window.convertToScreen(
            terminal.convert(
                NSRect(origin: expected, size: CGSize(width: terminal.cellDimension.width, height: terminal.cellDimension.height)),
                to: nil
            )
        )

        let imeRect = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(abs(imeRect.minX - expectedScreen.minX) < 1.0)
        #expect(abs(imeRect.minY - expectedScreen.minY) < 1.0)
    }

    @Test func resizingWhileComposingKeepsOverlayAlignedWithCursor() throws {
        let (window, surface, terminal) = try makeHostedSurface(width: 640, height: 360, useMetal: true)
        defer {
            surface.close()
            window.close()
        }

        terminal.feed(text: "\u{1b}[4;9H")
        terminal.setMarkedText(
            "pinyin",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        window.setContentSize(NSSize(width: 720, height: 480))
        surface.layoutSubtreeIfNeeded()

        let expectedRow = terminal.withTerminal { $0.displayBuffer.y }
        let expectedCol = terminal.withTerminal { $0.displayBuffer.x }
        let expectedOrigin = expectedCaretOrigin(row: expectedRow, col: expectedCol, in: terminal)
        let overlay = try #require(terminal.subviews.compactMap { $0 as? DictationOverlayTextView }.first)
        #expect(abs(overlay.frame.maxY - (expectedOrigin.y + terminal.cellDimension.height)) < 0.5)
    }
}
#endif
