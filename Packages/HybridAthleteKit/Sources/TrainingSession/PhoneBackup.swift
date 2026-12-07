import Foundation
import TrainingStore

// F3-05: Settings, `YOUR DATA`. The words and the rules of the screens; the app passes taps and files.

/// Where the phone keeps its recovery code: the Keychain, for this device only.
public protocol RecoveryCodeVault: Sendable {
    /// Nil only when there is none. It throws when that is not known, so no second code is made.
    func load() throws -> RecoveryCode?
    /// Adds the first code. Throws when there is one already.
    func add(_ code: RecoveryCode) throws
    /// Whether the owner said the code is saved. Kept apart from the code, which is there before that.
    func isSaved() throws -> Bool
    func setSaved(_ isSaved: Bool) throws
}

/// What `Back up now` gives.
public enum BackupAnswer: Equatable, Sendable {
    /// No file was made. The owner is shown the code, and `I saved it` comes first.
    case saveCodeFirst(RecoveryCode)
    case file(BackupFile)
}

public enum RecoveryCodes {
    /// The only way to a backup file: `make` runs with this phone's code, once the owner said it is saved.
    public static func backUp(
        _ vault: any RecoveryCodeVault, _ cipher: any BackupCipher, _ make: (RecoveryCode) throws -> BackupFile
    ) throws -> BackupAnswer {
        let (code, isSaved) = try forBackup(vault, cipher)
        guard isSaved else { return .saveCodeFirst(code) }
        return .file(try make(code))
    }

    /// The code of this phone, made the first time. A new one is used only after it was read back: a
    /// backup whose code was not kept could never be opened. No file is made while `isSaved` is false,
    /// however often the code was shown: a lost phone would leave a backup nobody can open.
    public static func forBackup(_ vault: any RecoveryCodeVault, _ cipher: any BackupCipher) throws -> (code: RecoveryCode, isSaved: Bool) {
        if let code = try vault.load() { return (code: code, isSaved: try vault.isSaved()) }
        let made = try RecoveryCode.make(with: cipher)
        // What was said about an earlier code says nothing about this one.
        try vault.setSaved(false)
        try vault.add(made)
        guard try vault.load() == made else { throw BackupProblem.failed }
        return (code: made, isSaved: false)
    }

    /// `I saved it`. Read back, so that the answer is there the next time too.
    public static func confirmSaved(in vault: any RecoveryCodeVault) throws {
        try vault.setSaved(true)
        guard try vault.isSaved() else { throw BackupProblem.failed }
    }

    /// After a restore with a code the owner typed: a phone without a code keeps it, so its next backup
    /// opens with the code the owner already has. A phone's own code is never replaced, because its
    /// earlier backups need it.
    public static func keepAfterRestore(_ code: RecoveryCode, in vault: any RecoveryCodeVault) {
        // Nothing to undo if this fails: the owner has the code, and adding never replaces one.
        try? vault.add(code)
        if (try? vault.load()) == code { try? vault.setSaved(true) }
    }
}

/// The restore the owner is waiting for: the one being prepared, then the one to confirm. `Cancel` is
/// final, whatever the preparation still gives. A plain copy nobody waits for is discarded at once.
public struct RestoreRequests {
    private let discard: (PreparedRestore) -> Void
    private var asked: UUID?
    private var waiting: PreparedRestore?

    public init(discard: @escaping (PreparedRestore) -> Void = { prepared in prepared.discard() }) { self.discard = discard }

    /// A preparation begins; `arrived` gives its result with this ID.
    public mutating func begin() -> UUID {
        cancel()
        let id = UUID()
        asked = id
        return id
    }

    public mutating func cancel() {
        asked = nil
        if let waiting { discard(waiting) }
        waiting = nil
    }

    /// Nil when the owner no longer waits for it.
    public mutating func arrived(
        _ result: Result<PreparedRestore, BackupProblem>, for id: UUID
    ) -> Result<PreparedRestore, BackupProblem>? {
        let isAsked = id == asked
        if isAsked { asked = nil }
        guard case .success(let prepared) = result else { return isAsked ? result : nil }
        guard isAsked else {
            discard(prepared)
            return nil
        }
        waiting = prepared
        return result
    }

    /// True once, for the one shown and not cancelled. From here on its copy is the restore's to remove.
    public mutating func confirm(_ prepared: PreparedRestore) -> Bool {
        guard waiting == prepared else { return false }
        waiting = nil
        return true
    }
}

public enum PhoneBackup {
    public static let header = "Your data"
    public static let backUp = "Back up now"
    public static let showCode = "Show recovery code"
    public static let restore = "Restore from a backup"
    public static let footer = "A backup is one encrypted file, kept where you choose. Runs and heart rate are not in it; runs come back from Health."
    public static let saved = "Backup saved"

    public static let codeTitle = "Recovery code"
    public static let codeWarning = "Without this code a backup cannot be opened. Not by you, not by anyone."
    public static let codeAdvice = "Save it in your password manager now."
    public static let copy = "Copy"
    public static let copied = "Copied for 2 minutes"
    public static let codeSaved = "I saved it"
    public static let done = "Done"
    /// How long a copied code stays on the clipboard.
    public static let copySeconds = 120

    /// "Hybrid 2026-12-07.hybridbackup"
    public static func fileName(_ nowMs: Int64, clock: PhoneClock) -> String {
        let parts = clock.calendar.dateComponents([.year, .month, .day], from: clock.date(nowMs))
        let numbers = [parts.month ?? 0, parts.day ?? 0].map { value -> String in value < 10 ? "0\(value)" : "\(value)" }
        return "Hybrid \(parts.year ?? 0)-\(numbers.joined(separator: "-")).hybridbackup"
    }

    /// Why there is no backup.
    public static func backupProblem(_ problem: BackupProblem) -> String {
        switch problem {
        case .noSpace: return "No backup: this iPhone is full."
        case .tooLarge: return "No backup: there is too much data for one file."
        case .damaged: return "No backup: the data here did not pass its check."
        case .notABackup, .newerVersion, .wrongCode, .failed: return "No backup was made. Try again."
        }
    }

    /// Why nothing was restored.
    public static func restoreProblem(_ problem: BackupProblem) -> String {
        switch problem {
        case .notABackup: return "Not a Hybrid backup. Nothing changed."
        case .newerVersion: return "Made by a newer app. Update first. Nothing changed."
        case .wrongCode: return "Not the code of this file. Nothing changed."
        case .damaged: return "The file is damaged. Nothing changed."
        case .tooLarge: return "The file is too large. Nothing changed."
        case .noSpace: return "This iPhone is full. Nothing changed."
        case .failed: return "Could not restore. Nothing changed."
        }
    }
}

/// The code the owner types for a file from another phone.
public struct RecoveryCodeEntry: Equatable, Sendable {
    public static let title = "Recovery code"
    public static let prompt = "ABCD-EFGH-…"
    public static let button = "Open"

    public var text = ""

    public init() {}

    /// Nil until it is a whole code whose check symbol fits.
    public var code: RecoveryCode? { RecoveryCode(text) }

    /// Shown once enough was typed for a whole code and it still is none.
    public var hint: String? {
        let typed = text.filter { character -> Bool in character.isLetter || character.isNumber }.count
        return typed >= 28 && code == nil ? "Check the code: something is mistyped." : nil
    }
}

/// What the backup holds beside what is on the phone, and the one question.
public struct PhoneRestorePreview: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public let label: String
        public let backup: String
        public let phone: String
    }

    public static let title = "Restore"
    public static let backupColumn = "Backup"
    public static let phoneColumn = "This iPhone"
    public static let cancel = "Cancel"
    static let detail = "What is here now is kept and can be put back. The watch sends again what it still has."
    static let button = "Replace what is here"
    /// The app no longer knows which of its stores was in use.
    static let damagedDetail = "The app cannot tell which data was in use here. This becomes the data in use. Everything else stays on this iPhone and can be put back."
    static let damagedButton = "Use this, keep the rest"

    public let lines: [Line]
    public let detail: String
    public let button: String

    public static func make(_ prepared: PreparedRestore, nowMs: Int64, clock: PhoneClock) -> PhoneRestorePreview {
        let phone = prepared.onThisPhone
        return PhoneRestorePreview(lines: [
            Line(label: "Date", backup: moment(prepared.dateMs, nowMs: nowMs, clock: clock), phone: "Now"),
            Line(
                label: "Workouts", backup: "\(prepared.contents.workouts)",
                phone: phone.map { contents -> String in "\(contents.workouts)" } ?? PhoneText.dash),
            Line(
                label: "BJJ sessions", backup: "\(prepared.contents.bjjSessions)",
                phone: phone.map { contents -> String in "\(contents.bjjSessions)" } ?? PhoneText.dash),
        ], detail: prepared.isListDamaged ? damagedDetail : detail, button: prepared.isListDamaged ? damagedButton : button)
    }

    /// "Mon 7 Dec, 12:02"; with the year when it is another one.
    static func moment(_ ms: Int64, nowMs: Int64, clock: PhoneClock) -> String {
        let year = clock.calendar.component(.year, from: clock.date(ms))
        let isThisYear = year == clock.calendar.component(.year, from: clock.date(nowMs))
        return clock.day(ms) + (isThisYear ? "" : " \(year)") + ", " + clock.time(ms)
    }

    /// "Put back data of Mon 7 Dec, 12:02"
    public static func putBack(_ kept: KeptStore, nowMs: Int64, clock: PhoneClock) -> String {
        "Put back data of \(moment(kept.replacedAtMs, nowMs: nowMs, clock: clock))"
    }
}

/// After the switch: the app holds the closed old store, so it must be opened again.
public enum PhoneRestored {
    public static let button = "Close Hybrid"

    public static func title(_ result: RestoreResult) -> String {
        switch result {
        case .restored: return "Restored"
        case .unknown: return "Not certain yet"
        }
    }

    public static func detail(_ result: RestoreResult) -> String {
        switch result {
        case .restored: return "Close Hybrid and open it again."
        case .unknown: return "Close Hybrid and open it again to see which data is in use. Both are kept."
        }
    }
}
