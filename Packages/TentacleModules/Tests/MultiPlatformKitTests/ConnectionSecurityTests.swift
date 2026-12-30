import Foundation
import Security
import CryptoKit
import Testing
@testable import ConnectAPI

struct ConnectionSecurityTests {
    private func trust() throws -> (SecTrust, String) {
        let url = try #require(Bundle.module.url(forResource: "host", withExtension: "der", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let cert = try #require(SecCertificateCreateWithData(nil, data as CFData))
        var value: SecTrust?
        #expect(SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &value) == errSecSuccess)
        return (try #require(value), SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
    @Test func pinnedCertificateValidity() throws {
        let (trust, pin) = try trust()
        let valid = try #require(ISO8601DateFormatter().date(from: "2026-11-25T12:00:00Z"))
        #expect(PinnedSessionDelegate.validate(trust: trust, pin: pin, date: valid))
        #expect(!PinnedSessionDelegate.validate(trust: trust, pin: String(repeating: "0", count: 64), date: valid))
        #expect(!PinnedSessionDelegate.validate(trust: trust, pin: pin, date: valid.addingTimeInterval(2 * 86400)))
        #expect(!PinnedSessionDelegate.validate(trust: trust, pin: pin, date: valid.addingTimeInterval(-2 * 86400)))
    }
    @Test func preventsCredentialRedirectsAndUnpinnedHosts() throws {
        let client = HostClient(connection: HostConnection(hostId: "host", baseURL: URL(string: "https://example.com")!, token: "secret"))
        #expect(throws: ServiceError.self) { try client.request("v1/info") }
        let url = URL(string: "https://example.com")!
        let delegate = PinnedSessionDelegate(pin: nil)
        delegate.urlSession(.shared, task: URLSession.shared.dataTask(with: url), willPerformHTTPRedirection: HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil)!, newRequest: URLRequest(url: URL(string: "https://other.example")!)) { request in
            #expect(request == nil)
        }
    }
}
