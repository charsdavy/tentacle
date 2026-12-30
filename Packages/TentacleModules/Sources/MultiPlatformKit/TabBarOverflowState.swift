import CoreGraphics
import Foundation

public enum TabBarScrollDirection: Equatable, Sendable {
    case leading
    case trailing
}

/// Summary of which edges currently have clipped/hidden tabs and whether the
/// active tab itself lies outside the visible strip.
public struct TabBarOverflowEdges: Equatable, Sendable {
    public var hasLeading: Bool
    public var hasTrailing: Bool
    public var selectedOffscreenDirection: TabBarScrollDirection?

    public init(
        hasLeading: Bool = false,
        hasTrailing: Bool = false,
        selectedOffscreenDirection: TabBarScrollDirection? = nil
    ) {
        self.hasLeading = hasLeading
        self.hasTrailing = hasTrailing
        self.selectedOffscreenDirection = selectedOffscreenDirection
    }

    public var hasAny: Bool { hasLeading || hasTrailing }
}

/// Pure scroll geometry and navigation math for the horizontal macOS terminal tab bar.
public struct TabBarOverflowState: Equatable, Sendable {
    public static let defaultOverflowThreshold: CGFloat = 2
    public static let defaultOverlayClearance: CGFloat = 44
    public static let defaultSnapTolerance: CGFloat = 44

    public var contentOffsetX: CGFloat
    public var contentWidth: CGFloat
    public var containerWidth: CGFloat
    public var leadingInset: CGFloat
    public var trailingInset: CGFloat

    public init(
        contentOffsetX: CGFloat = 0,
        contentWidth: CGFloat = 0,
        containerWidth: CGFloat = 0,
        leadingInset: CGFloat = 0,
        trailingInset: CGFloat = 0
    ) {
        self.contentOffsetX = contentOffsetX
        self.contentWidth = contentWidth
        self.containerWidth = containerWidth
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
    }

    public var minOffsetX: CGFloat {
        -leadingInset
    }

    public var maxOffsetX: CGFloat {
        guard containerWidth > 0 else { return minOffsetX }
        return max(minOffsetX, contentWidth + trailingInset - containerWidth)
    }

    public var leadingOverflowDistance: CGFloat {
        guard containerWidth > 0 else { return 0 }
        return max(0, contentOffsetX - minOffsetX)
    }

    public var trailingOverflowDistance: CGFloat {
        guard containerWidth > 0 else { return 0 }
        return max(0, maxOffsetX - contentOffsetX)
    }

    public func hasLeadingOverflow(threshold: CGFloat = Self.defaultOverflowThreshold) -> Bool {
        leadingOverflowDistance > threshold
    }

    public func hasTrailingOverflow(threshold: CGFloat = Self.defaultOverflowThreshold) -> Bool {
        trailingOverflowDistance > threshold
    }

    public static func expectedContentWidth(
        tabCount: Int,
        tabWidth: CGFloat,
        spacing: CGFloat,
        horizontalPadding: CGFloat
    ) -> CGFloat {
        expectedContentWidth(
            widths: Array(repeating: tabWidth, count: max(0, tabCount)),
            spacing: spacing,
            horizontalPadding: horizontalPadding
        )
    }

    public static func expectedContentWidth(
        widths: [CGFloat],
        spacing: CGFloat,
        horizontalPadding: CGFloat
    ) -> CGFloat {
        guard !widths.isEmpty else { return 0 }
        return horizontalPadding * 2
            + widths.reduce(0, +)
            + CGFloat(max(0, widths.count - 1)) * spacing
    }

    public static func averageTabStep(widths: [CGFloat], spacing: CGFloat) -> CGFloat {
        guard !widths.isEmpty else { return 0 }
        return widths.reduce(0, +) / CGFloat(widths.count) + spacing
    }

    public func edges(
        selectedIndex: Int?,
        tabCount: Int,
        tabWidth: CGFloat,
        spacing: CGFloat,
        horizontalPadding: CGFloat,
        threshold: CGFloat = Self.defaultOverflowThreshold
    ) -> TabBarOverflowEdges {
        edges(
            selectedIndex: selectedIndex,
            widths: Array(repeating: tabWidth, count: max(0, tabCount)),
            spacing: spacing,
            horizontalPadding: horizontalPadding,
            threshold: threshold
        )
    }

    public func edges(
        selectedIndex: Int?,
        widths: [CGFloat],
        spacing: CGFloat,
        horizontalPadding: CGFloat,
        threshold: CGFloat = Self.defaultOverflowThreshold
    ) -> TabBarOverflowEdges {
        let hasLeading = hasLeadingOverflow(threshold: threshold)
        let hasTrailing = hasTrailingOverflow(threshold: threshold)
        let offscreen = selectedOffscreenDirection(
            selectedIndex: selectedIndex,
            widths: widths,
            spacing: spacing,
            horizontalPadding: horizontalPadding,
            hasLeading: hasLeading,
            hasTrailing: hasTrailing
        )
        return TabBarOverflowEdges(
            hasLeading: hasLeading,
            hasTrailing: hasTrailing,
            selectedOffscreenDirection: offscreen
        )
    }

    private func selectedOffscreenDirection(
        selectedIndex: Int?,
        widths: [CGFloat],
        spacing: CGFloat,
        horizontalPadding: CGFloat,
        hasLeading: Bool,
        hasTrailing: Bool
    ) -> TabBarScrollDirection? {
        guard containerWidth > 0,
              let index = selectedIndex,
              index >= 0, index < widths.count else { return nil }
        let tabMinX = Self.tabMinX(
            at: index,
            widths: widths,
            spacing: spacing,
            horizontalPadding: horizontalPadding
        )
        let tabMaxX = tabMinX + max(0, widths[index])
        let tabMidX = (tabMinX + tabMaxX) * 0.5
        let visibleMinX = contentOffsetX
        let visibleMaxX = contentOffsetX + containerWidth

        if hasLeading && tabMidX < visibleMinX {
            return .leading
        }
        if hasTrailing && tabMidX > visibleMaxX {
            return .trailing
        }
        return nil
    }

    /// Computes the next scroll offset when clicking a leading/trailing overflow arrow.
    public func stepTargetX(
        direction: TabBarScrollDirection,
        tabStep: CGFloat,
        overlayClearance: CGFloat = Self.defaultOverlayClearance,
        snapTolerance: CGFloat = Self.defaultSnapTolerance
    ) -> CGFloat {
        guard containerWidth > 0, maxOffsetX > minOffsetX, tabStep > 0 else {
            return minOffsetX
        }
        let usableWidth = max(tabStep, (containerWidth - overlayClearance * 2) * 0.75)
        let tabsPerStep = max(1, Int(floor(usableWidth / tabStep)))
        let stepDistance = CGFloat(tabsPerStep) * tabStep

        switch direction {
        case .leading:
            let rawTarget = contentOffsetX - stepDistance
            if rawTarget - minOffsetX <= snapTolerance {
                return minOffsetX
            }
            return max(minOffsetX, rawTarget)
        case .trailing:
            let rawTarget = contentOffsetX + stepDistance
            if maxOffsetX - rawTarget <= snapTolerance {
                return maxOffsetX
            }
            return min(maxOffsetX, rawTarget)
        }
    }

    /// Computes a scroll offset that brings the tab at `index` into the clear
    /// zone between edge overflow indicators, or `nil` if already comfortably visible.
    public func targetXToRevealTab(
        at index: Int,
        tabCount: Int,
        tabWidth: CGFloat,
        spacing: CGFloat,
        horizontalPadding: CGFloat,
        overlayClearance: CGFloat = Self.defaultOverlayClearance
    ) -> CGFloat? {
        targetXToRevealTab(
            at: index,
            widths: Array(repeating: tabWidth, count: max(0, tabCount)),
            spacing: spacing,
            horizontalPadding: horizontalPadding,
            overlayClearance: overlayClearance
        )
    }

    public func targetXToRevealTab(
        at index: Int,
        widths: [CGFloat],
        spacing: CGFloat,
        horizontalPadding: CGFloat,
        overlayClearance: CGFloat = Self.defaultOverlayClearance
    ) -> CGFloat? {
        guard containerWidth > 0, index >= 0, index < widths.count else { return nil }
        let expectedWidth = Self.expectedContentWidth(
            widths: widths,
            spacing: spacing,
            horizontalPadding: horizontalPadding
        )
        let effectiveContentWidth = max(contentWidth, expectedWidth)
        let effectiveMaxX = max(minOffsetX, effectiveContentWidth + trailingInset - containerWidth)
        guard effectiveMaxX > minOffsetX else { return nil }

        let tabWidth = max(0, widths[index])
        let tabMinX = Self.tabMinX(
            at: index,
            widths: widths,
            spacing: spacing,
            horizontalPadding: horizontalPadding
        )
        let tabMaxX = tabMinX + tabWidth

        let maxInset = max(0, (containerWidth - tabWidth) * 0.5)
        let leftSafeInset = index > 0 ? min(overlayClearance, maxInset) : 0
        let rightSafeInset = index < widths.count - 1 ? min(overlayClearance, maxInset) : 0

        let visibleSafeMinX = contentOffsetX + leftSafeInset
        let visibleSafeMaxX = contentOffsetX + containerWidth - rightSafeInset

        if tabMinX >= visibleSafeMinX - 0.5 && tabMaxX <= visibleSafeMaxX + 0.5 {
            return nil
        }

        if tabMinX < visibleSafeMinX {
            if index == 0 {
                return minOffsetX
            }
            return max(minOffsetX, min(effectiveMaxX, tabMinX - leftSafeInset))
        } else {
            if index == widths.count - 1 {
                return effectiveMaxX
            }
            return max(minOffsetX, min(effectiveMaxX, tabMaxX - containerWidth + rightSafeInset))
        }
    }

    private static func tabMinX(
        at index: Int,
        widths: [CGFloat],
        spacing: CGFloat,
        horizontalPadding: CGFloat
    ) -> CGFloat {
        guard index > 0 else { return horizontalPadding }
        let previousWidth = widths.prefix(index).reduce(0) { $0 + max(0, $1) }
        return horizontalPadding + previousWidth + CGFloat(index) * spacing
    }
}
