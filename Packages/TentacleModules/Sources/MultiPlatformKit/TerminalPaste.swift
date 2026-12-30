import Foundation

public enum TerminalPaste {
    // Non-bracketed terminals interpret tabs as completion and CR as Return.
    public static func requiresReview(_ text: String) -> Bool {
        text.utf8.count > 16_384 || text.unicodeScalars.contains {
            $0.value < 32 || (127...159).contains($0.value) ||
            (0x2028...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }
    }

    public static func plain(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        output.reserveCapacity(lines.utf8.count)
        for value in lines.unicodeScalars {
            switch value.value {
            case 10, 0x2028, 0x2029: output.append("\n")
            case 0...31, 127...159, 0x202a...0x202e, 0x2066...0x2069: output.append(" ")
            default: output.append(value)
            }
        }
        return String(output)
    }

    public static func encode(_ text: String, bracketed: Bool, send: Bool) -> Data {
        let normalized = plain(text)
        guard !normalized.isEmpty else { return Data() }
        var result = bracketed
            ? "\u{1b}[200~" + normalized + "\u{1b}[201~"
            : normalized.replacingOccurrences(of: "\n", with: send ? "\r" : " ")
        if send && !result.hasSuffix("\r") { result.append("\r") }
        return Data(result.utf8)
    }
}
