#if os(iOS)
import UIKit
import Testing

@testable import SwiftTerm

@Suite(.serialized)
@MainActor
struct IOSPointerInputTests {
    private final class Delegate: TerminalViewDelegate {
        var writes: [[UInt8]] = []
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // The callback must run after the terminal lock is released.
            _ = source.terminalStateSnapshot()
            writes.append(Array(data))
        }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    }

    private final class PointerPan: UIPanGestureRecognizer {
        var testTranslation = CGPoint.zero
        var testState: UIGestureRecognizer.State = .changed
        override var state: UIGestureRecognizer.State {
            get { testState }
            set { testState = newValue }
        }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: 10, y: 10) }
        override func translation(in view: UIView?) -> CGPoint { testTranslation }
        override func setTranslation(_ translation: CGPoint, in view: UIView?) {
            testTranslation = translation
        }
    }

    private func fixture(_ modes: String = "") async -> (TerminalView, Delegate, PointerPan) {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        let delegate = Delegate()
        view.terminalDelegate = delegate
        view.feed(text: modes)
        let gesture = PointerPan()
        gesture.allowedScrollTypesMask = .continuous
        view.addGestureRecognizer(gesture)
        await drainCallbacks()
        return (view, delegate, gesture)
    }

    private func drainCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func seed(_ view: TerminalView) {
        for index in 1...120 {
            view.feed(text: "line-\(index)\r\n")
        }
        view.updateScroller()
    }

    private func yDisp(_ view: TerminalView) -> Int {
        view.withTerminal { $0.displayBuffer.yDisp }
    }

    @Test func pointerRecognizerAcceptsScrollWithoutTouches() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        let pointerPans = (view.gestureRecognizers ?? []).compactMap { $0 as? UIPanGestureRecognizer }
            .filter { $0 !== view.panGestureRecognizer && !$0.allowedScrollTypesMask.isEmpty }
        #expect(pointerPans.count == 2)
        #expect(pointerPans.filter { $0.allowedScrollTypesMask == .continuous }.count == 1)
        #expect(pointerPans.filter { $0.allowedScrollTypesMask == .discrete }.count == 1)
        #expect(pointerPans.allSatisfy { $0.allowedTouchTypes.isEmpty })
    }

    @Test func oneFingerSwipeScrollsLocalScrollbackByRows() async {
        let (view, delegate, gesture) = await fixture()
        seed(view)
        let before = yDisp(view)
        let rows = view.withTerminal { $0.rows }
        let cell = view.cellDimension.height
        #expect(before >= rows)
        #expect(cell > 1)

        gesture.testState = .began
        view.panMouseHandler(gesture)
        gesture.testState = .changed
        gesture.testTranslation = CGPoint(x: 0, y: cell)
        view.panMouseHandler(gesture)
        gesture.testState = .ended
        view.panMouseHandler(gesture)
        await drainCallbacks()

        #expect(yDisp(view) == before - 1)
        #expect(delegate.writes.isEmpty)
    }

    @Test func oneFingerSwipeSendsPageKeysInAlternateScreen() async {
        let (view, delegate, gesture) = await fixture("\u{1b}[?1049h")

        gesture.testState = .began
        view.panMouseHandler(gesture)
        gesture.testState = .changed
        gesture.testTranslation = CGPoint(x: 0, y: -44)
        view.panMouseHandler(gesture)
        await drainCallbacks()

        #expect(delegate.writes == [Array(EscapeSequences.cmdPageDown)])
    }

    @Test func mouseTrackingSwipeSendsOneWheelPressPerCell() async {
        let (view, delegate, gesture) = await fixture("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h")
        let cell = view.cellDimension.height
        let hit = view.calculateTapHit(gesture: gesture)
        let position = "\(hit.grid.col + 1);\(hit.grid.row + 1)M"
        let up = Array("\u{1b}[<64;\(position)".utf8)
        let down = Array("\u{1b}[<65;\(position)".utf8)

        gesture.testState = .began
        view.panMouseHandler(gesture)
        gesture.testState = .changed
        gesture.testTranslation.y = cell * 0.75
        view.panMouseHandler(gesture)
        #expect(delegate.writes.isEmpty)
        gesture.testTranslation.y = cell * 0.25
        view.panMouseHandler(gesture)
        gesture.testTranslation.y = -cell * 2
        view.panMouseHandler(gesture)
        gesture.testState = .ended
        view.panMouseHandler(gesture)
        await drainCallbacks()

        #expect(delegate.writes == [up, down + down])
    }

    @Test func mouseTrackingHandlesDiscreteAndContinuousPointers() async {
        let (view, delegate, gesture) = await fixture("\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h")
        gesture.allowedScrollTypesMask = .discrete
        gesture.testState = .began
        gesture.testTranslation.y = 4
        view.handlePointerScroll(gesture)
        gesture.testState = .ended
        view.handlePointerScroll(gesture)

        gesture.allowedScrollTypesMask = .continuous
        gesture.testState = .began
        view.handlePointerScroll(gesture)
        gesture.testState = .changed
        gesture.testTranslation.y = -view.cellDimension.height
        view.handlePointerScroll(gesture)
        await drainCallbacks()

        #expect(delegate.writes.count == 2)
        #expect(delegate.writes.first?.starts(with: "\u{1b}[<64;".utf8) == true)
        #expect(delegate.writes.last?.starts(with: "\u{1b}[<65;".utf8) == true)
    }

    @Test func cancelledSwipeDoesNotSpendTravelInTheNextGesture() async {
        let (view, delegate, gesture) = await fixture("\u{1b}[?1049h\u{1b}[?1002h\u{1b}[?1006h")
        for state in [UIGestureRecognizer.State.cancelled, .ended] {
            gesture.testState = .began
            view.panMouseHandler(gesture)
            gesture.testState = .changed
            gesture.testTranslation.y = view.cellDimension.height * 0.75
            view.panMouseHandler(gesture)
            gesture.testState = state
            view.panMouseHandler(gesture)
        }
        #expect(delegate.writes.isEmpty)

        view.allowMouseReporting = false
        gesture.testState = .changed
        gesture.testTranslation.y = 44
        view.panMouseHandler(gesture)
        #expect(delegate.writes == [EscapeSequences.cmdPageUp])
    }

    @Test func continuousPointerScrollMovesOneRowPerCell() async {
        let (view, delegate, gesture) = await fixture()
        seed(view)
        gesture.allowedScrollTypesMask = .continuous
        let before = yDisp(view)
        let cell = view.cellDimension.height
        #expect(cell > 1)
        #expect(cell < view.bounds.height * 0.25)

        let lead = cell * LineScrollQuantizer.leadFraction
        let belowLead = floor(lead - 0.001)
        let rest = max(1, (lead - belowLead).rounded(.up))
        gesture.testState = .began
        view.handlePointerScroll(gesture)
        gesture.testState = .changed
        gesture.testTranslation = CGPoint(x: 0, y: belowLead)
        view.handlePointerScroll(gesture)
        await drainCallbacks()
        #expect(yDisp(view) == before)

        gesture.testTranslation = CGPoint(x: 0, y: rest)
        view.handlePointerScroll(gesture)
        await drainCallbacks()

        #expect(yDisp(view) == before - 1)
        #expect(delegate.writes.isEmpty)
    }

    @Test func discretePointerScrollMovesAtLeastOneRow() async {
        let (view, delegate, gesture) = await fixture()
        seed(view)
        gesture.allowedScrollTypesMask = .discrete
        let before = yDisp(view)
        let rows = view.withTerminal { $0.rows }

        gesture.testState = .began
        view.handlePointerScroll(gesture)
        gesture.testState = .changed
        gesture.testTranslation = CGPoint(x: 0, y: 5)
        view.handlePointerScroll(gesture)
        await drainCallbacks()
        let moved = before - yDisp(view)
        #expect(moved >= 1)
        #expect(moved < rows)
        #expect(delegate.writes.isEmpty)

        gesture.testTranslation = CGPoint(x: 0, y: -5)
        view.handlePointerScroll(gesture)
        await drainCallbacks()
        #expect(yDisp(view) == before)
    }

    @Test func pointerScrollIsCapturedEvenWithoutMouseTracking() async {
        let (view, _, gesture) = await fixture()
        #expect(view.shouldCapturePointerScroll(gesture))
        // One finger scrolls by rows; native continuous scrolling stays on two fingers.
        #expect(view.panGestureRecognizer.minimumNumberOfTouches == 2)
    }
}
#endif
