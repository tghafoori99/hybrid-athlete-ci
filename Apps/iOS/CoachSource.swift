import TrainingCoach

/// F5-04a: the one place the app gets its coach's provider from. There is none, so there is no Coach tab. F5-04b connects
/// one, after the owner has approved data, provider and budget.
enum CoachSource {
    static func provider() -> (any CoachPaidProvider)? { nil }
}
