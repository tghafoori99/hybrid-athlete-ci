import Foundation

// UI2-5 (design v2, S11): the words Settings adds to what it showed before.

public enum PhoneSettingsText {
    /// The Runs row: "1 to check", from `PhoneRunFacts.toCheck`. Nil when there is none to check.
    public static func toCheck(_ count: String?) -> String? {
        count.map { count -> String in "\(count) to check" }
    }
}
