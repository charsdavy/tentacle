import Foundation
import Testing
import ConnectAPI
import MultiPlatformKit

struct DirectHostAddressTests {
    private let pin = String(repeating: "ab", count: 32)
    @Test func normalizesAddressAndFingerprint() throws {
        let result = try DirectHostAddress(address: " mac.local ", fingerprint: Array(repeating: "AB", count: 32).joined(separator: ":"))
        #expect(result.url.absoluteString == "https://mac.local:8443")
        #expect(result.fingerprint == pin)
        #expect(try DirectHostAddress(address: "https://example.com:443/", fingerprint: pin).url.port == 443)
        #expect(try DirectHostAddress(address: "[::1]:8443", fingerprint: pin).url.absoluteString == "https://[::1]:8443")
    }
    @Test(arguments: ["", "ssh://user@mac", "http://mac.local", "https://user:secret@mac", "https://mac/path", "https://mac?token=secret", "https://mac#value", "mac:0", "mac:99999", "mac name"])
    func rejectsWrongProtocolsCredentialsAndNonOriginAddresses(_ address: String) {
        #expect(throws: (any Error).self) { try DirectHostAddress(address: address, fingerprint: pin) }
    }
    @Test(arguments: ["", "abc", String(repeating: "g", count: 64), String(repeating: "Ａ", count: 64)])
    func rejectsInvalidFingerprints(_ fingerprint: String) {
        #expect(throws: (any Error).self) { try DirectHostAddress(address: "mac.local", fingerprint: fingerprint) }
    }
}

struct DirectHostLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_DIRECT_HOST_FIXTURE"] != nil))
    func discoversIdentityThroughPinnedTLSAndRejectsWrongFingerprint() async throws {
        let path = ProcessInfo.processInfo.environment["TENTACLE_DIRECT_HOST_FIXTURE"]!
        let fixture = try JSONDecoder().decode(HostConnection.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let pin = try #require(fixture.certificateSHA256)
        let address = try DirectHostAddress(address: fixture.baseURL.absoluteString, fingerprint: pin)
        let discovered = try await address.connection(token: fixture.token)
        #expect(discovered.hostId == fixture.hostId)
        #expect(discovered.certificateSHA256 == pin)
        let wrongPin = (pin.first == "0" ? "1" : "0") + pin.dropFirst()
        let wrong = try DirectHostAddress(address: fixture.baseURL.absoluteString, fingerprint: wrongPin)
        await #expect(throws: (any Error).self) { try await wrong.connection(token: fixture.token) }
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_TERMINAL_LIVE_FIXTURE"] != nil))
    func createsTerminalAndDeliversInputThroughStreamModel() async throws {
        let path = ProcessInfo.processInfo.environment["TENTACLE_TERMINAL_LIVE_FIXTURE"]!
        let connection = try JSONDecoder().decode(HostConnection.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let client = HostClient(connection: connection)
        let session = try await client.create(title: "live input", cwd: "/tmp", script: "")
        let model = TerminalModel(
            connection: connection,
            sessionID: session.id,
            automaticallyAcquireInput: true
        )
        var output = Data()
        var ready = false
        model.output = { output.append($0) }
        model.onReady = { ready = true }
        model.connect()
        defer { model.disconnect() }

        for _ in 0..<200 where !(ready && model.isConnected) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ready && model.isConnected)

        model.input(Data("printf 'STREAM_INPUT_OK\\n'\r".utf8))
        for _ in 0..<200 where !output.contains(Data("STREAM_INPUT_OK".utf8)) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(output.contains(Data("STREAM_INPUT_OK".utf8)), "terminal input produced no output: \(String(decoding: output, as: UTF8.self))")
        try await client.close(session.id)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_TERMINAL_LIVE_FIXTURE"] != nil))
    func remoteTerminalTakesWriterAndDeliversBufferedInput() async throws {
        let path = ProcessInfo.processInfo.environment["TENTACLE_TERMINAL_LIVE_FIXTURE"]!
        let connection = try JSONDecoder().decode(HostConnection.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let client = HostClient(connection: connection)
        let session = try await client.create(title: "remote input", cwd: "/tmp", script: "")
        let model = TerminalModel(
            connection: connection,
            sessionID: session.id,
            automaticallyAcquireInput: false
        )
        model.isFocused = false
        var output = Data()
        var ready = false
        model.output = { output.append($0) }
        model.onReady = { ready = true }
        model.connect()
        defer { model.disconnect() }

        for _ in 0..<200 where !(ready && model.isConnected) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ready && model.isConnected)
        #expect(!model.isWriter)

        model.input(Data("printf 'REMOTE_INPUT_OK\\n'\r".utf8))
        for _ in 0..<200 where !output.contains(Data("REMOTE_INPUT_OK".utf8)) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.isWriter)
        #expect(output.contains(Data("REMOTE_INPUT_OK".utf8)), "remote input produced no output: \(String(decoding: output, as: UTF8.self))")
        try await client.close(session.id)
    }
}
