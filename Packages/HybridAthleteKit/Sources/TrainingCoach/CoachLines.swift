import Foundation

// UI2-5 (design v2, S09 and S11): the short lines that sum up the coach's set-up, on the Coach tab's summaries row and
// on the Coach row of Settings. Words only: nothing here changes what the coach may read or send.

extension CoachText {
    /// What the second consent sends, in a few words: the figures of `summariesSent`.
    public static let summariesShort = "distance, pace, average heart rate"
    /// Settings' Coach row while nothing was allowed.
    public static let off = "Off"
    /// Settings' Coach row while the key or the limit is still missing.
    public static let notSetUp = "Not set up"

    /// The summaries row: its state, then what it sends. Nil while there is no switch (`hidden`).
    public static func summariesLine(_ state: CoachSummariesState) -> String? {
        switch state {
        case .hidden: return nil
        case .off: return "Off · \(summariesShort)"
        case .on: return "On · \(summariesShort)"
        case .notStopped: return notTurnedOff
        }
    }

    /// UI2-5 fix round 1: the meter pill on the Coach tab. As `budget`, and once the limit is reached it still names the
    /// limit: "Limit reached this month · $5".
    public static func meter(_ state: CoachAccessState) -> String {
        guard let limit = state.limit, state.spent >= limit else { return budget(state) }
        return "\(budget(state)) · \(limit.text)"
    }

    /// Settings' Coach row: "On · $5 a month · summaries off".
    public static func settingsLine(_ state: CoachAccessState) -> String {
        switch state.step {
        case .consent: return off
        case .key, .limit: return notSetUp
        case .notRead: return notRead
        case .ready:
            var parts = ["On"]
            if let limit = state.limit { parts.append("\(limit.text) a month") }
            switch state.summaries {
            case .hidden: break
            case .off: parts.append("summaries off")
            case .on: parts.append("summaries on")
            case .notStopped: parts.append("summaries not fully off")
            }
            return parts.joined(separator: " · ")
        }
    }
}
