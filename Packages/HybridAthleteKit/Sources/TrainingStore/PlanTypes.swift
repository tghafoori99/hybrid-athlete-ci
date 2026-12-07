import Foundation

// F3-02: the phone's exercise library and workouts as plain values. Editing works on the whole
// value (an `ExerciseDetails`, a `WorkoutDetails`), and the store takes or refuses it whole.

extension LoadConvention {
    /// The five conventions an exercise in the library can have (screens v1, P5). `total` is the
    /// convention of plans written before the library; it is kept as it was and never offered.
    public static let libraryChoices: [LoadConvention] = [
        .perDumbbell, .barTotal, .machinePlates, .machineStack, .bodyweightPlus,
    ]

    /// How many implements of the entered weight are lifted: both dumbbells, otherwise one load.
    public var libraryImplementCount: Int64 { self == .perDumbbell ? 2 : 1 }
}

public enum BodyArea: String, Codable, Sendable, CaseIterable {
    case chest, back, shoulders, arms, legs, core
}

/// The kinds of equipment. One exercise on one of them is one history. The raw value is the
/// `equipment_key` of plan and performed rows; `dumbbells` is the key the built-in plans use.
public enum EquipmentKind: String, Codable, Sendable, CaseIterable {
    case dumbbells = "two-dumbbells"
    case barbell = "barbell"
    case curlBar = "curl-bar"
    case smithMachine = "smith-machine"
    case plateMachine = "plate-machine"
    case stackMachine = "stack-machine"
    case cable = "cable"
    case bodyweight = "bodyweight"
    case other = "other"
}

/// What the owner enters for one exercise on one kind of equipment.
public struct ExerciseDetails: Equatable, Sendable, Identifiable {
    /// Stable, chosen by the caller, so saving the same exercise again never makes a second one.
    /// It is the `exercise_key` of every plan and performed row of this exercise.
    public let id: String
    public var name: String
    public var bodyArea: BodyArea
    public var equipment: EquipmentKind
    public var loadConvention: LoadConvention
    /// One Crown step, in grams.
    public var loadStepGrams: Int64
    public var repTargetLow: Int64
    public var repTargetHigh: Int64
    public var restSeconds: Int64
    /// The IDs of the exercises to offer when this one is taken, in order (used by F3-03).
    public var alternatives: [String]

    public init(
        id: String = UUID().uuidString, name: String = "", bodyArea: BodyArea = .chest,
        equipment: EquipmentKind = .dumbbells, loadConvention: LoadConvention = .perDumbbell,
        loadStepGrams: Int64 = 2_000, repTargetLow: Int64 = 8, repTargetHigh: Int64 = 12, restSeconds: Int64 = 120,
        alternatives: [String] = []
    ) {
        self.id = id
        self.name = name
        self.bodyArea = bodyArea
        self.equipment = equipment
        self.loadConvention = loadConvention
        self.loadStepGrams = loadStepGrams
        self.repTargetLow = repTargetLow
        self.repTargetHigh = repTargetHigh
        self.restSeconds = restSeconds
        self.alternatives = alternatives
    }

    /// Input limits, repeated as CHECKs in the schema.
    public static let stepGramsRange: ClosedRange<Int64> = 100...50_000
    public static let restRange: ClosedRange<Int64> = 15...600
    static let maximumIDBytes = 64

    /// The exercise as it would be stored, or the short reason it cannot be.
    func validated() throws -> ExerciseDetails {
        // In bytes: the ID travels twice in the message that starts a workout.
        guard (1...Self.maximumIDBytes).contains(id.utf8.count) else { throw StoreError.invalid("Unknown exercise.") }
        var checked = self
        checked.name = try PlanInput.name(name)
        guard LoadConvention.libraryChoices.contains(loadConvention) else {
            throw StoreError.invalid("Choose how the load is counted.")
        }
        guard Self.stepGramsRange.contains(loadStepGrams) else { throw StoreError.invalid("Step must be 0.1 to 50 kg.") }
        try PlanInput.check(repLow: repTargetLow, repHigh: repTargetHigh, restSeconds: restSeconds)
        guard !alternatives.contains(id), Set(alternatives).count == alternatives.count else {
            throw StoreError.invalid("List each alternative once.")
        }
        return checked
    }
}

/// One exercise of a workout: its sets, rep range and rest there.
public struct WorkoutLine: Equatable, Sendable, Identifiable {
    public let exerciseID: String
    public var warmupSets: Int64
    public var workingSets: Int64
    public var repTargetLow: Int64
    public var repTargetHigh: Int64
    public var restSeconds: Int64

    public var id: String { exerciseID }

    public init(
        exerciseID: String, warmupSets: Int64 = 0, workingSets: Int64 = 3, repTargetLow: Int64, repTargetHigh: Int64,
        restSeconds: Int64
    ) {
        self.exerciseID = exerciseID
        self.warmupSets = warmupSets
        self.workingSets = workingSets
        self.repTargetLow = repTargetLow
        self.repTargetHigh = repTargetHigh
        self.restSeconds = restSeconds
    }

    /// Three sets with the exercise's own reps and rest.
    public init(_ exercise: ExerciseDetails) {
        self.init(
            exerciseID: exercise.id, repTargetLow: exercise.repTargetLow, repTargetHigh: exercise.repTargetHigh,
            restSeconds: exercise.restSeconds)
    }

    public static let warmupRange: ClosedRange<Int64> = 0...5
    public static let setsRange: ClosedRange<Int64> = 1...20
}

/// What the owner enters for one workout. Saved whole, so adding, removing, reordering and changing
/// its exercises are one kind of edit.
public struct WorkoutDetails: Equatable, Sendable, Identifiable {
    /// Stable, chosen by the caller. Every version of the workout belongs to it.
    public let id: UUID
    public var name: String
    /// In order, each exercise at most once.
    public var lines: [WorkoutLine]

    public init(id: UUID = UUID(), name: String = "", lines: [WorkoutLine] = []) {
        self.id = id
        self.name = name
        self.lines = lines
    }

    /// The size of the message its start travels in is checked besides (`StartBudget`).
    public static let maximumExercises = 15
    public static let maximumSets: Int64 = 80

    func validated() throws -> WorkoutDetails {
        var checked = self
        checked.name = try PlanInput.name(name)
        guard lines.count <= Self.maximumExercises else {
            throw StoreError.invalid("At most \(Self.maximumExercises) exercises.")
        }
        guard Set(lines.map(\.exerciseID)).count == lines.count else {
            throw StoreError.invalid("Each exercise once per workout.")
        }
        var sets: Int64 = 0
        for line in lines {
            guard WorkoutLine.setsRange.contains(line.workingSets) else { throw StoreError.invalid("Sets must be 1 to 20.") }
            guard WorkoutLine.warmupRange.contains(line.warmupSets) else { throw StoreError.invalid("Warm-ups must be 0 to 5.") }
            try PlanInput.check(repLow: line.repTargetLow, repHigh: line.repTargetHigh, restSeconds: line.restSeconds)
            sets += line.workingSets + line.warmupSets
        }
        guard sets <= Self.maximumSets else { throw StoreError.invalid("At most \(Self.maximumSets) sets in a workout.") }
        return checked
    }
}

enum PlanInput {
    static let maximumNameLength = 60

    static func name(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.invalid("Give it a name.") }
        // Counted as SQLite counts characters.
        guard trimmed.unicodeScalars.count <= maximumNameLength else { throw StoreError.invalid("Use a shorter name.") }
        return trimmed
    }

    static func check(repLow: Int64, repHigh: Int64, restSeconds: Int64) throws {
        guard repLow <= repHigh else { throw StoreError.invalid("Put the lower reps first.") }
        guard SetValues.repsRange.contains(repLow), SetValues.repsRange.contains(repHigh) else {
            throw StoreError.invalid("Reps must be 1 to 100.")
        }
        guard ExerciseDetails.restRange.contains(restSeconds) else { throw StoreError.invalid("Rest must be 0:15 to 10:00.") }
    }
}

// MARK: What the phone's Plan tab reads

/// The owner confirmed this exercise at this gym, on that date.
public struct GymConfirmation: Equatable, Sendable {
    public let gymID: UUID
    public let confirmedAtMs: Int64
}

public struct LibraryExercise: Equatable, Sendable, Identifiable {
    public let details: ExerciseDetails
    public let isArchived: Bool
    /// In a workout now or before: it can be archived, never deleted.
    public let isUsed: Bool
    /// A started workout had it: its equipment and the way its load is counted stay as they are.
    public let hasHistory: Bool
    /// Only what was confirmed. A gym that is not here was not checked.
    public let confirmations: [GymConfirmation]

    public var id: String { details.id }
}

public struct Gym: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
}

public struct LibraryWorkout: Equatable, Sendable, Identifiable {
    public let details: WorkoutDetails
    public let isArchived: Bool

    public var id: UUID { details.id }
}

/// Everything the Plan tab shows, read in one transaction.
public struct PlanLibrary: Equatable, Sendable {
    /// By name. Archived ones included and marked.
    public let exercises: [LibraryExercise]
    public let gyms: [Gym]
    /// In the order they were added. Archived ones included and marked.
    public let workouts: [LibraryWorkout]
    /// The current plan's revision, and the one the watch acknowledged; 0 for none.
    public let revision: Int64
    public let acknowledgedRevision: Int64

    /// Changes the watch on the wrist now has not said it holds.
    public var waitingChanges: Int64 { max(0, revision - acknowledgedRevision) }

    public func exercise(_ id: String) -> LibraryExercise? {
        exercises.first { item -> Bool in item.id == id }
    }
}
