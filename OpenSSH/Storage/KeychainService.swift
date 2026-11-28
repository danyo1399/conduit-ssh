import Foundation
import Security

/// Stores secrets (passwords, private keys, key passphrases) as generic password
/// items in the user's login Keychain. Items are only readable by this app.
enum KeychainService {
    static let service = "com.example.openssh"

    enum Account {
        case password(connection: UUID)
        case privateKey(key: UUID)
        case passphrase(key: UUID)

        var rawValue: String {
            switch self {
            case .password(let id): return "password.\(id.uuidString)"
            case .privateKey(let id): return "privatekey.\(id.uuidString)"
            case .passphrase(let id): return "passphrase.\(id.uuidString)"
            }
        }

        var label: String {
            switch self {
            case .password: return "OpenSSH app: SSH password"
            case .privateKey: return "OpenSSH app: SSH private key"
            case .passphrase: return "OpenSSH app: SSH key passphrase"
            }
        }
    }

    struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown error"
            return "Keychain error \(status): \(message)"
        }
    }

    private static func baseQuery(_ account: Account) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
        ]
    }

    static func set(_ data: Data, for account: Account) throws {
        let query = baseQuery(account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: account.label,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attributes) { $1 }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    static func set(_ string: String, for account: Account) throws {
        try set(Data(string.utf8), for: account)
    }

    static func data(for account: Account) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    static func string(for account: Account) throws -> String? {
        try data(for: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func delete(_ account: Account) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }
}
