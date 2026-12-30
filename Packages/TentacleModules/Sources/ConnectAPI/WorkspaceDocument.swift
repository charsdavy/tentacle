import Foundation

/// Preorder encoding. Leaves omit axis and ratio. Each divider has two children.
public struct RemotePaneNode: Codable, Sendable, Equatable {
    public let id: String
    public let axis: String?
    public let ratio: Double?
    public init(id: String, axis: String? = nil, ratio: Double? = nil) {
        self.id = id
        self.axis = axis
        self.ratio = ratio
    }
}

public struct RemoteWorkspaceDocument: Codable, Sendable, Equatable {
    public var paneLayouts: [String: [RemotePaneNode]]?
    public var revision: Int = 0
    public var workspaces: [RemoteWorkspace] = []
    public init(revision: Int = 0, workspaces: [RemoteWorkspace] = []) { self.revision = revision; self.workspaces = workspaces }
}
public struct RemoteWorkspace: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var cwd: String
    public var tabs: [RemoteTab]
    public init(id: String = UUID().uuidString, name: String, cwd: String = "", tabs: [RemoteTab] = []) { self.id = id; self.name = name; self.cwd = cwd; self.tabs = tabs }
}
public struct RemoteTab: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var sessionIds: [String]
    public init(id: String = UUID().uuidString, name: String, sessionIds: [String] = []) { self.id = id; self.name = name; self.sessionIds = sessionIds }
}
public extension HostClient {
    func workspace() async throws -> RemoteWorkspaceDocument { try await fetch(RemoteWorkspaceDocument.self, path: "v1/workspace") }
    func saveWorkspace(_ document: RemoteWorkspaceDocument) async throws -> RemoteWorkspaceDocument {
        try await fetch(RemoteWorkspaceDocument.self, path: "v1/workspace", method: "PUT", body: JSONEncoder().encode(document))
    }
    func renameSession(_ id: String, title: String) async throws {
        struct Request: Encodable { let requestId = UUID().uuidString; let title: String }
        struct Response: Decodable, Sendable { let session: RemoteSession }
        _ = try await fetch(Response.self, path: "v1/sessions/\(id)", method: "PATCH", body: JSONEncoder().encode(Request(title: title)))
    }
}
