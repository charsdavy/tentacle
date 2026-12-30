import Foundation
import Network
import TentacleKit

public extension HostClient {
    func relaySettings(timeout: TimeInterval = 10) async throws -> RelaySettings {
        try await fetch(RelaySettings.self, path: "v1/relay/settings", timeout: timeout)
    }

    func updateRelaySettings(_ settings: RelaySettings, timeout: TimeInterval = 10) async throws -> RelaySettings {
        let body = try JSONEncoder().encode(settings)
        return try await fetch(RelaySettings.self, path: "v1/relay/settings", method: "PUT", body: body, timeout: timeout)
    }

    func relayTabs(workspaceID: String? = nil, all: Bool = true, timeout: TimeInterval = 10) async throws -> [RelayTabSummary] {
        struct Response: Decodable, Sendable { let tabs: [RelayTabSummary] }
        var query: [URLQueryItem] = []
        if let workspaceID, !workspaceID.isEmpty {
            query.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        if all {
            query.append(URLQueryItem(name: "all", value: "1"))
        }
        let (data, _) = try await fetchData(path: "v1/relay/tabs", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).tabs
    }

    func relayHooksStatus(timeout: TimeInterval = 10) async throws -> [AgentHookStatus] {
        struct Response: Decodable, Sendable { let hooks: [AgentHookStatus] }
        return try await fetch(Response.self, path: "v1/relay/hooks/status", timeout: timeout).hooks
    }

    func installRelayHook(agent: String, install: Bool, timeout: TimeInterval = 10) async throws -> [AgentHookStatus] {
        struct Request: Encodable { let agent: String; let install: Bool }
        struct Response: Decodable, Sendable { let hooks: [AgentHookStatus] }
        let body = try JSONEncoder().encode(Request(agent: agent, install: install))
        return try await fetch(Response.self, path: "v1/relay/hooks/install", method: "POST", body: body, timeout: timeout).hooks
    }

    func handoffs(
        workspaceID: String? = nil,
        sessionID: String? = nil,
        status: String? = nil,
        timeout: TimeInterval = 10
    ) async throws -> [HandoffPacket] {
        struct Response: Decodable, Sendable { let handoffs: [HandoffPacket] }
        var query: [URLQueryItem] = []
        if let workspaceID, !workspaceID.isEmpty {
            query.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        if let sessionID, !sessionID.isEmpty {
            query.append(URLQueryItem(name: "sessionId", value: sessionID))
        }
        if let status, !status.isEmpty {
            query.append(URLQueryItem(name: "status", value: status))
        }
        let (data, _) = try await fetchData(path: "v1/handoffs", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).handoffs
    }

    func createHandoff(_ payload: CreateHandoffPayload, timeout: TimeInterval = 20) async throws -> HandoffPacket {
        struct Response: Decodable, Sendable { let handoff: HandoffPacket }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/handoffs", method: "POST", body: body, timeout: timeout).handoff
    }

    func handoffDetail(id: String, include: String = "brief,diff,transcript,tail", timeout: TimeInterval = 15) async throws -> HandoffDetail {
        var query: [URLQueryItem] = []
        if !include.isEmpty {
            query.append(URLQueryItem(name: "include", value: include))
        }
        let (data, _) = try await fetchData(path: "v1/handoffs/\(id)", query: query, timeout: timeout)
        return try JSONDecoder().decode(HandoffDetail.self, from: data)
    }

    func deliverHandoff(id: String, payload: DeliverHandoffPayload = DeliverHandoffPayload(), timeout: TimeInterval = 20) async throws -> HandoffPacket {
        struct Response: Decodable, Sendable { let handoff: HandoffPacket }
        let body = try JSONEncoder().encode(payload)
        return try await fetch(Response.self, path: "v1/handoffs/\(id)/deliver", method: "POST", body: body, timeout: timeout).handoff
    }

    func updateHandoffStatus(
        id: String,
        action: String,
        sessionID: String? = nil,
        summary: String? = nil,
        reason: String? = nil,
        timeout: TimeInterval = 10
    ) async throws -> HandoffPacket {
        struct Request: Encodable {
            let action: String
            let sessionId: String?
            let summary: String?
            let reason: String?
        }
        struct Response: Decodable, Sendable { let handoff: HandoffPacket }
        let body = try JSONEncoder().encode(Request(action: action, sessionId: sessionID, summary: summary, reason: reason))
        return try await fetch(Response.self, path: "v1/handoffs/\(id)/status", method: "POST", body: body, timeout: timeout).handoff
    }

    func sessionMessages(sessionID: String, unackedOnly: Bool = true, timeout: TimeInterval = 10) async throws -> [TabMessage] {
        struct Response: Decodable, Sendable { let messages: [TabMessage] }
        let query = [URLQueryItem(name: "unacked", value: unackedOnly ? "1" : "0")]
        let (data, _) = try await fetchData(path: "v1/sessions/\(sessionID)/messages", query: query, timeout: timeout)
        return try JSONDecoder().decode(Response.self, from: data).messages
    }

    func sendSessionMessage(
        toSessionID: String,
        fromSessionID: String,
        kind: String = "text",
        body text: String,
        handoffID: String? = nil,
        replyTo: String? = nil,
        timeout: TimeInterval = 10
    ) async throws -> TabMessage {
        struct Request: Encodable {
            let fromSessionId: String
            let kind: String
            let body: String
            let handoffId: String?
            let replyTo: String?
        }
        struct Response: Decodable, Sendable { let message: TabMessage }
        let body = try JSONEncoder().encode(Request(
            fromSessionId: fromSessionID,
            kind: kind,
            body: text,
            handoffId: handoffID,
            replyTo: replyTo
        ))
        return try await fetch(Response.self, path: "v1/sessions/\(toSessionID)/messages", method: "POST", body: body, timeout: timeout).message
    }

    func ackSessionMessage(sessionID: String, messageID: String, timeout: TimeInterval = 10) async throws -> TabMessage {
        struct Response: Decodable, Sendable { let message: TabMessage }
        return try await fetch(Response.self, path: "v1/sessions/\(sessionID)/messages/\(messageID)/ack", method: "POST", timeout: timeout).message
    }

    func relayAudit(timeout: TimeInterval = 10) async throws -> [RelayAuditEntry] {
        struct Response: Decodable, Sendable { let entries: [RelayAuditEntry] }
        return try await fetch(Response.self, path: "v1/relay/audit", timeout: timeout).entries
    }

    /// Opens a pinned WebSocket stream to `/v1/bus/events` for live handoff and cross-tab updates.
    func openBusEventsWebSocket(workspaceID: String? = nil) async throws -> (URLSession, URLSessionWebSocketTask) {
        var query: [URLQueryItem] = []
        if let workspaceID, !workspaceID.isEmpty {
            query.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        var req = try await routedRequest("v1/bus/events", query: query, timeout: 20)
        guard let url = req.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        components.scheme = url.scheme == "https" ? "wss" : "ws"
        req.url = components.url

        let active = try await activeSession()
        let task = active.webSocketTask(with: req)
        task.maximumMessageSize = 4 * 1024 * 1024
        return (active, task)
    }
}
