import Foundation
import CryptoKit
import Security
import TentacleKit

/// Exchanges a short-lived QR invitation for a separate, host-approved device token.
enum HostPairing {
    private struct Request: Encodable {
        let id: String
        let clientId: String
        let name: String
        let tokenSHA256: String
    }
    private struct Status: Decodable, Sendable {
        let id: String
        let status: String
        let hostId: String
    }

    static func approve(address: DirectHostAddress, invitation: String, clientName: String?) async throws -> HostConnection {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ServiceError(L10n.string(.errorPairingGenerateToken))
        }
        let token = Data(bytes).base64EncodedString()
        let hash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let rawName: String
        if let clientName, !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawName = clientName
        } else {
            rawName = await DevicePlatform.currentDeviceName()
        }
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 128 { name.removeLast() }
        if name.isEmpty { name = "Tentacle" }
        let request = Request(id: UUID().uuidString, clientId: UUID().uuidString,
                              name: name, tokenSHA256: hash)
        let client = HostClient(connection: HostConnection(hostId: "pairing", baseURL: address.url,
                                                          token: invitation, certificateSHA256: address.fingerprint))
        var status = try await client.fetch(Status.self, path: "v1/pairing", method: "POST", body: JSONEncoder().encode(request))
        let hostID = status.hostId
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard status.id == request.id, status.hostId == hostID, !hostID.isEmpty else {
                throw ServiceError(L10n.string(.errorHostIdentityMismatch))
            }
            switch status.status {
            case "approved":
                let connection = try await address.connection(token: token)
                guard connection.hostId == hostID else { throw ServiceError(L10n.string(.errorHostIdentityMismatch)) }
                return connection
            case "rejected": throw ServiceError(L10n.string(.errorPairingRejected))
            case "pending": break
            default: throw ServiceError(L10n.string(.errorPairingExpired))
            }
            try await Task.sleep(for: .seconds(1))
            status = try await client.fetch(Status.self, path: "v1/pairing/\(request.id)")
        }
        throw ServiceError(L10n.string(.errorPairingExpired))
    }
}
