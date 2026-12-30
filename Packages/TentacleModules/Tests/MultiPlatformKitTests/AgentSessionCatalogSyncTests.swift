import Foundation
import Testing
@testable import ConnectAPI
@testable import MultiPlatformKit

struct AgentSessionCatalogSyncTests {
    private let host = HostConnection(hostId: "host", baseURL: URL(string: "https://example.invalid")!, token: "test")
    private func makeItem(id: String, updatedAt: String) -> RemoteAgentSession {
        RemoteAgentSession(
            id: id,
            agent: "codex",
            title: id,
            cwd: "/repo",
            updatedAt: updatedAt,
            messageCount: 1,
            transcriptPath: "/tmp/\(id).jsonl",
            sessionKey: id
        )
    }

    private func makePage(_ items: [RemoteAgentSession]) -> RemoteAgentSessionPage {
        RemoteAgentSessionPage(sessions: items, total: items.count, hasMore: false)
    }

    @Test func skipsFullPullUntilDueAndAdaptsInterval() async throws {
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "AgentSessionCatalogSyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer {
            try? FileManager.default.removeItem(at: cacheDirectory)
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let cache = AgentSessionCatalogCache(directory: cacheDirectory)
        let sync = AgentSessionCatalogSync(cache: cache, defaults: defaults)
        sync.reconcile([host])

        let firstPage = makePage([makeItem(id: "a", updatedAt: "2026-12-09T10:00:00Z")])
        let first = await sync.refreshIfNeeded(connection: host) { _, _ in firstPage }
        #expect(first)
        #expect(cache.load(connection: host)?.items.count == 1)
        #expect(sync.currentInterval(hostID: "host") == 300)

        let immediate = await sync.refreshIfNeeded(connection: host) { _, _ in
            Issue.record("full pull must not run before the interval is due")
            return RemoteAgentSessionPage(sessions: [], total: 0, hasMore: false)
        }
        #expect(!immediate)

        let unchanged = await sync.refreshIfNeeded(connection: host, force: true) { _, _ in firstPage }
        #expect(unchanged)
        #expect(sync.currentInterval(hostID: "host") == 450)

        let changedPage = makePage([makeItem(id: "a", updatedAt: "2026-12-09T10:05:00Z")])
        let changed = await sync.refreshIfNeeded(connection: host, force: true) { _, _ in changedPage }
        #expect(changed)
        #expect(sync.currentInterval(hostID: "host") == 315)
    }

    @Test func failuresBackOffAndPersistAcrossInstances() async throws {
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "AgentSessionCatalogSyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer {
            try? FileManager.default.removeItem(at: cacheDirectory)
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let cache = AgentSessionCatalogCache(directory: cacheDirectory)
        let sync = AgentSessionCatalogSync(cache: cache, defaults: defaults)
        sync.reconcile([host])

        let failed = await sync.refreshIfNeeded(connection: host, force: true) { _, _ in
            throw ServiceError("offline")
        }
        #expect(!failed)
        #expect(sync.currentInterval(hostID: "host") == 600)

        let restarted = AgentSessionCatalogSync(cache: cache, defaults: defaults)
        #expect(restarted.currentInterval(hostID: "host") == 600)
    }

    @MainActor @Test func forgetWhileFetchingRejectsLateResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: name)
        }
        let cache = AgentSessionCatalogCache(directory: directory)
        let sync = AgentSessionCatalogSync(cache: cache, defaults: defaults)
        let store = WorkspaceConnectionStore([host], catalogSync: sync)
        let model = WorkspaceModel(connections: [host], makeClient: { _ in fatalError() }, connectionStore: store)
        let page = makePage([makeItem(id: "test", updatedAt: "2026-12-09T10:00:00Z")])
        #expect(await sync.refreshIfNeeded(connection: host) { _, _ in page })
        #expect(cache.load(connection: host) != nil)
        let saved = await sync.refreshIfNeeded(connection: host, force: true) { _, _ in
            await model.forget("host")
            return page
        }
        #expect(!saved)
        #expect(cache.load(connection: host) == nil)
        #expect(defaults.object(forKey: "tentacle.agentCatalogSync.host") == nil)
        #expect(model.connections.isEmpty)
    }
}
