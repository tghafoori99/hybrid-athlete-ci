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

    func save(_ key: CoachKey) throws {
        try remove()
        var item = Self.item
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData] = Data(key.reveal().utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Problem(status: status) }
    }

    func remove() throws {
        let status = SecItemDelete(Self.item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem(status: status) }
    }
}
