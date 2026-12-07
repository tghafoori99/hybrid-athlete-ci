import Foundation

// F3-05: the backup file. Nothing here knows CryptoKit, which does not exist on Linux: the cipher is
// behind `BackupCipher`, and the apps use `CryptoKitBackupCipher`.
//
//   8 bytes   "HYBRIDBK"
//   1 byte    format, 1
//   32 bytes  salt, random for each file
//   16 bytes  key check: tells a wrong code from a damaged file
//   the rest  sealed: 4 bytes length of the manifest, the manifest as JSON, the SQLite database
//
// The first 57 bytes are authenticated with the sealed part, so a change anywhere is refused.

/// Why a backup or a restore did not happen. Nothing on the phone changed.
public enum BackupProblem: Error, Equatable, Sendable, CaseIterable {
    /// The file is not a backup of this app.
    case notABackup
    /// Made by a newer version of the app.
    case newerVersion
    /// The file was made with another code.
    case wrongCode
    /// The file, or what it holds, is not as it was made.
    case damaged
    /// Larger than any backup this app makes or opens.
    case tooLarge
    /// The phone's storage is full.
    case noSpace
    case failed
}

/// Standard cryptography from the system: a key derivation, an authenticated cipher and a hash.
public protocol BackupCipher: Sendable {
    /// From the system's secure source.
    func randomBytes(_ count: Int) throws -> Data
    func hash(_ data: Data) -> Data
    /// `BackupEnvelope.keyCheckBytes` bytes that depend on `secret` and `salt` and say nothing about the
    /// key that seals.
    func keyCheck(secret: Data, salt: Data) -> Data
    func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data
    /// Throws unless `sealed`, `salt`, `header` and `secret` are all as they were when it was sealed.
    func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data
}

/// What a backup holds, sealed with it.
public struct BackupManifest: Codable, Equatable, Sendable {
    public let format: Int
    /// The app's version and build.
    public let app: String
    /// The schema: the migrations that ran, in their order.
    public let migrations: [String]
    public let createdAtMs: Int64
    /// Rows per table.
    public let counts: [String: Int64]
    public let databaseBytes: Int
    public let databaseHash: Data
}

enum BackupEnvelope {
    static let magic = Data("HYBRIDBK".utf8)
    static let format: UInt8 = 1
    static let saltBytes = 32
    static let keyCheckBytes = 16
    static var headerBytes: Int { magic.count + 1 + saltBytes + keyCheckBytes }
    /// What AES-GCM adds: 12 bytes nonce and 16 bytes tag.
    static let sealBytes = 28

    /// The size of the file, known before it is made.
    static func expectedBytes(_ manifest: BackupManifest) throws -> Int {
        let head = try BodyCoding.encode(manifest)
        return headerBytes + 4 + head.count + manifest.databaseBytes + sealBytes
    }

    static func seal(_ manifest: BackupManifest, _ database: Data, code: RecoveryCode, cipher: any BackupCipher) throws -> Data {
        let salt = try cipher.randomBytes(saltBytes)
        let check = cipher.keyCheck(secret: code.secret, salt: salt)
        guard salt.count == saltBytes, check.count == keyCheckBytes else { throw BackupProblem.failed }
        var header = magic
        header.append(format)
        header.append(salt)
        header.append(check)

        let description = try BodyCoding.encode(manifest)
        var plain = Data(capacity: 4 + description.count + database.count)
        for shift in [24, 16, 8, 0] { plain.append(UInt8(truncatingIfNeeded: description.count >> shift)) }
        plain.append(description)
        plain.append(database)
        return header + (try cipher.seal(plain, secret: code.secret, salt: salt, authenticating: header))
    }

    static func open(_ file: Data, code: RecoveryCode, cipher: any BackupCipher) throws -> (BackupManifest, Data) {
        // New copies, so that every index counts from 0.
        let header = Data(file.prefix(headerBytes))
        guard header.starts(with: magic) else { throw BackupProblem.notABackup }
        guard header.count == headerBytes else { throw BackupProblem.damaged }
        guard header[magic.count] <= format else { throw BackupProblem.newerVersion }
        guard header[magic.count] == format else { throw BackupProblem.damaged }
        let salt = Data(header.dropFirst(magic.count + 1).prefix(saltBytes))
        guard Data(header.suffix(keyCheckBytes)) == cipher.keyCheck(secret: code.secret, salt: salt) else {
            throw BackupProblem.wrongCode
        }
        let plain: Data
        do {
            plain = Data(try cipher.open(
                Data(file.dropFirst(headerBytes)), secret: code.secret, salt: salt, authenticating: header))
        } catch {
            throw BackupProblem.damaged
        }
        let length = plain.prefix(4).reduce(0) { sum, byte -> Int in sum << 8 | Int(byte) }
        guard plain.count >= 4, plain.count - 4 >= length,
              let manifest = try? JSONDecoder().decode(BackupManifest.self, from: Data(plain.dropFirst(4).prefix(length)))
        else { throw BackupProblem.damaged }
        let database = Data(plain.dropFirst(4 + length))
        guard manifest.format == Int(format), manifest.databaseBytes == database.count,
              manifest.databaseHash == cipher.hash(database)
        else { throw BackupProblem.damaged }
        return (manifest, database)
    }
}
