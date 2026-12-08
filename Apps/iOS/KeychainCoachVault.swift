import Foundation
import Security
import TrainingCoach

/// F5-04a: the coach's key in the Keychain, as `KeychainCodeVault` keeps the recovery code: readable while the phone is
/// unlocked, never synchronised, and not carried to another phone by a device backup. An error is only its status.
struct KeychainCoachVault: CoachKeyVault {
    struct Problem: Error {
        let status: OSStatus
    }

    private static var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "hybrid.coach-key",
            kSecAttrAccount: "coach",
            kSecAttrSynchronizable: false,
        ]
    }

    func load() throws -> CoachKey? {
        var query = Self.item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data, let text = String(data: data, encoding: .utf8),
              let key = CoachKey(text)
        else { throw Problem(status: status) }
        return key
    }

    /// In place, so that a key that works is still there if this fails.
    func save(_ key: CoachKey) throws {
        let value: [CFString: Any] = [kSecValueData: Data(key.reveal().utf8)]
        let updated = SecItemUpdate(Self.item as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw Problem(status: updated) }
        var item = Self.item.merging(value) { _, new in new }
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Problem(status: status) }
    }

    func remove() throws {
        let status = SecItemDelete(Self.item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem(status: status) }
    }
}
