import Foundation
import TentacleKit
import ConnectAPI

public enum SidebarDeviceScope: String, Sendable, Equatable, Hashable {
    case local
    case remote
}

public struct SidebarDevicePartitions: Sendable, Equatable {
    public let local: [HostConnection]
    public let remote: [HostConnection]

    public init(connections: [HostConnection]) {
        self.local = connections.filter(\.isLocal)
        self.remote = connections.filter { !$0.isLocal }
    }

    public var ordered: [HostConnection] {
        local + remote
    }
}

public struct SidebarTerminalGroup: Identifiable, Sendable, Equatable {
    public let host: HostConnection
    public let sessions: [RemoteSession]

    public var id: String { host.id }
    public var isLocal: Bool { host.isLocal }
    public var runningCount: Int {
        sessions.reduce(0) { $0 + ($1.state == "running" ? 1 : 0) }
    }

    public init(host: HostConnection, sessions: [RemoteSession]) {
        self.host = host
        self.sessions = sessions
    }

    public func contains(selectedHostID: String?, selectedSessionID: String?) -> Bool {
        guard selectedHostID == host.id, let selectedSessionID else { return false }
        return sessions.contains { $0.id == selectedSessionID }
    }
}

public struct SidebarTerminalPartitions: Sendable, Equatable {
    public let local: [SidebarTerminalGroup]
    public let remote: [SidebarTerminalGroup]

    public var isEmpty: Bool {
        local.isEmpty && remote.isEmpty
    }

    public var ordered: [SidebarTerminalGroup] {
        local + remote
    }

    public var totalSessionCount: Int {
        local.reduce(0) { $0 + $1.sessions.count } + remote.reduce(0) { $0 + $1.sessions.count }
    }

    public init(
        connections: [HostConnection],
        sessionsForHost: (HostConnection) -> [RemoteSession]
    ) {
        let devices = SidebarDevicePartitions(connections: connections)
        self.local = devices.local.compactMap { host in
            let sessions = sessionsForHost(host)
            return sessions.isEmpty ? nil : SidebarTerminalGroup(host: host, sessions: sessions)
        }
        self.remote = devices.remote.compactMap { host in
            let sessions = sessionsForHost(host)
            return sessions.isEmpty ? nil : SidebarTerminalGroup(host: host, sessions: sessions)
        }
    }
}

public enum SidebarDeviceFormatting {
    /// Returns a concise device name for display under an explicit Local / Remote section header,
    /// stripping redundant localized `"Local · "` prefixes from local hosts.
    public static func sectionScopedName(for connection: HostConnection, fallbackLocalName: String? = nil) -> String {
        let raw = connection.displayLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connection.isLocal else { return raw }
        let stripped = L10n.stripLocalHostPrefix(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty { return stripped }
        if !raw.isEmpty { return raw }
        if let fallback = fallbackLocalName?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            return fallback
        }
        return connection.hostId
    }
}

public enum SidebarCollapsedStorage {
    public static func decode(_ json: String) -> Set<String> {
        Set((try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [])
    }

    public static func encode(_ ids: Set<String>) -> String {
        guard let data = try? JSONEncoder().encode(ids.sorted()) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func toggling(_ id: String, in json: String) -> String {
        var values = decode(json)
        if !values.insert(id).inserted {
            values.remove(id)
        }
        return encode(values)
    }
}
