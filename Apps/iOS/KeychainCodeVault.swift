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

    private static var item: [CFString: Any] { item("backup") }
    /// There once the owner said the code is saved. It holds nothing.
    private static var savedItem: [CFString: Any] { item("backup-saved") }

    private static func item(_ account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "hybrid.recovery-code",
            kSecAttrAccount: account,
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

    func isSaved() throws -> Bool {
        let status = SecItemCopyMatching(Self.savedItem as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem(status: status) }
        return status == errSecSuccess
    }

    func setSaved(_ isSaved: Bool) throws {
        guard isSaved else {
            let status = SecItemDelete(Self.savedItem as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem(status: status) }
            return
        }
        var item = Self.savedItem
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw Problem(status: status) }
    }
}
