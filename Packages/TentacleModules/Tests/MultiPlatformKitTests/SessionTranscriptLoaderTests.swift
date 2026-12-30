import ConnectAPI
import Foundation
import Testing
@testable import MultiPlatformKit

private actor PagedTranscriptFixture {
    let turns: [RemoteTranscriptTurn]
    let failOnCall: Int?
    private var calls = 0

    init(turns: [RemoteTranscriptTurn], failOnCall: Int? = nil) {
        self.turns = turns
        self.failOnCall = failOnCall
    }

    func page(turns requested: Int, before: Int?) throws -> RemoteSessionTranscript {
        calls += 1
        if calls == failOnCall {
            throw ServiceError("older page failed")
        }
        let end = min(before ?? turns.count, turns.count)
        let start = max(0, end - requested)
        let page = Array(turns[start..<end])
        return RemoteSessionTranscript(
            source: "codex",
            turns: page,
            terminalHistory: "",
            truncated: false,
            hasMore: start > 0,
            nextBefore: start > 0 ? start : nil,
            totalTurns: turns.count
        )
    }
}

@MainActor @Suite struct SessionTranscriptLoaderTests {
    @Test func automaticallyLoadsEveryOlderPage() async throws {
        let all = (0..<120).map {
            RemoteTranscriptTurn(id: "turn-\($0)", role: "user", text: "message \($0)")
        }
        let fixture = PagedTranscriptFixture(turns: all)

        let (_, result) = try await SessionTranscriptLoader.load(pageSize: 50) { turns, before in
            try await fixture.page(turns: turns, before: before)
        }

        #expect(result.turns.count == 120)
        #expect(result.turns.first?.text == "message 0")
        #expect(result.turns.last?.text == "message 119")
        #expect(result.hasMore == false)
        #expect(result.nextBefore == nil)
        #expect(result.olderError == nil)
    }

    @Test func keepsNewestPageWhenOlderPageFails() async throws {
        let all = (0..<120).map {
            RemoteTranscriptTurn(id: "turn-\($0)", role: "user", text: "message \($0)")
        }
        let fixture = PagedTranscriptFixture(turns: all, failOnCall: 2)

        let (_, result) = try await SessionTranscriptLoader.load(pageSize: 50) { turns, before in
            try await fixture.page(turns: turns, before: before)
        }

        #expect(result.turns.count == 50)
        #expect(result.hasMore == true)
        #expect(result.nextBefore == 70)
        #expect(result.olderError != nil)
    }

    @Test func stopsAutomaticLoadingAtByteBudget() async throws {
        let all = (0..<100).map {
            RemoteTranscriptTurn(
                id: "turn-\($0)",
                role: "user",
                text: String(repeating: "x", count: 200)
            )
        }
        let fixture = PagedTranscriptFixture(turns: all)

        let (_, result) = try await SessionTranscriptLoader.load(
            pageSize: 10,
            maxBytes: 1_200
        ) { turns, before in
            try await fixture.page(turns: turns, before: before)
        }

        #expect(result.turns.count == 10)
        #expect(result.hasMore == true)
        #expect(result.nextBefore == 90)
        #expect(result.olderError == nil)
    }
}
