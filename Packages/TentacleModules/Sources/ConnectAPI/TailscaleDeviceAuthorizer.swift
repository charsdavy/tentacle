import Foundation
import Network
import Security
import CryptoKit
import TentacleKit

/// Captures and validates a self-signed Host TLS certificate during an initial Tailscale
/// same-account authorization handshake routed strictly through the embedded Tailscale SOCKS5 proxy.
final class TailscaleTOFUDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _observedSHA256: String?

    var observedSHA256: String? {
        lock.lock()
        defer { lock.unlock() }
        return _observedSHA256
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let trust = challenge.protectionSpace.serverTrust,
              HostEndpoints.isTailscaleHost(challenge.protectionSpace.host),
              let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = certificates.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02x", $0) }
            .joined()
        let valid = SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess &&
            SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess &&
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess &&
            SecTrustEvaluateWithError(trust, nil)
        guard valid else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        lock.lock()
        _observedSHA256 = digest
        lock.unlock()
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Authorizes this client with a Tentacle Host discovered on the same Tailscale account,
/// obtaining a verified, certificate-pinned `HostConnection` with zero QR scanning or manual approval.
public enum TailscaleDeviceAuthorizer {
    private struct RequestBody: Encodable {
        let clientId: String
        let name: String
        let tokenSHA256: String
    }

    private struct ResponseBody: Decodable, Sendable {
        let protocolVersion: Int
        let hostId: String
        let name: String
        let certificateSHA256: String
    }

    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable {
            let code: String?
            let message: String
        }
        let error: Detail
    }

    public static func authorize(
        peer: TailscalePeerDevice,
        clientName: String? = nil,
        port: Int = 8443
    ) async throws -> HostConnection {
        guard let url = peer.preferredURL(port: port), HostEndpoints.isTailscaleAddress(url) else {
            throw ServiceError(L10n.string(.errorTailscalePeerUnavailable))
        }
        guard let proxy = try await EmbeddedTailscaleManager.shared.activeLoopbackProxy(),
              let nwPort = NWEndpoint.Port(rawValue: proxy.port) else {
            throw ServiceError(L10n.string(.errorTailscaleNotReady))
        }

        let delegate = TailscaleTOFUDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let nwEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(proxy.host), port: nwPort)
        let proxyConfig = ProxyConfiguration(socksv5Proxy: nwEndpoint)
        proxyConfig.applyCredential(username: proxy.username, password: proxy.password)
        config.proxyConfigurations = [proxyConfig]

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let resolvedClientName: String
        if let clientName, !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedClientName = clientName
        } else {
            resolvedClientName = await defaultClientDisplayName()
        }

        return try await authorize(
            url: url,
            peerID: peer.id,
            fallbackName: peer.displayName,
            clientName: resolvedClientName,
            session: session,
            observedPinProvider: { delegate.observedSHA256 }
        )
    }

    static func authorize(
        url: URL,
        peerID: String,
        fallbackName: String,
        clientName: String,
        session: URLSession,
        observedPinProvider: @escaping @Sendable () -> String?
    ) async throws -> HostConnection {
        var rawToken = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, rawToken.count, &rawToken) == errSecSuccess else {
            throw ServiceError(L10n.string(.errorPairingGenerateToken))
        }
        let token = Data(rawToken).base64EncodedString()
        let tokenHash = SHA256.hash(data: Data(token.utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        var cleanName = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanName.utf8.count > 128 { cleanName.removeLast() }
        if cleanName.isEmpty { cleanName = "Tentacle" }

        let clientID = stableClientID()
        let body = RequestBody(clientId: clientID, name: cleanName, tokenSHA256: tokenHash)
        var request = URLRequest(url: url.appendingPathComponent("v1/tailscale/authorize"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        HostClient.applyClientIdentityHeaders(to: &request, deviceName: cleanName)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw HostClient.transportError(error, viaTailscaleProxy: !session.configuration.proxyConfigurations.isEmpty)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let detail = try? JSONDecoder().decode(ErrorEnvelope.self, from: data).error
            let message = L10n.localizedBackendError(code: detail?.code, message: detail?.message)
            let status = (response as? HTTPURLResponse)?.statusCode
            throw ServiceError(message, retryable: status.map { $0 == 429 || $0 >= 500 } ?? true, httpStatus: status)
        }

        let payload = try JSONDecoder().decode(ResponseBody.self, from: data)
        let reportedPin = payload.certificateSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard payload.protocolVersion == 1,
              !payload.hostId.isEmpty,
              reportedPin.count == 64,
              reportedPin.allSatisfy(\.isHexDigit) else {
            throw ServiceError(L10n.string(.errorHostIdentityMismatch))
        }
        if let observedPin = observedPinProvider()?.lowercased() {
            guard observedPin == reportedPin else {
                throw ServiceError(L10n.string(.errorHostIdentityMismatch))
            }
        } else if url.scheme?.lowercased() == "https" {
            throw ServiceError(L10n.string(.errorHostPinRequired))
        }

        let hostDisplayName = Self.cleanHostDisplayName(payload.name, fallback: fallbackName)
        return HostConnection(
            hostId: payload.hostId,
            baseURL: url,
            token: token,
            certificateSHA256: reportedPin,
            displayName: hostDisplayName,
            ssh: nil,
            tailscaleNodeID: peerID
        )
    }

    static func cleanHostDisplayName(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        if trimmed.lowercased().hasSuffix(".local") {
            let withoutLocal = String(trimmed.dropLast(".local".count))
            if !withoutLocal.isEmpty { return withoutLocal }
        }
        return trimmed
    }

    private static func stableClientID() -> String {
        let key = "tentacle.tailscale.client_id"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = "ts-\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    private static func defaultClientDisplayName() async -> String {
        await DevicePlatform.currentDeviceName()
    }
}
