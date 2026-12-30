import Foundation
import TentacleKit

/// Encodes and decodes direct Host pairing payloads for QR codes and manual import.
public enum PairingPayload {
    public static let scheme = "tentacle"
    public static let host = "pair"

    public struct Decoded: Sendable, Equatable {
        public let address: String
        public let alternateAddresses: [String]
        public let token: String
        public let fingerprint: String
        public let hostId: String?
        public let displayName: String?

        public init(
            address: String,
            alternateAddresses: [String] = [],
            token: String,
            fingerprint: String,
            hostId: String? = nil,
            displayName: String? = nil
        ) {
            self.address = address
            self.alternateAddresses = alternateAddresses
            self.token = token
            self.fingerprint = fingerprint
            self.hostId = hostId
            self.displayName = displayName
        }

        public var allCandidateAddresses: [String] {
            HostEndpoints.normalizeEndpoints([address] + alternateAddresses)
        }

        public func directAddress() throws -> DirectHostAddress {
            try DirectHostAddress(address: address, fingerprint: fingerprint)
        }
    }

    /// Encodes a HostConnection into a compact `tentacle://pair?...` URI suitable for QR codes.
    public static func encode(_ connection: HostConnection, alternateAddresses: [String] = []) throws -> String {
        guard let pin = connection.certificateSHA256 else {
            throw ServiceError(L10n.string(.errorPairingMissingFingerprint))
        }
        let validated = try DirectHostAddress(address: connection.baseURL.absoluteString, fingerprint: pin)
        let token = connection.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(where: { $0.isNewline }) else {
            throw ServiceError(L10n.string(.errorPairingMissingToken))
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        var items = [
            URLQueryItem(name: "url", value: validated.url.absoluteString),
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "pin", value: validated.fingerprint),
        ]
        let alts = HostEndpoints.normalizeEndpoints(alternateAddresses)
            .filter { $0 != validated.url.absoluteString && !HostEndpoints.isLoopbackEndpoint($0) }
        for alt in alts.prefix(3) {
            items.append(URLQueryItem(name: "alt", value: alt))
        }
        if !connection.hostId.isEmpty {
            items.append(URLQueryItem(name: "hostId", value: connection.hostId))
        }
        if let name = connection.displayName, !name.isEmpty {
            items.append(URLQueryItem(name: "name", value: name))
        }
        components.queryItems = items
        guard let encoded = components.string else {
            throw ServiceError(L10n.string(.errorPairingEncodeFailed))
        }
        return encoded
    }

    /// Decodes either a `tentacle://pair?...` URI or a legacy `HostConnection` JSON payload.
    public static func decode(_ raw: String) throws -> Decoded {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ServiceError(L10n.string(.errorPairingEmpty))
        }
        if trimmed.hasPrefix("{") {
            let connection = try JSONDecoder().decode(HostConnection.self, from: Data(trimmed.utf8))
            guard let pin = connection.certificateSHA256 else {
                throw ServiceError(L10n.string(.errorPairingMissingPin64))
            }
            let validated = try DirectHostAddress(address: connection.baseURL.absoluteString, fingerprint: pin)
            let token = connection.token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, !token.contains(where: { $0.isNewline }) else {
                throw ServiceError(L10n.string(.errorPairingMissingToken))
            }
            return Decoded(
                address: validated.url.absoluteString,
                token: token,
                fingerprint: validated.fingerprint,
                hostId: connection.hostId.isEmpty ? nil : connection.hostId,
                displayName: connection.displayName
            )
        }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host else {
            throw ServiceError(L10n.string(.errorPairingUnrecognizedQR))
        }
        let items = components.queryItems ?? []
        let query = Dictionary(items.compactMap { item -> (String, String)? in
            guard let value = item.value else { return nil }
            return (item.name, value)
        }, uniquingKeysWith: { first, _ in first })

        guard let rawURL = query["url"], !rawURL.isEmpty,
              let rawPin = query["pin"], !rawPin.isEmpty else {
            throw ServiceError(L10n.string(.errorPairingQRMissingHostOrPin))
        }
        let validated = try DirectHostAddress(address: rawURL, fingerprint: rawPin)
        let token = (query["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(where: { $0.isNewline }) else {
            throw ServiceError(L10n.string(.errorPairingQRMissingToken))
        }
        let alts = HostEndpoints.normalizeEndpoints(
            items.filter { $0.name == "alt" }.compactMap(\.value)
        ).filter { $0 != validated.url.absoluteString }

        return Decoded(
            address: validated.url.absoluteString,
            alternateAddresses: alts,
            token: token,
            fingerprint: validated.fingerprint,
            hostId: query["hostId"].flatMap { $0.isEmpty ? nil : $0 },
            displayName: query["name"].flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}
