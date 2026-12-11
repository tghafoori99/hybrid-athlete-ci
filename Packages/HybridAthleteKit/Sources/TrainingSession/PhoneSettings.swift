import Foundation

// UI2-5 (design v2, S11): the words Settings adds to what it showed before.

public enum PhoneSettingsText {
    /// The Runs row: "1 to check", from `PhoneRunFacts.toCheck`. Nil when there is none to check.
    public static func toCheck(_ count: String?) -> String? {
        count.map { count -> String in "\(count) to check" }
    }
}

/// UI2-5 fix round 1: when a backup file was last saved from this phone. A fact of this device, not of the training: it
/// is kept in the app's own settings (`UserDefaults`), not in the store, so no backup holds it and a restore does not
/// change it.
public enum PhoneLastBackup {
    public static let key = "backup.lastSavedAtMs"
    public static let noneYet = "No backup yet"

    /// "Last backup Mon 7 Dec, 12:02"; "No backup yet" before the first.
    public static func line(_ savedAtMs: Int64?, nowMs: Int64, clock: PhoneClock) -> String {
        guard let savedAtMs else { return noneYet }
        return "Last backup \(PhoneRestorePreview.moment(savedAtMs, nowMs: nowMs, clock: clock))"
    }

    public static func read(_ defaults: UserDefaults) -> Int64? {
        (defaults.object(forKey: key) as? NSNumber)?.int64Value
    }

    /// The file export has ended. Only a file that was saved moves the date; after a cancel or a failure the earlier
    /// one stays.
    public static func exportEnded(isSaved: Bool, nowMs: Int64, in defaults: UserDefaults) {
        guard isSaved else { return }
        defaults.set(NSNumber(value: nowMs), forKey: key)
    }
}
