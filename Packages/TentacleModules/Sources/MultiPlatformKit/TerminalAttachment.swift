import Foundation
import TentacleKit
import ConnectAPI

public struct TerminalAttachment: Sendable {
    public let url: URL
    public let temporary: Bool
    public let requestID = UUID()
    public init(url: URL) {
        self.init(url: url, temporary: false)
    }

    private init(url: URL, temporary: Bool) {
        self.url = url
        self.temporary = temporary
    }

    public static func quotedPath(_ path: String) throws -> String {
        guard path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func stage(_ url: URL? = nil, png: Data? = nil, text: String? = nil) throws -> Self {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Tentacle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dest = dir.appendingPathComponent(url?.lastPathComponent ?? (text == nil ? "Clipboard.png" : "Draft.txt"))
        do {
            if let url {
                _ = try validatedSize(url)
                try FileManager.default.copyItem(at: url, to: dest)
            } else if let text {
                try Data(text.utf8).write(to: dest, options: .withoutOverwriting)
            } else if let png {
                try png.write(to: dest, options: .withoutOverwriting)
            } else { throw CocoaError(.fileReadCorruptFile) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
            return Self(url: dest, temporary: true)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    static func validatedSize(_ url: URL) throws -> Int {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, size <= 100 << 20 else {
            throw ServiceError(L10n.string(.attachLimit))
        }
        return size
    }

    public func clean() {
        if temporary, url.deletingLastPathComponent().lastPathComponent.hasPrefix("Tentacle-") {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    func resolve(client: HostClient, session: String) async throws -> String {
        let size = try Self.validatedSize(url)
        #if os(macOS)
        if client.connection.isLocal && !temporary { return try Self.quotedPath(url.path) }
        #endif
        let path = try await client.uploadAttachment(session: session, url: url, requestID: requestID, size: size)
        return try Self.quotedPath(path)
    }
}
