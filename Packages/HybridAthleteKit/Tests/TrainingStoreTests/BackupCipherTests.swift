#if canImport(CryptoKit)
import Foundation
import XCTest
@testable import TrainingStore

/// F3-05: the real cipher. These run only on the Mac; on Linux there is no CryptoKit.
final class BackupCipherTests: XCTestCase {
    private let cipher = CryptoKitBackupCipher()
    private let secret = Data("0123456789ABCDEFGHJKMNPQRST".utf8)
    private let salt = Data(repeating: 7, count: 32)
    private let header = Data("header".utf8)
    private let plain = Data("plain text of a database".utf8)

    func testWhatIsSealedOpensOnlyWithTheSameSecretSaltHeaderAndBytes() throws {
        let sealed = try cipher.seal(plain, secret: secret, salt: salt, authenticating: header)
        XCTAssertEqual(sealed.count, plain.count + BackupEnvelope.sealBytes, "a nonce of 12 bytes and a tag of 16")
        XCTAssertNil(sealed.range(of: plain))
        XCTAssertEqual(try cipher.open(sealed, secret: secret, salt: salt, authenticating: header), plain)
        for index in 0..<sealed.count {
            var bytes = [UInt8](sealed)
            bytes[index] ^= 1
            let changed = Data(bytes)
            XCTAssertThrowsError(
                try cipher.open(changed, secret: secret, salt: salt, authenticating: header), "byte \(index)")
        }
        let otherSecret = Data("1123456789ABCDEFGHJKMNPQRST".utf8)
        let otherSalt = Data(repeating: 8, count: 32)
        XCTAssertThrowsError(try cipher.open(sealed, secret: otherSecret, salt: salt, authenticating: header))
        XCTAssertThrowsError(try cipher.open(sealed, secret: secret, salt: otherSalt, authenticating: header))
        XCTAssertThrowsError(try cipher.open(sealed, secret: secret, salt: salt, authenticating: Data("Header".utf8)))
        XCTAssertThrowsError(try cipher.open(Data(), secret: secret, salt: salt, authenticating: header))
        XCTAssertNotEqual(
            try cipher.seal(plain, secret: secret, salt: salt, authenticating: header), sealed, "a new nonce each time")
    }

    /// The published SHA-256 of "abc" (FIPS 180-4).
    func testTheHashIsSHA256() {
        XCTAssertEqual(
            cipher.hash(Data("abc".utf8)).map { byte -> String in String(format: "%02x", byte) }.joined(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testTheKeyCheckDependsOnTheCodeAndTheSaltAndRandomBytesAreNew() throws {
        let check = cipher.keyCheck(secret: secret, salt: salt)
        XCTAssertEqual(check.count, BackupEnvelope.keyCheckBytes)
        XCTAssertEqual(cipher.keyCheck(secret: secret, salt: salt), check)
        XCTAssertNotEqual(cipher.keyCheck(secret: Data("1".utf8), salt: salt), check)
        XCTAssertNotEqual(cipher.keyCheck(secret: secret, salt: Data(repeating: 8, count: 32)), check)
        let one = try cipher.randomBytes(32)
        XCTAssertEqual(one.count, 32)
        XCTAssertNotEqual(try cipher.randomBytes(32), one)
        XCTAssertEqual(try cipher.randomBytes(27).count, 27)
    }

    /// R2, R3: a whole backup and restore with the real cipher.
    func testARealStoreGoesIntoAFileAndBack() throws {
        let folder = try PlanFolder()
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        let history = try fillPhone(phone.store, try folder.open("watch", .watch))
        let before = try phone.store.summary(workoutID: history.finishedID)
        let code = try RecoveryCode.make(with: cipher)
        let wrong = try RecoveryCode.make(with: cipher)
        let file = try phone.files.makeBackup(of: phone.store, code: code, cipher: cipher, app: "1.0 (1)", nowMs: 5).data
        for mark in HealthMarks.all { XCTAssertNil(file.range(of: mark.bytes), mark.name) }
        for index in stride(from: 0, to: file.count, by: max(1, file.count / 40)) {
            var bytes = [UInt8](file)
            bytes[index] ^= 1
            let changed = Data(bytes)
            XCTAssertThrowsError(
                try phone.files.prepareRestore(changed, code: code, cipher: cipher, replacing: phone.store), "byte \(index)")
        }
        XCTAssertThrowsError(try phone.files.prepareRestore(file, code: wrong, cipher: cipher, replacing: phone.store)) { error in
            XCTAssertEqual(error as? BackupProblem, .wrongCode)
        }
        let prepared = try phone.files.prepareRestore(file, code: code, cipher: cipher, replacing: phone.store)
        try phone.files.install(prepared, closing: phone.store, nowMs: 6)
        try phone.relaunch()
        XCTAssertEqual(try phone.store.summary(workoutID: history.finishedID), before)
    }
}
#endif
