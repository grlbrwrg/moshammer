#if canImport(UIKit)
import Foundation
import KeyStore
import Security

/// A Keychain failure. Carries only the operation and the status code, never
/// item data.
struct KeychainError: Error, CustomStringConvertible {
    var operation: String
    var status: OSStatus

    var description: String {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
        return "Keychain \(operation) failed: \(text) (\(status))"
    }
}

/// `SecretStorage` in the iOS Keychain (ADR 0003): generic-password items,
/// readable only while the device is unlocked, never leaving this device (no
/// iCloud Keychain, not in backups restored to another device), and without a
/// per-use biometric ACL.
///
/// `accessible` is the protection class of items this storage writes. The config backup
/// (ADR 0017) uses "after first unlock, this device only": it holds no secret and is
/// written when the app goes to the background, which can be after the device locked.
struct KeychainSecretStorage: SecretStorage {
    var service = "com.grlbrwrg.moshammer.keys"
    var accessible = Accessibility.whenUnlocked

    enum Accessibility: Sendable {
        case whenUnlocked
        case afterFirstUnlock

        /// Both "this device only": never in a backup that is restored to another device.
        var attribute: CFString {
            switch self {
            case .whenUnlocked: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
        }
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func data(for account: String) async throws -> Data? {
        var query = self.query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainError(operation: "read", status: status)
        }
        return data
    }

    func setData(_ data: Data, for account: String) async throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible.attribute,
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query(account).merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(operation: "write", status: status) }
    }

    func deleteData(for account: String) async throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(operation: "delete", status: status)
        }
    }
}
#endif
