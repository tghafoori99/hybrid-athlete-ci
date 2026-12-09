import CoachClaude
import TrainingCoach

/// F5-04a: the one place the app gets its coach's provider from. F5-04b: Claude, by Anthropic, with the owner's own key,
/// as the owner approved (D-F5-01). Without a provider there would be no Coach tab.
enum CoachSource {
    static func provider() -> (any CoachPaidProvider)? { ClaudeProvider() }
}
