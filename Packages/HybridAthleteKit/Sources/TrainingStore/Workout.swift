import Foundation
import GRDB

// F2 slice 1: the watch-side store for one synthetic workout. The watch is the only writer. Every
// command is one transaction that writes the change, its outbox operation and any rest state
// together, and returns only after COMMIT. Each command takes a caller-supplied `token`, which
// becomes the operation ID: calling again with the same token and the same arguments returns the
// first result and writes nothing; the same token with different arguments is refused.

//// One exercise of a synthetic plan. A suggestion is never a performed set.
public struct SyntheticExercise: Equatable, Sendable {
    public var exerciseKey: String
    public var equipmentKey: String
    public var loadConvention: LoadConvention
    public var implementCount: Int64
    public var warmupSets: Int64
    public var workingSets: Int64
    public var repTargetLow: Int64
    public var repTargetHigh: Int64
    public var restSeconds: Int64
    public var suggestedWeightGrams: Int64?
    public var suggestedReps: Int64?
    /// The suggestion for the warm-up sets, if the plan has one.
    public var warmupSuggestedWeightGrams: Int64?
    public var warmupSuggestedReps: Int64?

    public init(
        exerciseKey: String = "db-bench-press",
        equipmentKey: String = "two-dumbbells",
        loadConvention: LoadConvention = .perDumbbell,
        implementCount: Int64 = 2,
        warmupSets: Int64 = 0,
        workingSets: Int64 = 3,
        repTargetLow: Int64 = 8,
        repTargetHigh: Int64 = 10,
        restSeconds: Int64 = 120,
        suggestedWeightGrams: Int64? = 28_000,
        suggestedReps: Int64? = 8,
        warmupSuggestedWeightGrams: Int64? = nil,
        warmupSuggestedReps: Int64? = nil
    ) {
        self.exerciseKey = exerciseKey
        self.equipmentKey = equipmentKey
        self.loadConvention = loadConvention
        self.implementCount = implementCount
        self.warmupSets = warmupSets
        self.workingSets = workingSets
        self.repTargetLow = repTargetLow
        self.repTargetHigh = repTargetHigh
        self.restSeconds = restSeconds
        self.suggestedWeightGrams = suggestedWeightGrams
        self.suggestedReps = suggestedReps
        self.warmupSuggestedWeightGrams = warmupSuggestedWeightGrams
        self.warmupSuggestedReps = warmupSuggestedReps
    }

    func row(id: UUID, position: Int64) -> PlannedExerciseRow {
        PlannedExerciseRow(
            id: id, position: position, exerciseKey: exerciseKey, equipmentKey: equipmentKey,
            loadConvention: loadConvention, implementCount: implementCount, warmupSets: warmupSets,
            workingSets: workingSets, repTargetLow: repTargetLow, repTargetHigh: repTargetHigh,
            restSeconds: restSeconds, suggestedWeightGrams: suggestedWeightGrams, suggestedReps: suggestedReps,
            warmupSuggestedWeightGrams: warmupSuggestedWeightGrams, warmupSuggestedReps: warmupSuggestedReps)
    }
}

/// The synthetic plans seeded for host tests and the device trials. `benchPress` is the handover's
/// fixture (programme version 1): one dumbbell bench press, three working slots, 8 to 10 reps,
/// 120 s rest, a suggestion of 28 kg per dumbbell for 8 reps. `gymA` (programme version 2,
/// F3-01a) has three dumbbell exercises and a warm-up on the bench press.
///
/// The single-exercise properties (`exerciseKey`, `workingSets` and so on) read and change the
/// first exercise, as the version 1 plan and the tests written for it expect.
public struct SyntheticPlan: Equatable, Sendable {
    public var programmeVersion: Int64
    public var sessionName: String
    public var exercises: [SyntheticExercise]

    public init(
        programmeVersion: Int64 = 1,
        sessionName: String = "Synthetic upper A",
        exerciseKey: String = "db-bench-press",
        equipmentKey: String = "two-dumbbells",
        loadConvention: LoadConvention = .perDumbbell,
        implementCount: Int64 = 2,
        warmupSets: Int64 = 0,
        workingSets: Int64 = 3,
        repTargetLow: Int64 = 8,
        repTargetHigh: Int64 = 10,
        restSeconds: Int64 = 120,
        suggestedWeightGrams: Int64? = 28_000,
        suggestedReps: Int64? = 8
    ) {
        self.programmeVersion = programmeVersion
        self.sessionName = sessionName
        exercises = [
            SyntheticExercise(
                exerciseKey: exerciseKey, equipmentKey: equipmentKey, loadConvention: loadConvention,
                implementCount: implementCount, warmupSets: warmupSets, workingSets: workingSets,
                repTargetLow: repTargetLow, repTargetHigh: repTargetHigh, restSeconds: restSeconds,
                suggestedWeightGrams: suggestedWeightGrams, suggestedReps: suggestedReps),
        ]
    }

    public init(programmeVersion: Int64, sessionName: String, exercises: [SyntheticExercise]) {
        self.programmeVersion = programmeVersion
        self.sessionName = sessionName
        self.exercises = exercises
    }

    public static let benchPress = SyntheticPlan()

    /// F3-01a: "Gym A (synthetic)", programme version 2. Every exercise is two dumbbells, weight
    /// per dumbbell, 8 to 12 reps.
    public static let gymA = SyntheticPlan(
        programmeVersion: 2, sessionName: "Gym A (synthetic)",
        exercises: [
            SyntheticExercise(
                exerciseKey: "db-bench-press", warmupSets: 1, workingSets: 3, repTargetLow: 8, repTargetHigh: 12,
                restSeconds: 120, suggestedWeightGrams: 28_000, suggestedReps: 8,
                warmupSuggestedWeightGrams: 14_000, warmupSuggestedReps: 10),
            SyntheticExercise(
                exerciseKey: "db-row", warmupSets: 0, workingSets: 3, repTargetLow: 8, repTargetHigh: 12,
                restSeconds: 90, suggestedWeightGrams: 26_000, suggestedReps: 10),
            SyntheticExercise(
                exerciseKey: "db-shoulder-press", warmupSets: 0, workingSets: 3, repTargetLow: 8, repTargetHigh: 12,
                restSeconds: 90, suggestedWeightGrams: 18_000, suggestedReps: 10),
        ])

    // The first exercise, for the single-exercise plan and its tests.
    public var exerciseKey: String {
        get { exercises[0].exerciseKey }
        set { exercises[0].exerciseKey = newValue }
    }
    public var equipmentKey: String {
        get { exercises[0].equipmentKey }
        set { exercises[0].equipmentKey = newValue }
    }
    public var loadConvention: LoadConvention {
        get { exercises[0].loadConvention }
        set { exercises[0].loadConvention = newValue }
    }
    public var implementCount: Int64 {
        get { exercises[0].implementCount }
        set { exercises[0].implementCount = newValue }
    }
    public var warmupSets: Int64 {
        get { exercises[0].warmupSets }
        set { exercises[0].warmupSets = newValue }
    }
    public var workingSets: Int64 {
        get { exercises[0].workingSets }
        set { exercises[0].workingSets = newValue }
    }
    public var repTargetLow: Int64 {
        get { exercises[0].repTargetLow }
        set { exercises[0].repTargetLow = newValue }
    }
    public var repTargetHigh: Int64 {
        get { exercises[0].repTargetHigh }
        set { exercises[0].repTargetHigh = newValue }
    }
    public var restSeconds: Int64 {
        get { exercises[0].restSeconds }
        set { exercises[0].restSeconds = newValue }
    }
    public var suggestedWeightGrams: Int64? {
        get { exercises[0].suggestedWeightGrams }
        set { exercises[0].suggestedWeightGrams = newValue }
    }
    public var suggestedReps: Int64? {
        get { exercises[0].suggestedReps }
        set { exercises[0].suggestedReps = newValue }
    }

    func rows(sessionID: UUID, exerciseIDs: [UUID]) -> PlanRows {
        var rows: [PlannedExerciseRow] = []
        for (index, exercise) in exercises.enumerated() where index < exerciseIDs.count {
            rows.append(exercise.row(id: exerciseIDs[index], position: Int64(index + 1)))
        }
        return PlanRows(
            session: PlannedSessionRow(id: sessionID, programmeVersion: programmeVersion, name: sessionName),
            exercises: rows)
    }

    /// A name, a positive version, one to twenty exercises, each in range.
    var isValid: Bool {
        guard programmeVersion > 0, !sessionName.isEmpty, (1...20).contains(exercises.count) else { return false }
        return rows(sessionID: UUID(), exerciseIDs: exercises.map { _ -> UUID in UUID() }).exercises
            .allSatisfy { row -> Bool in row.isValid }
    }
}

public struct SeededPlan: Equatable, Sendable {
    public let plannedSessionID: UUID
    public let plannedExerciseIDs: [UUID]
}

public struct SetSlot: Equatable, Sendable {
    public let occurrenceID: UUID
    public let ordinal: Int64
    public let kind: SlotKind
}

public struct StartedExercise: Equatable, Sendable {
    /// The performed exercise's own ID, never the planned exercise's.
    public let performedExerciseID: UUID
    public let plannedExerciseID: UUID?
    public let slots: [SetSlot]
}

public struct StartedWorkout: Equatable, Sendable {
    public let operationID: UUID
    public let sequence: Int64
    public let workoutID: UUID
    public let startedAtMs: Int64
    public let exercises: [StartedExercise]
}

/// The outcome of `confirmSet`, `correctSet` or `voidSet`.
public struct SetRecord: Equatable, Sendable {
    public let operationID: UUID
    public let sequence: Int64
    public let attemptID: UUID
    public let occurrenceID: UUID
    public let revision: Int64
    public let status: AttemptStatus
    /// The values the command recorded; nil for a void.
    public let values: SetValues?
    /// Set by `confirmSet` only: when the rest period that started with this set ends.
    public let restDeadlineMs: Int64?
}

public struct FinishedWorkout: Equatable, Sendable {
    public let operationID: UUID
    public let sequence: Int64
    public let workoutID: UUID
    public let finishedAtMs: Int64
}

public struct RestTimer: Equatable, Sendable {
    public let occurrenceID: UUID
    public let deadlineMs: Int64
}

public enum OutboxStatus: String, Sendable, CaseIterable {
    case pending, acknowledged, blocked
}

public struct OutboxEntry: Equatable, Sendable {
    public let operation: WorkoutOperation
    /// The exact bytes stored when the command committed. The link sends these, unchanged.
    public let wire: Data
    public let status: OutboxStatus
    /// The receipt's reason once the operation is acknowledged or blocked.
    public let reason: ReceiptReason?
}

// MARK: Summary

public struct SummarySet: Equatable, Sendable {
    public let attemptID: UUID
    public let occurrenceID: UUID
    public let ordinal: Int64
    /// The slot's number among the exercise's slots of its kind: working set 1, 2, 3 (extra
    /// sets included, after the planned ones), or warm-up 1, 2.
    public let number: Int64
    /// The slot was added beyond the plan (`addSet`).
    public let isExtra: Bool
    public let revision: Int64
    public let weightGrams: Int64
    public let reps: Int64
    public let rir: Int64?
}

public struct ExerciseSummary: Equatable, Sendable {
    public let performedExerciseID: UUID
    public let exerciseKey: String
    public let loadConvention: LoadConvention
    public let implementCount: Int64
    /// The plan's working sets.
    public let plannedSetCount: Int64
    /// Live attempts on working slots, planned and extra, in slot order. Warm-ups, voided
    /// attempts and plan suggestions are never here. These are counted.
    public let sets: [SummarySet]
    /// How many planned working slots hold a live attempt.
    public let loggedPlannedSetCount: Int64
    /// The live attempts in `sets` whose slot was added beyond the plan.
    public let extraSets: [SummarySet]
    /// Live attempts on warm-up slots, listed and never counted in reps, volume or completion.
    public let warmups: [SummarySet]
    public let totalReps: Int64
    /// weight × implement count × reps, summed. Nil for `total` and `bodyweightPlus`.
    public let volumeGramReps: Int64?
    /// Every planned working slot holds a live attempt. An extra set never makes up for a
    /// missing planned one.
    public let isComplete: Bool
    public let methodID: String
    public let dataRevision: Int64
    public let progression: String
    /// F3-02: the name in the plan version the workout was started from, if it has one.
    public internal(set) var exerciseName: String?
    /// F3-03: what was changed about this exercise in this workout.
    public internal(set) var change = ExerciseChange.none
    /// F3-03: the working sets that were its to do. The sets a swap handed over are the other
    /// exercise's, so they are not missing here; every other one is.
    public var dueSetCount: Int64 { plannedSetCount - change.handedOverSetCount }
}

public struct WorkoutSummary: Equatable, Sendable {
    public let workoutID: UUID
    public let status: WorkoutStatus
    /// The workout's revision: advanced by every operation applied to it on either device.
    public let dataRevision: Int64
    public let exercises: [ExerciseSummary]
    /// Working reps over every exercise.
    public let totalReps: Int64
    /// Volume over every exercise; nil when any exercise has none. F3-02: also nil for a workout
    /// from the phone's library with more than one exercise, whose loads are not one kind.
    public let volumeGramReps: Int64?
    /// Complete only when every planned working slot of every exercise has a live attempt.
    public let isComplete: Bool
}

/// The outcome of `addSet`.
public struct AddedSet: Equatable, Sendable {
    public let operationID: UUID
    public let sequence: Int64
    public let workoutID: UUID
    public let performedExerciseID: UUID
    public let occurrenceID: UUID
    public let ordinal: Int64
    public let kind: SlotKind
}

/// `strength.volume_load.v1` and the spike's progression candidate. Pure functions, so the watch
/// and the phone compute the same summary from the same rows.
public enum StrengthVolume {
    public static let methodID = "strength.volume_load.v1"

    static func volumeGramReps(_ sets: [SummarySet], convention: LoadConvention, implementCount: Int64) -> Int64? {
        if let whole = wholeLoadGramReps(sets, convention: convention) { return whole }
        guard convention == .perDumbbell else { return nil }
        var total: Int64 = 0
        for item in sets {
            total += item.weightGrams * implementCount * item.reps
        }
        return total
    }

    /// F3-02: the load as entered × reps, for the conventions that name the whole load. Meaningful
    /// within one exercise on one kind of equipment only.
    static func wholeLoadGramReps(_ sets: [SummarySet], convention: LoadConvention) -> Int64? {
        switch convention {
        case .barTotal, .machinePlates, .machineStack:
            return sets.reduce(Int64(0)) { total, item -> Int64 in total + item.weightGrams * item.reps }
        case .perDumbbell, .total, .bodyweightPlus:
            return nil
        }
    }

    /// A candidate for review, never an automatic load change.
    static func progression(_ sets: [SummarySet], plannedSetCount: Int64, repTargetHigh: Int64?) -> String {
        if Int64(sets.count) != plannedSetCount { return "INCOMPLETE_SESSION" }
        if Set(sets.map { item -> Int64 in item.weightGrams }).count != 1 { return "REVIEW_MIXED_LOAD" }
        guard let target = repTargetHigh else { return "NO_REP_TARGET" }
        if sets.contains(where: { item -> Bool in item.reps < target }) { return "REP_RANGE_TOP_NOT_MET" }
        if sets.contains(where: { item -> Bool in item.rir == nil }) { return "CHECK_EFFORT_BEFORE_PROGRESSION" }
        if sets.contains(where: { item -> Bool in (item.rir ?? 0) < 2 }) { return "HOLD_REVIEW_EFFORT" }
        return "REVIEW_CANDIDATE_INCREASE"
    }
}

// MARK: Watch commands

extension AppDatabase {
    /// F2 has one writer and no handover, so every workout is written by generation 1.
    static let writerGeneration: Int64 = 1

    func requireWatch() throws {
        guard identity.role == .watch else {
            throw StoreError.invalid("only the watch writes workouts")
        }
    }

    /// Stores the synthetic plan. Plan rows never change once written. Seeding another plan, with
    /// another token, leaves every earlier plan and its workouts as they are.
    public func seedSyntheticPlan(token: UUID, plan: SyntheticPlan = .benchPress) throws -> SeededPlan {
        try requireWatch()
        guard plan.isValid else { throw StoreError.invalid("the synthetic plan is out of range") }
        return try transaction("seedSyntheticPlan") { db -> SeededPlan in
            if let sessionID = try String.fetchOne(
                db, sql: "SELECT id FROM planned_session WHERE seed_token = ?", arguments: [token.uuidString])
            {
                guard let id = UUID(uuidString: sessionID),
                      let stored = try WorkoutRecords.loadPlan(db, sessionID: id),
                      stored.exercises.count == plan.exercises.count,
                      stored == plan.rows(sessionID: id, exerciseIDs: stored.exercises.map { row -> UUID in row.id })
                else { throw StoreError.conflict("token reused for a different command") }
                return SeededPlan(plannedSessionID: id, plannedExerciseIDs: stored.exercises.map { row -> UUID in row.id })
            }
            // A token belongs to one command: one already spent on a "+30 s" never seeds a plan.
            let spentOnRest = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM rest_extension WHERE token = ?)",
                arguments: [token.uuidString]) ?? false
            guard !spentOnRest else { throw StoreError.conflict("token reused for a different command") }
            let rows = plan.rows(sessionID: UUID(), exerciseIDs: plan.exercises.map { _ -> UUID in UUID() })
            try WorkoutRecords.insertPlan(db, rows, seedToken: token)
            return SeededPlan(
                plannedSessionID: rows.session.id, plannedExerciseIDs: rows.exercises.map { row -> UUID in row.id })
        }
    }

    /// The plan a new workout starts from: the highest programme version stored (the version 1
    /// plan when nothing newer exists). Nil when no plan is stored. F3-02: only the built-in
    /// plans; a plan received from the phone is started by its own ID.
    public func newestPlannedSessionID() throws -> UUID? {
        try dbQueue.read { db -> UUID? in try Self.newestPlannedSessionID(db) }
    }

    static func newestPlannedSessionID(_ db: Database) throws -> UUID? {
        guard let text = try String.fetchOne(
            db, sql: """
                SELECT id FROM planned_session
                WHERE id NOT IN (SELECT planned_session_id FROM received_plan_workout)
                ORDER BY programme_version DESC, rowid DESC LIMIT 1
                """)
        else { return nil }
        guard let id = UUID(uuidString: text) else { throw StoreError.corruptRecord("planned_session.id") }
        return id
    }

    /// Creates the workout, its performed exercises and their set slots from a plan. One active
    /// workout at a time.
    public func startWorkout(token: UUID, plannedSessionID: UUID, nowMs: Int64 = WallClock.nowMs()) throws -> StartedWorkout {
        try requireWatch()
        let me = identity
        return try transaction("startWorkout") { db -> StartedWorkout in
            try Self.startWorkoutIn(db, me, token: token, plannedSessionID: plannedSessionID, nowMs: nowMs)
        }
    }

    /// `startWorkout` inside a transaction the caller holds.
    static func startWorkoutIn(
        _ db: Database, _ me: InstallationIdentity, token: UUID, plannedSessionID: UUID, nowMs: Int64
    ) throws -> StartedWorkout {
        do {
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .startWorkout,
                      let body = BodyCoding.decode(StartWorkoutBody.self, prior),
                      body.plannedSessionID == plannedSessionID
                else { throw StoreError.conflict("token reused for a different command") }
                return Self.started(prior, body)
            }
            let active = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM workout WHERE status = 'active')") ?? false
            guard !active else { throw StoreError.conflict("a workout is already active") }
            guard let plan = try WorkoutRecords.loadPlan(db, sessionID: plannedSessionID) else {
                throw StoreError.invalid("unknown plan")
            }
            var exercises: [PerformedExerciseRow] = []
            for planned in plan.exercises {
                var occurrences: [OccurrenceRow] = []
                for ordinal in Int64(1)...(planned.warmupSets + planned.workingSets) {
                    let kind: SlotKind = ordinal <= planned.warmupSets ? .warmup : .working
                    occurrences.append(OccurrenceRow(id: UUID(), ordinal: ordinal, kind: kind))
                }
                exercises.append(PerformedExerciseRow(
                    id: UUID(), plannedExerciseID: planned.id, position: planned.position,
                    exerciseKey: planned.exerciseKey, equipmentKey: planned.equipmentKey,
                    loadConvention: planned.loadConvention, implementCount: planned.implementCount,
                    restSeconds: planned.restSeconds, occurrences: occurrences))
            }
            let body = StartWorkoutBody(
                startedAtMs: nowMs, plannedSessionID: plannedSessionID, plan: plan, exercises: exercises)
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .startWorkout, workoutID: UUID(),
                generation: Self.writerGeneration, body: try BodyCoding.encode(body))
            try WorkoutRecords.applyStart(db, operation, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            return Self.started(operation, body)
        }
    }

    /// Records a set on an empty slot. The attempt, its operation and the rest deadline commit in
    /// one transaction; only then does this return.
    public func confirmSet(token: UUID, occurrenceID: UUID, values: SetValues, nowMs: Int64 = WallClock.nowMs()) throws -> SetRecord {
        try requireWatch()
        try values.validate()
        let me = identity
        return try transaction("confirmSet") { db -> SetRecord in
            try Self.confirmSetIn(db, me, token: token, occurrenceID: occurrenceID, values: values, nowMs: nowMs)
        }
    }

    /// F3-01b fix round, item 1: an extra set or warm-up chosen from Actions. Its slot is added
    /// and its set logged in ONE transaction: the occurrence, the attempt, both operations in the
    /// outbox and the rest commit together or not at all, so a failure or a kill leaves nothing.
    /// Each step keeps its own token: a retry with the same two tokens returns the first result
    /// and writes nothing.
    public func addAndConfirmSet(
        addToken: UUID, confirmToken: UUID, performedExerciseID: UUID, kind: SlotKind, values: SetValues,
        nowMs: Int64 = WallClock.nowMs()
    ) throws -> SetRecord {
        try requireWatch()
        try values.validate()
        let me = identity
        return try transaction("addAndConfirmSet") { db -> SetRecord in
            let added = try Self.addSetIn(
                db, me, token: addToken, performedExerciseID: performedExerciseID, kind: kind, nowMs: nowMs)
            return try Self.confirmSetIn(
                db, me, token: confirmToken, occurrenceID: added.occurrenceID, values: values, nowMs: nowMs)
        }
    }

    /// `confirmSet` inside a transaction the caller holds.
    static func confirmSetIn(
        _ db: Database, _ me: InstallationIdentity, token: UUID, occurrenceID: UUID, values: SetValues, nowMs: Int64
    ) throws -> SetRecord {
        do {
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .confirmSet,
                      let body = BodyCoding.decode(ConfirmSetBody.self, prior),
                      body.occurrenceID == occurrenceID, body.values == values
                else { throw StoreError.conflict("token reused for a different command") }
                // A set logged after the finish started no rest.
                let loggedAfterFinish = try Bool.fetchOne(
                    db, sql: """
                        SELECT EXISTS (SELECT 1 FROM operation_outbox
                            WHERE workout_id = ? AND kind = 'finishWorkout' AND sequence < ?)
                        """,
                    arguments: [prior.workoutID.uuidString, prior.sequence]) ?? false
                // F3-01b: the deadline this command returned the first time, as stored with it, so
                // "+30 s" or a changed setting since never changes a retry's answer. A set logged
                // before v4 has no stored rest: its rest was always the exercise's.
                let deadline: Int64?
                if let stored = try Row.fetchOne(
                    db, sql: "SELECT deadline_ms FROM confirm_rest WHERE operation_id = ?",
                    arguments: [prior.operationID.uuidString])
                {
                    deadline = stored["deadline_ms"]
                } else {
                    let restSeconds = try Self.restSeconds(db, occurrenceID: occurrenceID)
                    deadline = try loggedAfterFinish
                        ? nil : Self.restDeadline(confirmedAtMs: body.confirmedAtMs, restSeconds: restSeconds)
                }
                return SetRecord(
                    operationID: prior.operationID, sequence: prior.sequence, attemptID: body.attemptID,
                    occurrenceID: occurrenceID, revision: 1, status: .live, values: body.values,
                    restDeadlineMs: deadline)
            }
            guard let slot = try Row.fetchOne(
                db, sql: """
                    SELECT e.workout_id, e.rest_seconds, o.kind, w.status, w.writer_generation,
                           (SELECT s.warmup_rest_seconds FROM watch_setting s WHERE s.id = 1) AS warmup_rest_seconds
                    FROM set_occurrence o
                    JOIN performed_exercise e ON e.id = o.performed_exercise_id
                    JOIN workout w ON w.id = e.workout_id
                    WHERE o.id = ?
                    """,
                arguments: [occurrenceID.uuidString])
            else { throw StoreError.invalid("unknown set slot") }
            try Self.requireLoad(db, values, occurrenceID: occurrenceID)
            let workoutID = try uuid(slot, "workout_id")
            let restSeconds = try Self.effectiveRestSeconds(slot)
            let status: String = slot["status"]
            let generation: Int64 = slot["writer_generation"]
            // The confirmation time travels in the operation; checked here in either state, before
            // anything is written, so the phone never refuses a set the watch kept.
            guard nowMs >= 0 else { throw StoreError.invalid("the clock reading is out of range") }
            // F3-01a: a forgotten set may be logged on a finished workout. It never starts a rest.
            let startsRest = status == WorkoutStatus.active.rawValue
            let hasLive = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM set_attempt WHERE occurrence_id = ? AND status = 'live')",
                arguments: [occurrenceID.uuidString]) ?? false
            guard !hasLive else { throw StoreError.conflict("the slot already has a live set") }
            // A slot logged before holds only voided attempts. The new attempt follows the latest.
            var priorAttemptID: UUID?
            if let latest = try String.fetchOne(
                db, sql: """
                    SELECT a.id FROM set_attempt a
                    WHERE a.occurrence_id = ?
                      AND NOT EXISTS (SELECT 1 FROM set_attempt b WHERE b.prior_attempt_id = a.id)
                    """,
                arguments: [occurrenceID.uuidString])
            {
                guard let id = UUID(uuidString: latest) else { throw StoreError.corruptRecord("set_attempt.id") }
                priorAttemptID = id
            }
            let deadline: Int64? = try startsRest
                ? Self.restDeadline(confirmedAtMs: nowMs, restSeconds: restSeconds) : nil
            let body = ConfirmSetBody(
                attemptID: UUID(), occurrenceID: occurrenceID, priorAttemptID: priorAttemptID,
                values: values, confirmedAtMs: nowMs)
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .confirmSet, workoutID: workoutID,
                generation: generation, body: try BodyCoding.encode(body))
            try WorkoutRecords.applyConfirm(db, workoutID: workoutID, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            if let deadline {
                try db.execute(
                    sql: "UPDATE workout SET rest_occurrence_id = ?, rest_deadline_ms = ? WHERE id = ?",
                    arguments: [occurrenceID.uuidString, deadline, workoutID.uuidString])
            }
            // The rest this command started, kept with it for a retry. Watch-local.
            try db.execute(
                sql: "INSERT INTO confirm_rest (operation_id, occurrence_id, rest_seconds, deadline_ms) VALUES (?, ?, ?, ?)",
                arguments: [operation.operationID.uuidString, occurrenceID.uuidString, restSeconds, deadline])
            return SetRecord(
                operationID: operation.operationID, sequence: operation.sequence, attemptID: body.attemptID,
                occurrenceID: occurrenceID, revision: 1, status: .live, values: values, restDeadlineMs: deadline)
        }
    }

    /// F3-01b fix round, item 2: the rest a confirmed set starts. A warm-up rests for the watch's
    /// warm-up rest (D5); a working set for its exercise's rest, which the plan sets. The watch's
    /// default rest applies only to an exercise with no rest of its own, and every stored
    /// exercise has one (the column is NOT NULL).
    static func effectiveRestSeconds(_ slot: Row) throws -> Int64 {
        let kind: String = slot["kind"]
        let exerciseRest: Int64 = slot["rest_seconds"]
        guard kind == SlotKind.warmup.rawValue else { return exerciseRest }
        let warmupRest: Int64? = slot["warmup_rest_seconds"]
        guard let warmupRest else { throw StoreError.corruptRecord("watch_setting") }
        return warmupRest
    }

    /// Changes the values of a live attempt at `expectedRevision`. Allowed after finishing.
    public func correctSet(
        token: UUID, attemptID: UUID, expectedRevision: Int64, values: SetValues, nowMs: Int64 = WallClock.nowMs()
    ) throws -> SetRecord {
        try requireWatch()
        try values.validate()
        guard expectedRevision > 0 else { throw StoreError.invalid("expected revision must be positive") }
        let me = identity
        return try transaction("correctSet") { db -> SetRecord in
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .correctSet,
                      let body = BodyCoding.decode(CorrectSetBody.self, prior),
                      body.attemptID == attemptID, body.expectedRevision == expectedRevision, body.values == values
                else { throw StoreError.conflict("token reused for a different command") }
                return SetRecord(
                    operationID: prior.operationID, sequence: prior.sequence, attemptID: attemptID,
                    occurrenceID: body.occurrenceID, revision: expectedRevision + 1, status: .live,
                    values: body.values, restDeadlineMs: nil)
            }
            let attempt = try Self.attemptForCommand(db, attemptID)
            guard attempt.status == .live else { throw StoreError.conflict("a voided set cannot change") }
            guard attempt.revision == expectedRevision else {
                throw StoreError.conflict("the set has changed since that revision")
            }
            try Self.requireLoad(db, values, occurrenceID: attempt.occurrenceID)
            let body = CorrectSetBody(
                attemptID: attemptID, occurrenceID: attempt.occurrenceID, expectedRevision: expectedRevision, values: values)
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .correctSet, workoutID: attempt.workoutID,
                generation: attempt.generation, body: try BodyCoding.encode(body))
            try WorkoutRecords.applyCorrect(db, workoutID: attempt.workoutID, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            return SetRecord(
                operationID: operation.operationID, sequence: operation.sequence, attemptID: attemptID,
                occurrenceID: attempt.occurrenceID, revision: expectedRevision + 1, status: .live,
                values: values, restDeadlineMs: nil)
        }
    }

    /// Voids a live attempt. It is never changed again; logging the slot again creates a new attempt.
    /// Clears the rest deadline only if it belongs to this attempt's slot.
    public func voidSet(token: UUID, attemptID: UUID, expectedRevision: Int64, nowMs: Int64 = WallClock.nowMs()) throws -> SetRecord {
        try requireWatch()
        guard expectedRevision > 0 else { throw StoreError.invalid("expected revision must be positive") }
        let me = identity
        return try transaction("voidSet") { db -> SetRecord in
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .voidSet,
                      let body = BodyCoding.decode(VoidSetBody.self, prior),
                      body.attemptID == attemptID, body.expectedRevision == expectedRevision
                else { throw StoreError.conflict("token reused for a different command") }
                return SetRecord(
                    operationID: prior.operationID, sequence: prior.sequence, attemptID: attemptID,
                    occurrenceID: body.occurrenceID, revision: expectedRevision + 1, status: .voided,
                    values: nil, restDeadlineMs: nil)
            }
            let attempt = try Self.attemptForCommand(db, attemptID)
            guard attempt.status != .voided else { throw StoreError.conflict("a voided set cannot change") }
            guard expectedRevision == attempt.revision else {
                throw StoreError.conflict("the set has changed since that revision")
            }
            let body = VoidSetBody(attemptID: attemptID, occurrenceID: attempt.occurrenceID, expectedRevision: expectedRevision)
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .voidSet, workoutID: attempt.workoutID,
                generation: attempt.generation, body: try BodyCoding.encode(body))
            try WorkoutRecords.applyVoid(db, workoutID: attempt.workoutID, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            try db.execute(
                sql: """
                    UPDATE workout SET rest_occurrence_id = NULL, rest_deadline_ms = NULL
                    WHERE id = ? AND rest_occurrence_id = ?
                    """,
                arguments: [attempt.workoutID.uuidString, attempt.occurrenceID.uuidString])
            return SetRecord(
                operationID: operation.operationID, sequence: operation.sequence, attemptID: attemptID,
                occurrenceID: attempt.occurrenceID, revision: expectedRevision + 1, status: .voided,
                values: nil, restDeadlineMs: nil)
        }
    }

    /// Finishes the active workout. Its sets can still be corrected or voided afterwards; no new
    /// set can be confirmed on it.
    public func finishWorkout(token: UUID, workoutID: UUID, nowMs: Int64 = WallClock.nowMs()) throws -> FinishedWorkout {
        try requireWatch()
        let me = identity
        return try transaction("finishWorkout") { db -> FinishedWorkout in
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .finishWorkout, prior.workoutID == workoutID,
                      let body = BodyCoding.decode(FinishWorkoutBody.self, prior)
                else { throw StoreError.conflict("token reused for a different command") }
                return FinishedWorkout(
                    operationID: prior.operationID, sequence: prior.sequence, workoutID: workoutID,
                    finishedAtMs: body.finishedAtMs)
            }
            guard let row = try Row.fetchOne(
                db, sql: "SELECT status, writer_generation FROM workout WHERE id = ?",
                arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            let status: String = row["status"]
            let generation: Int64 = row["writer_generation"]
            guard status == WorkoutStatus.active.rawValue else { throw StoreError.conflict("the workout is finished") }
            let body = FinishWorkoutBody(finishedAtMs: nowMs)
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .finishWorkout, workoutID: workoutID,
                generation: generation, body: try BodyCoding.encode(body))
            try WorkoutRecords.applyFinish(db, workoutID: workoutID, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            return FinishedWorkout(
                operationID: operation.operationID, sequence: operation.sequence, workoutID: workoutID,
                finishedAtMs: nowMs)
        }
    }

    /// F3-01a: adds a set slot to an exercise beyond the plan, a working set or a warm-up, with a
    /// new ID and the next ordinal. The slot and its operation commit in one transaction. Allowed
    /// on a finished workout, so a forgotten set can be added and logged.
    public func addSet(
        token: UUID, performedExerciseID: UUID, kind: SlotKind, nowMs: Int64 = WallClock.nowMs()
    ) throws -> AddedSet {
        try requireWatch()
        let me = identity
        return try transaction("addSet") { db -> AddedSet in
            try Self.addSetIn(db, me, token: token, performedExerciseID: performedExerciseID, kind: kind, nowMs: nowMs)
        }
    }

    /// `addSet` inside a transaction the caller holds.
    static func addSetIn(
        _ db: Database, _ me: InstallationIdentity, token: UUID, performedExerciseID: UUID, kind: SlotKind, nowMs: Int64
    ) throws -> AddedSet {
        do {
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .addSet,
                      let body = BodyCoding.decode(AddSetBody.self, prior),
                      body.performedExerciseID == performedExerciseID, body.kind == kind
                else { throw StoreError.conflict("token reused for a different command") }
                return Self.added(prior, body)
            }
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT e.workout_id, w.writer_generation,
                           (SELECT COALESCE(MAX(o.ordinal), 0) FROM set_occurrence o
                            WHERE o.performed_exercise_id = e.id) AS last_ordinal
                    FROM performed_exercise e
                    JOIN workout w ON w.id = e.workout_id
                    WHERE e.id = ?
                    """,
                arguments: [performedExerciseID.uuidString])
            else { throw StoreError.invalid("unknown exercise") }
            let workoutID = try uuid(row, "workout_id")
            let generation: Int64 = row["writer_generation"]
            let lastOrdinal: Int64 = row["last_ordinal"]
            // Always a new slot after every existing one: a planned or voided slot is never reused.
            let body = AddSetBody(
                occurrenceID: UUID(), performedExerciseID: performedExerciseID, ordinal: lastOrdinal + 1, kind: kind)
            guard body.isValid else { throw StoreError.invalid("the exercise has too many sets") }
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .addSet, workoutID: workoutID,
                generation: generation, body: try BodyCoding.encode(body))
            try WorkoutRecords.applyAddSet(db, operation, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            return Self.added(operation, body)
        }
    }

    /// The length of one "+30 s".
    public static let restExtensionMs: Int64 = 30_000

    /// F3-01a: "+30 s". Moves the end of the current rest 30 s later: from its deadline, or from
    /// now if the rest is already over. Only for the rest named by `attemptID` and `deadlineMs`
    /// (the live set it follows and the end it had when the button was drawn); any other is
    /// refused. The same token extends once: a retry returns the first result.
    ///
    /// Local to the watch and not replicated: the phone holds no rest state and shows none, and
    /// the rest is not part of the summary or the workout's revision.
    public func extendRest(
        token: UUID, workoutID: UUID, attemptID: UUID, deadlineMs: Int64, nowMs: Int64 = WallClock.nowMs()
    ) throws -> RestTimer {
        try requireWatch()
        return try transaction("extendRest") { db -> RestTimer in
            if let prior = try Row.fetchOne(
                db, sql: """
                    SELECT workout_id, occurrence_id, attempt_id, deadline_before_ms, deadline_after_ms
                    FROM rest_extension WHERE token = ?
                    """,
                arguments: [token.uuidString])
            {
                let before: Int64 = prior["deadline_before_ms"]
                let after: Int64 = prior["deadline_after_ms"]
                guard try uuid(prior, "workout_id") == workoutID, try uuid(prior, "attempt_id") == attemptID,
                      before == deadlineMs
                else { throw StoreError.conflict("token reused for a different command") }
                return RestTimer(occurrenceID: try uuid(prior, "occurrence_id"), deadlineMs: after)
            }
            // A token belongs to one command: one already spent on an operation never extends a rest.
            let operationToken = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM operation_outbox WHERE operation_id = ?)",
                arguments: [token.uuidString]) ?? false
            guard !operationToken else { throw StoreError.conflict("token reused for a different command") }
            // Nor one that seeded a plan.
            let seedToken = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM planned_session WHERE seed_token = ?)",
                arguments: [token.uuidString]) ?? false
            guard !seedToken else { throw StoreError.conflict("token reused for a different command") }
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT w.status, w.rest_occurrence_id, w.rest_deadline_ms, a.id AS live_attempt_id
                    FROM workout w
                    LEFT JOIN set_attempt a ON a.occurrence_id = w.rest_occurrence_id AND a.status = 'live'
                    WHERE w.id = ?
                    """,
                arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            let status: String = row["status"]
            let occurrenceText: String? = row["rest_occurrence_id"]
            let storedDeadline: Int64? = row["rest_deadline_ms"]
            let liveAttempt: String? = row["live_attempt_id"]
            guard status == WorkoutStatus.active.rawValue else { throw StoreError.conflict("the workout is finished") }
            guard let occurrenceText, let storedDeadline, storedDeadline == deadlineMs,
                  liveAttempt == attemptID.uuidString,
                  let occurrenceID = UUID(uuidString: occurrenceText)
            else { throw StoreError.conflict("that rest is no longer the current one") }
            let (extended, overflow) = max(storedDeadline, nowMs).addingReportingOverflow(Self.restExtensionMs)
            guard nowMs >= 0, !overflow else { throw StoreError.invalid("the clock reading is out of range") }
            try db.execute(
                sql: """
                    UPDATE workout SET rest_deadline_ms = ?
                    WHERE rest_occurrence_id = ? AND rest_deadline_ms = ? AND id = ?
                    """,
                arguments: [extended, occurrenceText, storedDeadline, workoutID.uuidString])
            guard db.changesCount == 1 else { throw StoreError.storage("the rest was not extended") }
            let values: [(any DatabaseValueConvertible)?] = [
                token.uuidString, workoutID.uuidString, occurrenceText, attemptID.uuidString, storedDeadline,
                extended, nowMs,
            ]
            try db.execute(
                sql: """
                    INSERT INTO rest_extension (token, workout_id, occurrence_id, attempt_id, deadline_before_ms,
                        deadline_after_ms, created_at_ms)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: StatementArguments(values))
            return RestTimer(occurrenceID: occurrenceID, deadlineMs: extended)
        }
    }

    // MARK: Reads

    public func restTimer(workoutID: UUID) throws -> RestTimer? {
        try dbQueue.read { db -> RestTimer? in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT rest_occurrence_id, rest_deadline_ms FROM workout WHERE id = ?",
                arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            let occurrence: String? = row["rest_occurrence_id"]
            let deadline: Int64? = row["rest_deadline_ms"]
            guard let occurrence, let deadline else { return nil }
            guard let id = UUID(uuidString: occurrence) else { throw StoreError.corruptRecord("rest_occurrence_id") }
            return RestTimer(occurrenceID: id, deadlineMs: deadline)
        }
    }

    /// Operations not yet acknowledged or blocked, in sequence order. Empty on the phone.
    public func pendingOperations() throws -> [OutboxEntry] {
        try outbox(.pending)
    }

    /// For Diagnostics: every operation without a final receipt, also those held back until the phone
    /// is updated, which `pendingOperations` leaves out.
    public func pendingOperationCount() throws -> Int {
        try dbQueue.read { db -> Int in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM operation_outbox WHERE status = 'pending'") ?? 0
        }
    }

    /// Operations the phone refused. They stay listed so the person can see them.
    public func blockedOperations() throws -> [OutboxEntry] {
        try outbox(.blocked)
    }

    /// F3-03: the pending ones without those the phone has not said it takes (`sendable`).
    func outbox(_ status: OutboxStatus) throws -> [OutboxEntry] {
        try dbQueue.read { db -> [OutboxEntry] in
            let rows = try Row.fetchAll(
                db, sql: """
                    SELECT wire, status, receipt_reason,
                           EXISTS (SELECT 1 FROM workout_change)
                           AND NOT EXISTS (SELECT 1 FROM phone_support WHERE kind = 'changeWorkout') AS holds_back
                    FROM operation_outbox WHERE status = ? ORDER BY sequence
                    """,
                arguments: [status.rawValue])
            let entries = try rows.map { row -> OutboxEntry in
                let wire: Data = row["wire"]
                let reasonText: String? = row["receipt_reason"]
                guard case .operation(let operation) = try LinkWire.decode(wire) else {
                    throw StoreError.corruptRecord("operation_outbox.wire")
                }
                var reason: ReceiptReason?
                if let reasonText {
                    guard let parsed = ReceiptReason(rawValue: reasonText) else {
                        throw StoreError.corruptRecord("operation_outbox.receipt_reason")
                    }
                    reason = parsed
                }
                return OutboxEntry(operation: operation, wire: wire, status: status, reason: reason)
            }
            guard status == .pending, let first = rows.first, first["holds_back"] as Bool else { return entries }
            return try Self.sendable(db, entries)
        }
    }

    /// Computed on read, in one read transaction, from the live attempts on working slots.
    /// The watch and the phone both use this function.
    public func summary(workoutID: UUID) throws -> WorkoutSummary {
        try dbQueue.read { db -> WorkoutSummary in
            try Self.summary(db, workoutID: workoutID)
        }
    }

    static func summary(_ db: Database, workoutID: UUID) throws -> WorkoutSummary {
        try summaryAndLayout(db, workoutID: workoutID).summary
    }

    /// F3-03: with the layout it was made from, nil for a workout that was not changed.
    static func summaryAndLayout(
        _ db: Database, workoutID: UUID
    ) throws -> (summary: WorkoutSummary, layout: WorkoutLayout?) {
        guard let workoutRow = try Row.fetchOne(
            db, sql: "SELECT status, revision FROM workout WHERE id = ?", arguments: [workoutID.uuidString])
        else { throw StoreError.invalid("unknown workout") }
        let statusText: String = workoutRow["status"]
        // The workout's own revision, not the store-wide counter, so that two databases that
        // agree on this workout report the same revision whatever else they hold.
        let dataRevision: Int64 = workoutRow["revision"]
        guard let status = WorkoutStatus(rawValue: statusText) else { throw StoreError.corruptRecord("workout.status") }
        var exerciseRows = try Row.fetchAll(
            db, sql: """
                SELECT e.id, e.exercise_key, e.load_convention, e.implement_count,
                       EXISTS (SELECT 1 FROM workout_change c WHERE c.workout_id = e.workout_id) AS is_changed,
                       p.working_sets, COALESCE(p.rep_target_high, (SELECT s.rep_target_high FROM swapped_exercise s
                                                                    WHERE s.performed_exercise_id = e.id)) AS rep_target_high,
                       COALESCE((SELECT d.name FROM planned_exercise_detail d
                                 WHERE d.planned_exercise_id = e.planned_exercise_id),
                                (SELECT s.name FROM swapped_exercise s
                                 WHERE s.performed_exercise_id = e.id)) AS exercise_name,
                       (SELECT COUNT(*) FROM set_occurrence s
                        WHERE s.performed_exercise_id = e.id AND s.kind = 'working'
                          AND NOT EXISTS (SELECT 1 FROM set_occurrence_added x WHERE x.occurrence_id = s.id)
                       ) AS working_slots
                FROM performed_exercise e
                LEFT JOIN planned_exercise p ON p.id = e.planned_exercise_id
                WHERE e.workout_id = ?
                ORDER BY e.position
                """,
            arguments: [workoutID.uuidString])
        // An exercise whose swap was undone is no part of the workout, so not of its volume either.
        var layout: WorkoutLayout?
        if let first = exerciseRows.first, first["is_changed"] as Bool {
            let today = try workoutLayout(db, workoutID: workoutID)
            exerciseRows = try exerciseRows.filter { row -> Bool in
                let id = try uuid(row, "id")
                return today?.order.contains(id) ?? true
            }
            layout = today
        }
        var exercises: [ExerciseSummary] = []
        var workoutReps: Int64 = 0
        var workoutVolume: Int64? = 0
        var workoutComplete = true
        for row in exerciseRows {
            let exerciseID = try uuid(row, "id")
            let exerciseKey: String = row["exercise_key"]
            let conventionText: String = row["load_convention"]
            let implementCount: Int64 = row["implement_count"]
            let plannedWorkingSets: Int64? = row["working_sets"]
            let repTargetHigh: Int64? = row["rep_target_high"]
            let workingSlots: Int64 = row["working_slots"]
            let exerciseName: String? = row["exercise_name"]
            if exerciseName != nil, exerciseRows.count > 1 { workoutVolume = nil }
            guard let convention = LoadConvention(rawValue: conventionText) else {
                throw StoreError.corruptRecord("performed_exercise.load_convention")
            }
            let sets = try Row.fetchAll(
                db, sql: """
                    SELECT a.id, a.occurrence_id, o.ordinal, a.revision, a.weight_grams, a.reps, a.rir,
                           \(slotNumberColumn), \(slotAddedColumn)
                    FROM set_attempt a
                    JOIN set_occurrence o ON o.id = a.occurrence_id
                    WHERE o.performed_exercise_id = ?
                      AND a.status = 'live'
                      AND o.kind = 'working'
                    ORDER BY o.ordinal
                    """,
                arguments: [exerciseID.uuidString]
            ).map { setRow -> SummarySet in try summarySet(setRow) }
            let warmups = try Row.fetchAll(
                db, sql: """
                    SELECT a.id, a.occurrence_id, o.ordinal, a.revision, a.weight_grams, a.reps, a.rir,
                           \(slotNumberColumn), \(slotAddedColumn)
                    FROM set_attempt a
                    JOIN set_occurrence o ON o.id = a.occurrence_id
                    WHERE o.performed_exercise_id = ? AND a.status = 'live' AND o.kind = 'warmup'
                    ORDER BY o.ordinal
                    """,
                arguments: [exerciseID.uuidString]
            ).map { setRow -> SummarySet in try summarySet(setRow) }
            let plannedSetCount = plannedWorkingSets ?? workingSlots
            // Completion and the progression candidate look at the planned slots only: an extra
            // set is counted in reps and volume but never stands in for a missing planned set.
            let plannedSets = sets.filter { item -> Bool in !item.isExtra }
            let extraSets = sets.filter { item -> Bool in item.isExtra }
            let isComplete = Int64(plannedSets.count) == plannedSetCount
            var totalReps: Int64 = 0
            for item in sets { totalReps += item.reps }
            let volume = StrengthVolume.volumeGramReps(sets, convention: convention, implementCount: implementCount)
            exercises.append(ExerciseSummary(
                performedExerciseID: exerciseID, exerciseKey: exerciseKey, loadConvention: convention,
                implementCount: implementCount, plannedSetCount: plannedSetCount, sets: sets,
                loggedPlannedSetCount: Int64(plannedSets.count), extraSets: extraSets, warmups: warmups,
                totalReps: totalReps, volumeGramReps: volume, isComplete: isComplete,
                methodID: StrengthVolume.methodID, dataRevision: dataRevision,
                progression: StrengthVolume.progression(
                    plannedSets, plannedSetCount: plannedSetCount, repTargetHigh: repTargetHigh)))
            exercises[exercises.count - 1].exerciseName = exerciseName
            workoutReps += totalReps
            if let part = volume, let sum = workoutVolume {
                workoutVolume = sum + part
            } else {
                workoutVolume = nil
            }
            if !isComplete { workoutComplete = false }
        }
        if let layout {
            exercises = layout.arrange(exercises.map { item -> (id: UUID, item: ExerciseSummary) in
                (id: item.performedExerciseID, item: item)
            })
            for index in exercises.indices {
                exercises[index].change = layout.change(exercises[index].performedExerciseID)
            }
            workoutComplete = exercises.allSatisfy { item -> Bool in item.loggedPlannedSetCount == item.dueSetCount }
        }
        let summary = WorkoutSummary(
            workoutID: workoutID, status: status, dataRevision: dataRevision, exercises: exercises,
            totalReps: workoutReps, volumeGramReps: workoutVolume, isComplete: workoutComplete)
        return (summary: summary, layout: layout)
    }

    /// The slot's number among its exercise's slots of the same kind, for a query over `o`.
    static let slotNumberColumn = """
        (SELECT COUNT(*) FROM set_occurrence n
         WHERE n.performed_exercise_id = o.performed_exercise_id AND n.kind = o.kind AND n.ordinal <= o.ordinal
        ) AS slot_number
        """

    /// Whether the slot `o` was added beyond the plan.
    static let slotAddedColumn = """
        EXISTS (SELECT 1 FROM set_occurrence_added x WHERE x.occurrence_id = o.id) AS slot_added
        """

    static func summarySet(_ row: Row) throws -> SummarySet {
        let ordinal: Int64 = row["ordinal"]
        let number: Int64 = row["slot_number"]
        let added: Bool = row["slot_added"]
        let revision: Int64 = row["revision"]
        let weightGrams: Int64 = row["weight_grams"]
        let reps: Int64 = row["reps"]
        let rir: Int64? = row["rir"]
        return SummarySet(
            attemptID: try uuid(row, "id"), occurrenceID: try uuid(row, "occurrence_id"), ordinal: ordinal,
            number: number, isExtra: added, revision: revision, weightGrams: weightGrams, reps: reps, rir: rir)
    }

    // MARK: Helpers

    static func added(_ operation: WorkoutOperation, _ body: AddSetBody) -> AddedSet {
        AddedSet(
            operationID: operation.operationID, sequence: operation.sequence, workoutID: operation.workoutID,
            performedExerciseID: body.performedExerciseID, occurrenceID: body.occurrenceID, ordinal: body.ordinal,
            kind: body.kind)
    }

    static func started(_ operation: WorkoutOperation, _ body: StartWorkoutBody) -> StartedWorkout {
        StartedWorkout(
            operationID: operation.operationID, sequence: operation.sequence, workoutID: operation.workoutID,
            startedAtMs: body.startedAtMs,
            exercises: body.exercises.map { exercise -> StartedExercise in
                StartedExercise(
                    performedExerciseID: exercise.id, plannedExerciseID: exercise.plannedExerciseID,
                    slots: exercise.occurrences.map { occurrence -> SetSlot in
                        SetSlot(occurrenceID: occurrence.id, ordinal: occurrence.ordinal, kind: occurrence.kind)
                    })
            })
    }

    static func restDeadline(confirmedAtMs: Int64, restSeconds: Int64) throws -> Int64 {
        let (deadline, overflow) = confirmedAtMs.addingReportingOverflow(restSeconds * 1000)
        guard confirmedAtMs >= 0, !overflow else { throw StoreError.invalid("the clock reading is out of range") }
        return deadline
    }

    static func restSeconds(_ db: Database, occurrenceID: UUID) throws -> Int64 {
        guard let seconds = try Int64.fetchOne(
            db, sql: """
                SELECT e.rest_seconds FROM set_occurrence o
                JOIN performed_exercise e ON e.id = o.performed_exercise_id
                WHERE o.id = ?
                """,
            arguments: [occurrenceID.uuidString])
        else { throw StoreError.corruptRecord("set_occurrence") }
        return seconds
    }

    struct CommandAttempt {
        let occurrenceID: UUID
        let workoutID: UUID
        let revision: Int64
        let status: AttemptStatus
        let generation: Int64
    }

    static func attemptForCommand(_ db: Database, _ attemptID: UUID) throws -> CommandAttempt {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT a.occurrence_id, a.revision, a.status, e.workout_id, w.writer_generation
                FROM set_attempt a
                JOIN set_occurrence o ON o.id = a.occurrence_id
                JOIN performed_exercise e ON e.id = o.performed_exercise_id
                JOIN workout w ON w.id = e.workout_id
                WHERE a.id = ?
                """,
            arguments: [attemptID.uuidString])
        else { throw StoreError.invalid("unknown set") }
        let revision: Int64 = row["revision"]
        let statusText: String = row["status"]
        let generation: Int64 = row["writer_generation"]
        guard let status = AttemptStatus(rawValue: statusText) else { throw StoreError.corruptRecord("set_attempt.status") }
        return CommandAttempt(
            occurrenceID: try uuid(row, "occurrence_id"), workoutID: try uuid(row, "workout_id"),
            revision: revision, status: status, generation: generation)
    }

    /// The operation an earlier call with this token committed, decoded from its stored bytes.
    static func outboxOperation(_ db: Database, _ operationID: UUID) throws -> WorkoutOperation? {
        guard let wire = try Data.fetchOne(
            db, sql: "SELECT wire FROM operation_outbox WHERE operation_id = ?", arguments: [operationID.uuidString])
        else { return nil }
        guard case .operation(let operation) = try LinkWire.decode(wire) else {
            throw StoreError.corruptRecord("operation_outbox.wire")
        }
        return operation
    }

    static func makeOperation(
        _ db: Database, _ me: InstallationIdentity, token: UUID, kind: OperationKind, workoutID: UUID,
        generation: Int64, body: Data
    ) throws -> WorkoutOperation {
        // A token belongs to one command: one already spent on a "+30 s" is never an operation's.
        let extensionToken = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM rest_extension WHERE token = ?)", arguments: [token.uuidString]) ?? false
        guard !extensionToken else { throw StoreError.conflict("token reused for a different command") }
        let sequence = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(sequence), 0) + 1 FROM operation_outbox") ?? 1
        return WorkoutOperation(
            operationID: token, senderInstallationID: me.installationID, senderEpoch: me.databaseEpoch,
            sequence: sequence, writerGeneration: generation, workoutID: workoutID, kind: kind, body: body)
    }

    /// Stores the operation's exact wire bytes. Refuses one too large to send, so nothing is kept
    /// that could never be delivered.
    static func insertOutbox(_ db: Database, _ operation: WorkoutOperation, nowMs: Int64) throws {
        let wire = try LinkWire.encode(.operation(operation))
        guard wire.count <= LinkWire.maximumOperationBytes else {
            throw StoreError.invalid("the operation is too large to send")
        }
        let values: [(any DatabaseValueConvertible)?] = [
            operation.operationID.uuidString, operation.sequence, operation.kind.rawValue,
            operation.workoutID.uuidString, wire, nowMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO operation_outbox (operation_id, sequence, kind, workout_id, wire, created_at_ms, status)
                VALUES (?, ?, ?, ?, ?, ?, 'pending')
                """,
            arguments: StatementArguments(values))
    }
}

// MARK: Applying an operation (shared by the watch's commands and the phone's ingest)

enum WorkoutRecords {
    /// Advances the store-wide data revision and the workout's own revision together.
    static func bumpRevisions(_ db: Database, workoutID: UUID) throws {
        try db.execute(sql: "UPDATE store_state SET data_revision = data_revision + 1 WHERE id = 1")
        try db.execute(
            sql: "UPDATE workout SET revision = revision + 1 WHERE id = ?", arguments: [workoutID.uuidString])
        guard db.changesCount == 1 else { throw StoreError.storage("the workout revision did not advance") }
    }

    static func insertPlan(_ db: Database, _ plan: PlanRows, seedToken: UUID?) throws {
        let sessionValues: [(any DatabaseValueConvertible)?] = [
            plan.session.id.uuidString, plan.session.programmeVersion, plan.session.name, seedToken?.uuidString,
        ]
        try db.execute(
            sql: """
                INSERT INTO planned_session (id, programme_version, name, seed_token) VALUES (?, ?, ?, ?)
                ON CONFLICT (id) DO NOTHING
                """,
            arguments: StatementArguments(sessionValues))
        for exercise in plan.exercises {
            let values: [(any DatabaseValueConvertible)?] = [
                exercise.id.uuidString, plan.session.id.uuidString, exercise.position, exercise.exerciseKey,
                exercise.equipmentKey, exercise.loadConvention.rawValue, exercise.implementCount,
                exercise.warmupSets, exercise.workingSets, exercise.repTargetLow, exercise.repTargetHigh,
                exercise.restSeconds, exercise.suggestedWeightGrams, exercise.suggestedReps,
            ]
            try db.execute(
                sql: """
                    INSERT INTO planned_exercise (id, planned_session_id, position, exercise_key, equipment_key,
                        load_convention, implement_count, warmup_sets, working_sets, rep_target_low,
                        rep_target_high, rest_seconds, suggested_weight_grams, suggested_reps)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO NOTHING
                    """,
                arguments: StatementArguments(values))
            if exercise.warmupSuggestedWeightGrams != nil || exercise.warmupSuggestedReps != nil {
                let warmup: [(any DatabaseValueConvertible)?] = [
                    exercise.id.uuidString, exercise.warmupSuggestedWeightGrams, exercise.warmupSuggestedReps,
                ]
                try db.execute(
                    sql: """
                        INSERT INTO planned_warmup_suggestion (planned_exercise_id, suggested_weight_grams, suggested_reps)
                        VALUES (?, ?, ?)
                        ON CONFLICT (planned_exercise_id) DO NOTHING
                        """,
                    arguments: StatementArguments(warmup))
            }
            if let name = exercise.exerciseName, let step = exercise.loadStepGrams {
                try db.execute(
                    sql: """
                        INSERT INTO planned_exercise_detail (planned_exercise_id, name, load_step_grams)
                        VALUES (?, ?, ?)
                        ON CONFLICT (planned_exercise_id) DO NOTHING
                        """,
                    arguments: [exercise.id.uuidString, name, step])
            }
        }
    }

    static func loadPlan(_ db: Database, sessionID: UUID) throws -> PlanRows? {
        guard let session = try Row.fetchOne(
            db, sql: "SELECT programme_version, name FROM planned_session WHERE id = ?",
            arguments: [sessionID.uuidString])
        else { return nil }
        let programmeVersion: Int64 = session["programme_version"]
        let name: String = session["name"]
        let exercises = try Row.fetchAll(
            db, sql: """
                SELECT p.id, p.position, p.exercise_key, p.equipment_key, p.load_convention, p.implement_count,
                       p.warmup_sets, p.working_sets, p.rep_target_low, p.rep_target_high, p.rest_seconds,
                       p.suggested_weight_grams, p.suggested_reps,
                       w.suggested_weight_grams AS warmup_weight_grams, w.suggested_reps AS warmup_reps,
                       d.name AS exercise_name, d.load_step_grams
                FROM planned_exercise p
                LEFT JOIN planned_warmup_suggestion w ON w.planned_exercise_id = p.id
                LEFT JOIN planned_exercise_detail d ON d.planned_exercise_id = p.id
                WHERE p.planned_session_id = ? ORDER BY p.position
                """,
            arguments: [sessionID.uuidString]
        ).map { row -> PlannedExerciseRow in try plannedExercise(row) }
        return PlanRows(
            session: PlannedSessionRow(id: sessionID, programmeVersion: programmeVersion, name: name),
            exercises: exercises)
    }

    static func plannedExercise(_ row: Row) throws -> PlannedExerciseRow {
        let position: Int64 = row["position"]
        let exerciseKey: String = row["exercise_key"]
        let equipmentKey: String = row["equipment_key"]
        let conventionText: String = row["load_convention"]
        let implementCount: Int64 = row["implement_count"]
        let warmupSets: Int64 = row["warmup_sets"]
        let workingSets: Int64 = row["working_sets"]
        let repTargetLow: Int64 = row["rep_target_low"]
        let repTargetHigh: Int64 = row["rep_target_high"]
        let restSeconds: Int64 = row["rest_seconds"]
        let suggestedWeightGrams: Int64? = row["suggested_weight_grams"]
        let suggestedReps: Int64? = row["suggested_reps"]
        let warmupWeightGrams: Int64? = row["warmup_weight_grams"]
        let warmupReps: Int64? = row["warmup_reps"]
        let exerciseName: String? = row["exercise_name"]
        let loadStepGrams: Int64? = row["load_step_grams"]
        guard let convention = LoadConvention(rawValue: conventionText) else {
            throw StoreError.corruptRecord("planned_exercise.load_convention")
        }
        return PlannedExerciseRow(
            id: try uuid(row, "id"), position: position, exerciseKey: exerciseKey, equipmentKey: equipmentKey,
            loadConvention: convention, implementCount: implementCount, warmupSets: warmupSets,
            workingSets: workingSets, repTargetLow: repTargetLow, repTargetHigh: repTargetHigh,
            restSeconds: restSeconds, suggestedWeightGrams: suggestedWeightGrams, suggestedReps: suggestedReps,
            warmupSuggestedWeightGrams: warmupWeightGrams, warmupSuggestedReps: warmupReps,
            exerciseName: exerciseName, loadStepGrams: loadStepGrams)
    }

    /// Inserts the plan (if absent), the workout, its performed exercises and their slots. The
    /// writer recorded on the workout is the operation's sender.
    static func applyStart(_ db: Database, _ operation: WorkoutOperation, _ body: StartWorkoutBody) throws {
        if let plan = body.plan {
            try insertPlan(db, plan, seedToken: nil)
        }
        let workoutValues: [(any DatabaseValueConvertible)?] = [
            operation.workoutID.uuidString, body.plannedSessionID?.uuidString, body.startedAtMs,
            operation.senderInstallationID.uuidString, operation.senderEpoch.uuidString, operation.writerGeneration,
        ]
        try db.execute(
            sql: """
                INSERT INTO workout (id, planned_session_id, status, started_at_ms, writer_installation_id,
                    writer_epoch, writer_generation, revision)
                VALUES (?, ?, 'active', ?, ?, ?, ?, 0)
                """,
            arguments: StatementArguments(workoutValues))
        for exercise in body.exercises {
            let values: [(any DatabaseValueConvertible)?] = [
                exercise.id.uuidString, operation.workoutID.uuidString, exercise.plannedExerciseID?.uuidString,
                exercise.position, exercise.exerciseKey, exercise.equipmentKey, exercise.loadConvention.rawValue,
                exercise.implementCount, exercise.restSeconds,
            ]
            try db.execute(
                sql: """
                    INSERT INTO performed_exercise (id, workout_id, planned_exercise_id, position, exercise_key,
                        equipment_key, load_convention, implement_count, rest_seconds)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: StatementArguments(values))
            for occurrence in exercise.occurrences {
                try db.execute(
                    sql: "INSERT INTO set_occurrence (id, performed_exercise_id, ordinal, kind) VALUES (?, ?, ?, ?)",
                    arguments: [occurrence.id.uuidString, exercise.id.uuidString, occurrence.ordinal, occurrence.kind.rawValue])
            }
        }
        try bumpRevisions(db, workoutID: operation.workoutID)
    }

    static func applyConfirm(_ db: Database, workoutID: UUID, _ body: ConfirmSetBody) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            body.attemptID.uuidString, body.occurrenceID.uuidString, body.priorAttemptID?.uuidString,
            body.values.weightGrams, body.values.reps, body.values.rir, body.confirmedAtMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO set_attempt (id, occurrence_id, prior_attempt_id, revision, status, weight_grams,
                    reps, rir, confirmed_at_ms)
                VALUES (?, ?, ?, 1, 'live', ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
        try bumpRevisions(db, workoutID: workoutID)
    }

    static func applyCorrect(_ db: Database, workoutID: UUID, _ body: CorrectSetBody) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            body.values.weightGrams, body.values.reps, body.values.rir, body.attemptID.uuidString, body.expectedRevision,
        ]
        try db.execute(
            sql: """
                UPDATE set_attempt SET revision = revision + 1, weight_grams = ?, reps = ?, rir = ?
                WHERE id = ? AND revision = ? AND status = 'live'
                """,
            arguments: StatementArguments(values))
        guard db.changesCount == 1 else { throw StoreError.storage("the correction did not apply") }
        try bumpRevisions(db, workoutID: workoutID)
    }

    static func applyVoid(_ db: Database, workoutID: UUID, _ body: VoidSetBody) throws {
        try db.execute(
            sql: """
                UPDATE set_attempt SET revision = revision + 1, status = 'voided'
                WHERE id = ? AND revision = ? AND status = 'live'
                """,
            arguments: [body.attemptID.uuidString, body.expectedRevision])
        guard db.changesCount == 1 else { throw StoreError.storage("the void did not apply") }
        try bumpRevisions(db, workoutID: workoutID)
    }

    /// Inserts an added slot and records it as added beyond the plan.
    static func applyAddSet(_ db: Database, _ operation: WorkoutOperation, _ body: AddSetBody) throws {
        try db.execute(
            sql: "INSERT INTO set_occurrence (id, performed_exercise_id, ordinal, kind) VALUES (?, ?, ?, ?)",
            arguments: [body.occurrenceID.uuidString, body.performedExerciseID.uuidString, body.ordinal, body.kind.rawValue])
        try db.execute(
            sql: "INSERT INTO set_occurrence_added (occurrence_id, operation_id) VALUES (?, ?)",
            arguments: [body.occurrenceID.uuidString, operation.operationID.uuidString])
        try bumpRevisions(db, workoutID: operation.workoutID)
    }

    /// Finishing ends any rest period too. The phone never holds one, so this changes nothing there.
    static func applyFinish(_ db: Database, workoutID: UUID, _ body: FinishWorkoutBody) throws {
        try db.execute(
            sql: """
                UPDATE workout SET status = 'finished', finished_at_ms = ?,
                    rest_occurrence_id = NULL, rest_deadline_ms = NULL
                WHERE id = ? AND status = 'active'
                """,
            arguments: [body.finishedAtMs, workoutID.uuidString])
        guard db.changesCount == 1 else { throw StoreError.storage("the finish did not apply") }
        try bumpRevisions(db, workoutID: workoutID)
    }
}
