import Foundation

/// Pure state machine deciding when the terminal "scroll to bottom" control
/// should appear, whether new output arrived while viewing scrollback, and
/// whether the control should rest in its dimmed idle state.
public struct TerminalScrollToBottomState: Equatable, Sendable {
    /// Minimum lines above the bottom before showing the button (filters tiny accidental scrolls).
    public static let defaultShowThresholdLines = 4
    /// Lines from the bottom at or below which the button hides (hysteresis prevents flicker).
    public static let defaultHideThresholdLines = 1
    /// Idle duration after which a visible control softens its opacity to reduce obstruction.
    public static let idleDimDelay: Duration = .seconds(3)

    /// Whether the scroll-to-bottom control is in its visible band.
    /// One line off the bottom hides the button, but that is not the snapshot
    /// gate: `shouldDeferScrollback` keeps history until the viewport is actually
    /// at the bottom.
    public static func isScrolledUp(
        canScroll: Bool,
        linesFromBottom: Int,
        hideThreshold: Int = Self.defaultHideThresholdLines
    ) -> Bool {
        canScroll && linesFromBottom > max(0, hideThreshold)
    }

    /// Authoritative scrollback snapshots erase local history (CSI 3 J) and
    /// rebuild it. Defer that for any departure from the bottom, including a
    /// single row. The button's one-line hysteresis is a separate decision.
    public static func shouldDeferScrollback(canScroll: Bool, linesFromBottom: Int) -> Bool {
        canScroll && linesFromBottom > 0
    }

    public private(set) var isVisible: Bool
    public private(set) var hasUnreadOutput: Bool
    public private(set) var isDimmed: Bool
    public private(set) var linesFromBottom: Int

    public init(
        isVisible: Bool = false,
        hasUnreadOutput: Bool = false,
        isDimmed: Bool = false,
        linesFromBottom: Int = 0
    ) {
        self.isVisible = isVisible
        self.hasUnreadOutput = hasUnreadOutput
        self.isDimmed = isDimmed
        self.linesFromBottom = linesFromBottom
    }

    /// Updates visibility from the terminal's current scroll metrics using hysteresis.
    /// Returns `true` if any state property changed.
    @discardableResult
    public mutating func updateScroll(
        canScroll: Bool,
        linesFromBottom: Int,
        showThreshold: Int = Self.defaultShowThresholdLines,
        hideThreshold: Int = Self.defaultHideThresholdLines
    ) -> Bool {
        let previous = self
        let clampedLines = canScroll ? max(0, linesFromBottom) : 0
        let positionMoved = clampedLines != self.linesFromBottom
        self.linesFromBottom = clampedLines

        guard canScroll else {
            isVisible = false
            hasUnreadOutput = false
            isDimmed = false
            return self != previous
        }

        let effectiveHide = max(0, hideThreshold)
        let effectiveShow = max(effectiveHide + 1, showThreshold)

        if isVisible {
            if clampedLines <= effectiveHide {
                isVisible = false
                hasUnreadOutput = false
                isDimmed = false
            } else if positionMoved {
                // Active scroll movement wakes the control from idle dim.
                isDimmed = false
            }
        } else if clampedLines >= effectiveShow {
            isVisible = true
            isDimmed = false
        }

        return self != previous
    }

    /// Records live terminal output. Lights the unread indicator and wakes from idle dim
    /// only when the user is currently scrolled up with the control visible.
    @discardableResult
    public mutating func markOutputReceived() -> Bool {
        guard isVisible else { return false }
        let previous = self
        hasUnreadOutput = true
        isDimmed = false
        return self != previous
    }

    /// Transitions a visible control into its softened idle appearance.
    @discardableResult
    public mutating func markIdleDimmed() -> Bool {
        guard isVisible, !isDimmed else { return false }
        isDimmed = true
        return true
    }

    /// Restores full prominence without clearing unread output state.
    @discardableResult
    public mutating func wakeFromIdle() -> Bool {
        guard isVisible, isDimmed else { return false }
        isDimmed = false
        return true
    }

    /// Resets visibility and unread state immediately (e.g. scroll-to-bottom tap or terminal reset).
    @discardableResult
    public mutating func reset() -> Bool {
        let previous = self
        isVisible = false
        hasUnreadOutput = false
        isDimmed = false
        linesFromBottom = 0
        return self != previous
    }
}
