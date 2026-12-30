import Foundation
import TentacleKit

public struct DirectHostAddress: Sendable {
    public let url: URL
    public let fingerprint: String

    public init(address: String, fingerprint: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = address.contains("://") ? address : "https://" + address
        guard var parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.port == nil || (1...65535).contains(parts.port!),
              !address.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw ServiceError(L10n.string(.errorDirectAddressFormat))
        }
        parts.scheme = "https"
        if parts.port == nil { parts.port = 8443 }
        parts.path = ""
        guard let url = parts.url else { throw ServiceError(L10n.string(.errorDirectAddressInvalid)) }
        let pin = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ":", with: "").lowercased()
        guard pin.count == 64, pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ServiceError(L10n.string(.errorDirectFingerprintInvalid))
        }
        self.url = url; self.fingerprint = pin
    }

    public func connection(token: String, clientName: String? = nil) async throws -> HostConnection {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(where: { $0.isNewline }) else { throw ServiceError(L10n.string(.errorDirectTokenRequired)) }
        if token.hasPrefix("pair_") { return try await HostPairing.approve(address: self, invitation: token, clientName: clientName) }
        let provisional = HostConnection(hostId: "discovery", baseURL: url, token: token, certificateSHA256: fingerprint)
        // TLS pin validation precedes sending credentials; redirects are disabled by HostClient.
        let info = try await HostClient(connection: provisional).fetch(HostInfo.self, path: "v1/info")
        guard info.protocolVersion == 1, !info.hostId.isEmpty else { throw ServiceError(L10n.string(.errorHostIdentityMismatch)) }
        return HostConnection(hostId: info.hostId, baseURL: url, token: token, certificateSHA256: fingerprint, displayName: info.name)
    }
}
