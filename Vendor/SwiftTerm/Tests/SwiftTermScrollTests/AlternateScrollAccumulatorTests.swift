#if canImport(AppKit) || canImport(UIKit)
import Testing

@testable import SwiftTerm

@Suite struct AlternateScrollAccumulatorTests {
    @Test func travelIsBankedUntilItCoversAPage() {
        var accumulator = AlternateScrollAccumulator()

        #expect(accumulator.steps(distance: 30, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: 30, stepDistance: 50, mouse: false) == 1)
        #expect(accumulator.remainder == 10)
    }

    @Test func remainderCarriesIntoTheNextPage() {
        var accumulator = AlternateScrollAccumulator()

        #expect(accumulator.steps(distance: 30, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: 30, stepDistance: 50, mouse: false) == 1)
        #expect(accumulator.steps(distance: 40, stepDistance: 50, mouse: false) == 1)
        #expect(accumulator.remainder == 0)
    }

    @Test func directionIsPreserved() {
        var accumulator = AlternateScrollAccumulator()

        #expect(accumulator.steps(distance: -100, stepDistance: 50, mouse: false) == -2)
        #expect(accumulator.steps(distance: -25, stepDistance: 50, mouse: false) == 0)
    }

    @Test func changingScrollModeOrUnitsDiscardsFractionalTravel() {
        var accumulator = AlternateScrollAccumulator()
        #expect(accumulator.steps(distance: 45, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: 8, stepDistance: 20, mouse: true) == 0)
        #expect(accumulator.steps(distance: -12, stepDistance: 20, mouse: true) == 0)
        #expect(accumulator.steps(distance: -8, stepDistance: 20, mouse: true) == -1)
        #expect(accumulator.steps(distance: -45, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: -1, stepDistance: 1, mouse: false) == -1)
    }

    /// A reversal must not spend distance banked while moving the other way.
    @Test func directionChangeStartsANewBank() {
        var accumulator = AlternateScrollAccumulator()

        #expect(accumulator.steps(distance: 45, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: -10, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.remainder == 10)
        #expect(accumulator.steps(distance: -40, stepDistance: 50, mouse: false) == -1)
    }

    @Test func lineScrollLeadsAtHalfACellAndStaysOneRowPerCell() {
        var quantizer = LineScrollQuantizer()
        #expect(quantizer.lines(distance: 9, lineDistance: 20) == 0)
        #expect(quantizer.lines(distance: 1, lineDistance: 20) == 1)
        #expect(quantizer.remainder < 0)

        var total = 0
        quantizer.reset()
        for _ in 0..<10 {
            total += quantizer.lines(distance: 20, lineDistance: 20)
        }
        #expect(total == 10)
    }

    @Test func lineScrollCommitsAPartialCellAndDoesNotReverseTheLead() {
        var quantizer = LineScrollQuantizer()
        #expect(quantizer.lines(distance: 8, lineDistance: 20) == 0)
        #expect(quantizer.commitPartial(lineDistance: 20) == 1)

        quantizer.reset()
        #expect(quantizer.lines(distance: 12, lineDistance: 20) == 1)
        #expect(quantizer.commitPartial(lineDistance: 20) == 0)
    }

    @Test func lineScrollDirectionChangeDropsThePreviousBank() {
        var quantizer = LineScrollQuantizer()
        #expect(quantizer.lines(distance: 9, lineDistance: 20) == 0)
        #expect(quantizer.lines(distance: -9, lineDistance: 20) == 0)
        #expect(quantizer.remainder == 9)
        #expect(quantizer.lines(distance: -1, lineDistance: 20) == -1)
    }

    @Test func resetAndInvalidInputProduceNoPages() {
        var accumulator = AlternateScrollAccumulator()
        #expect(accumulator.steps(distance: 45, stepDistance: 50, mouse: false) == 0)

        accumulator.reset()
        #expect(accumulator.remainder == 0)
        #expect(accumulator.steps(distance: 40, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: .infinity, stepDistance: 50, mouse: false) == 0)
        #expect(accumulator.steps(distance: 50, stepDistance: 0, mouse: false) == 0)
    }
}
#endif
