import Foundation
import TentacleKit
import TerminalAPI

@MainActor final class TerminalSendQueue {
    private var pending: [TerminalCommand] = []
    private var bytes = 0
    private static let limit = 1024 * 1024
    private static let chunk = 64 * 1024
    private static func cost(_ command: TerminalCommand) -> Int {
        (command.rawData?.count ?? 0) + (command.data?.utf8.count ?? 0) + 128
    }
    private var head = 0
    private var generation = UUID()
    private var drain: Task<Void, Never>?
    private var sender: (@Sendable (TerminalCommand) async throws -> Void)?
    var onFailure: ((Error) -> Void)?

    @discardableResult
    func reset(sender: (@Sendable (TerminalCommand) async throws -> Void)? = nil) -> Task<Void, Never>? {
        let previous = drain
        generation = UUID(); drain?.cancel(); drain = nil
        pending.removeAll(); bytes = 0; head = 0; self.sender = sender
        return previous
    }
    // Reserve the entire paste before sending its first byte. A rejected paste
    // must never execute a prefix, or cancel previously accepted keystrokes.
    @discardableResult
    func enqueue(_ command: TerminalCommand) -> Bool {
        guard let sender else { return false }
        let cost = Self.cost(command)
        let isInput = command.type == "input"
        guard bytes + cost <= Self.limit + (isInput ? 0 : 16384) else {
            if !isInput {
                reset()
                onFailure?(NSError(domain: "TerminalSendQueue", code: 1, userInfo: [NSLocalizedDescriptionKey: L10n.string(.errorTerminalInputQueueFull)]))
            }
            return false
        }
        if isInput, let raw = command.rawData, raw.count > Self.chunk {
            let extra = ((raw.count - 1) / Self.chunk) * 128
            guard bytes + cost + extra <= Self.limit else { return false }
            for offset in stride(from: 0, to: raw.count, by: Self.chunk) {
                var part = command
                part.rawData = raw.subdata(in: offset..<min(raw.count, offset + Self.chunk))
                pending.append(part)
            }
            bytes += extra
        } else {
            pending.append(command)
        }
        bytes += cost
        guard drain == nil else { return true }
        let token = generation
        drain = Task { [weak self] in
            guard let self else { return }
            while token == generation, !Task.isCancelled, head < pending.count {
                let command = pending[head]; head += 1
                pending[head - 1] = TerminalCommand(type: "")
                if head >= 256 { pending.removeFirst(head); head = 0 }
                do {
                    try await sender(command)
                    guard token == generation else { return }
                    bytes -= Self.cost(command)
                }
                catch {
                    guard token == generation, !Task.isCancelled else { return }
                    reset(); onFailure?(error); return
                }
            }
            guard token == generation else { return }
            pending.removeAll(keepingCapacity: true); head = 0
            drain = nil
        }
        return true
    }
    func waitUntilIdle() async { await drain?.value }
}
