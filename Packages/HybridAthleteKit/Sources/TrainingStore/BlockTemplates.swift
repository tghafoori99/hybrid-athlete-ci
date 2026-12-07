import Foundation

// F5-01: the gym workouts a block can start from when the library has none that fit: A and B for the
// whole body, C for an optional day. Compound lifts come first, so the last sets are the first to go when
// time is short. Written for this app, without weights, and meant to be edited. They enter the library
// only when a block that uses them is approved.

public enum BlockTemplate: String, CaseIterable, Sendable {
    case gymA = "Gym A"
    case gymB = "Gym B"
    case gymC = "Gym C"

    /// The exercises of the templates that the starter list does not have.
    static let moreExercises: [ExerciseDetails] = [
        ExerciseDetails(
            id: "chest-supported-row", name: "Chest-supported row", bodyArea: .back, equipment: .dumbbells,
            loadConvention: .perDumbbell, loadStepGrams: 2_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90,
            alternatives: ["cable-row", "db-row"]),
    ]

    /// The exercise behind a line of a template.
    public static func exercise(_ id: String) -> ExerciseDetails? {
        (StarterLibrary.exercises + moreExercises).first { item -> Bool in item.id == id }
    }

    private static func line(_ id: String, _ sets: Int64, _ low: Int64, _ high: Int64, rest: Int64) -> WorkoutLine {
        WorkoutLine(exerciseID: id, workingSets: sets, repTargetLow: low, repTargetHigh: high, restSeconds: rest)
    }

    /// About 45 minutes by `GymEstimate`.
    var short: [WorkoutLine] {
        switch self {
        case .gymA:
            return [
                Self.line("db-bench-press", 3, 6, 10, rest: 120), Self.line("chest-supported-row", 3, 8, 12, rest: 90),
                Self.line("leg-press", 2, 6, 10, rest: 105), Self.line("lat-pulldown", 2, 8, 12, rest: 75),
                Self.line("db-lateral-raise", 2, 12, 20, rest: 45), Self.line("cable-crunch", 2, 10, 15, rest: 45),
            ]
        case .gymB:
            return [
                Self.line("romanian-deadlift", 2, 6, 10, rest: 120), Self.line("db-incline-press", 3, 8, 12, rest: 90),
                Self.line("lat-pulldown", 3, 6, 12, rest: 75), Self.line("db-split-squat", 2, 8, 12, rest: 75),
                Self.line("overhead-press", 2, 6, 10, rest: 90), Self.line("db-curl", 2, 10, 15, rest: 45),
            ]
        case .gymC:
            return [
                Self.line("machine-chest-press", 3, 8, 12, rest: 75), Self.line("cable-row", 3, 8, 12, rest: 75),
                Self.line("db-lateral-raise", 2, 12, 20, rest: 45), Self.line("face-pull", 2, 12, 15, rest: 45),
                Self.line("db-curl", 2, 10, 15, rest: 45), Self.line("triceps-pushdown", 2, 10, 15, rest: 45),
                Self.line("cable-crunch", 2, 10, 15, rest: 45),
            ]
        }
    }

    /// At most 60 minutes by `GymEstimate`: more sets, and longer rests for the compound lifts.
    var long: [WorkoutLine] {
        switch self {
        case .gymA:
            return [
                Self.line("db-bench-press", 3, 6, 10, rest: 150), Self.line("chest-supported-row", 3, 8, 12, rest: 120),
                Self.line("leg-press", 2, 6, 10, rest: 150), Self.line("lat-pulldown", 2, 8, 12, rest: 90),
                Self.line("leg-curl", 2, 10, 15, rest: 60), Self.line("db-lateral-raise", 2, 12, 20, rest: 60),
                Self.line("db-curl", 2, 10, 15, rest: 60), Self.line("cable-crunch", 2, 10, 15, rest: 60),
            ]
        case .gymB:
            return [
                Self.line("romanian-deadlift", 2, 6, 10, rest: 150), Self.line("db-incline-press", 3, 8, 12, rest: 120),
                Self.line("lat-pulldown", 3, 6, 12, rest: 90), Self.line("db-split-squat", 2, 8, 12, rest: 90),
                Self.line("overhead-press", 2, 6, 10, rest: 120), Self.line("cable-row", 2, 8, 12, rest: 90),
                Self.line("db-curl", 2, 10, 15, rest: 60), Self.line("db-lateral-raise", 2, 12, 20, rest: 60),
            ]
        case .gymC:
            return [
                Self.line("machine-chest-press", 3, 8, 12, rest: 90), Self.line("cable-row", 3, 8, 12, rest: 90),
                Self.line("cable-fly", 2, 10, 15, rest: 60), Self.line("db-lateral-raise", 3, 12, 20, rest: 60),
                Self.line("face-pull", 2, 12, 15, rest: 60), Self.line("db-curl", 3, 10, 15, rest: 60),
                Self.line("triceps-pushdown", 3, 10, 15, rest: 60), Self.line("cable-crunch", 2, 10, 15, rest: 60),
            ]
        }
    }
}
