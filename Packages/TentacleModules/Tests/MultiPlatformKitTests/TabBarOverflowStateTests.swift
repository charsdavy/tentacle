import CoreGraphics
import Testing
@testable import MultiPlatformKit

@Suite struct TabBarOverflowStateTests {
    private let tabWidth: CGFloat = 172
    private let spacing: CGFloat = 8
    private let padding: CGFloat = 4
    private var tabStep: CGFloat { tabWidth + spacing }

    @Test func noOverflowWhenContentFitsInsideContainer() {
        let contentWidth = TabBarOverflowState.expectedContentWidth(
            tabCount: 3, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        )
        let state = TabBarOverflowState(
            contentOffsetX: 0,
            contentWidth: contentWidth,
            containerWidth: contentWidth + 40
        )
        #expect(!state.hasLeadingOverflow())
        #expect(!state.hasTrailingOverflow())
        #expect(state.edges(
            selectedIndex: 1,
            tabCount: 3,
            tabWidth: tabWidth,
            spacing: spacing,
            horizontalPadding: padding
        ) == TabBarOverflowEdges())
    }

    @Test func overflowFlagsTransitionAcrossLeadingMiddleAndTrailingPositions() {
        let contentWidth = TabBarOverflowState.expectedContentWidth(
            tabCount: 8, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        )
        let containerWidth: CGFloat = 600
        let maxOffset = contentWidth - containerWidth

        // Far left: only trailing overflow.
        let atStart = TabBarOverflowState(
            contentOffsetX: 0,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        #expect(!atStart.hasLeadingOverflow())
        #expect(atStart.hasTrailingOverflow())

        // Tiny sub-threshold jitter near left edge stays false.
        let nearStart = TabBarOverflowState(
            contentOffsetX: 1.5,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        #expect(!nearStart.hasLeadingOverflow())
        #expect(nearStart.hasTrailingOverflow())

        // Middle: both edges overflow.
        let atMiddle = TabBarOverflowState(
            contentOffsetX: 360,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        #expect(atMiddle.hasLeadingOverflow())
        #expect(atMiddle.hasTrailingOverflow())

        // Far right: only leading overflow.
        let atEnd = TabBarOverflowState(
            contentOffsetX: maxOffset,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        #expect(atEnd.hasLeadingOverflow())
        #expect(!atEnd.hasTrailingOverflow())
    }

    @Test func elasticOverscrollNeverShowsSpuriousEdgeIndicator() {
        let statePastLeft = TabBarOverflowState(
            contentOffsetX: -24,
            contentWidth: 1400,
            containerWidth: 600
        )
        #expect(!statePastLeft.hasLeadingOverflow())
        #expect(statePastLeft.hasTrailingOverflow())

        let statePastRight = TabBarOverflowState(
            contentOffsetX: 830,
            contentWidth: 1400,
            containerWidth: 600
        )
        #expect(statePastRight.hasLeadingOverflow())
        #expect(!statePastRight.hasTrailingOverflow())
    }

    @Test func stepTargetSnapsCleanlyToEdges() {
        let contentWidth: CGFloat = 1440
        let containerWidth: CGFloat = 600
        let maxOffset: CGFloat = 840

        // From start, stepping trailing advances by whole tab steps.
        let start = TabBarOverflowState(
            contentOffsetX: 0,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        let firstStep = start.stepTargetX(direction: .trailing, tabStep: tabStep)
        #expect(firstStep == 360)

        // When within snap tolerance of trailing edge, snap all the way to maxOffset.
        let almostEnd = TabBarOverflowState(
            contentOffsetX: maxOffset - 380,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        #expect(almostEnd.stepTargetX(direction: .trailing, tabStep: tabStep) == maxOffset)

        // When within snap tolerance of leading edge, snap all the way to 0.
        let almostStart = TabBarOverflowState(
            contentOffsetX: 380,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )
        #expect(almostStart.stepTargetX(direction: .leading, tabStep: tabStep) == 0)
    }

    @Test func revealTabClearsEdgeOverlayAndAvoidsJumpingAlreadyVisibleTab() {
        let count = 8
        let contentWidth = TabBarOverflowState.expectedContentWidth(
            tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        )
        let containerWidth: CGFloat = 600
        let state = TabBarOverflowState(
            contentOffsetX: 240,
            contentWidth: contentWidth,
            containerWidth: containerWidth
        )

        // Tab 2 spans [364, 536], comfortably inside [240+44, 840-44] = [284, 796].
        #expect(state.targetXToRevealTab(
            at: 2, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ) == nil)

        // Tab 0 scrolls all the way to 0 so the leading overlay hides cleanly.
        #expect(state.targetXToRevealTab(
            at: 0, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ) == 0)

        // Tab 1 spans [184, 356]: must scroll left with overlay clearance (184 - 44 = 140).
        #expect(state.targetXToRevealTab(
            at: 1, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ) == 140)

        // Last tab scrolls all the way to maxOffset so the trailing overlay hides cleanly.
        #expect(state.targetXToRevealTab(
            at: count - 1, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ) == contentWidth - containerWidth)
    }

    @Test func offscreenSelectedTabDirectionMatchesScrollPosition() {
        let count = 8
        let contentWidth = TabBarOverflowState.expectedContentWidth(
            tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        )
        let middle = TabBarOverflowState(
            contentOffsetX: 400,
            contentWidth: contentWidth,
            containerWidth: 500
        )

        // Selected tab 0 is off-screen to the leading side.
        #expect(middle.edges(
            selectedIndex: 0, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ).selectedOffscreenDirection == .leading)

        // Selected tab 3 (midX = 630) is visible inside [400, 900].
        #expect(middle.edges(
            selectedIndex: 3, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ).selectedOffscreenDirection == nil)

        // Selected tab 7 is off-screen to the trailing side.
        #expect(middle.edges(
            selectedIndex: 7, tabCount: count, tabWidth: tabWidth, spacing: spacing, horizontalPadding: padding
        ).selectedOffscreenDirection == .trailing)
    }

    @Test func variableWidthTabsUsePerTabGeometry() {
        let widths: [CGFloat] = [120, 180, 240]
        let contentWidth = TabBarOverflowState.expectedContentWidth(
            widths: widths, spacing: spacing, horizontalPadding: padding
        )
        #expect(contentWidth == 564)
        #expect(TabBarOverflowState.averageTabStep(widths: widths, spacing: spacing) == 188)

        let state = TabBarOverflowState(
            contentOffsetX: 120,
            contentWidth: contentWidth,
            containerWidth: 400
        )

        #expect(state.edges(
            selectedIndex: 0, widths: widths, spacing: spacing, horizontalPadding: padding
        ).selectedOffscreenDirection == .leading)

        #expect(state.edges(
            selectedIndex: 1, widths: widths, spacing: spacing, horizontalPadding: padding
        ).selectedOffscreenDirection == nil)

        #expect(state.targetXToRevealTab(
            at: 1, widths: widths, spacing: spacing, horizontalPadding: padding
        ) == 88)

        #expect(state.targetXToRevealTab(
            at: 2, widths: widths, spacing: spacing, horizontalPadding: padding
        ) == contentWidth - 400)
    }
}
