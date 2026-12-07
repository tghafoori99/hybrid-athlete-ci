import Foundation
import GRDB

// F3-02: the plan on its way from the phone to the watch. The phone publishes its whole current
// plan as one snapshot with a revision (`PlanState`); the watch stores a newer one whole, in one
// transaction, and then publishes the revision it holds. Nothing here touches a workout: a started
// workout keeps the plan version it started from, and old versions are never changed or removed.

/// One workout of a snapshot: which workout it is, and its current version.
struct SnapshotWorkout: Codable, Equatable, Sendable {
    let workoutID: UUID
    let plan: PlanRows

    /// True for exactly what the phone's editor could have made: its own checks, on the same values.
    var isAsEdited: Bool {
        let details = WorkoutDetails(
            id: workoutID, name: plan.session.name,
            lines: plan.exercises.map { row -> WorkoutLine in
                WorkoutLine(
                    exerciseID: row.exerciseKey, warmupSets: row.warmupSets, workingSets: row.workingSets,
                    repTargetLow: row.repTargetLow, repTargetHigh: row.repTargetHigh, restSeconds: row.restSeconds)
            })
        guard !plan.exercises.isEmpty, (try? details.validated()) == details else { return false }
        for row in plan.exercises {
            guard let name = row.exerciseName, let step = row.loadStepGrams,
                  let equipment = EquipmentKind(rawValue: row.equipmentKey),
                  row.implementCount == row.loadConvention.libraryImplementCount,
                  row.suggestedWeightGrams == nil, row.suggestedReps == nil,
                  row.warmupSuggestedWeightGrams == nil, row.warmupSuggestedReps == nil
            else { return false }
            let exercise = ExerciseDetails(
                id: row.exerciseKey, name: name, equipment: equipment, loadConvention: row.loadConvention,
                loadStepGrams: step, repTargetLow: row.repTargetLow, repTargetHigh: row.repTargetHigh,
                restSeconds: row.restSeconds)
            guard (try? exercise.validated()) == exercise else { return false }
        }
        return StartBudget.fits(plan)
    }
}

/// The phone's whole current plan.
public struct PlanSnapshot: Codable, Equatable, Sendable {
    public let phoneInstallationID: UUID
    public let phoneEpoch: UUID
    /// Raised by one for every change of the content. Never derived from a clock.
    public let revision: Int64
    /// In the owner's order. May be empty: every workout was archived.
    let workouts: [SnapshotWorkout]
    /// F3-03: what to offer instead of the plan's exercises. Absent when nothing is listed.
    var alternatives: [SnapshotAlternatives]? = nil

    var isValid: Bool {
        guard revision > 0 else { return false }
        var ids = Set<UUID>()
        var workoutIDs = Set<UUID>()
        for workout in workouts {
            let plan = workout.plan
            guard workoutIDs.insert(workout.workoutID).inserted, ids.insert(plan.session.id).inserted,
                  plan.session.programmeVersion > 0, workout.isAsEdited
            else { return false }
            for (index, exercise) in plan.exercises.enumerated() {
                guard exercise.isValid, exercise.position == Int64(index + 1), ids.insert(exercise.id).inserted else {
                    return false
                }
            }
        }
        return true
    }
}

// MARK: The phone's side

/// Makes the plan to send follow the library, inside the edit's transaction.
enum PlanPublishing {
    /// Writes a new version of every workout whose content changed, and a new revision if what the
    /// watch would get changed. A workout without exercises is a draft and is not sent; before the
    /// first one with an exercise there is nothing to send.
    static func publish(_ db: Database, _ me: InstallationIdentity, nowMs: Int64) throws {
        var workouts: [SnapshotWorkout] = []
        for row in try Row.fetchAll(
            db, sql: "SELECT id, name FROM library_workout WHERE archived_at_ms IS NULL ORDER BY position")
        {
            let workoutID = try uuid(row, "id")
            let name: String = row["name"]
            if let plan = try currentVersion(db, workoutID: workoutID, name: name, nowMs: nowMs) {
                workouts.append(SnapshotWorkout(workoutID: workoutID, plan: plan))
            }
        }
        let sent = try current(db)
        if let sent {
            let listed = try sendable(db, me, workouts, sent.revision + 1)
            guard sent.workouts != workouts || sent.alternatives != listed else { return }
        } else if workouts.isEmpty {
            return
        }
        let next = (sent?.revision ?? 0) + 1
        let snapshot = PlanSnapshot(
            phoneInstallationID: me.installationID, phoneEpoch: me.databaseEpoch, revision: next,
            workouts: workouts, alternatives: try sendable(db, me, workouts, next))
        guard try fits(db, snapshot) else {
            throw StoreError.invalid("Too much for the watch. Archive a workout first.")
        }
        try db.execute(
            sql: """
                INSERT INTO plan_outgoing (id, revision, body) VALUES (1, ?, ?)
                ON CONFLICT (id) DO UPDATE SET revision = excluded.revision, body = excluded.body
                """,
            arguments: [snapshot.revision, try BodyCoding.encode(snapshot)])
        try db.execute(
            sql: "INSERT INTO plan_watch (id, pairing_id, revision) VALUES (1, ?, 0) ON CONFLICT (id) DO NOTHING",
            arguments: [UUID().uuidString])
    }

    /// The alternatives, or nil when the plan has no room for them: they never stand in its way.
    private static func sendable(
        _ db: Database, _ me: InstallationIdentity, _ workouts: [SnapshotWorkout], _ revision: Int64
    ) throws -> [SnapshotAlternatives]? {
        let listed = try alternatives(db, for: workouts)
        let snapshot = PlanSnapshot(
            phoneInstallationID: me.installationID, phoneEpoch: me.databaseEpoch, revision: revision, workouts: workouts,
            alternatives: listed)
        return try fits(db, snapshot) ? listed : nil
    }

    /// Whether the watch can be sent this plan. Measured as it is sent: with the mark, if this store was
    /// restored (F3-05).
    static func fits(_ db: Database, _ snapshot: PlanSnapshot) throws -> Bool {
        let isRestored = try AppDatabase.isRestored(db)
        let state = PlanState.phone(PhonePlanState(pairingID: UUID(), plan: snapshot, isRestored: isRestored))
        return (try? PlanStateWire.encode(state)) != nil
    }

    /// The plan as last published.
    static func current(_ db: Database) throws -> PlanSnapshot? {
        guard let body = try Data.fetchOne(db, sql: "SELECT body FROM plan_outgoing WHERE id = 1") else { return nil }
        guard let snapshot = try? JSONDecoder().decode(PlanSnapshot.self, from: body) else {
            throw StoreError.corruptRecord("plan_outgoing.body")
        }
        return snapshot
    }

    /// The workout's newest version if its content is still the library's, otherwise a new one.
    private static func currentVersion(_ db: Database, workoutID: UUID, name: String, nowMs: Int64) throws -> PlanRows? {
        let lines = try LibraryRecords.lines(db, workoutID)
        guard !lines.isEmpty else { return nil }
        var newest: PlanRows?
        if let text = try String.fetchOne(
            db, sql: """
                SELECT s.id FROM plan_version v JOIN planned_session s ON s.id = v.planned_session_id
                WHERE v.workout_id = ? ORDER BY s.programme_version DESC LIMIT 1
                """,
            arguments: [workoutID.uuidString])
        {
            guard let id = UUID(uuidString: text) else { throw StoreError.corruptRecord("plan_version") }
            newest = try WorkoutRecords.loadPlan(db, sessionID: id)
        }
        if let newest, newest.exercises.count == lines.count {
            let same = try rows(
                db, lines, name: name, sessionID: newest.session.id, version: newest.session.programmeVersion,
                exerciseIDs: newest.exercises.map { row -> UUID in row.id })
            if same == newest { return newest }
        }
        let next = try rows(
            db, lines, name: name, sessionID: UUID(), version: (newest?.session.programmeVersion ?? 0) + 1,
            exerciseIDs: lines.map { _ -> UUID in UUID() })
        guard StartBudget.fits(next) else {
            throw StoreError.invalid("Too long for the watch. Use shorter names or fewer sets.")
        }
        try WorkoutRecords.insertPlan(db, next, seedToken: nil)
        try db.execute(
            sql: "INSERT INTO plan_version (planned_session_id, workout_id, created_at_ms) VALUES (?, ?, ?)",
            arguments: [next.session.id.uuidString, workoutID.uuidString, nowMs])
        return next
    }

    /// The library's content as plan rows. No suggested weight: the library holds none.
    private static func rows(
        _ db: Database, _ lines: [WorkoutLine], name: String, sessionID: UUID, version: Int64, exerciseIDs: [UUID]
    ) throws -> PlanRows {
        var exercises: [PlannedExerciseRow] = []
        for (index, line) in lines.enumerated() {
            guard let exercise = try LibraryRecords.details(db, line.exerciseID) else {
                throw StoreError.corruptRecord("library_workout_exercise")
            }
            exercises.append(PlannedExerciseRow(
                id: exerciseIDs[index], position: Int64(index + 1), exerciseKey: exercise.id,
                equipmentKey: exercise.equipment.rawValue, loadConvention: exercise.loadConvention,
                implementCount: exercise.loadConvention.libraryImplementCount, warmupSets: line.warmupSets,
                workingSets: line.workingSets, repTargetLow: line.repTargetLow, repTargetHigh: line.repTargetHigh,
                restSeconds: line.restSeconds, suggestedWeightGrams: nil, suggestedReps: nil,
                exerciseName: exercise.name, loadStepGrams: exercise.loadStepGrams))
        }
        return PlanRows(session: PlannedSessionRow(id: sessionID, programmeVersion: version, name: name), exercises: exercises)
    }
}

extension AppDatabase {
    /// The current plan's workouts for the phone's screens, the next one up first. Nil until the
    /// phone has made a plan.
    static func libraryPlans(_ db: Database) throws -> [PhonePlannedSession]? {
        guard let snapshot = try PlanPublishing.current(db) else { return nil }
        // The last one done, in the watch's own order of finishing, as the watch itself decides it:
        // never by a clock, and not by the order in which the finishes arrived. After a change of
        // watch, the one whose finish arrived last counts.
        let last = try String.fetchOne(
            db, sql: """
                SELECT v.workout_id FROM operation_inbox i
                JOIN workout w ON w.id = i.workout_id
                JOIN plan_version v ON v.planned_session_id = w.planned_session_id
                WHERE i.kind = 'finishWorkout' AND i.disposition = 'applied'
                  AND (i.sender_installation_id, i.sender_epoch) = (
                    SELECT n.sender_installation_id, n.sender_epoch FROM operation_inbox n
                    WHERE n.kind = 'finishWorkout' AND n.disposition = 'applied' ORDER BY n.rowid DESC LIMIT 1)
                ORDER BY i.sequence DESC LIMIT 1
                """)
        let start = PlanOrder.next(after: last, in: snapshot.workouts.map { item -> UUID in item.workoutID })
        let ordered = snapshot.workouts[start...] + snapshot.workouts[..<start]
        return ordered.map { item -> PhonePlannedSession in
            PhonePlannedSession(
                plannedSessionID: item.plan.session.id, name: item.plan.session.name,
                programmeVersion: item.plan.session.programmeVersion,
                exercises: item.plan.exercises.map { row -> PhonePlannedExercise in
                    PhonePlannedExercise(
                        plannedExerciseID: row.id, position: row.position, exerciseKey: row.exerciseKey,
                        equipmentKey: row.equipmentKey, loadConvention: row.loadConvention,
                        implementCount: row.implementCount, warmupSets: row.warmupSets, workingSets: row.workingSets,
                        repTargetLow: row.repTargetLow, repTargetHigh: row.repTargetHigh, restSeconds: row.restSeconds,
                        exerciseName: row.exerciseName)
                },
                libraryWorkoutID: item.workoutID)
        }
    }
}

/// "Next up" is the workout after the last one done, in the owner's order, then from the start.
enum PlanOrder {
    /// The index of the next workout; 0 when none was done, or when the last one is no longer there.
    static func next(after last: String?, in ids: [UUID]) -> Int {
        guard let last, let index = ids.firstIndex(where: { id -> Bool in id.uuidString == last }) else { return 0 }
        return (index + 1) % ids.count
    }
}

// MARK: The watch's side

/// One workout of the received plan, as Today offers it.
public struct PlannedWorkoutChoice: Equatable, Sendable, Identifiable {
    /// The version Start begins.
    public let plannedSessionID: UUID
    /// The workout itself, the same for all its versions.
    public let workoutID: UUID
    public let name: String
    public let exerciseCount: Int

    public var id: UUID { workoutID }
}

/// The plan the watch holds.
public struct WatchPlanRead: Equatable, Sendable {
    public let revision: Int64
    /// In the owner's order.
    public let choices: [PlannedWorkoutChoice]
    /// The workout after the last one done. Nil when there is none to choose.
    public let next: PlannedWorkoutChoice?
}

extension AppDatabase {
    /// Stores a snapshot that is newer than the plan held, whole and in one transaction. Returns
    /// whether it did: an older or repeated one changes nothing. Refused with nothing written, so
    /// the plan held stays: a snapshot the phone's editor could not have made, one from another
    /// phone or epoch than the plan held, and one whose content contradicts what is already here
    /// under the same revision or IDs.
    @discardableResult
    public func receivePlan(
        _ snapshot: PlanSnapshot, isRestored: Bool? = nil, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requireWatch()
        guard snapshot.isValid else { throw StoreError.invalid("the plan is out of range") }
        let body = try BodyCoding.encode(snapshot.workouts)
        return try transaction("receivePlan") { db -> Bool in
            try Self.requirePhoneInUse(db, snapshot.phoneEpoch, isRestored: isRestored)
            // F3-05: the plan of a restored phone takes the place of a plan from the store it replaced,
            // whatever their revisions.
            if let held = try Row.fetchOne(
                db, sql: """
                    SELECT phone_installation_id, phone_epoch, revision, body FROM received_plan
                    WHERE id = 1 AND phone_epoch NOT IN (SELECT epoch FROM replaced_phone_epoch)
                    """)
            {
                let installation = try uuid(held, "phone_installation_id")
                let epoch = try uuid(held, "phone_epoch")
                let revision: Int64 = held["revision"]
                let heldBody: Data = held["body"]
                guard installation == snapshot.phoneInstallationID, epoch == snapshot.phoneEpoch else {
                    throw StoreError.conflict("the plan is another phone's")
                }
                if snapshot.revision == revision, heldBody != body {
                    throw StoreError.conflict("the plan differs under the same revision")
                }
                // F3-03: an older build of this app kept the plan without them.
                if snapshot.revision == revision { return try Self.storeAlternatives(db, snapshot.alternatives) }
                if snapshot.revision <= revision { return false }
            }
            try db.execute(sql: "UPDATE received_plan_workout SET position = NULL")
            for (index, workout) in snapshot.workouts.enumerated() {
                let sessionID = workout.plan.session.id
                if try !Self.holdsVersion(db, workout) {
                    try WorkoutRecords.insertPlan(db, workout.plan, seedToken: nil)
                }
                try db.execute(
                    sql: """
                        INSERT INTO received_plan_workout (planned_session_id, workout_id, position) VALUES (?, ?, ?)
                        ON CONFLICT (planned_session_id) DO UPDATE SET position = excluded.position
                        """,
                    arguments: [sessionID.uuidString, workout.workoutID.uuidString, index + 1])
            }
            try db.execute(
                sql: """
                    INSERT INTO received_plan (id, phone_installation_id, phone_epoch, revision, body, received_at_ms)
                    VALUES (1, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET phone_installation_id = excluded.phone_installation_id,
                        phone_epoch = excluded.phone_epoch, revision = excluded.revision, body = excluded.body,
                        received_at_ms = excluded.received_at_ms
                    """,
                arguments: [
                    snapshot.phoneInstallationID.uuidString, snapshot.phoneEpoch.uuidString, snapshot.revision, body, nowMs,
                ])
            _ = try Self.storeAlternatives(db, snapshot.alternatives)
            return true
        }
    }

    /// True when exactly this version of exactly this workout is already here; false when nothing of
    /// it is. Decided before anything is inserted, because an insert leaves the rows that exist as
    /// they are and adds what they lack, and those rows may belong to a started workout.
    private static func holdsVersion(_ db: Database, _ workout: SnapshotWorkout) throws -> Bool {
        let sessionID = workout.plan.session.id
        if let stored = try WorkoutRecords.loadPlan(db, sessionID: sessionID) {
            let owner = try String.fetchOne(
                db, sql: "SELECT workout_id FROM received_plan_workout WHERE planned_session_id = ?",
                arguments: [sessionID.uuidString])
            guard stored == workout.plan, owner == workout.workoutID.uuidString else {
                throw StoreError.conflict("the plan reuses an ID with different content")
            }
            return true
        }
        for exercise in workout.plan.exercises {
            if try Self.exists(db, "planned_exercise", exercise.id) {
                throw StoreError.conflict("the plan reuses an ID with different content")
            }
        }
        return false
    }

    /// The received plan for Today. Nil until one arrived: the built-in workouts then remain.
    public func watchPlan() throws -> WatchPlanRead? {
        try dbQueue.read { db -> WatchPlanRead? in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM received_plan WHERE id = 1") else {
                return nil
            }
            let choices = try Row.fetchAll(
                db, sql: """
                    SELECT r.planned_session_id, r.workout_id, s.name,
                           (SELECT COUNT(*) FROM planned_exercise p WHERE p.planned_session_id = s.id) AS exercise_count
                    FROM received_plan_workout r JOIN planned_session s ON s.id = r.planned_session_id
                    WHERE r.position IS NOT NULL ORDER BY r.position
                    """
            ).map { row -> PlannedWorkoutChoice in
                let name: String = row["name"]
                let count: Int = row["exercise_count"]
                return PlannedWorkoutChoice(
                    plannedSessionID: try uuid(row, "planned_session_id"), workoutID: try uuid(row, "workout_id"),
                    name: name, exerciseCount: count)
            }
            // The last one done, by this watch's own finish operations, never by the clock.
            let last = try String.fetchOne(
                db, sql: """
                    SELECT r.workout_id FROM operation_outbox o
                    JOIN workout w ON w.id = o.workout_id
                    JOIN received_plan_workout r ON r.planned_session_id = w.planned_session_id
                    WHERE o.kind = 'finishWorkout' ORDER BY o.sequence DESC LIMIT 1
                    """)
            let next = PlanOrder.next(after: last, in: choices.map { choice -> UUID in choice.workoutID })
            return WatchPlanRead(revision: revision, choices: choices, next: choices.isEmpty ? nil : choices[next])
        }
    }
}
