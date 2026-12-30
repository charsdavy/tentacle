import Foundation
import TentacleKit
import ConnectAPI
import TerminalAPI

struct TerminalOutputCursor {
    private var epoch: String?
    private(set) var sequence = 0
    mutating func reset(epoch: String, sequence: Int = 0) {
        self.epoch = epoch
        self.sequence = max(0, sequence)
    }
    mutating func consume(_ event: TerminalEvent) throws -> Data? {
        guard let epoch,
              event.epoch == nil || event.epoch == epoch,
              let next = event.sequence, next > 0 else {
            throw ServiceError(L10n.string(.errorTerminalOutputFormat))
        }
        let data: Data
        if let raw = event.rawData {
            data = raw
        } else if let encoded = event.data, let decoded = Data(base64Encoded: encoded) {
            data = decoded
        } else {
            throw ServiceError(L10n.string(.errorTerminalOutputFormat))
        }
        if next <= sequence { return nil }
        guard next == sequence + 1 else { throw ServiceError(L10n.string(.errorTerminalOutputGap), retryable: true) }
        sequence = next
        return data
    }
}
