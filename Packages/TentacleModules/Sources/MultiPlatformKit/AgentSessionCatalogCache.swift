import Foundation
import CryptoKit
import ConnectAPI

public struct CachedAgentSessionCatalog: Codable, Sendable {
    public let cachedAt: Date
    public let items: [RemoteAgentSession]

    public init(cachedAt: Date, items: [RemoteAgentSession]) {
        self.cachedAt = cachedAt
        self.items = items
    }
}

/// Last-known catalog per host, so the history panel can still browse and
/// metadata-search while the Host is offline. Deep message search still
/// requires a live Host.
public final class AgentSessionCatalogCache: @unchecked Sendable {
    public static let shared = AgentSessionCatalogCache()

    private let lock = NSLock()
    private let directory: URL?
    private let maxItems = 2000
    private static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    public init(directory: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        self.directory = directory ?? base?.appendingPathComponent("Tentacle/AgentSessionCatalog", isDirectory: true)
        // Remove the old plaintext format, including entries for previously forgotten hosts.
        if var folder = self.directory, FileManager.default.fileExists(atPath: folder.path) {
            try? protect(&folder)
            let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
            for file in files ?? [] where ["json", "sealed"].contains(file.pathExtension) {
                guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                if file.pathExtension == "json" || (values.contentModificationDate ?? .distantPast).timeIntervalSinceNow < -Self.lifetime {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private func protect(_ folder: inout URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    // Separate this key from the random Keychain credential used on the wire.
    private func key(for connection: HostConnection) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(connection.token.utf8)),
            salt: Data(connection.hostId.utf8),
            info: Data("Tentacle.AgentCatalog.v1".utf8), outputByteCount: 32
        )
    }

    public func load(connection: HostConnection) -> CachedAgentSessionCatalog? {
        lock.lock()
        defer { lock.unlock() }
        guard !connection.token.isEmpty, let url = fileURL(connection.id),
              let data = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plaintext = try? AES.GCM.open(box, using: key(for: connection)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let catalog = try? decoder.decode(CachedAgentSessionCatalog.self, from: plaintext),
              catalog.cachedAt.timeIntervalSinceNow >= -Self.lifetime else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return catalog
    }

    func save(connection: HostConnection, items: [RemoteAgentSession]) {
        lock.lock()
        defer { lock.unlock() }
        guard !connection.token.isEmpty, let url = fileURL(connection.id), var directory else { return }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try protect(&directory)
            let payload = CachedAgentSessionCatalog(cachedAt: Date(), items: Array(items.prefix(maxItems)))
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let box = try AES.GCM.seal(encoder.encode(payload), using: key(for: connection))
            guard let data = box.combined else { return }
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Never fall back to writing plaintext if protection is unavailable.
        }
    }

    public func clear(hostID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let url = fileURL(hostID) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func fileURL(_ hostID: String) -> URL? {
        guard let directory, !hostID.isEmpty else { return nil }
        let encoded = Data(hostID.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return directory.appendingPathComponent(encoded + ".sealed")
    }
}
