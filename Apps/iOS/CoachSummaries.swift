/// F5-04c: whether this build offers the coach's second consent, for summaries of runs and workouts. It stays false
/// until run import has passed on the owner's phone and the owner has said yes (D-F5-01, phase 2). While it is false
/// there is no switch, and the summaries stay off whatever is stored.
enum CoachSummaries {
    static let isOffered = false
}
