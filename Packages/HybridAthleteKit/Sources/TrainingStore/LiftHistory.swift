import Foundation

// F4-04: an exercise's best working set per workout, and an estimated one-repetition maximum. Pure
// functions of the stored sets. Warm-ups and removed sets are never in them (P4).

/// An estimate from a set that was not a maximum, never a measured one (`docs/research-handover.md` 4.13).
public struct OneRepMaxEstimate: Equatable, Sendable {
    /// The method and its version. A changed calculation gets a new one.
    public static let method = "strength.e1rm_epley.v1"
    /// The repetitions the method is used for. Outside them there is no estimate (P5).
    public static let repRange: ClosedRange<Int64> = 1...12

    /// To 10 g, as it is shown, and in the exercise's own load convention: per dumbbell when the set is.
    public let grams: Int64
    public let method: String
    /// The set it comes from.
    public let weightGrams: Int64
    public let reps: Int64

    /// Epley: weight × (1 + reps / 30), rounded once, to 10 g; a single repetition is the weight lifted. Nil
    /// for bodyweight exercises: what was lifted includes the body's weight, which is not stored.
    public static func make(weightGrams: Int64, reps: Int64, convention: LoadConvention) -> OneRepMaxEstimate? {
        guard convention != .bodyweightPlus, weightGrams > 0, repRange.contains(reps) else { return nil }
        let grams = reps == 1 ? weightGrams : (weightGrams * (30 + reps) + 150) / 300 * 10
        return OneRepMaxEstimate(grams: grams, method: method, weightGrams: weightGrams, reps: reps)
    }
}

/// One exercise on one kind of equipment, counted one way: one history, never added to another (P4).
public struct LiftID: Hashable, Sendable {
    public let exerciseKey: String
    public let equipmentKey: String
    public let loadConvention: LoadConvention
    public let implementCount: Int64
}

/// The exercise in one finished workout.
public struct LiftWorkout: Equatable, Sendable {
    public let workoutID: UUID
    public let startedAtMs: Int64
    /// The best working set: the heaviest, and of equally heavy ones the one with the most repetitions.
    public let weightGrams: Int64
    public let reps: Int64
    /// The highest estimate from any working set of the workout. Nil when no set allows one.
    public let estimate: OneRepMaxEstimate?
}

public struct LiftHistory: Equatable, Sendable {
    public let id: LiftID
    /// The name in the newest workout's plan, if it has one.
    public let name: String?
    /// Oldest first; never empty.
    public let workouts: [LiftWorkout]

    /// Every exercise with a working set in a finished workout, the one with the latest working set first.
    /// `workouts` are newest first, as `PhoneStoreRead` has them.
    public static func all(_ workouts: [PhoneWorkoutRead]) -> [LiftHistory] {
        var order: [LiftID] = []
        var names: [LiftID: String] = [:]
        var found: [LiftID: [LiftWorkout]] = [:]
        var lastSetAtMs: [LiftID: Int64] = [:]
        for workout in workouts where workout.finishedAtMs != nil {
            var inWorkout: [LiftID] = []
            var sets: [LiftID: [SummarySet]] = [:]
            for exercise in workout.summary.exercises where !exercise.sets.isEmpty {
                let performed = workout.exercises.first { item -> Bool in
                    item.performedExerciseID == exercise.performedExerciseID
                }
                guard let performed else { continue }
                let id = LiftID(
                    exerciseKey: exercise.exerciseKey, equipmentKey: performed.equipmentKey,
                    loadConvention: exercise.loadConvention, implementCount: exercise.implementCount)
                if sets[id] == nil { inWorkout.append(id) }
                sets[id, default: []] += exercise.sets
                if let setAtMs = performed.lastWorkingSetAtMs {
                    lastSetAtMs[id] = max(lastSetAtMs[id] ?? setAtMs, setAtMs)
                }
                if names[id] == nil, let name = exercise.exerciseName { names[id] = name }
            }
            for id in inWorkout {
                let working = sets[id] ?? []
                guard let top = bestSet(working) else { continue }
                if found[id] == nil { order.append(id) }
                found[id, default: []].append(LiftWorkout(
                    workoutID: workout.workoutID, startedAtMs: workout.startedAtMs, weightGrams: top.weightGrams,
                    reps: top.reps, estimate: bestEstimate(working, id.loadConvention)))
            }
        }
        // Equal times keep the order above: newest workout first, then the order in the workout.
        let ranked = order.enumerated().sorted { one, other -> Bool in
            let first = lastSetAtMs[one.element] ?? 0
            let second = lastSetAtMs[other.element] ?? 0
            return first == second ? one.offset < other.offset : first > second
        }
        return ranked.map { _, id -> LiftHistory in
            LiftHistory(id: id, name: names[id], workouts: (found[id] ?? []).reversed())
        }
    }

    static func bestSet(_ sets: [SummarySet]) -> SummarySet? {
        sets.max { one, other -> Bool in (one.weightGrams, one.reps) < (other.weightGrams, other.reps) }
    }

    static func bestEstimate(_ sets: [SummarySet], _ convention: LoadConvention) -> OneRepMaxEstimate? {
        sets.compactMap { item -> OneRepMaxEstimate? in
            OneRepMaxEstimate.make(weightGrams: item.weightGrams, reps: item.reps, convention: convention)
        }.max { one, other -> Bool in one.grams < other.grams }
    }
}
