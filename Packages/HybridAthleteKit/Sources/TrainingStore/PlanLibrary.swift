import Foundation
import GRDB

// F3-02: the phone's commands on its exercise library and workouts, and the Plan tab's read. The
// phone is the only writer of the plan. Every command is one transaction: the edit, the new plan
// version of each workout it changes, and the plan to send to the watch commit together or not at
// all. The caller chooses the IDs, so a command that is repeated changes nothing.

extension AppDatabase {
    func requirePhone() throws {
        guard identity.role == .phone else { throw StoreError.invalid("only the phone edits the plan") }
    }

    /// One edit that may change the plan: after `body`, the plan to send follows (`PlanPublishing`). `nowMs` is
    /// read only then, so `body` can take the time itself.
    func editPlan(_ operation: String, nowMs: @autoclosure () -> Int64, _ body: (Database) throws -> Void) throws {
        try requirePhone()
        let me = identity
        try transaction(operation) { db -> Void in
            try body(db)
            try PlanPublishing.publish(db, me, nowMs: nowMs())
        }
    }

    // MARK: Exercises

    /// Adds the exercise, or changes the one with its ID. A rename reaches later workouts only: a
    /// started workout keeps the name in its plan version.
    public func saveExercise(_ details: ExerciseDetails, nowMs: Int64 = WallClock.nowMs()) throws {
        let checked = try details.validated()
        try editPlan("saveExercise", nowMs: nowMs) { db -> Void in
            var isArchived = false
            if let stored = try Row.fetchOne(
                db, sql: "SELECT equipment_key, load_convention, archived_at_ms FROM library_exercise WHERE id = ?",
                arguments: [checked.id])
            {
                let equipment: String = stored["equipment_key"]
                let convention: String = stored["load_convention"]
                let archivedAtMs: Int64? = stored["archived_at_ms"]
                isArchived = archivedAtMs != nil
                let changed = equipment != checked.equipment.rawValue || convention != checked.loadConvention.rawValue
                if changed, try LibraryRecords.hasHistory(db, checked.id) {
                    throw StoreError.invalid("It has history. Add a new exercise for other equipment.")
                }
            }
            if !isArchived, try LibraryRecords.activeTwin(db, of: checked) != nil {
                throw StoreError.invalid("Already in your list.")
            }
            try LibraryRecords.write(db, checked)
            try LibraryRecords.writeAlternatives(db, checked.id, checked.alternatives)
        }
    }

    /// Takes the exercise out of the pickers, or puts it back. Workouts that have it keep it, and
    /// its history stays.
    public func setExerciseArchived(_ id: String, _ archived: Bool, nowMs: Int64 = WallClock.nowMs()) throws {
        try editPlan("setExerciseArchived", nowMs: nowMs) { db -> Void in
            guard let stored = try LibraryRecords.details(db, id) else { throw StoreError.invalid("Unknown exercise.") }
            if !archived, try LibraryRecords.activeTwin(db, of: stored) != nil {
                throw StoreError.invalid("Already in your list.")
            }
            let archivedAtMs: Int64? = archived ? nowMs : nil
            let values: [(any DatabaseValueConvertible)?] = [archivedAtMs, id]
            try db.execute(
                sql: "UPDATE library_exercise SET archived_at_ms = ? WHERE id = ?", arguments: StatementArguments(values))
        }
    }

    /// Deletes an exercise no workout ever had. One that was used is refused; it can be archived.
    public func deleteExercise(_ id: String, nowMs: Int64 = WallClock.nowMs()) throws {
        try editPlan("deleteExercise", nowMs: nowMs) { db -> Void in
            if try LibraryRecords.isUsed(db, id) {
                throw StoreError.invalid("Used by a workout. Archive it instead.")
            }
            try db.execute(
                sql: "DELETE FROM library_alternative WHERE exercise_id = ? OR alternative_id = ?", arguments: [id, id])
            try db.execute(sql: "DELETE FROM gym_exercise WHERE exercise_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM library_exercise WHERE id = ?", arguments: [id])
        }
    }

    // MARK: Gyms. They are the phone's own notes and no part of the plan the watch gets.

    /// Adds the gym, or renames the one with its ID.
    public func saveGym(id: UUID, name: String) throws {
        try requirePhone()
        let checked = try PlanInput.name(name)
        let me = identity
        try transaction("saveGym") { db -> Void in
            try db.execute(
                sql: """
                    INSERT INTO gym (id, name) VALUES (?, ?)
                    ON CONFLICT (id) DO UPDATE SET name = excluded.name
                    """,
                arguments: [id.uuidString, checked])
            try PlanPublishing.publish(db, me, nowMs: WallClock.nowMs())
        }
    }

    /// Removes the gym and what was confirmed there. No workout refers to a gym.
    public func deleteGym(id: UUID) throws {
        try requirePhone()
        let me = identity
        try transaction("deleteGym") { db -> Void in
            try db.execute(sql: "DELETE FROM gym_exercise WHERE gym_id = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM gym WHERE id = ?", arguments: [id.uuidString])
            try PlanPublishing.publish(db, me, nowMs: WallClock.nowMs())
        }
    }

    /// Records that the owner confirmed the exercise at the gym on that date, or nil: not checked.
    public func setConfirmed(gymID: UUID, exerciseID: String, atMs: Int64?) throws {
        try requirePhone()
        let me = identity
        try transaction("setConfirmed") { db -> Void in
            let known = try Bool.fetchOne(
                db, sql: """
                    SELECT EXISTS (SELECT 1 FROM gym WHERE id = ?)
                       AND EXISTS (SELECT 1 FROM library_exercise WHERE id = ?)
                    """,
                arguments: [gymID.uuidString, exerciseID]) ?? false
            guard known else { throw StoreError.invalid("Unknown gym or exercise.") }
            if let atMs {
                try db.execute(
                    sql: """
                        INSERT INTO gym_exercise (gym_id, exercise_id, confirmed_at_ms) VALUES (?, ?, ?)
                        ON CONFLICT (gym_id, exercise_id) DO UPDATE SET confirmed_at_ms = excluded.confirmed_at_ms
                        """,
                    arguments: [gymID.uuidString, exerciseID, atMs])
            } else {
                try db.execute(
                    sql: "DELETE FROM gym_exercise WHERE gym_id = ? AND exercise_id = ?",
                    arguments: [gymID.uuidString, exerciseID])
            }
            // F3-03: what is confirmed orders the watch's alternatives.
            try PlanPublishing.publish(db, me, nowMs: WallClock.nowMs())
        }
    }

    // MARK: Workouts

    /// Adds the workout, or replaces the content of the one with its ID. The change is a new plan
    /// version: a workout in progress and every finished one keep the version they started from.
    public func saveWorkout(_ details: WorkoutDetails, nowMs: Int64 = WallClock.nowMs()) throws {
        let checked = try details.validated()
        try editPlan("saveWorkout", nowMs: nowMs) { db -> Void in
            let before = try String.fetchAll(
                db, sql: "SELECT exercise_id FROM library_workout_exercise WHERE workout_id = ?",
                arguments: [checked.id.uuidString])
            for line in checked.lines where !before.contains(line.exerciseID) {
                let offered = try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM library_exercise WHERE id = ? AND archived_at_ms IS NULL)",
                    arguments: [line.exerciseID]) ?? false
                guard offered else { throw StoreError.invalid("Pick an exercise from your list.") }
            }
            try LibraryRecords.write(db, checked)
        }
    }

    /// Takes the workout off the watch and out of the list, or puts it back. Its history stays.
    public func setWorkoutArchived(_ id: UUID, _ archived: Bool, nowMs: Int64 = WallClock.nowMs()) throws {
        try editPlan("setWorkoutArchived", nowMs: nowMs) { db -> Void in
            let archivedAtMs: Int64? = archived ? nowMs : nil
            let values: [(any DatabaseValueConvertible)?] = [archivedAtMs, id.uuidString]
            try db.execute(
                sql: "UPDATE library_workout SET archived_at_ms = ? WHERE id = ?", arguments: StatementArguments(values))
            guard db.changesCount == 1 else { throw StoreError.invalid("Unknown workout.") }
        }
    }

    // MARK: The starter list

    /// Adds the starter exercises that are not in the list yet.
    public func addStarterExercises(nowMs: Int64 = WallClock.nowMs()) throws {
        try editPlan("addStarterExercises", nowMs: nowMs) { db -> Void in
            _ = try LibraryRecords.addStarters(db)
        }
    }

    /// Adds one of the built-in workouts, with the starter exercises, to edit from there. Adding it
    /// again changes nothing but brings it back if it was archived.
    public func addStarterWorkout(_ id: UUID, nowMs: Int64 = WallClock.nowMs()) throws {
        guard let starter = StarterLibrary.workouts.first(where: { item -> Bool in item.id == id }) else {
            throw StoreError.invalid("Unknown workout.")
        }
        try editPlan("addStarterWorkout", nowMs: nowMs) { db -> Void in
            let stored = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM library_workout WHERE id = ?)", arguments: [id.uuidString]) ?? false
            if stored {
                try db.execute(
                    sql: "UPDATE library_workout SET archived_at_ms = NULL WHERE id = ?", arguments: [id.uuidString])
                return
            }
            let ids = try LibraryRecords.addStarters(db)
            let lines = starter.lines.map { line -> WorkoutLine in
                WorkoutLine(
                    exerciseID: ids[line.exerciseID] ?? line.exerciseID, warmupSets: line.warmupSets,
                    workingSets: line.workingSets, repTargetLow: line.repTargetLow, repTargetHigh: line.repTargetHigh,
                    restSeconds: line.restSeconds)
            }
            let workout = try WorkoutDetails(id: id, name: starter.name, lines: lines).validated()
            try LibraryRecords.write(db, workout)
        }
    }

    // MARK: The Plan tab's read

    public func planLibrary() throws -> PlanLibrary {
        try dbQueue.read { db -> PlanLibrary in
            let gyms = try Row.fetchAll(db, sql: "SELECT id, name FROM gym ORDER BY rowid").map { row -> Gym in
                let name: String = row["name"]
                return Gym(id: try uuid(row, "id"), name: name)
            }
            var exercises: [LibraryExercise] = []
            for row in try Row.fetchAll(db, sql: "SELECT * FROM library_exercise ORDER BY name COLLATE NOCASE, id") {
                let details = try LibraryRecords.details(db, row: row)
                let archivedAtMs: Int64? = row["archived_at_ms"]
                let confirmations = try Row.fetchAll(
                    db, sql: "SELECT gym_id, confirmed_at_ms FROM gym_exercise WHERE exercise_id = ? ORDER BY gym_id",
                    arguments: [details.id]
                ).map { confirmed -> GymConfirmation in
                    let at: Int64 = confirmed["confirmed_at_ms"]
                    return GymConfirmation(gymID: try uuid(confirmed, "gym_id"), confirmedAtMs: at)
                }
                exercises.append(LibraryExercise(
                    details: details, isArchived: archivedAtMs != nil, isUsed: try LibraryRecords.isUsed(db, details.id),
                    hasHistory: try LibraryRecords.hasHistory(db, details.id), confirmations: confirmations))
            }
            var workouts: [LibraryWorkout] = []
            for row in try Row.fetchAll(db, sql: "SELECT id, name, archived_at_ms FROM library_workout ORDER BY position") {
                let id = try uuid(row, "id")
                let name: String = row["name"]
                let archivedAtMs: Int64? = row["archived_at_ms"]
                workouts.append(LibraryWorkout(
                    details: WorkoutDetails(id: id, name: name, lines: try LibraryRecords.lines(db, id)),
                    isArchived: archivedAtMs != nil))
            }
            let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM plan_outgoing WHERE id = 1") ?? 0
            let acknowledged = try Int64.fetchOne(db, sql: "SELECT revision FROM plan_watch WHERE id = 1") ?? 0
            return PlanLibrary(
                exercises: exercises, gyms: gyms, workouts: workouts, revision: revision, acknowledgedRevision: acknowledged)
        }
    }
}

/// The library's rows, inside a transaction the caller holds.
enum LibraryRecords {
    /// In a workout, now or in any version of one, or in a workout that was started. The exercises of
    /// the watch's built-in workouts always count: one may have been started out of reach.
    static func isUsed(_ db: Database, _ id: String) throws -> Bool {
        if StarterLibrary.builtInExerciseIDs.contains(id) { return true }
        return try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM planned_exercise WHERE exercise_key = ?)
                    OR EXISTS (SELECT 1 FROM performed_exercise WHERE exercise_key = ?)
                    OR EXISTS (SELECT 1 FROM library_workout_exercise WHERE exercise_id = ?)
                """,
            arguments: [id, id, id]) ?? false
    }

    static func hasHistory(_ db: Database, _ id: String) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM performed_exercise WHERE exercise_key = ?)", arguments: [id]) ?? false
    }

    /// Another exercise in the pickers with the same name on the same equipment: the two would
    /// split one history.
    static func activeTwin(_ db: Database, of details: ExerciseDetails) throws -> String? {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT id, name FROM library_exercise
                WHERE equipment_key = ? AND id <> ? AND archived_at_ms IS NULL
                """,
            arguments: [details.equipment.rawValue, details.id])
        for row in rows {
            let id: String = row["id"]
            let name: String = row["name"]
            if name.lowercased() == details.name.lowercased() { return id }
        }
        return nil
    }

    static func details(_ db: Database, _ id: String) throws -> ExerciseDetails? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM library_exercise WHERE id = ?", arguments: [id]) else {
            return nil
        }
        return try details(db, row: row)
    }

    static func details(_ db: Database, row: Row) throws -> ExerciseDetails {
        let id: String = row["id"]
        let name: String = row["name"]
        let areaText: String = row["body_area"]
        let equipmentText: String = row["equipment_key"]
        let conventionText: String = row["load_convention"]
        let step: Int64 = row["load_step_grams"]
        let low: Int64 = row["rep_target_low"]
        let high: Int64 = row["rep_target_high"]
        let rest: Int64 = row["rest_seconds"]
        guard let area = BodyArea(rawValue: areaText), let equipment = EquipmentKind(rawValue: equipmentText),
              let convention = LoadConvention(rawValue: conventionText)
        else { throw StoreError.corruptRecord("library_exercise") }
        let alternatives = try String.fetchAll(
            db, sql: "SELECT alternative_id FROM library_alternative WHERE exercise_id = ? ORDER BY position",
            arguments: [id])
        return ExerciseDetails(
            id: id, name: name, bodyArea: area, equipment: equipment, loadConvention: convention, loadStepGrams: step,
            repTargetLow: low, repTargetHigh: high, restSeconds: rest, alternatives: alternatives)
    }

    static func lines(_ db: Database, _ workoutID: UUID) throws -> [WorkoutLine] {
        try Row.fetchAll(
            db, sql: """
                SELECT exercise_id, warmup_sets, working_sets, rep_target_low, rep_target_high, rest_seconds
                FROM library_workout_exercise WHERE workout_id = ? ORDER BY position
                """,
            arguments: [workoutID.uuidString]
        ).map { row -> WorkoutLine in
            let exerciseID: String = row["exercise_id"]
            let warmups: Int64 = row["warmup_sets"]
            let sets: Int64 = row["working_sets"]
            let low: Int64 = row["rep_target_low"]
            let high: Int64 = row["rep_target_high"]
            let rest: Int64 = row["rest_seconds"]
            return WorkoutLine(
                exerciseID: exerciseID, warmupSets: warmups, workingSets: sets, repTargetLow: low, repTargetHigh: high,
                restSeconds: rest)
        }
    }

    /// Adds the exercise or changes its row. Whether it is archived stays as it is.
    static func write(_ db: Database, _ details: ExerciseDetails) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            details.id, details.name, details.bodyArea.rawValue, details.equipment.rawValue,
            details.loadConvention.rawValue, details.loadStepGrams, details.repTargetLow, details.repTargetHigh,
            details.restSeconds,
        ]
        try db.execute(
            sql: """
                INSERT INTO library_exercise (id, name, body_area, equipment_key, load_convention, load_step_grams,
                    rep_target_low, rep_target_high, rest_seconds)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET name = excluded.name, body_area = excluded.body_area,
                    equipment_key = excluded.equipment_key, load_convention = excluded.load_convention,
                    load_step_grams = excluded.load_step_grams, rep_target_low = excluded.rep_target_low,
                    rep_target_high = excluded.rep_target_high, rest_seconds = excluded.rest_seconds
                """,
            arguments: StatementArguments(values))
    }

    static func writeAlternatives(_ db: Database, _ id: String, _ alternatives: [String]) throws {
        try db.execute(sql: "DELETE FROM library_alternative WHERE exercise_id = ?", arguments: [id])
        for (index, alternative) in alternatives.enumerated() {
            let known = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM library_exercise WHERE id = ?)", arguments: [alternative]) ?? false
            guard known else { throw StoreError.invalid("Pick alternatives from your list.") }
            try db.execute(
                sql: "INSERT INTO library_alternative (exercise_id, position, alternative_id) VALUES (?, ?, ?)",
                arguments: [id, index + 1, alternative])
        }
    }

    static func write(_ db: Database, _ workout: WorkoutDetails) throws {
        try db.execute(
            sql: """
                INSERT INTO library_workout (id, name, position)
                VALUES (?, ?, (SELECT COALESCE(MAX(position), 0) + 1 FROM library_workout))
                ON CONFLICT (id) DO UPDATE SET name = excluded.name
                """,
            arguments: [workout.id.uuidString, workout.name])
        try db.execute(
            sql: "DELETE FROM library_workout_exercise WHERE workout_id = ?", arguments: [workout.id.uuidString])
        for (index, line) in workout.lines.enumerated() {
            let values: [(any DatabaseValueConvertible)?] = [
                workout.id.uuidString, index + 1, line.exerciseID, line.warmupSets, line.workingSets, line.repTargetLow,
                line.repTargetHigh, line.restSeconds,
            ]
            try db.execute(
                sql: """
                    INSERT INTO library_workout_exercise (workout_id, position, exercise_id, warmup_sets, working_sets,
                        rep_target_low, rep_target_high, rest_seconds)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: StatementArguments(values))
        }
    }

    /// Adds every starter exercise that is missing. Returns, for each starter ID, the exercise in
    /// the list that stands for it: itself, or the owner's own with the same name and equipment.
    static func addStarters(_ db: Database) throws -> [String: String] {
        var ids: [String: String] = [:]
        var added: [ExerciseDetails] = []
        for starter in StarterLibrary.exercises {
            if let twin = try activeTwin(db, of: starter) {
                ids[starter.id] = twin
                continue
            }
            ids[starter.id] = starter.id
            if try details(db, starter.id) == nil {
                try write(db, starter)
                added.append(starter)
            }
        }
        for starter in added {
            var alternatives: [String] = []
            for alternative in starter.alternatives {
                if let id = ids[alternative], id != starter.id, !alternatives.contains(id) { alternatives.append(id) }
            }
            try writeAlternatives(db, starter.id, alternatives)
        }
        return ids
    }
}
