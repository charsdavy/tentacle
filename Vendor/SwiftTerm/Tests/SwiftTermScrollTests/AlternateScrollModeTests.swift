//
//  AlternateScrollModeTests.swift
//
//  DECSET/DECRST 1007: Alternate Scroll Mode (xterm's "alternateScroll" resource).
//  Terminal mode state and macOS wheel routing.
//
import Foundation
import Testing

@testable import SwiftTerm

#if os(macOS)
import AppKit
#endif

final class AlternateScrollModeTests: TerminalDelegate {
    var sent: [UInt8] = []

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        sent.append(contentsOf: data)
    }

    func makeTerminal() -> Terminal {
        Terminal(delegate: self, options: TerminalOptions(cols: 80, rows: 25))
    }

    @Test func defaultsToEnabled() {
        let terminal = makeTerminal()
        #expect(terminal.alternateScrollMode == true, "SwiftTerm defaults 1007 to on, matching modern terminals like Ghostty")
    }

    @Test func decsetEnablesAndDecrstDisables() {
        let terminal = makeTerminal()

        terminal.feed(text: "\u{1b}[?1007l")
        #expect(terminal.alternateScrollMode == false)

        terminal.feed(text: "\u{1b}[?1007h")
        #expect(terminal.alternateScrollMode == true)
    }

    @Test func fullResetRestoresDefault() {
        let terminal = makeTerminal()
        terminal.feed(text: "\u{1b}[?1007l")
        terminal.feed(text: "\u{1b}c")
        #expect(terminal.alternateScrollMode == true)
    }

    @Test func modeIsIndependentOfAltScreenAndMouseTracking() {
        let terminal = makeTerminal()
        terminal.feed(text: "\u{1b}[?1007l")
        terminal.feed(text: "\u{1b}[?1049h")
        #expect(terminal.alternateScrollMode == false, "entering the alt screen must not change 1007's own state")
        terminal.feed(text: "\u{1b}[?1000h")
        #expect(terminal.alternateScrollMode == false, "enabling mouse tracking must not implicitly change 1007's state")
    }

    @Test func decrqmReportsCurrentState() {
        let terminal = makeTerminal()

        sent = []
        terminal.feed(text: "\u{1b}[?1007$p")
        #expect(String(decoding: sent, as: UTF8.self) == "\u{1b}[?1007;1$y", "set is reported as 1")

        terminal.feed(text: "\u{1b}[?1007l")
        sent = []
        terminal.feed(text: "\u{1b}[?1007$p")
        #expect(String(decoding: sent, as: UTF8.self) == "\u{1b}[?1007;2$y", "reset is reported as 2")
    }

#if os(macOS)
    @MainActor private func makeView(rows: Int = 5) -> TerminalView {
        TerminalView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 160),
            font: nil,
            options: TerminalOptions(cols: 40, rows: rows, scrollback: 100))
    }

    @MainActor private func seed(_ view: TerminalView) {
        for index in 1...40 {
            view.feed(text: "line-\(index)\r\n")
        }
    }

    @MainActor @Test func classicWheelScrollsLocalScrollbackByLines() {
        let view = makeView()
        view.scrollSensitivity = 1
        seed(view)
        // A mouse mode can outlive the program's alternate buffer.
        view.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        let delegate = WheelCapturingDelegate()
        view.terminalDelegate = delegate
        let before = view.terminal.displayBuffer.yDisp
        #expect(before >= view.terminal.rows)

        guard let up = Self.makeWheelEvent(lines: 1),
              let down = Self.makeWheelEvent(lines: -1) else {
            Issue.record("could not synthesize scroll wheel events")
            return
        }

        view.scrollWheel(with: up)
        let moved = before - view.terminal.displayBuffer.yDisp
        #expect(moved >= 1)
        #expect(moved < view.terminal.rows)
        #expect(delegate.sent.isEmpty)

        view.scrollWheel(with: down)
        #expect(view.terminal.displayBuffer.yDisp == before)
    }

    @MainActor @Test func optionWheelUsesFastScrollSensitivity() {
        let view = makeView()
        view.scrollSensitivity = 1
        view.fastScrollSensitivity = 5
        seed(view)
        let before = view.terminal.displayBuffer.yDisp

        guard let up = Self.makeWheelEvent(lines: 1, option: true),
              let plain = Self.makeWheelEvent(lines: 1) else {
            Issue.record("could not synthesize scroll wheel events")
            return
        }
        view.scrollWheel(with: plain)
        let plainMoved = before - view.terminal.displayBuffer.yDisp
        view.scroll(toPosition: 1)
        view.scrollWheel(with: up)
        let fastMoved = before - view.terminal.displayBuffer.yDisp
        #expect(plainMoved >= 1)
        #expect(fastMoved >= plainMoved * 4)
    }

    @MainActor @Test func classicWheelSendsPageKeysInAlternateScreen() {
        let view = makeView(rows: 12)
        view.feed(text: "\u{1b}[?1049h")
        let delegate = WheelCapturingDelegate()
        view.terminalDelegate = delegate

        guard let up = Self.makeWheelEvent(lines: 1),
              let down = Self.makeWheelEvent(lines: -1) else {
            Issue.record("could not synthesize scroll wheel events")
            return
        }

        view.scrollWheel(with: up)
        view.scrollWheel(with: down)

        #expect(delegate.sent == [
            Array(EscapeSequences.cmdPageUp),
            Array(EscapeSequences.cmdPageDown),
        ])
    }

    @MainActor @Test func mouseTrackingReceivesWheelPressesAtThePointer() throws {
        let view = makeView(rows: 12)
        view.feed(text: "\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h")
        let delegate = WheelCapturingDelegate()
        view.terminalDelegate = delegate

        let up = try #require(Self.makeWheelEvent(lines: 1))
        let down = try #require(Self.makeWheelEvent(lines: -1))
        let hit = view.calculateMouseHit(with: up)
        let position = "\(hit.grid.col + 1);\(hit.grid.row + 1)M"
        view.scrollWheel(with: up)
        view.scrollWheel(with: down)
        #expect(delegate.sent == [
            Array("\u{1b}[<64;\(position)".utf8),
            Array("\u{1b}[<65;\(position)".utf8),
        ])

        let accelerated = try #require(Self.makeWheelEvent(lines: 30))
        view.scrollWheel(with: accelerated)
        let bounded = Array(String(repeating: "\u{1b}[<64;\(position)", count: 6).utf8)
        #expect(delegate.sent.count == 3)
        #expect(delegate.sent.last == bounded)

        view.allowMouseReporting = false
        view.scrollWheel(with: up)
        #expect(delegate.sent.last == EscapeSequences.cmdPageUp)
    }

    @MainActor @Test func preciseWheelAccumulatesFullCellsAndBatchesMomentum() throws {
        let view = makeView()
        view.scrollSensitivity = 1.15
        view.feed(text: "\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h")
        let delegate = WheelCapturingDelegate()
        view.terminalDelegate = delegate
        let cell = view.cellDimension.height
        let first = Int32(floor(cell * 0.75))
        view.scrollWheel(with: try #require(Self.makePreciseWheelEvent(pixels: first)))
        #expect(delegate.sent.isEmpty)
        let end = Int64(NSEvent.Phase.ended.rawValue)
        view.scrollWheel(with: try #require(Self.makePreciseWheelEvent(pixels: 0, scrollPhase: end)))
        view.scrollWheel(with: try #require(Self.makePreciseWheelEvent(pixels: Int32(ceil(cell)) - first, momentum: true)))
        let packet = try #require(delegate.sent.first)
        #expect(packet.starts(with: "\u{1b}[<64;".utf8))
        view.scrollWheel(with: try #require(Self.makePreciseWheelEvent(pixels: Int32(ceil(cell * 3)), momentum: true)))
        #expect(delegate.sent == [packet, packet + packet + packet])
    }

    @MainActor @Test func partialScrollDoesNotCrossBufferChanges() throws {
        let view = makeView()
        seed(view)
        let delegate = WheelCapturingDelegate()
        view.terminalDelegate = delegate
        let before = view.linesFromBottom
        let partial = try #require(Self.makePreciseWheelEvent(pixels: Int32(view.cellDimension.height * 0.35)))
        view.scrollWheel(with: partial)
        view.feed(text: "\u{1b}[?1049h\u{1b}[?1002h\u{1b}[?1006h")
        view.scrollWheel(with: partial)
        view.feed(text: "\u{1b}[?1049l")
        view.scrollWheel(with: partial)
        #expect(delegate.sent.isEmpty)
        #expect(view.linesFromBottom == before)
    }

    /// Trackpad travel shorter than a quarter of the viewport still scrolls once it covers one row.
    @MainActor @Test func preciseWheelScrollsOneRowPerCell() {
        let view = makeView()
        view.scrollSensitivity = 1
        seed(view)
        let delegate = WheelCapturingDelegate()
        view.terminalDelegate = delegate
        let before = view.terminal.displayBuffer.yDisp
        let lineDistance = view.cellDimension.height
        #expect(lineDistance > 1)
        #expect(lineDistance < view.bounds.height * 0.25)

        // The first row leads at half a cell. Travel below that stays put.
        // One extra pixel is not always enough: a fractional cell height can
        // leave `floor(lead - 0.001) + 1` still short of the lead.
        let lead = lineDistance * LineScrollQuantizer.leadFraction
        let belowLead = Int32(floor(lead - 0.001))
        let rest = max(Int32(1), Int32((lead - CGFloat(belowLead)).rounded(.up)))
        let oneCell = Int32(lineDistance.rounded(.up))
        guard let partial = Self.makePreciseWheelEvent(pixels: belowLead),
              let completing = Self.makePreciseWheelEvent(pixels: rest),
              let anotherCell = Self.makePreciseWheelEvent(pixels: oneCell) else {
            Issue.record("could not synthesize precise scroll wheel events")
            return
        }

        view.scrollWheel(with: partial)
        #expect(view.terminal.displayBuffer.yDisp == before)

        view.scrollWheel(with: completing)
        #expect(view.terminal.displayBuffer.yDisp == before - 1)

        // A further full cell is still one row, not a second row from the lead.
        view.scrollWheel(with: anotherCell)
        #expect(view.terminal.displayBuffer.yDisp == before - 2)
        #expect(delegate.sent.isEmpty)
    }

    /// Lifting after most of a cell still reveals a row. The lead debt is not a reverse scroll.
    @MainActor @Test func preciseWheelCommitsAPartialCellWhenTheGestureEnds() {
        let view = makeView()
        view.scrollSensitivity = 1
        seed(view)
        let before = view.terminal.displayBuffer.yDisp
        let lineDistance = view.cellDimension.height
        let partial = Int32(floor(lineDistance * 0.4))
        #expect(CGFloat(partial) >= lineDistance * LineScrollQuantizer.commitFraction)
        #expect(CGFloat(partial) < lineDistance * LineScrollQuantizer.leadFraction)

        guard let end = Self.makePreciseWheelEvent(pixels: partial, scrollPhase: 8) else {
            Issue.record("could not synthesize a precise scroll wheel event")
            return
        }
        view.scrollWheel(with: end)
        #expect(view.terminal.displayBuffer.yDisp == before - 1)
    }

    /// Inertia after the fingers lift is still wheel travel, not a discarded tail.
    @MainActor @Test func preciseMomentumScrollsLocalScrollback() {
        let view = makeView()
        view.scrollSensitivity = 1
        seed(view)
        let before = view.terminal.displayBuffer.yDisp
        let oneCell = Int32(view.cellDimension.height.rounded(.up))

        guard let momentum = Self.makePreciseWheelEvent(pixels: oneCell, momentum: true) else {
            Issue.record("could not synthesize a momentum scroll event")
            return
        }
        #expect(!momentum.momentumPhase.isEmpty)

        view.scrollWheel(with: momentum)
        #expect(view.terminal.displayBuffer.yDisp == before - 1)
    }

    @MainActor @Test func preciseWheelDirectionChangeDropsTheOldBank() {
        let view = makeView()
        view.scrollSensitivity = 1
        seed(view)
        let before = view.terminal.displayBuffer.yDisp
        let lineDistance = view.cellDimension.height
        let lead = lineDistance * LineScrollQuantizer.leadFraction
        let belowLead = Int32(floor(lead - 0.001))
        let rest = max(Int32(1), Int32((lead - CGFloat(belowLead)).rounded(.up)))
        guard let first = Self.makePreciseWheelEvent(pixels: belowLead + rest),
              let began = Self.makePreciseWheelEvent(pixels: 0, scrollPhase: Int64(NSEvent.Phase.began.rawValue)),
              let sameDirection = Self.makePreciseWheelEvent(pixels: belowLead),
              let reverse = Self.makePreciseWheelEvent(pixels: -belowLead),
              let reverseRest = Self.makePreciseWheelEvent(pixels: -rest) else {
            Issue.record("could not synthesize precise scroll wheel events")
            return
        }

        view.scrollWheel(with: first)
        #expect(view.terminal.displayBuffer.yDisp == before - 1)
        // Drop the lead debt so the next samples are a new gesture.
        view.scrollWheel(with: began)

        view.scrollWheel(with: sameDirection)
        view.scrollWheel(with: reverse)
        #expect(view.terminal.displayBuffer.yDisp == before - 1)

        view.scrollWheel(with: reverseRest)
        #expect(view.terminal.displayBuffer.yDisp == before)
    }

    private static func makeWheelEvent(lines: Int32, option: Bool = false) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil,
                               units: .line,
                               wheelCount: 1,
                               wheel1: lines,
                               wheel2: 0,
                               wheel3: 0) else {
            return nil
        }
        cg.location = CGPoint(x: 10, y: 10)
        if option {
            cg.flags = .maskAlternate
        }
        return NSEvent(cgEvent: cg)
    }

    /// Pixel units give `hasPreciseScrollingDeltas`.
    private static func makePreciseWheelEvent(pixels: Int32, momentum: Bool = false, scrollPhase: Int64 = 0) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil,
                               units: .pixel,
                               wheelCount: 1,
                               wheel1: pixels,
                               wheel2: 0,
                               wheel3: 0) else {
            return nil
        }
        cg.location = CGPoint(x: 10, y: 10)
        if momentum {
            // CGMomentumScrollPhaseContinue. NSEvent.Phase and this enum do not share values.
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        }
        if scrollPhase != 0 {
            // The CG field is not `NSEvent.Phase`. began stays 1; changed,
            // ended, and cancelled are CG 2, 4, and 8.
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Self.cgScrollPhase(from: scrollPhase))
        }
        return NSEvent(cgEvent: cg)
    }

    private static func cgScrollPhase(from nsPhase: Int64) -> Int64 {
        switch nsPhase {
        case 1: return 1
        case 4: return 2
        case 8: return 4
        case 16: return 8
        default: return nsPhase
        }
    }
#endif
}

#if os(macOS)
private final class WheelCapturingDelegate: TerminalViewDelegate {
    var sent: [[UInt8]] = []

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) { sent.append(Array(data)) }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
#endif
