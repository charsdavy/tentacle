import Foundation
import ConnectAPI

public struct SessionTranscriptLoadResult: Sendable, Equatable {
    public let turns: [RemoteTranscriptTurn]
    public let hasMore: Bool
    public let nextBefore: Int?
    public let truncated: Bool
    public let olderError: String?

    public init(
        turns: [RemoteTranscriptTurn],
        hasMore: Bool,
        nextBefore: Int?,
        truncated: Bool,
        olderError: String? = nil
    ) {
        self.turns = turns
        self.hasMore = hasMore
        self.nextBefore = nextBefore
        self.truncated = truncated
        self.olderError = olderError
    }
}

/// Loads the first page and automatically walks older cursors so both clients
/// show the same complete conversation instead of a platform-specific tail.
public enum SessionTranscriptLoader {
    public static let defaultPageSize = 1000
    public static let defaultMaxPages = 50
    public static let defaultMaxAutoLoadBytes = 24 << 20

    @MainActor
    public static func load(
        pageSize: Int = defaultPageSize,
        maxPages: Int = defaultMaxPages,
        maxBytes: Int = defaultMaxAutoLoadBytes,
        fetch: (_ turns: Int, _ before: Int?) async throws -> RemoteSessionTranscript
    ) async throws -> (first: RemoteSessionTranscript, result: SessionTranscriptLoadResult) {
        let first = try await fetch(pageSize, nil)
        var loadedPages = [first.turns]
        var hasMore = first.hasMore ?? false
        var nextBefore = first.nextBefore
        var truncated = first.truncated
        var pageCount = 1
        var loadedBytes = estimatedBytes(first.turns) + first.terminalHistory.utf8.count
        var olderError: String?

        while hasMore,
              let before = nextBefore,
              pageCount < maxPages,
              (maxBytes <= 0 || loadedBytes < maxBytes),
              !Task.isCancelled {
            do {
                let older = try await fetch(pageSize, before)
                loadedPages.append(older.turns)
                loadedBytes += estimatedBytes(older.turns)
                hasMore = older.hasMore ?? false
                nextBefore = older.nextBefore
                truncated = truncated || older.truncated
                pageCount += 1
            } catch {
                olderError = error.localizedDescription
                break
            }
        }
        if nextBefore == nil {
            hasMore = false
        }

        let turnCount = loadedPages.reduce(0) { $0 + $1.count }
        var turns: [RemoteTranscriptTurn] = []
        turns.reserveCapacity(turnCount)
        for page in loadedPages.reversed() {
            turns.append(contentsOf: page)
        }

        return (
            first,
            SessionTranscriptLoadResult(
                turns: turns,
                hasMore: hasMore,
                nextBefore: nextBefore,
                truncated: truncated,
                olderError: olderError
            )
        )
    }

    private static func estimatedBytes(_ turns: [RemoteTranscriptTurn]) -> Int {
        var total = 0
        for turn in turns {
            total += 64
            total += turn.id.utf8.count
            total += turn.role.utf8.count
            total += turn.timestamp?.utf8.count ?? 0
            total += turn.text.utf8.count
            for tool in turn.tools ?? [] {
                total += 64
                total += tool.callId?.utf8.count ?? 0
                total += tool.name.utf8.count
                total += tool.summary.utf8.count
                total += tool.detail?.utf8.count ?? 0
                total += tool.diff?.utf8.count ?? 0
                total += tool.output?.utf8.count ?? 0
            }
        }
        return total
    }
}
