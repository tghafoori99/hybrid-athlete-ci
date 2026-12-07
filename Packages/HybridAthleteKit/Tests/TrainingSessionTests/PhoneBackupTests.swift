import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F3-05: the words and rules of `YOUR DATA`. The views, the Keychain and the file pickers are not tested here.
final class PhoneBackupTests: XCTestCase {
    /// Keeps at most one code, as the Keychain does.
    private final class Vault: RecoveryCodeVault, @unchecked Sendable {
        var held: RecoveryCode?
        var loadFails = false
        var forgets = false
        var saved = false
        var savesNothing = false
        private(set) var adds = 0

        func load() throws -> RecoveryCode? {
            if loadFails { throw BackupProblem.failed }
            return held
        }

        func add(_ code: RecoveryCode) throws {
            guard held == nil else { throw BackupProblem.failed }
            adds += 1
            if !forgets { held = code }
        }

        func isSaved() throws -> Bool { saved }

        func setSaved(_ isSaved: Bool) throws {
            if !savesNothing { saved = isSaved }
        }
    }

    /// Only the random bytes are used here.
    private struct RandomOnly: BackupCipher {
        func randomBytes(_ count: Int) throws -> Data {
            Data((0..<count).map { _ -> UInt8 in UInt8.random(in: 0...255) })
        }
        func hash(_ data: Data) -> Data { data }
        func keyCheck(secret: Data, salt: Data) -> Data { salt }
        func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data { plain }
        func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data { sealed }
    }

    private let clock = PhoneClock(timeZone: TimeZone(secondsFromGMT: 0)!)
    /// Mon 7 Dec 2026, 12:02 UTC.
    private let noon: Int64 = 1_796_644_920_000

    func testTheFirstBackupMakesOneCodeAndEveryLaterOneUsesIt() throws {
        let vault = Vault()
        let first = try RecoveryCodes.forBackup(vault, RandomOnly())
        XCTAssertEqual(vault.held, first.code)
        let second = try RecoveryCodes.forBackup(vault, RandomOnly())
        XCTAssertEqual(second.code, first.code)
        XCTAssertEqual(vault.adds, 1)
    }

    /// The app can stop while the code is on the screen. The code is there the next time, the answer is not.
    func testNoFileBeforeTheOwnerSaidTheCodeIsSaved() throws {
        let vault = Vault()
        vault.saved = true
        XCTAssertFalse(try RecoveryCodes.forBackup(vault, RandomOnly()).isSaved, "that was about an earlier code")
        XCTAssertFalse(try RecoveryCodes.forBackup(vault, RandomOnly()).isSaved, "shown, and not answered")
        vault.savesNothing = true
        XCTAssertThrowsError(try RecoveryCodes.confirmSaved(in: vault))
        XCTAssertFalse(try RecoveryCodes.forBackup(vault, RandomOnly()).isSaved)
        vault.savesNothing = false
        try RecoveryCodes.confirmSaved(in: vault)
        XCTAssertTrue(try RecoveryCodes.forBackup(vault, RandomOnly()).isSaved)
        XCTAssertEqual(vault.adds, 1)
    }

    /// `Back up now`, until there is a file: with every answer but `I saved it` the code is shown and nothing is made.
    func testABackupIsMadeOnlyAfterISavedIt() throws {
        let vault = Vault()
        var codes: [RecoveryCode] = []
        let file = BackupFile(data: Data("file".utf8), contents: StoreContents(workouts: 1, bjjSessions: 0))
        func backUp() throws -> BackupAnswer {
            try RecoveryCodes.backUp(vault, RandomOnly()) { code -> BackupFile in
                codes.append(code)
                return file
            }
        }
        for _ in 0..<2 {
            let answer = try backUp()
            XCTAssertEqual(answer, .saveCodeFirst(try XCTUnwrap(vault.held)))
        }
        vault.savesNothing = true
        XCTAssertThrowsError(try RecoveryCodes.confirmSaved(in: vault))
        XCTAssertEqual(try backUp(), .saveCodeFirst(try XCTUnwrap(vault.held)))
        XCTAssertEqual(codes, [], "no file yet")
        vault.savesNothing = false
        try RecoveryCodes.confirmSaved(in: vault)
        XCTAssertEqual(try backUp(), .file(file))
        XCTAssertEqual(codes, [try XCTUnwrap(vault.held)], "one file, with the code that was shown")
    }

    private func prepared(_ work: URL = URL(fileURLWithPath: "/nowhere")) -> PreparedRestore {
        PreparedRestore(
            contents: StoreContents(workouts: 1, bjjSessions: 0), dateMs: noon, onThisPhone: nil,
            replacing: PreparedRestore.Replacing(current: "original", epoch: UUID()), epoch: UUID(), work: work)
    }

    private final class Discarded {
        var epochs: [UUID] = []
    }

    /// As the app makes it: `Cancel` removes the copy itself.
    func testCancelRemovesThePlainCopy() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var requests = RestoreRequests()
        let id = requests.begin()
        XCTAssertNotNil(requests.arrived(.success(prepared(work)), for: id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.path))
        requests.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.path))
    }

    func testCancelIsFinalAlsoWhileTheFileIsBeingPrepared() {
        let discarded = Discarded()
        var requests = RestoreRequests(discard: { prepared in discarded.epochs.append(prepared.epoch) })
        let cancelled = requests.begin()
        requests.cancel()
        let late = prepared()
        XCTAssertNil(requests.arrived(.success(late), for: cancelled), "no preview after Cancel")
        XCTAssertEqual(discarded.epochs, [late.epoch], "and no plain copy")
        XCTAssertFalse(requests.confirm(late))

        // The late result of a cancelled one does not disturb the next.
        let second = requests.begin()
        XCTAssertNil(requests.arrived(.failure(.wrongCode), for: cancelled))
        let shown = prepared()
        XCTAssertEqual(requests.arrived(.success(shown), for: second), .success(shown))
        XCTAssertNil(requests.arrived(.failure(.failed), for: second), "once")
        XCTAssertEqual(discarded.epochs, [late.epoch])
        requests.cancel()
        XCTAssertEqual(discarded.epochs, [late.epoch, shown.epoch])
        XCTAssertFalse(requests.confirm(shown), "cancelled")

        let third = requests.begin()
        XCTAssertEqual(requests.arrived(.failure(.wrongCode), for: third), .failure(.wrongCode))
        let fourth = requests.begin()
        let confirmed = prepared()
        XCTAssertEqual(requests.arrived(.success(confirmed), for: fourth), .success(confirmed))
        XCTAssertFalse(requests.confirm(prepared()), "another one")
        XCTAssertTrue(requests.confirm(confirmed))
        XCTAssertFalse(requests.confirm(confirmed), "once")
        requests.cancel()
        XCTAssertEqual(discarded.epochs, [late.epoch, shown.epoch], "from then on the copy is the restore's")
    }

    /// A code that was not kept, or a Keychain that cannot be read, gives no backup at all.
    func testNoBackupWithACodeThatIsNotKept() throws {
        let forgetful = Vault()
        forgetful.forgets = true
        XCTAssertThrowsError(try RecoveryCodes.forBackup(forgetful, RandomOnly()))
        let locked = Vault()
        locked.loadFails = true
        XCTAssertThrowsError(try RecoveryCodes.forBackup(locked, RandomOnly()))
        XCTAssertEqual(locked.adds, 0)
    }

    func testARestoreGivesAPhoneWithoutACodeTheOneThatWasTypedAndReplacesNone() throws {
        let typed = try RecoveryCode.make(with: RandomOnly())
        let vault = Vault()
        RecoveryCodes.keepAfterRestore(typed, in: vault)
        XCTAssertEqual(vault.held, typed)
        XCTAssertTrue(vault.saved, "the owner typed it, so the owner has it")
        vault.saved = false
        RecoveryCodes.keepAfterRestore(try RecoveryCode.make(with: RandomOnly()), in: vault)
        XCTAssertEqual(vault.held, typed)
        XCTAssertFalse(vault.saved, "another code says nothing about this one")
    }

    func testTheEntryTakesAWholeCodeAndHintsOnlyWhenEnoughWasTyped() throws {
        let code = try RecoveryCode.make(with: RandomOnly())
        var entry = RecoveryCodeEntry()
        XCTAssertNil(entry.code)
        XCTAssertNil(entry.hint)
        entry.text = String(code.text.dropLast())
        XCTAssertNil(entry.code)
        XCTAssertNil(entry.hint, "still typing")
        entry.text = code.text
        XCTAssertEqual(entry.code, code)
        XCTAssertNil(entry.hint)
        entry.text = String(code.text.dropLast()) + (code.text.hasSuffix("A") ? "B" : "A")
        XCTAssertNil(entry.code)
        XCTAssertEqual(entry.hint, "Check the code: something is mistyped.")
    }

    func testThePreviewShowsTheBackupBesideThePhone() {
        let work = URL(fileURLWithPath: "/nowhere")
        let prepared = PreparedRestore(
            contents: StoreContents(workouts: 12, bjjSessions: 3), dateMs: noon,
            onThisPhone: StoreContents(workouts: 14, bjjSessions: 4),
            replacing: PreparedRestore.Replacing(current: "original", epoch: UUID()), epoch: UUID(), work: work)
        XCTAssertEqual(PhoneRestorePreview.make(prepared, nowMs: noon + 86_400_000, clock: clock).lines, [
            PhoneRestorePreview.Line(label: "Date", backup: "Mon 7 Dec, 12:02", phone: "Now"),
            PhoneRestorePreview.Line(label: "Workouts", backup: "12", phone: "14"),
            PhoneRestorePreview.Line(label: "BJJ sessions", backup: "3", phone: "4"),
        ])
        let unreadable = PreparedRestore(
            contents: StoreContents(workouts: 1, bjjSessions: 0), dateMs: noon, onThisPhone: nil,
            replacing: PreparedRestore.Replacing(current: nil, epoch: nil), epoch: UUID(), work: work)
        let nextYear = PhoneRestorePreview.make(unreadable, nowMs: noon + 40 * 86_400_000, clock: clock)
        // With a damaged list the owner confirms something else, in other words.
        let usual = PhoneRestorePreview.make(prepared, nowMs: noon, clock: clock)
        XCTAssertEqual(usual.button, "Replace what is here")
        XCTAssertEqual(nextYear.button, "Use this, keep the rest")
        XCTAssertNotEqual(nextYear.detail, usual.detail)
        XCTAssertEqual(nextYear.lines.map(\.backup), ["Mon 7 Dec 2026, 12:02", "1", "0"])
        XCTAssertEqual(nextYear.lines.map(\.phone), ["Now", "–", "–"])
        XCTAssertEqual(
            PhoneRestorePreview.putBack(KeptStore(name: "original", replacedAtMs: noon), nowMs: noon, clock: clock),
            "Put back data of Mon 7 Dec, 12:02")
        XCTAssertEqual(PhoneBackup.fileName(noon, clock: clock), "Hybrid 2026-12-07.hybridbackup")
    }

    func testAnUncertainSwitchIsNotCalledRestored() {
        XCTAssertEqual(PhoneRestored.title(.restored), "Restored")
        XCTAssertEqual(PhoneRestored.title(.unknown), "Not certain yet")
        XCTAssertTrue(PhoneRestored.detail(.unknown).hasSuffix("Both are kept."))
    }

    /// Every refusal says that nothing changed, and each has its own reason.
    func testEveryProblemSaysWhyInAFewWords() {
        let texts = BackupProblem.allCases.map { problem -> String in PhoneBackup.restoreProblem(problem) }
        XCTAssertEqual(Set(texts).count, texts.count)
        for text in texts {
            XCTAssertTrue(text.hasSuffix("Nothing changed."), text)
            XCTAssertLessThanOrEqual(text.split(separator: " ").count, 9, text)
        }
        for problem in BackupProblem.allCases { XCTAssertTrue(PhoneBackup.backupProblem(problem).hasPrefix("No backup")) }
    }
}
