import Foundation
import TentacleKit

extension HostClient {
    private struct Ticket: Decodable, Sendable {
        let id: UUID
        let path: String
        let size: Int
    }

    public func uploadAttachment(session: String, url: URL, requestID: UUID, size: Int) async throws -> String {
        guard try await info().capabilities?.contains("fileUpload") == true else {
            throw ServiceError(L10n.string(.attachUpgrade))
        }
        let root = "v1/sessions/\(session)/attachments"
        let body = try JSONSerialization.data(withJSONObject: [
            "name": url.lastPathComponent, "requestId": requestID.uuidString, "size": size
        ])
        let ticket = try await fetch(Ticket.self, path: root, method: "POST", body: body)
        let route = root + "/" + ticket.id.uuidString.lowercased()
        do {
            try Task.checkCancellation()
            if !ticket.path.isEmpty { return ticket.path }
            var req = try await routedRequest(route, method: "PUT", timeout: 600)
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let active = try await activeSession()
            let (data, response) = try await active.upload(for: req, fromFile: url)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard http.statusCode == 200 else { throw Self.backendError(from: data, response: http) }
            let result = try JSONDecoder().decode(Ticket.self, from: data)
            guard result.id == ticket.id, result.size == size, result.path.hasPrefix("/") else {
                throw URLError(.cannotParseResponse)
            }
            try Task.checkCancellation()
            return result.path
        } catch {
            if Task.isCancelled {
                Task { _ = try? await self.fetchData(path: route, method: "DELETE") }
            }
            throw error
        }
    }
}
