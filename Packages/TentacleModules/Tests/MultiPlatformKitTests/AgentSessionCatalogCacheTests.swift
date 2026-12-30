import Foundation
import Testing
@testable import ConnectAPI
@testable import MultiPlatformKit

struct AgentSessionCatalogCacheTests {
    @Test func savesAndLoadsCatalogPerHost() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentSessionCatalogCache(directory: directory)
        let a = HostConnection(hostId: "host-a", baseURL: URL(string: "https://example.invalid")!, token: "a")
        let b = HostConnection(hostId: "host-b", baseURL: a.baseURL, token: "b")
        let items = [
            RemoteAgentSession(
                id: "codex-a",
                agent: "codex",
                title: "Add history",
                preview: "Implemented",
                cwd: "/repo",
                branch: "develop",
                updatedAt: "2026-12-09T10:00:00Z",
                messageCount: 4,
                transcriptPath: "/tmp/rollout-a.jsonl",
                sessionKey: "a",
                resumeCommand: "codex resume 'a'"
            ),
            RemoteAgentSession(
                id: "claude-b",
                agent: "claude",
                title: "Fix login",
                cwd: "/repo",
                updatedAt: "2026-12-09T09:00:00Z",
                messageCount: 2,
                transcriptPath: "/tmp/session-b.jsonl",
                sessionKey: "b"
            ),
        ]
        cache.save(connection: a, items: items)

        let loaded = try #require(cache.load(connection: a))
        #expect(loaded.items == items)
        #expect(cache.load(connection: b) == nil)

        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let data = try Data(contentsOf: file)
        #expect(data.range(of: Data("Implemented".utf8)) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        let rotated = HostConnection(hostId: a.id, baseURL: a.baseURL, token: "different")
        #expect(cache.load(connection: rotated) == nil)
        #expect(AgentSessionCatalogCache(directory: directory).load(connection: a)?.items == items)
        cache.clear(hostID: "host-a")
        #expect(cache.load(connection: a) == nil)
    }
}
