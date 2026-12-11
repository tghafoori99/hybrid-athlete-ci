import Foundation
import GRDB

// F3-01b: what the iPhone's screens read, in one read transaction, so Today, History, a workout and
// the Plan tab never mix two states of the store. Nothing here writes, and no schema changes.
//
// Every number comes from rows this store holds. A slot with no live attempt is reported without
// values; the plan's suggested weight and reps are not read at all, so a screen cannot show a
// suggestion as a set.

/// One set slot of a received workout and its live attempt, if the phone holds one.
public struct PhoneSlot: Equatable, Sendable {
    public let occurrenceID: UUID
    public let ordinal: Int64
    public let kind: SlotKind
    /// The slot's number among its exercise's slots of the same kind.
    public let number: Int64
    /// Added beyond the plan (`addSet`).
    public let isExtra: Bool
    /// Nil when the phone holds no live attempt on the slot: not logged, voided, or not received.
    public let live: SummarySet?
    /// The live set follows a removed one on the same slot: it was logged again.
    public let followsRemovedSet: Bool
    /// A correction applied to the live set changed its weight or reps. A correction of the
    /// effort (RIR) alone does not count.
    public let valuesCorrected: Bool
    /// UI2-3: when the live set was confirmed, on the watch's clock. A correction keeps it; a set logged again after
    /// one was removed has its own. Nil without a live set.
    public internal(set) var confirmedAtMs: Int64? = nil
    /// UI2-3 fix round 2: the sequence of the writer's operation that confirmed the live set, which only increases,
    /// whatever the watch's clock does. Nil without a live set, or when this store holds no applied operation for it.
    public internal(set) var confirmedSequence: Int64? = nil
}

/// One performed exercise of a received workout, with every slot the phone knows of.
public struct PhoneExerciseRead: Equatable, Sendable {
    public let performedExerciseID: UUID
    public let exerciseKey: String
    public let equipmentKey: String
    public let loadConvention: LoadConvention
    public let implementCount: Int64
    /// In slot order (ordinal).
    public let slots: [PhoneSlot]
    /// F4-04: when the last of its live working sets was confirmed. Nil without one.
    public internal(set) var lastWorkingSetAtMs: Int64?
}

/// One workout as the phone holds it.
public struct PhoneWorkoutRead: Equatable, Sendable {
    public let workoutID: UUID
    /// The name of the plan the start carried, if it carried one.
    public let planName: String?
    public let startedAtMs: Int64
    public let finishedAtMs: Int64?
    /// The same summary function the watch uses.
    public let summary: WorkoutSummary
    public let exercises: [PhoneExerciseRead]
    /// When this store last applied an operation to the workout.
    public let lastUpdatedAtMs: Int64?
    /// Operations from this workout's writer that this store knows it has not got yet.
    public let missingCount: Int64
    /// Operations from this workout's writer that arrived but wait for something they depend on.
    public let deferredCount: Int64
    /// Operations for this workout that this store refused: they will never be applied here.
    /// Refused figures are not counted: no set is missing for them.
    public let refusedCount: Int64
    /// F3-07b: the duration, average heart rate and active energy the watch sent, or nil.
    public var figures: SessionFigures? = nil
    /// UI2-1: the plan the start carried, if it carried one.
    public internal(set) var plannedSessionID: UUID? = nil
}

/// One exercise of a plan the phone received with a start.
public struct PhonePlannedExercise: Equatable, Sendable {
    public let plannedExerciseID: UUID
    public let position: Int64
    public let exerciseKey: String
    public let equipmentKey: String
    public let loadConvention: LoadConvention
    public let implementCount: Int64
    public let warmupSets: Int64
    public let workingSets: Int64
    public let repTargetLow: Int64
    public let repTargetHigh: Int64
    public let restSeconds: Int64
    /// F3-02: the exercise's name in this plan version, if it has one.
    public internal(set) var exerciseName: String?
}

/// A plan the phone received with a start. The phone does not write plans in F3-01b.
public struct PhonePlannedSession: Equatable, Sendable {
    public let plannedSessionID: UUID
    public let name: String
    public let programmeVersion: Int64
    /// In plan order.
    public let exercises: [PhonePlannedExercise]
    /// F5-01: the library workout this is the current version of. Nil for a plan that came from the watch.
    public internal(set) var libraryWorkoutID: UUID?

    /// F5-01: the workout, whichever version of it: an edit does not change this ID.
    public var workoutID: UUID { libraryWorkoutID ?? plannedSessionID }
}

/// Everything the phone's screens show, read in one transaction.
public struct PhoneStoreRead: Equatable, Sendable {
    /// Every workout this store holds, newest start first.
    public let workouts: [PhoneWorkoutRead]
    /// Every plan this store holds, newest programme version first: the order Start on the watch
    /// uses to choose a plan. F3-02: once the phone has sent a plan of its own, that plan's
    /// workouts instead, the next one up first.
    public let plans: [PhonePlannedSession]
    public let sync: SyncStatus
    /// When this store last applied any operation. Nil when nothing has been applied.
    public let lastAppliedAtMs: Int64?
    /// F3-07b: the watch's Health access as it last reported it; nil before any report.
    public var watchHealthAccess: ReportedHealthAccess? = nil
}

extension AppDatabase {
    /// The phone's screens' read. Read-only and one read transaction.
    public func phoneStoreRead() throws -> PhoneStoreRead {
        try dbQueue.read { db -> PhoneStoreRead in
            let sync = try Self.syncStatus(db)
            let workoutRows = try Row.fetchAll(
                db, sql: """
                    SELECT w.id, w.writer_installation_id, w.writer_epoch, w.started_at_ms, w.finished_at_ms,
                           s.name AS plan_name, w.planned_session_id
                    FROM workout w
                    LEFT JOIN planned_session s ON s.id = w.planned_session_id
                    ORDER BY w.started_at_ms DESC, w.rowid DESC
                    """)
            var workouts: [PhoneWorkoutRead] = []
            for row in workoutRows {
                let workoutID = try uuid(row, "id")
                let writer: String = row["writer_installation_id"]
                let epoch: String = row["writer_epoch"]
                let startedAtMs: Int64 = row["started_at_ms"]
                let finishedAtMs: Int64? = row["finished_at_ms"]
                let planName: String? = row["plan_name"]
                let planned: String? = row["planned_session_id"]
                let lastUpdated = try Int64.fetchOne(
                    db, sql: """
                        SELECT MAX(decided_at_ms) FROM operation_inbox
                        WHERE workout_id = ? AND disposition = 'applied'
                        """,
                    arguments: [workoutID.uuidString])
                var missing: Int64 = 0
                for sender in sync.senders
                where sender.installationID.uuidString == writer && sender.epoch.uuidString == epoch {
                    missing += sender.missingCount
                }
                let deferred = try Int64.fetchOne(
                    db, sql: """
                        SELECT COUNT(*) FROM operation_inbox
                        WHERE sender_installation_id = ? AND sender_epoch = ? AND disposition = 'deferred'
                        """,
                    arguments: [writer, epoch]) ?? 0
                let refused = try Int64.fetchOne(
                    db, sql: """
                        SELECT COUNT(*) FROM operation_inbox
                        WHERE workout_id = ? AND disposition = 'refused' AND kind <> 'sessionFigures'
                        """,
                    arguments: [workoutID.uuidString]) ?? 0
                workouts.append(PhoneWorkoutRead(
                    workoutID: workoutID, planName: planName, startedAtMs: startedAtMs, finishedAtMs: finishedAtMs,
                    summary: try Self.summary(db, workoutID: workoutID),
                    exercises: try Self.phoneExercises(db, workoutID: workoutID),
                    lastUpdatedAtMs: lastUpdated, missingCount: missing, deferredCount: deferred,
                    refusedCount: refused, figures: try Self.sessionFigures(db, workoutID: workoutID),
                    plannedSessionID: planned.flatMap { text -> UUID? in UUID(uuidString: text) }))
            }
            let lastApplied = try Int64.fetchOne(
                db, sql: "SELECT MAX(decided_at_ms) FROM operation_inbox WHERE disposition = 'applied'")
            return PhoneStoreRead(
                workouts: workouts, plans: try Self.libraryPlans(db) ?? Self.phonePlans(db), sync: sync, lastAppliedAtMs: lastApplied,
                watchHealthAccess: try Self.watchHealthAccess(db))
        }
    }

    /// The sets of the workout whose weight or reps an applied correction changed from the values
    /// they were confirmed with, read from the operations this store applied (no history table).
    static func valuesChanged(_ db: Database, workoutID: UUID) throws -> Set<UUID> {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT kind, body FROM operation_inbox
                WHERE workout_id = ? AND kind IN ('confirmSet', 'correctSet') AND disposition = 'applied'
                """,
            arguments: [workoutID.uuidString])
        var confirmed: [UUID: SetValues] = [:]
        var corrections: [(UUID, SetValues)] = []
        let decoder = JSONDecoder()
        for row in rows {
            let kind: String = row["kind"]
            let body: Data = row["body"]
            if kind == OperationKind.confirmSet.rawValue {
                guard let set = try? decoder.decode(ConfirmSetBody.self, from: body) else {
                    throw StoreError.corruptRecord("operation_inbox.body")
                }
                confirmed[set.attemptID] = set.values
            } else {
                guard let correction = try? decoder.decode(CorrectSetBody.self, from: body) else {
                    throw StoreError.corruptRecord("operation_inbox.body")
                }
                corrections.append((correction.attemptID, correction.values))
            }
        }
        var changed = Set<UUID>()
        for (attemptID, values) in corrections {
            guard let original = confirmed[attemptID] else { continue }
            if values.weightGrams != original.weightGrams || values.reps != original.reps { changed.insert(attemptID) }
        }
        return changed
    }

    /// UI2-3 fix round 2: for each set of the workout, the sequence of the applied operation that confirmed it. One
    /// writer per workout, so the order of these is the order the sets were confirmed in.
    static func confirmationSequences(_ db: Database, workoutID: UUID) throws -> [UUID: Int64] {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT sequence, body FROM operation_inbox
                WHERE workout_id = ? AND kind = 'confirmSet' AND disposition = 'applied'
                """,
            arguments: [workoutID.uuidString])
        var sequences: [UUID: Int64] = [:]
        let decoder = JSONDecoder()
        for row in rows {
            let sequence: Int64 = row["sequence"]
            let body: Data = row["body"]
            guard let set = try? decoder.decode(ConfirmSetBody.self, from: body) else {
                throw StoreError.corruptRecord("operation_inbox.body")
            }
            sequences[set.attemptID] = sequence
        }
        return sequences
    }

    static func phoneExercises(_ db: Database, workoutID: UUID) throws -> [PhoneExerciseRead] {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT id, exercise_key, equipment_key, load_convention, implement_count
                FROM performed_exercise WHERE workout_id = ? ORDER BY position
                """,
            arguments: [workoutID.uuidString])
        let changed = try valuesChanged(db, workoutID: workoutID)
        let sequences = try confirmationSequences(db, workoutID: workoutID)
        // F3-03: in today's order, without the slots that were not to be done.
        let layout = try workoutLayout(db, workoutID: workoutID)
        let closed = layout?.closedSlots ?? []
        var exercises: [PhoneExerciseRead] = []
        for row in rows {
            let exerciseID = try uuid(row, "id")
            let conventionText: String = row["load_convention"]
            guard let convention = LoadConvention(rawValue: conventionText) else {
                throw StoreError.corruptRecord("performed_exercise.load_convention")
            }
            let slots = try Row.fetchAll(
                db, sql: """
                    SELECT o.id, o.ordinal, o.kind, \(Self.slotNumberColumn), \(Self.slotAddedColumn),
                           a.id AS attempt_id, a.revision, a.weight_grams, a.reps, a.rir, a.prior_attempt_id,
                           a.confirmed_at_ms
                    FROM set_occurrence o
                    LEFT JOIN set_attempt a ON a.occurrence_id = o.id AND a.status = 'live'
                    WHERE o.performed_exercise_id = ?
                    ORDER BY o.ordinal
                    """,
                arguments: [exerciseID.uuidString]
            ).map { slotRow -> PhoneSlot in
                let occurrenceID = try uuid(slotRow, "id")
                let ordinal: Int64 = slotRow["ordinal"]
                let kindText: String = slotRow["kind"]
                guard let kind = SlotKind(rawValue: kindText) else { throw StoreError.corruptRecord("set_occurrence.kind") }
                let number: Int64 = slotRow["slot_number"]
                let added: Bool = slotRow["slot_added"]
                let attemptText: String? = slotRow["attempt_id"]
                let priorText: String? = slotRow["prior_attempt_id"]
                // Null without a live attempt (the left join).
                let confirmedAtMs: Int64? = slotRow["confirmed_at_ms"]
                var live: SummarySet?
                if let attemptText {
                    guard let attemptID = UUID(uuidString: attemptText) else {
                        throw StoreError.corruptRecord("set_attempt.id")
                    }
                    let revision: Int64 = slotRow["revision"]
                    let weightGrams: Int64 = slotRow["weight_grams"]
                    let reps: Int64 = slotRow["reps"]
                    let rir: Int64? = slotRow["rir"]
                    live = SummarySet(
                        attemptID: attemptID, occurrenceID: occurrenceID, ordinal: ordinal, number: number,
                        isExtra: added, revision: revision, weightGrams: weightGrams, reps: reps, rir: rir)
                }
                return PhoneSlot(
                    occurrenceID: occurrenceID, ordinal: ordinal, kind: kind, number: number, isExtra: added, live: live,
                    followsRemovedSet: live != nil && priorText != nil,
                    valuesCorrected: live.map { set -> Bool in changed.contains(set.attemptID) } ?? false,
                    confirmedAtMs: confirmedAtMs,
                    confirmedSequence: live.flatMap { set -> Int64? in sequences[set.attemptID] })
            }.filter { slot -> Bool in !closed.contains(slot.occurrenceID) }
            let exerciseKey: String = row["exercise_key"]
            let equipmentKey: String = row["equipment_key"]
            let implementCount: Int64 = row["implement_count"]
            let lastWorkingSetAtMs = try Int64.fetchOne(
                db, sql: """
                    SELECT MAX(a.confirmed_at_ms) FROM set_attempt a JOIN set_occurrence o ON o.id = a.occurrence_id
                    WHERE o.performed_exercise_id = ? AND o.kind = 'working' AND a.status = 'live'
                    """,
                arguments: [exerciseID.uuidString])
            exercises.append(PhoneExerciseRead(
                performedExerciseID: exerciseID, exerciseKey: exerciseKey, equipmentKey: equipmentKey,
                loadConvention: convention, implementCount: implementCount, slots: slots,
                lastWorkingSetAtMs: lastWorkingSetAtMs))
        }
        guard let layout else { return exercises }
        return layout.arrange(exercises.map { item -> (id: UUID, item: PhoneExerciseRead) in
            (id: item.performedExerciseID, item: item)
        })
    }

    static func phonePlans(_ db: Database) throws -> [PhonePlannedSession] {
        let sessions = try Row.fetchAll(
            db, sql: "SELECT id, name, programme_version FROM planned_session ORDER BY programme_version DESC, rowid DESC")
        var plans: [PhonePlannedSession] = []
        for session in sessions {
            let sessionID = try uuid(session, "id")
            let exercises = try Row.fetchAll(
                db, sql: """
                    SELECT id, position, exercise_key, equipment_key, load_convention, implement_count, warmup_sets,
                           working_sets, rep_target_low, rep_target_high, rest_seconds,
                           (SELECT d.name FROM planned_exercise_detail d
                            WHERE d.planned_exercise_id = planned_exercise.id) AS exercise_name
                    FROM planned_exercise WHERE planned_session_id = ? ORDER BY position
                    """,
                arguments: [sessionID.uuidString]
            ).map { row -> PhonePlannedExercise in
                let conventionText: String = row["load_convention"]
                guard let convention = LoadConvention(rawValue: conventionText) else {
                    throw StoreError.corruptRecord("planned_exercise.load_convention")
                }
                let position: Int64 = row["position"]
                let exerciseKey: String = row["exercise_key"]
                let equipmentKey: String = row["equipment_key"]
                let implementCount: Int64 = row["implement_count"]
                let warmupSets: Int64 = row["warmup_sets"]
                let workingSets: Int64 = row["working_sets"]
                let repTargetLow: Int64 = row["rep_target_low"]
                let repTargetHigh: Int64 = row["rep_target_high"]
                let restSeconds: Int64 = row["rest_seconds"]
                let exerciseName: String? = row["exercise_name"]
                return PhonePlannedExercise(
                    plannedExerciseID: try uuid(row, "id"), position: position, exerciseKey: exerciseKey,
                    equipmentKey: equipmentKey, loadConvention: convention, implementCount: implementCount,
                    warmupSets: warmupSets, workingSets: workingSets, repTargetLow: repTargetLow,
                    repTargetHigh: repTargetHigh, restSeconds: restSeconds, exerciseName: exerciseName)
            }
            let name: String = session["name"]
            let programmeVersion: Int64 = session["programme_version"]
            plans.append(PhonePlannedSession(
                plannedSessionID: sessionID, name: name, programmeVersion: programmeVersion, exercises: exercises))
        }
        return plans
    }
}
