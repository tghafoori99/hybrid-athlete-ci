import Foundation
import TrainingStore

// F3-05: Settings, `YOUR DATA`. The words and the rules of the screens; the app passes taps and files.

/// Where the phone keeps its recovery code: the Keychain, for this device only.
public protocol RecoveryCodeVault: Sendable {
    /// Nil only when there is none. It throws when that is not known, so no second code is made.
    func load() throws -> RecoveryCode?
    /// Adds the first code. Throws when there is one already.
    func add(_ code: RecoveryCode) throws
}

public enum RecoveryCodes {
    /// The code for a backup, made the first time. A new one is used only after it was read back: a
    /// backup whose code was not kept could never be opened.
    public static func forBackup(_ vault: any RecoveryCodeVault, _ cipher: any BackupCipher) throws -> (code: RecoveryCode, isNew: Bool) {
        if let code = try vault.load() { return (code: code, isNew: false) }
        let made = try RecoveryCode.make(with: cipher)
        try vault.add(made)
        guard try vault.load() == made else { throw BackupProblem.failed }
        return (code: made, isNew: true)
    }

    /// After a restore with a code the owner typed: a phone without a code keeps it, so its next backup
    /// opens with the code the owner already has. A phone's own code is never replaced, because its
    /// earlier backups need it.
    public static func keepAfterRestore(_ code: RecoveryCode, in vault: any RecoveryCodeVault) {
        // Nothing to undo if this fails: the owner has the code, and adding never replaces one.
        try? vault.add(code)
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
    public static let button = "Replace what is here"
    public static let cancel = "Cancel"
    public static let detail = "What is here now is kept and can be put back. The watch sends again what it still has."

    public let lines: [Line]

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
        ])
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
    public static let title = "Restored"
    public static let detail = "Close Hybrid and open it again."
    public static let button = "Close Hybrid"
}
