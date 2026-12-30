import Foundation

/// Persists terminal font sizing preferences across sessions.
public enum TerminalFontPreferences {
    public static let minSize: Double = 6
    public static let maxSize: Double = 22
    public static let step: Double = 1
    public static let defaultSize: Double = 12
    private static let storageKey = "terminal.fontSize"

    public static func current(defaults: UserDefaults = .standard) -> Double {
        let saved = defaults.double(forKey: storageKey)
        guard saved > 0 else { return defaultSize }
        return clamp(saved)
    }

    @discardableResult
    public static func set(_ size: Double, defaults: UserDefaults = .standard) -> Double {
        let clamped = clamp(size)
        defaults.set(clamped, forKey: storageKey)
        return clamped
    }

    public static func stepped(from size: Double, delta: Int) -> Double {
        clamp(size + Double(delta) * step)
    }

    public static func clamp(_ size: Double) -> Double {
        min(maxSize, max(minSize, size))
    }
}

/// Computes mobile terminal canvas widths and fit-width font sizes.
public enum MobileTerminalLayout {
    /// Safety column floor for degenerate viewports; normal phone widths fit natively without horizontal scrolling.
    public static let minimumColumns = 20
    public static let maximumColumns = 500

    public static func targetColumns(
        viewportWidth: Double,
        cellWidth: Double,
        remoteCols: Int?,
        desktopAttached: Bool,
        preferMobileFit: Bool,
        minimumColumns: Int = MobileTerminalLayout.minimumColumns
    ) -> Int {
        guard viewportWidth > 0, cellWidth > 0 else { return max(1, minimumColumns) }
        let visibleCols = max(1, Int(floor(viewportWidth / cellWidth)))
        let floorCols = max(1, min(maximumColumns, minimumColumns))
        // In mobile-fit mode (default on iOS), strictly fit the phone screen width so the
        // outer terminal never triggers whole-screen horizontal scrolling. Wide diff content
        // is rendered in its own horizontally-scrollable diff container instead.
        if preferMobileFit {
            return min(maximumColumns, max(visibleCols, floorCols))
        }
        if let remoteCols, remoteCols > visibleCols {
            return min(maximumColumns, remoteCols)
        }
        return min(maximumColumns, max(visibleCols, floorCols))
    }

    public static func canvasWidth(viewportWidth: Double, cellWidth: Double, targetColumns: Int) -> Double {
        guard viewportWidth > 0 else { return 0 }
        guard cellWidth > 0, targetColumns > 0 else { return viewportWidth }
        let exact = Double(targetColumns) * cellWidth
        if exact <= viewportWidth {
            return viewportWidth
        }
        return ceil(exact) + 1
    }

    public static func fitFontSize(
        viewportWidth: Double,
        targetColumns: Int,
        referenceCellWidth: Double,
        referenceFontSize: Double
    ) -> Double {
        guard viewportWidth > 0, targetColumns > 0, referenceCellWidth > 0, referenceFontSize > 0 else {
            return TerminalFontPreferences.clamp(referenceFontSize)
        }
        let ratio = referenceCellWidth / referenceFontSize
        guard ratio > 0 else { return TerminalFontPreferences.clamp(referenceFontSize) }
        let ideal = floor(((viewportWidth - 1) / (Double(targetColumns) * ratio)) * 2) / 2
        return TerminalFontPreferences.clamp(ideal)
    }
}

/// Encodes mobile toolbar and clipboard inputs into safe terminal byte sequences.
public enum TerminalInputEncoder {
    public enum ArrowKey: String, Sendable {
        case up = "A"
        case down = "B"
        case right = "C"
        case left = "D"
    }

    /// Strips unsafe control bytes and normalizes newlines to CR (raw-mode TUIs read LF as Ctrl+J).
    public static func encodePaste(_ text: String) -> Data {
        let normalizedNewlines = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(normalizedNewlines.unicodeScalars.count)
        for scalar in normalizedNewlines.unicodeScalars {
            let value = scalar.value
            if value == 0x09 || value == 0x0D || (value >= 0x20 && value != 0x7F) {
                scalars.append(scalar)
            } else {
                scalars.append(UnicodeScalar(0x20))
            }
        }
        return Data(String(scalars).utf8)
    }

    /// Encodes an arrow key with optional Ctrl / Meta (Alt) modifier chords.
    public static func encodeArrow(_ key: ArrowKey, control: Bool = false, meta: Bool = false) -> Data {
        if control && meta {
            return Data("\u{1b}[1;7\(key.rawValue)".utf8)
        }
        if control {
            return Data("\u{1b}[1;5\(key.rawValue)".utf8)
        }
        if meta {
            return Data("\u{1b}[1;3\(key.rawValue)".utf8)
        }
        return Data("\u{1b}[\(key.rawValue)".utf8)
    }
}
