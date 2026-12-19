import Foundation
import RemoteCore
import Security

/// Keeps pairing keys in the Keychain, one entry per Apple TV ID.
enum CredentialStore {
    private static func query(_ device: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            // The app's original name. Changing it would lose existing pairings.
            kSecAttrService as String: "Apple TV Remote",
            kSecAttrAccount as String: device,
        ]
    }

    static func load(_ device: String) -> Credentials? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query(device).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    static func save(_ credentials: Credentials, for device: String) throws {
        delete(device)
        let data = try JSONEncoder().encode(credentials)
        let status = SecItemAdd(query(device).merging([kSecValueData as String: data]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete(_ device: String) {
        SecItemDelete(query(device) as CFDictionary)
    }
}
