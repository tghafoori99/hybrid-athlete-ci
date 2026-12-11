import Foundation

// UI2-3: the best-ever banner of a gym workout (`docs/design/screens-v2.md` section 6, S05). A pure function of the
// stored sets, worked out again each time and never stored. The estimate is Progress's (`strength.e1rm_epley.v1`), and
// a lift is Progress's: one exercise on one kind of equipment, counted one way (P4), never compared with another.
// Warm-ups are never in it, in the workout shown nor in the earlier ones.
//
// What it means (fix round 1, ruling 2), at the level of the workout: for each lift, the banner and "best" go on this
// workout's single highest working set, and only when that set is strictly above the best of every earlier finished
// workout. A lift's first workout never has one. Of equal sets in the workout, the one confirmed first wins (a
// correction keeps a set's place; a set removed and logged again takes its new place). First confirmed is by the
// writer's operation sequence, which only increases, so a watch clock set back cannot reorder two sets; then by slot
// order (fix round 2). The rule is chosen once for all the equal sets (fix round 3): by sequence only when every one
// of them has one, otherwise by confirmation time, so the answer never depends on the order they are looked at in. A workout still open shows
// none (ruling 3). Earlier means another finished workout that started before this one started; a workout that started
// at the same moment is not earlier, either way round.

/// The highest working set of a lift in a finished workout, when it is strictly above the lift's best in every earlier
/// finished workout.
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
    /// highest estimate of the workout, of equal ones the first confirmed. Earlier is a finished workout of `workouts`
    /// that started strictly before this one. None while `workout` is not finished, none for a lift without an earlier
    /// estimate (its first time), none for an equal estimate, and none across equipment, load conventions or implement
    /// counts.
    public static func all(_ workout: PhoneWorkoutRead, among workouts: [PhoneWorkoutRead]) -> [NewBest] {
        guard workout.finishedAtMs != nil else { return [] }
        let confirmed = confirmedSlots(workout)
        var order: [LiftID] = []
        // Per lift, the sets with its highest estimate so far, in the workout's order.
        var tied: [LiftID: [NewBestCandidate]] = [:]
        for (id, performedExerciseID, sets) in lifts(workout) {
            for set in sets {
                guard let estimate = OneRepMaxEstimate.make(
                    weightGrams: set.weightGrams, reps: set.reps, convention: id.loadConvention)
                else { continue }
                let slot = confirmed[set.occurrenceID]
                let candidate = NewBestCandidate(
                    performedExerciseID: performedExerciseID, occurrenceID: set.occurrenceID, estimate: estimate,
                    confirmedSequence: slot?.confirmedSequence, confirmedAtMs: slot?.confirmedAtMs ?? Int64.max)
                if let best = tied[id]?.first, best.estimate.grams > candidate.estimate.grams { continue }
                if let best = tied[id]?.first, best.estimate.grams == candidate.estimate.grams {
                    tied[id]?.append(candidate)
                } else {
                    if tied[id] == nil { order.append(id) }
                    tied[id] = [candidate]
                }
            }
        }
        let earlier = previousBests(before: workout, among: workouts)
        return order.compactMap { id -> NewBest? in
            guard let candidate = NewBestCandidate.firstConfirmed(tied[id] ?? []) else { return nil }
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

    /// Each slot of `workout`, which says when its live set was confirmed, by its ID.
    static func confirmedSlots(_ workout: PhoneWorkoutRead) -> [UUID: PhoneSlot] {
        var confirmed: [UUID: PhoneSlot] = [:]
        for exercise in workout.exercises {
            for slot in exercise.slots { confirmed[slot.occurrenceID] = slot }
        }
        return confirmed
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
    /// The writer's operation sequence that confirmed the set, when the store holds it.
    let confirmedSequence: Int64?
    /// When the set was confirmed; `Int64.max` when that is not known, so it comes after every known one.
    let confirmedAtMs: Int64

    /// Of equal sets, in the workout's order, the one confirmed first. By the writer's sequence when every one of them
    /// has one; otherwise by time for all of them, a set whose time is not known last. Equal in that, the first in the
    /// workout's order. One rule for the whole group, so no three sets can beat each other in a circle.
    static func firstConfirmed(_ tied: [NewBestCandidate]) -> NewBestCandidate? {
        let bySequence = tied.allSatisfy { candidate -> Bool in candidate.confirmedSequence != nil }
        var first: NewBestCandidate?
        for candidate in tied {
            guard let chosen = first else {
                first = candidate
                continue
            }
            let earlier = bySequence
                ? (candidate.confirmedSequence ?? Int64.max) < (chosen.confirmedSequence ?? Int64.max)
                : candidate.confirmedAtMs < chosen.confirmedAtMs
            if earlier { first = candidate }
        }
        return first
    }
}
