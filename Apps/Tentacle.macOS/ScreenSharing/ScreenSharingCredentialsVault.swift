import Foundation
import Security

enum ScreenSharingCredentialsVault {
    private struct SavedCredentials: Codable {
        let username: String
    }

    private static let service = "com.tentacle.screen-sharing"

    static func loadUsername(hostID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostID,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let credentials = try? JSONDecoder().decode(SavedCredentials.self, from: data)
        return credentials?.username
    }
}
