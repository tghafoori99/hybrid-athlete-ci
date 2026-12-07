import Foundation
import GRDB

// F3-02: a set with no added weight (0 grams) exists only for an exercise counted as bodyweight plus
// load: a plain pull-up is the same exercise, and the same history, as one with a belt. The schema
// repeats the rule as triggers (`createPlanLibrarySchema`).

extension AppDatabase {
    /// False only for no added weight on a slot whose exercise is counted another way. A slot that
    /// is not here yet is not judged: the operation waits for it and is decided again.
    static func loadIsAllowed(_ db: Database, _ values: SetValues, occurrenceID: UUID) throws -> Bool {
        guard values.weightGrams == 0 else { return true }
        let convention = try String.fetchOne(
            db, sql: """
                SELECT e.load_convention FROM set_occurrence o
                JOIN performed_exercise e ON e.id = o.performed_exercise_id
                WHERE o.id = ?
                """,
            arguments: [occurrenceID.uuidString])
        return convention == nil || convention == LoadConvention.bodyweightPlus.rawValue
    }

    static func requireLoad(_ db: Database, _ values: SetValues, occurrenceID: UUID) throws {
        guard try loadIsAllowed(db, values, occurrenceID: occurrenceID) else {
            throw StoreError.invalid("weight, reps or RIR is out of range")
        }
    }
}
