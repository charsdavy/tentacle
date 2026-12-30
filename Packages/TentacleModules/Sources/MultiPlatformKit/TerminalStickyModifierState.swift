import Foundation

/// Three-state sticky modifier model for mobile terminal keyboards
/// (`off` -> single tap `once` -> double tap within 350ms `locked` -> tap `off`),
/// modeled after Orca's `terminal-sticky-modifiers`.
public enum TerminalStickyModifierLevel: Equatable, Sendable {
    case off
    case once
    case locked

    public var isActive: Bool {
        self != .off
    }
}

public struct TerminalStickyModifierState: Equatable, Sendable {
    public static let doubleTapWindow: TimeInterval = 0.35

    public private(set) var control: TerminalStickyModifierLevel = .off
    public private(set) var alt: TerminalStickyModifierLevel = .off
    public private(set) var shift: TerminalStickyModifierLevel = .off

    private var lastControlTapAt: Date?
    private var lastAltTapAt: Date?
    private var lastShiftTapAt: Date?

    public init() {}

    public enum Modifier: Sendable {
        case control
        case alt
        case shift
    }

    public mutating func tap(_ modifier: Modifier, now: Date = Date()) {
        switch modifier {
        case .control:
            control = nextLevel(current: control, lastTap: lastControlTapAt, now: now)
            lastControlTapAt = control == .off ? nil : now
        case .alt:
            alt = nextLevel(current: alt, lastTap: lastAltTapAt, now: now)
            lastAltTapAt = alt == .off ? nil : now
        case .shift:
            shift = nextLevel(current: shift, lastTap: lastShiftTapAt, now: now)
            lastShiftTapAt = shift == .off ? nil : now
        }
    }

    /// Consumes one-shot (`once`) modifiers after a key is dispatched while preserving `locked` modifiers.
    public mutating func consumeAfterKeyPress() {
        if control == .once { control = .off; lastControlTapAt = nil }
        if alt == .once { alt = .off; lastAltTapAt = nil }
        if shift == .once { shift = .off; lastShiftTapAt = nil }
    }

    public mutating func syncExternalReset(controlActive: Bool, altActive: Bool) {
        if !controlActive && control == .once {
            control = .off
            lastControlTapAt = nil
        }
        if !altActive && alt == .once {
            alt = .off
            lastAltTapAt = nil
        }
    }

    public mutating func clearAll() {
        control = .off
        alt = .off
        shift = .off
        lastControlTapAt = nil
        lastAltTapAt = nil
        lastShiftTapAt = nil
    }

    private func nextLevel(
        current: TerminalStickyModifierLevel,
        lastTap: Date?,
        now: Date
    ) -> TerminalStickyModifierLevel {
        switch current {
        case .off:
            return .once
        case .once:
            if let lastTap, now.timeIntervalSince(lastTap) <= Self.doubleTapWindow {
                return .locked
            }
            return .off
        case .locked:
            return .off
        }
    }
}
