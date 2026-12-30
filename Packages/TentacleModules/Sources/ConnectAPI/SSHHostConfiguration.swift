import Foundation
import TentacleKit

/// Persisted SSH destination. Authentication remains with OpenSSH and the user's agent/config.
public struct SSHHostConfiguration: Codable, Sendable, Equatable {
    public let host: String
    public let user: String?
    public let port: Int?

    public init(address: String) throws {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw.contains("://") ? raw : "ssh://" + raw
        guard let parts = URLComponents(string: value), parts.scheme == "ssh",
              let host = parts.host, !host.isEmpty,
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else {
            throw ServiceError(L10n.string(.errorSSHAddressFormat))
        }
        self.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        user = parts.user; port = parts.port
        try validate()
    }

    // Decoded pairing JSON is untrusted too: validate again before every process launch.
    func validate() throws {
        let hostCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:")
        let userCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(hostCharacters.contains),
              port == nil || (1...65535).contains(port!),
              user == nil || (!user!.isEmpty && !user!.hasPrefix("-") && user!.unicodeScalars.allSatisfy(userCharacters.contains)) else {
            throw ServiceError(L10n.string(.errorSSHInvalidComponents))
        }
    }

    public var address: String {
        let destination = host.contains(":") ? "[\(host)]" : host
        return (user.map { $0 + "@" } ?? "") + destination + (port.map { ":\($0)" } ?? "")
    }
}

#if os(macOS)
import CryptoKit
import Security

extension SSHHostConfiguration {
    public func connection(remoteExecutable: String = "/Applications/Tentacle.app/Contents/Helpers/tentacle-host", stateDirectory: String = "") async throws -> HostConnection {
        try await connection(remoteExecutable: remoteExecutable, stateDirectory: stateDirectory, configurationFile: nil)
    }

    func connection(remoteExecutable: String, stateDirectory: String, configurationFile: String?) async throws -> HostConnection {
        try validate()
        guard remoteExecutable.hasPrefix("/"), !remoteExecutable.contains(where: { $0.isNewline || $0 == "\0" }),
              stateDirectory.isEmpty || (stateDirectory.hasPrefix("/") && !stateDirectory.contains(where: { $0.isNewline || $0 == "\0" })) else {
            throw ServiceError(L10n.string(.errorSSHAbsolutePathsRequired))
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw ServiceError(L10n.string(.errorSSHGenerateTokenFailed)) }
        let token = Data(bytes).base64EncodedString()
        let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        var command = [remoteExecutable, "local-authorize"]
        if !stateDirectory.isEmpty { command += ["--state-dir", stateDirectory] }
        let payload = [
            "tokenSHA256": digest,
            "name": DevicePlatform.localComputerName,
            "deviceModel": DevicePlatform.localDeviceModel,
            "platform": DevicePlatform.current.rawValue,
        ]
        let data = try await SSHProcess.command(
            arguments: arguments(configurationFile: configurationFile) + [destination, command.map(Self.shellQuote).joined(separator: " ")],
            input: JSONEncoder().encode(payload))
        struct Descriptor: Decodable { let hostId: String; let baseURL: URL; let certificateSHA256: String }
        let descriptor: Descriptor
        do { descriptor = try JSONDecoder().decode(Descriptor.self, from: data) }
        catch { throw ServiceError(L10n.string(.errorSSHInvalidRemoteHostInfo)) }
        guard !descriptor.hostId.isEmpty, descriptor.baseURL.scheme == "https",
              ["127.0.0.1", "localhost", "[::1]", "::1"].contains(descriptor.baseURL.host ?? "") else {
            throw ServiceError(L10n.string(.errorSSHInvalidRemoteHostIdentity))
        }
        let origin = try DirectHostAddress(address: descriptor.baseURL.absoluteString, fingerprint: descriptor.certificateSHA256)
        let result = HostConnection(hostId: descriptor.hostId, baseURL: origin.url, token: token, certificateSHA256: origin.fingerprint, ssh: self)
        let client = HostClient(connection: result, sshConfigurationFile: configurationFile)
        let info = try await client.info()
        try Task.checkCancellation()
        return HostConnection(hostId: result.hostId, baseURL: result.baseURL, token: token, certificateSHA256: result.certificateSHA256, displayName: info.name, ssh: self)
    }

    var destination: String { (user.map { $0 + "@" } ?? "") + host }
    func arguments(configurationFile: String? = nil) -> [String] {
        var result = ["-T", "-o", "BatchMode=yes", "-o", "NumberOfPasswordPrompts=0", "-o", "StrictHostKeyChecking=yes",
                      "-o", "ConnectTimeout=10", "-o", "ConnectionAttempts=1", "-o", "ServerAliveInterval=15",
                      "-o", "ServerAliveCountMax=3", "-o", "ControlMaster=no", "-o", "ControlPath=none",
                      "-o", "ForkAfterAuthentication=no",
                      "-o", "PermitLocalCommand=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no"]
        if let configurationFile { result += ["-F", configurationFile] }
        if let port { result += ["-p", String(port)] }
        return result
    }
    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
#endif
