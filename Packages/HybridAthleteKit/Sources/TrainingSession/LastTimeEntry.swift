import Foundation
import TrainingStore

// F3-03: the suggestion from the last time with the same exercise, equipment and load convention
// (`AppDatabase.lastTimes`). It fills the entry and is never a set: nothing is written before Log.

extension WatchSession {
    /// The working entry from last time, or nil where there is none: the plan's suggestion, or no
    /// weight, then stays as it was. Set `number` takes that set of last time, or its last one.
    /// Once a set is logged in this workout its weight leads, and only the reps come from last time.
    static func lastTimePrefill(
        _ exercise: ExerciseState, kind: SlotKind, number: Int, lastLogged: SummarySet?, lastTime: LastTime?
    ) -> SetEntry? {
        guard kind == .working, let before = lastTime?.set(number) else { return nil }
        // The same numbers as the set just logged: the entry says so, as before.
        if let lastLogged, lastLogged.reps == before.reps { return nil }
        return SetEntry(
            weightGrams: lastLogged?.weightGrams ?? before.weightGrams, reps: before.reps, source: .lastTime,
            weightStepGrams: crownStep(exercise), allowsNoLoad: exercise.loadConvention == .bodyweightPlus)
    }

    /// The one step more that last time allows, for the first working set only.
    static func maybeStep(
        _ exercise: ExerciseState, kind: SlotKind, lastLogged: SummarySet?, lastTime: LastTime?
    ) -> Int64? {
        guard kind == .working, lastLogged == nil, let lastTime, lastTime.mayIncrease else { return nil }
        return crownStep(exercise)
    }
}

extension CurrentSet {
    /// The state line of an entry filled from last time: "From last time · not logged", with the
    /// hint "Maybe +2 kg · not logged", and "Suggested · not logged" once the weight is this
    /// workout's own.
    var lastTimeText: String {
        if let maybeStepGrams { return "Maybe +\(DisplayText.kilograms(maybeStepGrams)) · not logged" }
        return copiedFrom == nil ? "From last time · not logged" : "Suggested · not logged"
    }
}
