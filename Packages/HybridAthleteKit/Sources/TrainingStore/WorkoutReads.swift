import Foundation
import GRDB

// F2 brief A: the reads the screens need. Each one is a single read transaction, so a screen never
// mixes two states of the store. Nothing here writes.

/// One set slot and the live attempt on it, if any. A voided attempt never appears here.
public struct SlotState: Equatable, Sendable {
    public let occurrenceID: UUID
    public let ordinal: Int64
    public let kind: SlotKind
    /// The slot's number among its exercise's slots of the same kind (working set 2, warm-up 1).
    public let number: Int64
    /// Added beyond the plan (`addSet`).
    public let isExtra: Bool
    public let live: SummarySet?
    /// When the live attempt was first confirmed. A correction keeps it; a void ends the attempt.
    public let liveConfirmedAtMs: Int64?
}

public struct ExerciseState: Equatable, Sendable {
    public let performedExerciseID: UUID
    public let exerciseKey: String
    public let loadConvention: LoadConvention
    public let implementCount: Int64
    public let restSeconds: Int64
    /// The plan's suggestion. A suggestion is never a set and is never counted.
    public let suggestedWeightGrams: Int64?
    public let suggestedReps: Int64?
    /// The plan's suggestion for a warm-up set, if it has one.
    public let warmupSuggestedWeightGrams: Int64?
    public let warmupSuggestedReps: Int64?
    public let repTargetLow: Int64?
    public let repTargetHigh: Int64?
    /// In slot order (ordinal): planned slots, then added ones.
    public let slots: [SlotState]
    /// F3-08: how many slots of each kind the store has, those closed by a change too. `SlotState.number` counts them.
    public internal(set) var storedSlotCounts: [SlotKind: Int] = [:]
    /// F3-02: the exercise's name and load step in the plan version the workout was started from.
    public internal(set) var exerciseName: String?
    public internal(set) var loadStepGrams: Int64?
    /// F3-03: what was changed about this exercise in this workout.
    public internal(set) var change = ExerciseChange.none
}

/// Everything the watch's logging screen shows for one workout, read in one transaction.
public struct WorkoutState: Equatable, Sendable {
    public let workoutID: UUID
    public let status: WorkoutStatus
    public let restTimer: RestTimer?
    public let exercises: [ExerciseState]
    public let summary: WorkoutSummary
    /// F3-03: there is a change that can be undone, unless a set was logged after it.
    public internal(set) var mayUndoChange = false
    /// F3-03: the workout's time limit on the watch, nil for none.
    public internal(set) var timeLimitMinutes: Int64?
}

/// The newest workout this store holds, as the phone shows it.
public struct ReceivedWorkout: Equatable, Sendable {
    public let summary: WorkoutSummary
    public let startedAtMs: Int64
    public let finishedAtMs: Int64?
    /// When this store last applied an operation to the workout. Nil on the watch, which applies
    /// its own commands and keeps no inbox.
    public let lastUpdatedAtMs: Int64?
    /// Operations from this workout's writer that this store knows it has not got yet.
    public let missingCount: Int64
    /// Operations from this workout's writer that arrived but wait for something they depend on.
    public let deferredCount: Int64
}

public struct LatestWorkoutRead: Equatable, Sendable {
    public let latest: ReceivedWorkout?
    public let sync: SyncStatus
}

extension AppDatabase {
    /// The workout the watch is logging, if one is active.
    public func activeWorkoutID() throws -> UUID? {
        try dbQueue.read { db -> UUID? in
            guard let text = try String.fetchOne(
                db, sql: "SELECT id FROM workout WHERE status = 'active' ORDER BY started_at_ms DESC, rowid DESC LIMIT 1")
            else { return nil }
            guard let id = UUID(uuidString: text) else { throw StoreError.corruptRecord("workout.id") }
            return id
        }
    }

    /// The slots, their live attempts, the plan's suggestion, the rest state and the summary.
    public func workoutState(workoutID: UUID) throws -> WorkoutState {
        try dbQueue.read { db -> WorkoutState in
            let (summary, layout) = try Self.summaryAndLayout(db, workoutID: workoutID)
            guard let workoutRow = try Row.fetchOne(
                db, sql: """
                    SELECT rest_occurrence_id, rest_deadline_ms,
                           (SELECT t.minutes FROM workout_time_limit t WHERE t.workout_id = workout.id) AS time_limit
                    FROM workout WHERE id = ?
                    """,
                arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            let restOccurrence: String? = workoutRow["rest_occurrence_id"]
            let restDeadline: Int64? = workoutRow["rest_deadline_ms"]
            var rest: RestTimer?
            if let restOccurrence, let restDeadline {
                guard let id = UUID(uuidString: restOccurrence) else {
                    throw StoreError.corruptRecord("workout.rest_occurrence_id")
                }
                rest = RestTimer(occurrenceID: id, deadlineMs: restDeadline)
            }
            let exerciseRows = try Row.fetchAll(
                db, sql: """
                    SELECT e.id, e.exercise_key, e.load_convention, e.implement_count, e.rest_seconds,
                           p.suggested_weight_grams, p.suggested_reps,
                           COALESCE(p.rep_target_low, s.rep_target_low) AS rep_target_low,
                           COALESCE(p.rep_target_high, s.rep_target_high) AS rep_target_high,
                           w.suggested_weight_grams AS warmup_weight_grams, w.suggested_reps AS warmup_reps,
                           COALESCE(d.name, s.name) AS exercise_name,
                           COALESCE(d.load_step_grams, s.load_step_grams) AS load_step_grams
                    FROM performed_exercise e
                    LEFT JOIN planned_exercise p ON p.id = e.planned_exercise_id
                    LEFT JOIN planned_exercise_detail d ON d.planned_exercise_id = e.planned_exercise_id
                    LEFT JOIN planned_warmup_suggestion w ON w.planned_exercise_id = e.planned_exercise_id
                    LEFT JOIN swapped_exercise s ON s.performed_exercise_id = e.id
                    WHERE e.workout_id = ?
                    ORDER BY e.position
                    """,
                arguments: [workoutID.uuidString])
            var exercises: [ExerciseState] = []
            for row in exerciseRows {
                let exerciseID = try uuid(row, "id")
                let exerciseKey: String = row["exercise_key"]
                let conventionText: String = row["load_convention"]
                let implementCount: Int64 = row["implement_count"]
                let restSeconds: Int64 = row["rest_seconds"]
                let suggestedWeight: Int64? = row["suggested_weight_grams"]
                let suggestedReps: Int64? = row["suggested_reps"]
                let repTargetLow: Int64? = row["rep_target_low"]
                let repTargetHigh: Int64? = row["rep_target_high"]
                let warmupWeight: Int64? = row["warmup_weight_grams"]
                let warmupReps: Int64? = row["warmup_reps"]
                let exerciseName: String? = row["exercise_name"]
                let loadStepGrams: Int64? = row["load_step_grams"]
                guard let convention = LoadConvention(rawValue: conventionText) else {
                    throw StoreError.corruptRecord("performed_exercise.load_convention")
                }
                let stored = try Row.fetchAll(
                    db, sql: """
                        SELECT o.id, o.ordinal, o.kind, \(Self.slotNumberColumn), \(Self.slotAddedColumn),
                               a.id AS attempt_id, a.revision, a.weight_grams, a.reps, a.rir, a.confirmed_at_ms
                        FROM set_occurrence o
                        LEFT JOIN set_attempt a ON a.occurrence_id = o.id AND a.status = 'live'
                        WHERE o.performed_exercise_id = ?
                        ORDER BY o.ordinal
                        """,
                    arguments: [exerciseID.uuidString]
                ).map { slotRow -> SlotState in
                    let occurrenceID = try uuid(slotRow, "id")
                    let ordinal: Int64 = slotRow["ordinal"]
                    let kindText: String = slotRow["kind"]
                    guard let kind = SlotKind(rawValue: kindText) else { throw StoreError.corruptRecord("set_occurrence.kind") }
                    let number: Int64 = slotRow["slot_number"]
                    let added: Bool = slotRow["slot_added"]
                    let attemptText: String? = slotRow["attempt_id"]
                    var live: SummarySet?
                    var confirmedAtMs: Int64?
                    if let attemptText {
                        guard let attemptID = UUID(uuidString: attemptText) else {
                            throw StoreError.corruptRecord("set_attempt.id")
                        }
                        let revision: Int64 = slotRow["revision"]
                        let weightGrams: Int64 = slotRow["weight_grams"]
                        let reps: Int64 = slotRow["reps"]
                        let rir: Int64? = slotRow["rir"]
                        confirmedAtMs = slotRow["confirmed_at_ms"]
                        live = SummarySet(
                            attemptID: attemptID, occurrenceID: occurrenceID, ordinal: ordinal, number: number,
                            isExtra: added, revision: revision, weightGrams: weightGrams, reps: reps, rir: rir)
                    }
                    return SlotState(
                        occurrenceID: occurrenceID, ordinal: ordinal, kind: kind, number: number, isExtra: added,
                        live: live, liveConfirmedAtMs: confirmedAtMs)
                }
                let slots = stored.filter { slot -> Bool in
                    layout.map { today -> Bool in !today.closedSlots.contains(slot.occurrenceID) } ?? true
                }
                var exercise = ExerciseState(
                    performedExerciseID: exerciseID, exerciseKey: exerciseKey, loadConvention: convention,
                    implementCount: implementCount, restSeconds: restSeconds, suggestedWeightGrams: suggestedWeight,
                    suggestedReps: suggestedReps, warmupSuggestedWeightGrams: warmupWeight,
                    warmupSuggestedReps: warmupReps, repTargetLow: repTargetLow, repTargetHigh: repTargetHigh,
                    slots: slots, exerciseName: exerciseName, loadStepGrams: loadStepGrams)
                for slot in stored { exercise.storedSlotCounts[slot.kind, default: 0] += 1 }
                exercises.append(exercise)
            }
            if let layout {
                exercises = layout.arrange(exercises.map { item -> (id: UUID, item: ExerciseState) in
                    (id: item.performedExerciseID, item: item)
                })
                for index in exercises.indices {
                    exercises[index].change = layout.change(exercises[index].performedExerciseID)
                }
            }
            var state = WorkoutState(
                workoutID: workoutID, status: summary.status, restTimer: rest, exercises: exercises, summary: summary)
            state.mayUndoChange = layout?.mayUndo ?? false
            state.timeLimitMinutes = workoutRow["time_limit"]
            return state
        }
    }

    /// The newest workout in this store with its own summary, and whether operations from its
    /// writer are known to be missing or deferred. Numbers come only from rows this store holds.
    public func latestWorkoutRead() throws -> LatestWorkoutRead {
        try dbQueue.read { db -> LatestWorkoutRead in
            let sync = try Self.syncStatus(db)
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT id, writer_installation_id, writer_epoch, started_at_ms, finished_at_ms
                    FROM workout ORDER BY started_at_ms DESC, rowid DESC LIMIT 1
                    """)
            else { return LatestWorkoutRead(latest: nil, sync: sync) }
            let workoutID = try uuid(row, "id")
            let writer: String = row["writer_installation_id"]
            let epoch: String = row["writer_epoch"]
            let startedAtMs: Int64 = row["started_at_ms"]
            let finishedAtMs: Int64? = row["finished_at_ms"]
            let summary = try Self.summary(db, workoutID: workoutID)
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
            return LatestWorkoutRead(
                latest: ReceivedWorkout(
                    summary: summary, startedAtMs: startedAtMs, finishedAtMs: finishedAtMs,
                    lastUpdatedAtMs: lastUpdated, missingCount: missing, deferredCount: deferred),
                sync: sync)
        }
    }
}
