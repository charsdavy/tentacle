import Foundation
import CryptoKit
import ConnectAPI

/// Refreshes the cached agent-session catalog on an adaptive interval.
///
/// A host with changing history is polled more often; a quiet host backs off up
/// to 30 minutes, and failures double the interval. The history panel only
/// requests a full pull when this coordinator says it is due.
public final class AgentSessionCatalogSync: @unchecked Sendable {
    public static let shared = AgentSessionCatalogSync()
    public typealias FetchPage = @Sendable (_ offset: Int, _ limit: Int) async throws -> RemoteAgentSessionPage

    private static let defaultInterval: TimeInterval = 5 * 60
    private static let minInterval: TimeInterval = 2 * 60
    private static let maxInterval: TimeInterval = 30 * 60
    private static let maxItems = 2000
    private static let pageSize = 200
    private static let statePrefix = "tentacle.agentCatalogSync."

    private struct HostState: Codable {
        var interval: TimeInterval
        var nextAllowed: Date
        var failures: Int
        var fingerprint: String?
    }

    private let cache: AgentSessionCatalogCache
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var inFlight: [String: UUID] = [:]
    private var allowed: [String: HostConnection] = [:]

    // Called once per successful change to the credential store, across all windows.
    func reconcile(_ connections: [HostConnection]) {
        lock.withLock {
            let next = Dictionary(connections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for (id, old) in allowed where next[id]?.token != old.token || next[id]?.certificateSHA256 != old.certificateSHA256 {
                inFlight[id] = nil
                cache.clear(hostID: id)
                defaults.removeObject(forKey: Self.statePrefix + id)
            }
            allowed = next
        }
    }

    public init(
        cache: AgentSessionCatalogCache = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.cache = cache
        self.defaults = defaults
    }

    public func refreshIfNeeded(
        connection: HostConnection,
        force: Bool = false,
        fetchPage: FetchPage
    ) async -> Bool {
        let now = Date()
        let hostID = connection.id
        let ticket = UUID()
        guard lock.withLock({
            guard allowed[hostID]?.token == connection.token,
                  allowed[hostID]?.certificateSHA256 == connection.certificateSHA256,
                  inFlight[hostID] == nil else { return false }
            inFlight[hostID] = ticket
            return true
        }) else { return false }
        defer {
            lock.withLock {
                if inFlight[hostID] == ticket { inFlight[hostID] = nil }
            }
        }
        let cached = cache.load(connection: connection)
        var state = loadState(hostID: hostID, cachedAt: cached?.cachedAt)
        if !force && now < state.nextAllowed && (cached != nil || state.failures > 0) { return false }

        do {
            var items: [RemoteAgentSession] = []
            var seen = Set<String>()
            var offset = 0
            while items.count < Self.maxItems {
                guard !Task.isCancelled, lock.withLock({ inFlight[hostID] == ticket }) else { return false }
                let page = try await fetchPage(offset, Self.pageSize)
                for item in page.sessions where seen.insert(item.id).inserted {
                    items.append(item)
                }
                guard page.hasMore else { break }
                let next = page.nextOffset ?? items.count
                guard next > offset, !page.sessions.isEmpty else { break }
                offset = next
            }

            let fingerprint = fingerprint(items)
            let changed = state.fingerprint != nil && state.fingerprint != fingerprint
            if state.fingerprint == nil {
                state.interval = Self.defaultInterval
            } else if changed {
                state.interval = max(Self.minInterval, state.interval * 0.7)
            } else {
                state.interval = min(Self.maxInterval, state.interval * 1.5)
            }
            state.failures = 0
            state.fingerprint = fingerprint
            state.nextAllowed = now.addingTimeInterval(state.interval)
            return lock.withLock {
                guard !Task.isCancelled, inFlight[hostID] == ticket else { return false }
                cache.save(connection: connection, items: items)
                saveState(hostID: hostID, state)
                return true
            }
        } catch {
            state.failures += 1
            state.interval = min(Self.maxInterval, max(Self.minInterval, state.interval * 2))
            state.nextAllowed = now.addingTimeInterval(state.interval)
            lock.withLock {
                if !Task.isCancelled, inFlight[hostID] == ticket { saveState(hostID: hostID, state) }
            }
            return false
        }
    }

    public func currentInterval(hostID: String) -> TimeInterval {
        loadState(hostID: hostID, cachedAt: nil).interval
    }

    public func reset(hostID: String) {
        lock.withLock {
            inFlight[hostID] = nil
            cache.clear(hostID: hostID)
            defaults.removeObject(forKey: Self.statePrefix + hostID)
        }
    }

    private func loadState(hostID: String, cachedAt: Date?) -> HostState {
        if let data = defaults.data(forKey: Self.statePrefix + hostID),
           let state = try? JSONDecoder().decode(HostState.self, from: data) {
            return state
        }
        let nextAllowed = cachedAt?.addingTimeInterval(Self.defaultInterval) ?? .distantPast
        return HostState(
            interval: Self.defaultInterval,
            nextAllowed: nextAllowed,
            failures: 0,
            fingerprint: nil
        )
    }

    private func saveState(hostID: String, _ state: HostState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.statePrefix + hostID)
    }

    private func fingerprint(_ items: [RemoteAgentSession]) -> String {
        let payload = items
            .map { "\($0.id)\u{0}\($0.updatedAt)\u{0}\($0.messageCount)" }
            .sorted()
            .joined(separator: "\u{1}")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return Data(digest).base64EncodedString()
    }
}
