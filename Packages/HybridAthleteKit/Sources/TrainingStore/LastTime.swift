import Foundation
import GRDB

// F3-03: what was done the last time with an exercise, for the watch's suggestion. Read-only. A
// suggestion is never a set and is never stored.

/// The last finished workout's working sets with the same exercise, equipment and load convention:
/// corrected values, removed sets and warm-ups left out, in the order they were done. Never empty.
public struct LastTime: Equatable, Sendable {
    public let sets: [SummarySet]
    /// The progression code of that time (`StrengthVolume.progression`).
    public let progression: String

    public init(sets: [SummarySet], progression: String) {
        self.sets = sets
        self.progression = progression
    }

    /// Set `number` (from 1) of that time, or its last one.
    public func set(_ number: Int) -> SummarySet? {
        sets.indices.contains(number - 1) ? sets[number - 1] : sets.last
    }

    /// The codes allow one step more. An offer only: the weight suggested stays the one lifted.
    public var mayIncrease: Bool { progression == "REVIEW_CANDIDATE_INCREASE" }
}

extension AppDatabase {
    /// For each exercise of `workoutID` that has one, its last time on this watch, by performed
    /// exercise. "Last" is the order of the committed finishes, never the clock.
    public func lastTimes(workoutID: UUID) throws -> [UUID: LastTime] {
        try dbQueue.read { db -> [UUID: LastTime] in
            var found: [UUID: LastTime] = [:]
            for row in try Row.fetchAll(
                db, sql: """
                    SELECT id, exercise_key, equipment_key, load_convention, implement_count
                    FROM performed_exercise WHERE workout_id = ?
                    """,
                arguments: [workoutID.uuidString])
            {
                let lift = LiftKey(
                    exerciseKey: row["exercise_key"], equipmentKey: row["equipment_key"],
                    loadConvention: row["load_convention"], implementCount: row["implement_count"])
                let exerciseID = try uuid(row, "id")
                found[exerciseID] = try Self.lastTime(db, lift, before: workoutID)
            }
            return found
        }
    }

    /// What makes two exercises one history. A load convention as it is stored.
    struct LiftKey {
        let exerciseKey: String
        let equipmentKey: String
        let loadConvention: String
        let implementCount: Int64
    }

    static func lastTime(_ db: Database, _ lift: LiftKey, before workoutID: UUID?) throws -> LastTime? {
        let values: [(any DatabaseValueConvertible)?] = [
            lift.exerciseKey, lift.equipmentKey, lift.loadConvention, lift.implementCount, workoutID?.uuidString ?? "",
        ]
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT e.id, e.workout_id
                FROM performed_exercise e
                JOIN workout w ON w.id = e.workout_id AND w.status = 'finished'
                JOIN operation_outbox f ON f.workout_id = e.workout_id AND f.kind = 'finishWorkout'
                WHERE e.exercise_key = ?
                  AND e.equipment_key = ?
                  AND e.load_convention = ?
                  AND e.implement_count = ?
                  AND e.workout_id <> ?
                  AND EXISTS (SELECT 1 FROM set_occurrence o
                              JOIN set_attempt a ON a.occurrence_id = o.id AND a.status = 'live'
                              WHERE o.performed_exercise_id = e.id AND o.kind = 'working')
                ORDER BY f.sequence DESC, e.position LIMIT 1
                """,
            arguments: StatementArguments(values))
        else { return nil }
        let exerciseID = try uuid(row, "id")
        let whole = try Self.summary(db, workoutID: try uuid(row, "workout_id"))
        guard let exercise = whole.exercises.first(where: { item -> Bool in item.performedExerciseID == exerciseID }),
              !exercise.sets.isEmpty
        else { return nil }
        return LastTime(sets: exercise.sets, progression: exercise.progression)
    }
}
