import Foundation
import Security

/// Login passwords for servers, one for each, kept in this Mac's keychain. Only Convoy itself reads
/// them; the keychain asks before any other app may.
enum SavedPasswords {
    private static let service = "Convoy"

    private static func query(_ serverID: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: serverID]
    }

    /// Whether a password is saved, without reading it.
    static func has(_ serverID: String) -> Bool {
        var search = query(serverID)
        search[kSecReturnAttributes] = true
        search[kSecMatchLimit] = kSecMatchLimitOne
        return SecItemCopyMatching(search as CFDictionary, nil) == errSecSuccess
    }

    static func password(for serverID: String) -> String? {
        var search = query(serverID)
        search[kSecReturnData] = true
        search[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Replaces any password saved for the server. False if the keychain would not take it.
    static func save(_ password: String, for serverID: String, serverName: String) -> Bool {
        remove(for: serverID)
        var item = query(serverID)
        item[kSecValueData] = Data(password.utf8)
        // What Keychain Access shows for it.
        item[kSecAttrLabel] = "Convoy: \(serverName)"
        item[kSecAttrDescription] = "Login password for a Mac Convoy connects to"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(for serverID: String) {
        SecItemDelete(query(serverID) as CFDictionary)
    }
}
