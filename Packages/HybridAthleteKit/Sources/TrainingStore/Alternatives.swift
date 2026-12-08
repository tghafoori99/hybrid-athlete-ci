import Foundation
import GRDB

// F3-03: the alternatives of the plan's exercises, on their way to the watch. They travel in the
// plan snapshot as one more, optional field: a watch of an older build ignores it, and a plan
// without alternatives has the same bytes as before. The plan's versions do not contain them.

/// One exercise of the plan and what to offer instead, in order.
struct SnapshotAlternatives: Codable, Equatable, Sendable {
    let exerciseID: String
    let options: [SwapOption]

    var isValid: Bool {
        options.allSatisfy { option -> Bool in
            guard option.id != exerciseID, let equipment = EquipmentKind(rawValue: option.equipmentKey) else { return false }
            let details = ExerciseDetails(
                id: option.id, name: option.name, equipment: equipment, loadConvention: option.loadConvention,
                loadStepGrams: option.loadStepGrams, repTargetLow: option.repTargetLow, repTargetHigh: option.repTargetHigh,
                restSeconds: option.restSeconds)
            return (try? details.validated()) == details
        }
    }
}

extension PlanPublishing {
    /// What the library lists for the exercises of `workouts`: first the ones confirmed at the gym
    /// in use, then those not checked there, each in the owner's order; archived ones are left out.
    /// The gym in use is known only while there is exactly one. Nil when nothing is listed.
    static func alternatives(_ db: Database, for workouts: [SnapshotWorkout]) throws -> [SnapshotAlternatives]? {
        let ids = Set(workouts.flatMap { item -> [String] in
            item.plan.exercises.map { row -> String in row.exerciseKey }
        }).sorted()
        let found = try alternatives(db, of: ids)
        return found.isEmpty ? nil : found
    }

    /// The same for any exercises of the library (F5-03).
    static func alternatives(_ db: Database, of ids: [String]) throws -> [SnapshotAlternatives] {
        var found: [SnapshotAlternatives] = []
        for id in ids {
            let options = try Row.fetchAll(
                db, sql: """
                    SELECT e.id, e.name, e.equipment_key, e.load_convention, e.load_step_grams, e.rep_target_low,
                           e.rep_target_high, e.rest_seconds,
                           (SELECT COUNT(*) FROM gym) = 1
                             AND EXISTS (SELECT 1 FROM gym_exercise g WHERE g.exercise_id = e.id) AS is_checked
                    FROM library_alternative a JOIN library_exercise e ON e.id = a.alternative_id
                    WHERE a.exercise_id = ? AND e.archived_at_ms IS NULL
                    ORDER BY is_checked DESC, a.position
                    """,
                arguments: [id]
            ).map { row -> SwapOption in
                let conventionText: String = row["load_convention"]
                guard let convention = LoadConvention(rawValue: conventionText) else {
                    throw StoreError.corruptRecord("library_exercise.load_convention")
                }
                let optionID: String = row["id"]
                let name: String = row["name"]
                let equipment: String = row["equipment_key"]
                let step: Int64 = row["load_step_grams"]
                let low: Int64 = row["rep_target_low"]
                let high: Int64 = row["rep_target_high"]
                let rest: Int64 = row["rest_seconds"]
                let isChecked: Bool = row["is_checked"]
                return SwapOption(
                    id: optionID, name: name, equipmentKey: equipment, loadConvention: convention, loadStepGrams: step,
                    repTargetLow: low, repTargetHigh: high, restSeconds: rest, isChecked: isChecked)
            }
            if !options.isEmpty { found.append(SnapshotAlternatives(exerciseID: id, options: options)) }
        }
        return found
    }
}

/// One row of the watch's list: an exercise to do instead, and its last time on this watch.
public struct SwapChoice: Equatable, Sendable {
    public let option: SwapOption
    public let lastTime: LastTime?
}

extension AppDatabase {
    /// The phone, once per connection: a plan published before this build has no alternatives yet.
    public func addAlternativesToPlan(nowMs: Int64 = WallClock.nowMs()) throws {
        guard identity.role == .phone else { return }
        let lacks = try dbQueue.read { db -> Bool in
            guard let plan = try PlanPublishing.current(db), plan.alternatives == nil else { return false }
            return try PlanPublishing.alternatives(db, for: plan.workouts) != nil
        }
        if lacks { try editPlan("addAlternativesToPlan", nowMs: nowMs) { _ -> Void in } }
    }

    /// The watch: keeps the alternatives of the plan it holds. True when they changed. Ones out of
    /// range are not kept; they never cost the plan.
    static func storeAlternatives(_ db: Database, _ alternatives: [SnapshotAlternatives]?) throws -> Bool {
        let valid = (alternatives ?? []).filter { item -> Bool in item.isValid }
        let body = try BodyCoding.encode(valid)
        let held = try Data.fetchOne(db, sql: "SELECT body FROM received_alternatives WHERE id = 1")
        if held == body || (held == nil && valid.isEmpty) { return false }
        try db.execute(
            sql: """
                INSERT INTO received_alternatives (id, body) VALUES (1, ?)
                ON CONFLICT (id) DO UPDATE SET body = excluded.body
                """,
            arguments: [body])
        return true
    }

    /// What the watch offers instead of an exercise of a workout. An exercise that was itself
    /// swapped in offers what the planned one has. One that is already in this workout is left out.
    public func swapChoices(workoutID: UUID, exerciseID: UUID) throws -> [SwapChoice] {
        try dbQueue.read { db -> [SwapChoice] in
            guard let body = try Data.fetchOne(db, sql: "SELECT body FROM received_alternatives WHERE id = 1") else { return [] }
            guard let all = try? JSONDecoder().decode([SnapshotAlternatives].self, from: body) else {
                throw StoreError.corruptRecord("received_alternatives.body")
            }
            let layout = WorkoutLayout(
                try Self.layoutExercises(db, workoutID: workoutID), try Self.changeBodies(db, workoutID: workoutID))
            var planned = exerciseID
            // Each step goes to an exercise stored earlier, so this ends.
            while let before = layout.change(planned).standsInFor { planned = before }
            var keys: [UUID: String] = [:]
            for row in try Row.fetchAll(
                db, sql: "SELECT id, exercise_key FROM performed_exercise WHERE workout_id = ?",
                arguments: [workoutID.uuidString])
            {
                let key: String = row["exercise_key"]
                keys[try uuid(row, "id")] = key
            }
            let options = all.first { item -> Bool in item.exerciseID == keys[planned] }?.options ?? []
            let present = Set(layout.order.compactMap { id -> String? in keys[id] })
            var choices: [SwapChoice] = []
            for option in options where !present.contains(option.id) {
                let lift = LiftKey(
                    exerciseKey: option.id, equipmentKey: option.equipmentKey,
                    loadConvention: option.loadConvention.rawValue, implementCount: option.loadConvention.libraryImplementCount)
                choices.append(SwapChoice(option: option, lastTime: try Self.lastTime(db, lift, before: workoutID)))
            }
            return choices
        }
    }
}
