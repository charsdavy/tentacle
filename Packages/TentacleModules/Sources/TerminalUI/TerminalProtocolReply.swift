import Foundation

// Only protocol-originated replies enter this whitelist; user input is never classified by content.
enum TerminalProtocolReply {
    static func isSupported(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= 4096, let text = String(data: data, encoding: .utf8) else { return false }
        let csi = "\\x1b\\[[?>=]?[0-9;:]*(?:[cnRtu]|\\$?y)"
        let osc = "\\x1b\\](?:4;[0-9]{1,3}|10|11|12);rgb:[0-9a-fA-F]{1,4}/[0-9a-fA-F]{1,4}/[0-9a-fA-F]{1,4}(?:\\x07|\\x1b\\\\)"
        return text.range(of: "^(?:" + csi + "|" + osc + ")+$", options: .regularExpression) != nil
    }
}
