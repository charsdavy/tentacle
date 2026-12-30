import Foundation
import Security
import TentacleKit

public enum ConnectionVault {
    private static let service = "com.tentacle.connections"
    public static func load() throws -> [HostConnection] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "hosts", kSecReturnData as String: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { throw ServiceError(L10n.string(.errorKeychainReadFailed, Int64(status))) }
        return try decodeConnections(data)
    }
    // Drop only retired relay entries, preserving direct and SSH credentials.
    static func decodeConnections(_ data: Data) throws -> [HostConnection] {
        let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        guard let entries else { throw ServiceError(L10n.string(.errorWorkspaceMissingPairingFields)) }
        return try entries.filter { $0["relayCloudURL"] == nil || $0["relayCloudURL"] is NSNull }.map {
            try JSONDecoder().decode(HostConnection.self, from: JSONSerialization.data(withJSONObject: $0))
        }
    }
    public static func save(_ connections: [HostConnection]) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "hosts"]
        let data = try JSONEncoder().encode(connections)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query; insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let inserted = SecItemAdd(insert as CFDictionary, nil)
            guard inserted == errSecSuccess else { throw ServiceError(L10n.string(.errorKeychainSaveFailed, Int64(inserted))) }; return
        }
        guard status == errSecSuccess else { throw ServiceError(L10n.string(.errorKeychainSaveFailed, Int64(status))) }
    }
}
