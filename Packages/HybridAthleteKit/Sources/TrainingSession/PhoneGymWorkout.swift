import Foundation
import TrainingStore

// UI2-3: the gym workout screen of design v2 (`docs/design/screens-v2.md` section 6, S05), as values. Everything P2
// says stays as `PhoneWorkoutDetail` makes it; added are the sport label, the best-ever banner (`NewBest`) and "best"
// on the set that made it.

public enum GymWorkoutText {
    /// The note on the set that is a new best.
    public static let best = "best"
}

/// "New best on Dumbbell bench press: est. 1RM 40 kg each", in the exercise's own load convention.
public struct PhoneBestBanner: Equatable, Sendable {
    public let text: String
    /// "New best on Dumbbell bench press, estimated one-rep max 40 kg each, best before 38.5 kg each".
    public let accessibilityText: String

    static func make(_ best: NewBest, name: String) -> PhoneBestBanner {
        let now = ProgressText.weight(best.estimate.grams, best.lift.loadConvention)
        let before = ProgressText.weight(best.previous.grams, best.lift.loadConvention)
        return PhoneBestBanner(
            text: "New best on \(name): est. 1RM \(now)",
            accessibilityText: "New best on \(name), estimated one-rep max \(now), best before \(before)")
    }
}

public struct PhoneGymWorkout: Equatable, Sendable {
    /// "Gym"; the view sets it in capitals beside the sport's glyph.
    public let sport: String
    /// P2 as built, with "best" first in the note of each set that is a new best.
    public let detail: PhoneWorkoutDetail
    /// One per lift with a new best, in the workout's order.
    public let bests: [PhoneBestBanner]

    /// `workouts`: every workout the phone holds, as `PhoneStoreRead` has them.
    public static func make(_ workout: PhoneWorkoutRead, among workouts: [PhoneWorkoutRead], clock: PhoneClock)
        -> PhoneGymWorkout
    {
        let detail = PhoneWorkoutDetail.make(workout, clock: clock)
        let found = NewBest.all(workout, among: workouts)
        let slots = Set(found.map { best -> UUID in best.occurrenceID })
        let banners = found.map { best -> PhoneBestBanner in
            let planned = workout.summary.exercises.first { item -> Bool in
                item.performedExerciseID == best.performedExerciseID
            }?.exerciseName
            return PhoneBestBanner.make(best, name: DisplayText.exerciseName(best.lift.exerciseKey, planned: planned))
        }
        let exercises = detail.exercises.map { block -> PhoneExerciseBlock in
            var marked = PhoneExerciseBlock(
                performedExerciseID: block.performedExerciseID, header: block.header,
                rows: block.rows.map { row -> PhoneSetLine in marking(row, slots) }, footer: block.footer)
            marked.facts = block.facts
            return marked
        }
        return PhoneGymWorkout(
            sport: ProgressText.sport(.gym),
            detail: PhoneWorkoutDetail(
                workoutID: detail.workoutID, title: detail.title, isFinished: detail.isFinished, chip: detail.chip,
                banners: detail.banners, metrics: detail.metrics, exercises: exercises),
            bests: banners)
    }

    /// The row with "best" first in its note, when its slot holds a new best. A warm-up never does.
    static func marking(_ row: PhoneSetLine, _ slots: Set<UUID>) -> PhoneSetLine {
        guard !row.isWarmup, let slot = row.occurrenceID, slots.contains(slot) else { return row }
        let note = ([GymWorkoutText.best] + (row.note.map { text -> [String] in [text] } ?? [])).joined(separator: " · ")
        return PhoneSetLine(
            label: row.label, value: row.value, note: note, isWarmup: row.isWarmup, isReceived: row.isReceived,
            occurrenceID: row.occurrenceID)
    }
}
