import Foundation
import TentacleKit

/// Formats the live activity fields hosts expose for a terminal summary.
public enum SessionActivityFormatter {
    public static func relativeTime(_ raw: String?, now: Date = Date()) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: raw) ?? plain.date(from: raw) else {
            return nil
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: LocalizationStore.shared.language.rawValue)
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .numeric
        return formatter.localizedString(for: date, relativeTo: now)
    }

    public static func preview(_ raw: String?, maxLength: Int = 180) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard isMeaningfulPreview(collapsed) else { return nil }
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static let previewChromeMarkers = [
        "for shortcuts",
        "for agents",
        "f2 to view",
        "ask codex to do anything",
        "esc to interrupt",
        "to choose a syntax highlighting theme",
    ]

    private static func isMeaningfulPreview(_ text: String) -> Bool {
        let lower = text.lowercased()
        if previewChromeMarkers.contains(where: lower.contains) {
            return false
        }
        if lower.range(of: #"\bcontext\s+\d+%\s+used\b"#, options: .regularExpression) != nil {
            return false
        }
        if lower.range(of: #"\b\d+(?:\.\d+)?\s*[kmgt]?\s+window\b"#, options: .regularExpression) != nil {
            return false
        }
        if text.range(of: #"(?:^|\s)[%$#❯›>]\s*$"#, options: .regularExpression) != nil {
            return false
        }
        if text.range(of: #"(?:^|\s)[%$#]\s+\S"#, options: .regularExpression) != nil {
            return false
        }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        return letters >= 2
    }

    public static func activityLine(
        preview: String?,
        lastOutputAt: String?,
        now: Date = Date()
    ) -> String? {
        let preview = Self.preview(preview)
        let time = relativeTime(lastOutputAt, now: now)
        switch (preview, time) {
        case let (preview?, time?):
            return "\(time) · \(preview)"
        case let (preview?, nil):
            return preview
        case let (nil, time?):
            return time
        case (nil, nil):
            return nil
        }
    }
}
