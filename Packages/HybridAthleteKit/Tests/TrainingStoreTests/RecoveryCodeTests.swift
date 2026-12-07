import Foundation
import XCTest
@testable import TrainingStore

/// F3-05: the recovery code and the backup file's format, with the toy cipher.
final class RecoveryCodeTests: XCTestCase {
    private let cipher = ToyCipher()

    func testACodeIsSevenGroupsOfFourAndReadsBackHoweverItIsTyped() throws {
        let code = try RecoveryCode.make(with: cipher)
        let groups = code.text.components(separatedBy: "-").map { group -> Int in group.count }
        XCTAssertEqual(groups, [4, 4, 4, 4, 4, 4, 4])
        XCTAssertEqual(RecoveryCode(code.text), code)
        XCTAssertEqual(RecoveryCode(code.text.lowercased()), code)
        XCTAssertEqual(RecoveryCode(" " + code.text.replacingOccurrences(of: "-", with: " ") + "\n"), code)
        XCTAssertEqual(RecoveryCode(code.text.replacingOccurrences(of: "-", with: "")), code)
        XCTAssertEqual(
            RecoveryCode(code.text.replacingOccurrences(of: "0", with: "O").replacingOccurrences(of: "1", with: "l")), code)
        XCTAssertNotEqual(try RecoveryCode.make(with: cipher), code)
        XCTAssertGreaterThanOrEqual(RecoveryCode.secretSymbols * 5, 128, "bits")
        XCTAssertEqual(Set(RecoveryCode.alphabet).count, 32)
        XCTAssertEqual(code.secret.count, 27)
    }

    func testEveryWrongSymbolAndEverySwapIsFound() throws {
        let code = try RecoveryCode.make(with: cipher)
        let symbols = Array(code.text.filter { symbol -> Bool in symbol != "-" })
        XCTAssertEqual(symbols.count, 28)
        for place in symbols.indices {
            for symbol in RecoveryCode.alphabet where symbol != symbols[place] {
                var typed = symbols
                typed[place] = symbol
                XCTAssertNil(RecoveryCode(String(typed)), "symbol \(place)")
            }
            for other in symbols.indices where symbols[other] != symbols[place] {
                var typed = symbols
                typed.swapAt(place, other)
                XCTAssertNil(RecoveryCode(String(typed)), "\(place) and \(other)")
            }
        }
        XCTAssertNil(RecoveryCode(String(symbols.dropLast())))
        XCTAssertNil(RecoveryCode(String(symbols) + "0"))
        XCTAssertNil(RecoveryCode(""))
        XCTAssertNil(RecoveryCode(String(symbols.dropLast()) + "U"))
    }

    /// R5: printing, logging or dumping the code by accident shows nothing of it.
    func testTheCodeDoesNotShowInAnyDescription() throws {
        let code = try RecoveryCode.make(with: cipher)
        var dumped = ""
        dump(code, to: &dumped)
        let shown = ["\(code)", String(describing: code), String(reflecting: code), "\([code])", dumped]
        let first = String(code.text.prefix(4))
        for text in shown {
            XCTAssertFalse(text.contains(first))
            XCTAssertTrue(text.contains("hidden"), text)
        }
    }

    // MARK: The file

    private struct Sample {
        let file: Data
        let code: RecoveryCode
        let manifest: BackupManifest
        let database: Data
    }

    private func sample() throws -> Sample {
        let code = try RecoveryCode.make(with: cipher)
        let database = Data("the database".utf8)
        let manifest = BackupManifest(
            format: 1, app: "1.0 (1)", migrations: ["v1"], createdAtMs: 5, counts: ["workout": 2],
            databaseBytes: database.count, databaseHash: cipher.hash(database))
        let file = try BackupEnvelope.seal(manifest, database, code: code, cipher: cipher)
        return Sample(file: file, code: code, manifest: manifest, database: database)
    }

    private func problem(_ file: Data, _ code: RecoveryCode) -> BackupProblem? {
        do {
            _ = try BackupEnvelope.open(file, code: code, cipher: cipher)
            return nil
        } catch {
            return error as? BackupProblem
        }
    }

    func testAFileOpensWithItsCodeAndShowsNothingWithoutIt() throws {
        let made = try sample()
        let opened = try BackupEnvelope.open(made.file, code: made.code, cipher: cipher)
        XCTAssertEqual(opened.0, made.manifest)
        XCTAssertEqual(opened.1, made.database)
        XCTAssertNil(made.file.range(of: made.database))
        XCTAssertNil(made.file.range(of: Data("workout".utf8)), "the manifest is sealed too")
        XCTAssertNil(made.file.range(of: made.code.secret))
        XCTAssertNil(made.file.range(of: Data(made.code.text.utf8)))
        // Each file has its own salt, so its own key.
        let again = try BackupEnvelope.seal(made.manifest, made.database, code: made.code, cipher: cipher)
        XCTAssertNotEqual(Data(again.prefix(57)), Data(made.file.prefix(57)))
        XCTAssertEqual(BackupEnvelope.headerBytes, 57)
        XCTAssertEqual(Data(again.prefix(9)), Data("HYBRIDBK".utf8) + Data([1]))
    }

    /// R3: no byte of the file can change, be missing or be added.
    func testAChangeOfAnyByteAndAnyOtherLengthIsRefused() throws {
        let made = try sample()
        for index in 0..<made.file.count {
            for bit in [UInt8(1), UInt8(128)] {
                var bytes = [UInt8](made.file)
                bytes[index] ^= bit
                XCTAssertNotNil(problem(Data(bytes), made.code), "byte \(index)")
            }
            XCTAssertNotNil(problem(Data(made.file.prefix(index)), made.code), "only \(index) bytes")
        }
        XCTAssertEqual(problem(made.file + Data([0]), made.code), .damaged)
        XCTAssertNil(problem(made.file, made.code))
    }

    func testTheReasonIsTheOneTheOwnerCanActOn() throws {
        let made = try sample()
        XCTAssertEqual(problem(made.file, try RecoveryCode.make(with: cipher)), .wrongCode)
        XCTAssertEqual(problem(Data("a holiday photo".utf8), made.code), .notABackup)
        XCTAssertEqual(problem(Data(), made.code), .notABackup)
        var bytes = [UInt8](made.file)
        bytes[8] = 2
        XCTAssertEqual(problem(Data(bytes), made.code), .newerVersion)
        bytes = [UInt8](made.file)
        bytes[bytes.count - 1] ^= 1
        XCTAssertEqual(problem(Data(bytes), made.code), .damaged)
        // Sealed with the right code and still not what the manifest says.
        let longer = BackupManifest(
            format: 1, app: "", migrations: [], createdAtMs: 5, counts: [:], databaseBytes: made.database.count + 1,
            databaseHash: made.manifest.databaseHash)
        let otherHash = BackupManifest(
            format: 1, app: "", migrations: [], createdAtMs: 5, counts: [:], databaseBytes: made.database.count,
            databaseHash: cipher.hash(Data("other".utf8)))
        for manifest in [longer, otherHash] {
            let file = try BackupEnvelope.seal(manifest, made.database, code: made.code, cipher: cipher)
            XCTAssertEqual(problem(file, made.code), .damaged)
        }
    }
}
