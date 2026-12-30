import Testing
@testable import MultiPlatformKit
import ConnectAPI

struct SessionHistoryRowTests {
    @Test func splitsToolHeavyTurnIntoIndividuallyReusableRows() {
        let tools = (0..<250).map { index in
            RemoteTranscriptToolCall(name: "tool-\(index)", summary: "summary")
        }
        let turn = RemoteTranscriptTurn(
            id: "turn-1",
            role: "assistant",
            timestamp: "2026-12-09T00:00:00Z",
            text: "working",
            tools: tools
        )

        let rows = SessionHistoryRowBuilder.rows(for: [turn])
        #expect(rows.count == 251)
        #expect(rows.first?.kind == .message)
        #expect(rows.first?.text == "working")
        #expect(rows.dropFirst().allSatisfy { $0.kind == .tool })
        #expect(rows.last?.tool?.name == "tool-249")
    }
}
