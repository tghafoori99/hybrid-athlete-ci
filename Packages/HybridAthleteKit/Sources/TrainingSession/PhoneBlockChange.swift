import Foundation
import TrainingStore

// F5-04a: a change to the active block that is no suggestion of F5-02, as its card and its review show it. It is made
// from the two plans and the library alone, with the lines of a suggestion.

public struct PhoneBlockChange: Equatable, Sendable {
    /// "Change Fri 11 Dec and Sat 12 Dec?"
    public let question: String
    /// Every day that differs: what was, and what will be.
    public let lines: [PhoneSuggestionLine]
    /// The library's workouts on those days, before or after, with their exercises.
    public let workouts: [BlockNewWorkoutLines]

    public init(from before: BlockPlan, to after: BlockPlan, library: PlanLibrary) {
        // No running is held, so no line is kept for later and the day does not matter.
        lines = PhoneSuggestion.lines(before, after, holding: [], BlockWorkouts(library), today: before.startDay).first
        workouts = library.details(changing: before, to: after).map { details -> BlockNewWorkoutLines in
            BlockNewWorkoutLines(BlockNewWorkout(details: details, newExercises: [], droppedSets: 0), library: library)
        }
        let titles = lines.map { line -> String in line.title }
        question = titles.count > 2
            ? "Change \(titles.count) days?" : "Change \(titles.joined(separator: " and "))?"
    }
}
