#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// F3-05: the backup's cipher on Apple's systems. HKDF with SHA-256 derives a key for each file from the
/// recovery code and the file's salt; AES-GCM with a 256-bit key and CryptoKit's own random nonce seals.
public struct CryptoKitBackupCipher: BackupCipher {
    public init() {}

    private static func derive(_ purpose: String, _ secret: Data, _ salt: Data, bytes: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: Data(purpose.utf8), outputByteCount: bytes)
    }

    private static func sealingKey(_ secret: Data, _ salt: Data) -> SymmetricKey {
        derive("hybrid backup v1 seal", secret, salt, bytes: 32)
    }

    public func randomBytes(_ count: Int) throws -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { bytes -> Data in Data(bytes) }
    }

    public func hash(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    public func keyCheck(secret: Data, salt: Data) -> Data {
        Self.derive("hybrid backup v1 check", secret, salt, bytes: BackupEnvelope.keyCheckBytes)
            .withUnsafeBytes { bytes -> Data in Data(bytes) }
    }

    public func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: Self.sealingKey(secret, salt), authenticating: header)
        guard let sealed = box.combined else { throw BackupProblem.failed }
        return sealed
    }

    public func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        try AES.GCM.open(
            try AES.GCM.SealedBox(combined: sealed), using: Self.sealingKey(secret, salt), authenticating: header)
    }
}
#endif
