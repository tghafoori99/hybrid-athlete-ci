import Foundation
import Security
import TrainingSession
import TrainingStore

/// F3-05: the recovery code in the Keychain: readable while the phone is unlocked, never synchronised,
/// and not carried to another phone by a device backup. Never logged; an error is only its status.
struct KeychainCodeVault: RecoveryCodeVault {
    struct Problem: Error {
        let status: OSStatus
    }

    private static var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "hybrid.recovery-code",
            kSecAttrAccount: "backup",
            kSecAttrSynchronizable: false,
        ]
    }

    func load() throws -> RecoveryCode? {
        var query = Self.item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data, let text = String(data: data, encoding: .utf8),
              let code = RecoveryCode(text)
        else { throw Problem(status: status) }
        return code
    }

    func add(_ code: RecoveryCode) throws {
        var item = Self.item
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData] = Data(code.text.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Problem(status: status) }
    }
}
