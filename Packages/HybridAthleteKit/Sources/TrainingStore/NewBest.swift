import Foundation

// UI2-3: the best-ever banner of a gym workout (`docs/design/screens-v2.md` section 6, S05). A pure function of the
// stored sets, worked out again each time and never stored. The estimate is Progress's (`strength.e1rm_epley.v1`), and
// a lift is Progress's: one exercise on one kind of equipment, counted one way (P4), never compared with another.
// Warm-ups are never in it, in the workout shown nor in the earlier ones.

/// A working set whose estimated 1RM is strictly above every estimate of its lift in the earlier finished workouts.
public struct NewBest: Equatable, Sendable {
    public let lift: LiftID
    /// The exercise the set was logged on, in the workout shown.
    public let performedExerciseID: UUID
    /// The set's slot.
    public let occurrenceID: UUID
    public let estimate: OneRepMaxEstimate
    /// The best estimate of the lift before this workout.
    public let previous: OneRepMaxEstimate

    /// Per lift of `workout`, in the workout's order, its best set when that set beats the lift's earlier best: the
    /// highest estimate of the workout, the first of equal ones. Earlier is a finished workout of `workouts` that
    /// started before this one. None for a lift without an earlier estimate (its first time), for an equal estimate,
    /// and none across equipment, load conventions or implement counts.
    public static func all(_ workout: PhoneWorkoutRead, among workouts: [PhoneWorkoutRead]) -> [NewBest] {
        var order: [LiftID] = []
        var candidates: [LiftID: NewBestCandidate] = [:]
        for (id, performedExerciseID, sets) in lifts(workout) {
            for set in sets {
                guard let estimate = OneRepMaxEstimate.make(
                    weightGrams: set.weightGrams, reps: set.reps, convention: id.loadConvention)
                else { continue }
                if let best = candidates[id], best.estimate.grams >= estimate.grams { continue }
                if candidates[id] == nil { order.append(id) }
                candidates[id] = NewBestCandidate(
                    performedExerciseID: performedExerciseID, occurrenceID: set.occurrenceID, estimate: estimate)
            }
        }
        let earlier = previousBests(before: workout, among: workouts)
        return order.compactMap { id -> NewBest? in
            guard let candidate = candidates[id] else { return nil }
            guard let previous = earlier[id] else { return nil }
            guard candidate.estimate.grams > previous.grams else { return nil }
            return NewBest(
                lift: id, performedExerciseID: candidate.performedExerciseID, occurrenceID: candidate.occurrenceID,
                estimate: candidate.estimate, previous: previous)
        }
    }

    /// The set on this slot of `workout` is a new best.
    public static func isNewBest(_ occurrenceID: UUID, in workout: PhoneWorkoutRead, among workouts: [PhoneWorkoutRead])
        -> Bool
    {
        all(workout, among: workouts).contains { best -> Bool in best.occurrenceID == occurrenceID }
    }

    /// The best estimate of each lift over the finished workouts that started before `workout`.
    static func previousBests(before workout: PhoneWorkoutRead, among workouts: [PhoneWorkoutRead])
        -> [LiftID: OneRepMaxEstimate]
    {
        var bests: [LiftID: OneRepMaxEstimate] = [:]
        for other in workouts where other.finishedAtMs != nil && other.startedAtMs < workout.startedAtMs {
            guard other.workoutID != workout.workoutID else { continue }
            for (id, _, sets) in lifts(other) {
                for set in sets {
                    guard let estimate = OneRepMaxEstimate.make(
                        weightGrams: set.weightGrams, reps: set.reps, convention: id.loadConvention)
                    else { continue }
                    if let best = bests[id], best.grams >= estimate.grams { continue }
                    bests[id] = estimate
                }
            }
        }
        return bests
    }

    /// Each exercise of a workout as its lift, with its working sets only, in the workout's order.
    static func lifts(_ workout: PhoneWorkoutRead) -> [(LiftID, UUID, [SummarySet])] {
        workout.summary.exercises.compactMap { exercise -> (LiftID, UUID, [SummarySet])? in
            let performed = workout.exercises.first { item -> Bool in
                item.performedExerciseID == exercise.performedExerciseID
            }
            guard let performed else { return nil }
            let id = LiftID(
                exerciseKey: exercise.exerciseKey, equipmentKey: performed.equipmentKey,
                loadConvention: exercise.loadConvention, implementCount: exercise.implementCount)
            return (id, exercise.performedExerciseID, exercise.sets)
        }
    }
}

/// The best set of a lift in the workout shown, so far.
struct NewBestCandidate: Equatable, Sendable {
    let performedExerciseID: UUID
    let occurrenceID: UUID
    let estimate: OneRepMaxEstimate
}
