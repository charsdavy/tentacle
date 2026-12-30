import Foundation
import ConnectAPI
import TerminalAPI
import Testing
@testable import MultiPlatformKit

@MainActor struct AgentResumeTests {
    @Test func onlyColdOffersWithKnownAgentsCanBeAccepted() throws {
        let host = HostConnection(hostId: "test", baseURL: URL(string: "https://example.com")!, token: "")
        let model = TerminalModel(connection: host, sessionID: "s")
        defer { model.disconnect() }
        func ready(_ agent: String?, _ nonce: String?) throws {
            try model.handle(.init(type: "ready", attachmentId: "a", epoch: "e", resumeAgent: agent, resumeNonce: nonce))
        }
        try ready("codex", nil)
        #expect(model.resumeAgentName == nil)
        try ready("sh", "unknown")
        #expect(model.resumeAgentName == nil)
        try ready("claude", "one")
        #expect(model.resumeAgentName == "Claude Code")
        try model.handle(.init(type: "agent.cleared"))
        #expect(model.resumeAgentName == nil)
        try ready("agy", "two")
        #expect(model.resumeAgentName == "Antigravity")
        try ready(nil, nil)
        #expect(model.resumeAgentName == nil)
    }
}
