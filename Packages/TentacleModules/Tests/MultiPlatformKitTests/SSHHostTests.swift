import Foundation
import Testing
@testable import ConnectAPI
import TerminalAPI

struct SSHHostConfigurationTests {
    @Test func parsesAliasesUsersPortsAndIPv6() throws {
        let alias = try SSHHostConfiguration(address: " build-mac ")
        #expect(alias.host == "build-mac")
        #expect(alias.user == nil && alias.port == nil)
        let remote = try SSHHostConfiguration(address: "ssh://alice@mac.local:2222")
        #expect(remote.user == "alice" && remote.port == 2222)
        #expect(try SSHHostConfiguration(address: "user@[::1]:22").address == "user@[::1]:22")
        let connection = HostConnection(hostId: "remote", baseURL: URL(string: "https://127.0.0.1:8443")!, token: "token", ssh: remote)
        #expect(!connection.isLocal)
        #expect(try JSONDecoder().decode(HostConnection.self, from: JSONEncoder().encode(connection)) == connection)
        let legacy = Data(#"{"hostId":"local","baseURL":"https://127.0.0.1:8443","token":"token"}"#.utf8)
        #expect(try JSONDecoder().decode(HostConnection.self, from: legacy).isLocal)
    }
    @Test(arguments: ["", "-oProxyCommand=evil", "ssh://user:password@host", "ssh://host/path", "ssh://host?x=1", "ssh://host#tag", "user@host:0", "user@host:65536", "user@host name", "user@host\nother", "https://mac", "ssh://-user@host", "ssh://user@%2Dhost", "ssh://user@host;touch"])
    func rejectsInvalidDestinations(_ value: String) { #expect(throws: (any Error).self) { try SSHHostConfiguration(address: value) } }
}

#if os(macOS)
@Suite(.serialized) struct SSHHostLiveTests {
    private struct Fixture: Decodable {
        let address: String
        let configurationFile: String
        let remoteExecutable: String
        let stateDirectory: String
        let blockedAddress: String
        let blockedReadyPath: String
        let blockedClosedPath: String
    }
    private func fixture() throws -> Fixture {
        let path = try #require(ProcessInfo.processInfo.environment["TENTACLE_SSH_FIXTURE"])
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
    private func waitForFile(_ path: String) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: path) {
            guard ContinuousClock.now < deadline else { throw ServiceError("Timed out waiting for isolated SSH fixture") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_SSH_FIXTURE"] != nil))
    func cancellingBootstrapClosesSSHAndRemovesPrivateFiles() async throws {
        let fixture = try fixture()
        for path in [fixture.blockedReadyPath, fixture.blockedClosedPath] { try? FileManager.default.removeItem(atPath: path) }
        let ssh = try SSHHostConfiguration(address: fixture.blockedAddress)
        let directory = URL(fileURLWithPath: "/tmp/tssh-cancel-" + UUID().uuidString)
        let operation = Task {
            try await SSHProcess.command(arguments: ssh.arguments(configurationFile: fixture.configurationFile) + [ssh.destination, "true"], input: Data(), directory: directory)
        }
        defer { operation.cancel() }
        try await waitForFile(fixture.blockedReadyPath)
        let start = ContinuousClock.now
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        try await waitForFile(fixture.blockedClosedPath)
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_SSH_FIXTURE"] != nil))
    func stoppingDuringTunnelStartupClosesSSH() async throws {
        let fixture = try fixture()
        for path in [fixture.blockedReadyPath, fixture.blockedClosedPath] { try? FileManager.default.removeItem(atPath: path) }
        let ssh = try SSHHostConfiguration(address: fixture.blockedAddress)
        let bridge = SSHBridge()
        let operation = Task { try await bridge.start(configuration: ssh, remotePort: 8443, configurationFile: fixture.configurationFile) }
        try await waitForFile(fixture.blockedReadyPath)
        let start = ContinuousClock.now
        await bridge.stop()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(ContinuousClock.now - start < .seconds(1))
        try await waitForFile(fixture.blockedClosedPath)
    }
    private func exerciseTerminal(client: HostClient, sessionID: String) async throws -> String {
        let transport = try await TerminalTransport(client: client, sessionId: sessionID, clientId: "ssh-live-test")
        let deadline = Task { try await Task.sleep(for: .seconds(10)); transport.close() }
        defer { deadline.cancel(); transport.close() }
        while try await transport.receive().type != "ready" { }
        try await transport.send(TerminalCommand(type: "writer.acquire"))
        var lease: Int?
        while lease == nil {
            let event = try await transport.receive()
            if event.type == "writer" { lease = event.writer?.leaseEpoch }
        }
        let suffix = UUID().uuidString
        let marker = "TENTACLE_SSH_IO_" + suffix
        // The echoed command does not contain the expected output marker.
        let command = "printf '\\124\\105\\116\\124\\101\\103\\114\\105_SSH_IO_" + suffix + "\\n'\n"
        try await transport.send(TerminalCommand(type: "input", leaseEpoch: lease, data: Data(command.utf8).base64EncodedString()))
        var output = ""
        while !output.contains(marker) {
            let event = try await transport.receive()
            if let bytes = event.rawData ?? event.data.flatMap({ Data(base64Encoded: $0) }) {
                output += String(decoding: bytes, as: UTF8.self)
            }
            guard output.utf8.count < 1_048_576 else { throw ServiceError("Unexpected terminal output flood") }
        }
        return marker
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_SSH_FIXTURE"] != nil))
    func authorizesThroughSSHAndKeepsTerminalAcrossTunnelReconnect() async throws {
        let fixture = try fixture()
        let ssh = try SSHHostConfiguration(address: fixture.address)
        let connection = try await ssh.connection(remoteExecutable: fixture.remoteExecutable, stateDirectory: fixture.stateDirectory, configurationFile: fixture.configurationFile)
        #expect(connection.ssh == ssh && !connection.isLocal)
        var client: HostClient? = HostClient(connection: connection, sshConfigurationFile: fixture.configurationFile)
        let terminal = try await client!.create(title: "SSH isolated verification", cwd: "/tmp", script: "printf 'TENTACLE_SSH_READY\\n'; exec /bin/sh")
        do {
            let marker = try await exerciseTerminal(client: client!, sessionID: terminal.id)
            client = nil // Detaches the owned SSH channel, not the server's terminal.
            let reconnected = HostClient(connection: connection, sshConfigurationFile: fixture.configurationFile)
            #expect(try await reconnected.sessions().contains { $0.id == terminal.id && $0.state == "running" })
            var history = ""
            for _ in 0..<30 {
                history = try await reconnected.history(terminal.id)
                if history.contains(marker) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(history.contains(marker))
            try await reconnected.close(terminal.id)
            let wrong = HostConnection(hostId: connection.hostId, baseURL: connection.baseURL, token: connection.token, certificateSHA256: String(repeating: "0", count: 64), ssh: ssh)
            await #expect(throws: (any Error).self) { try await HostClient(connection: wrong, sshConfigurationFile: fixture.configurationFile).info() }
        } catch {
            try? await HostClient(connection: connection, sshConfigurationFile: fixture.configurationFile).close(terminal.id)
            throw error
        }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TENTACLE_SSH_FIXTURE"] != nil))
    func refusesUnknownSSHHostWithoutSavingTrust() async throws {
        let fixture = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try String(contentsOfFile: fixture.configurationFile, encoding: .utf8)
        let config = directory.appendingPathComponent("ssh_config")
        let changed = original.split(separator: "\n").filter { !$0.contains("UserKnownHostsFile") }.joined(separator: "\n") + "\n UserKnownHostsFile \(directory.appendingPathComponent("unknown_hosts").path)\n"
        try changed.write(to: config, atomically: true, encoding: .utf8)
        let ssh = try SSHHostConfiguration(address: fixture.address)
        do {
            _ = try await ssh.connection(remoteExecutable: fixture.remoteExecutable, stateDirectory: fixture.stateDirectory, configurationFile: config.path)
            Issue.record("An unknown SSH host was accepted")
        } catch {
            #expect(error.localizedDescription.contains("Host key verification failed"))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("unknown_hosts").path))
    }
}
#endif
