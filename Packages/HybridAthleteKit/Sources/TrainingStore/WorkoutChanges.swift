import Foundation
import GRDB

// F3-03: making, storing and receiving changes to a running workout (`WorkoutLayout`). The watch is
// the only writer.

/// An exercise that can be swapped in, as the phone's library has it.
public struct SwapOption: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let equipmentKey: String
    public let loadConvention: LoadConvention
    public let loadStepGrams: Int64
    public let repTargetLow: Int64
    public let repTargetHigh: Int64
    public let restSeconds: Int64
    /// The owner confirmed it at the gym in use.
    public let isChecked: Bool

    public init(
        id: String, name: String, equipmentKey: String, loadConvention: LoadConvention, loadStepGrams: Int64,
        repTargetLow: Int64, repTargetHigh: Int64, restSeconds: Int64, isChecked: Bool
    ) {
        self.id = id
        self.name = name
        self.equipmentKey = equipmentKey
        self.loadConvention = loadConvention
        self.loadStepGrams = loadStepGrams
        self.repTargetLow = repTargetLow
        self.repTargetHigh = repTargetHigh
        self.restSeconds = restSeconds
        self.isChecked = isChecked
    }
}

public enum WorkoutChangeRequest: Equatable, Sendable {
    case swap(exerciseID: UUID, option: SwapOption)
    case skip(exerciseID: UUID)
    case later(exerciseID: UUID)
    case now(exerciseID: UUID)
    case leaveOut(slots: [UUID])
    case undo(number: Int64)

    public var action: WorkoutChangeAction {
        switch self {
        case .swap: return .swap
        case .skip: return .skip
        case .later: return .later
        case .now: return .now
        case .leaveOut: return .leaveOut
        case .undo: return .undo
        }
    }

    public var exerciseID: UUID? {
        switch self {
        case .swap(let id, _): return id
        case .skip(let id), .later(let id), .now(let id): return id
        case .leaveOut, .undo: return nil
        }
    }

    func isMade(by body: ChangeWorkoutBody) -> Bool {
        guard action == body.action, exerciseID == body.exerciseID else { return false }
        switch self {
        case .swap(_, let option):
            return body.swap?.exercise.exerciseKey == option.id && body.swap?.exercise.equipmentKey == option.equipmentKey
        case .leaveOut(let slots): return slots == body.slots
        case .undo(let number): return number == body.undoes
        case .skip, .later, .now: return true
        }
    }
}

public struct WorkoutChange: Equatable, Sendable {
    public let operationID: UUID
    public let workoutID: UUID
    public let number: Int64
    public let action: WorkoutChangeAction
    /// The exercise the watch shows after it.
    public let currentExerciseID: UUID?
}

/// The last change, while it can be taken back.
public struct UndoableChange: Equatable, Sendable {
    public let number: Int64
    public let action: WorkoutChangeAction
    public let exerciseID: UUID?
}

extension AppDatabase {
    /// Makes one change to the active workout: the change, what it adds and its operation in one
    /// transaction. The same token and request again return the first result and write nothing.
    /// `shownExerciseID` is the exercise on screen.
    public func changeWorkout(
        token: UUID, workoutID: UUID, _ request: WorkoutChangeRequest, shownExerciseID: UUID?,
        nowMs: Int64 = WallClock.nowMs()
    ) throws -> WorkoutChange {
        try requireWatch()
        let me = identity
        return try transaction("changeWorkout") { db -> WorkoutChange in
            if let prior = try Self.outboxOperation(db, token) {
                guard prior.kind == .changeWorkout, prior.workoutID == workoutID,
                      let body = BodyCoding.decode(ChangeWorkoutBody.self, prior), request.isMade(by: body)
                else { throw StoreError.conflict("token reused for a different command") }
                return Self.changed(prior, body)
            }
            guard let row = try Row.fetchOne(
                db, sql: "SELECT status, writer_generation FROM workout WHERE id = ?", arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            let status: String = row["status"]
            let generation: Int64 = row["writer_generation"]
            guard status == WorkoutStatus.active.rawValue else { throw StoreError.conflict("the workout is finished") }
            let body = try Self.changeBody(db, workoutID: workoutID, request, shown: shownExerciseID, nowMs: nowMs)
            guard body.isValid else { throw StoreError.invalid("the change is out of range") }
            let operation = try Self.makeOperation(
                db, me, token: token, kind: .changeWorkout, workoutID: workoutID, generation: generation,
                body: try BodyCoding.encode(body))
            try Self.applyChange(db, operation, body)
            try Self.insertOutbox(db, operation, nowMs: nowMs)
            return Self.changed(operation, body)
        }
    }

    private static func changed(_ operation: WorkoutOperation, _ body: ChangeWorkoutBody) -> WorkoutChange {
        WorkoutChange(
            operationID: operation.operationID, workoutID: operation.workoutID, number: body.number, action: body.action,
            currentExerciseID: body.currentExerciseID)
    }

    /// What the request writes, decided from the store as it is now.
    private static func changeBody(
        _ db: Database, workoutID: UUID, _ request: WorkoutChangeRequest, shown: UUID?, nowMs: Int64
    ) throws -> ChangeWorkoutBody {
        let exercises = try layoutExercises(db, workoutID: workoutID)
        let bodies = try changeBodies(db, workoutID: workoutID)
        let before = WorkoutLayout(exercises, bodies)
        var open: [WorkoutLayout.Slot] = []
        if let id = request.exerciseID {
            guard before.order.contains(id) else { throw StoreError.invalid("unknown exercise") }
            open = before.openSlots[id] ?? []
        }
        var slots: [UUID] = []
        var swap: SwapRow?
        var undoes: Int64?
        var current = shown
        switch request {
        case .swap(let id, let option):
            // The alternative gets the planned working sets that are left. An extra whose set was
            // removed stays here, closed.
            let left = open.filter { slot -> Bool in slot.kind == .working && !slot.isExtra }
            guard !left.isEmpty else { throw StoreError.conflict("no sets are left") }
            slots = open.map { slot -> UUID in slot.id }
            let added = try swapRow(db, workoutID: workoutID, option, setCount: left.count)
            swap = added
            if shown == id { current = added.exercise.id }
        case .skip:
            guard !open.isEmpty else { throw StoreError.conflict("no sets are left") }
            slots = open.map { slot -> UUID in slot.id }
        case .later:
            guard !open.isEmpty else { throw StoreError.conflict("no sets are left") }
        case .now(let id):
            current = id
        case .leaveOut(let wanted):
            var allOpen = Set<UUID>()
            for id in before.order { allOpen.formUnion((before.openSlots[id] ?? []).map { slot -> UUID in slot.id }) }
            guard !wanted.isEmpty, Set(wanted).isSubset(of: allOpen) else {
                throw StoreError.conflict("the workout has changed since")
            }
            slots = wanted
        case .undo(let number):
            guard let last = try undoableChange(db, workoutID: workoutID), last.number == number else {
                throw StoreError.conflict("that change can no longer be undone")
            }
            undoes = number
        }
        let number = (bodies.map { item -> Int64 in item.number }.max() ?? 0) + 1
        let draft = ChangeWorkoutBody(
            number: number, action: request.action, exerciseID: request.exerciseID, slots: slots, swap: swap,
            undoes: undoes, currentExerciseID: current, priorExerciseID: shown, changedAtMs: nowMs)
        guard let shown, [.skip, .later, .leaveOut, .undo].contains(request.action) else { return draft }
        let after = WorkoutLayout(exercises, bodies + [draft])
        if request.action == .undo {
            current = back(from: shown, undoing: bodies.first { body -> Bool in body.number == undoes }, after)
        } else if request.action == .later, shown == request.exerciseID {
            current = after.other(than: shown, in: before.order) ?? shown
        } else if before.hasOpenSlots(shown) {
            // What was skipped or left out is not what comes next. A change that took nothing from
            // the exercise on screen leaves it there.
            current = after.next(from: shown, in: before.order)
        }
        return ChangeWorkoutBody(
            number: number, action: request.action, exerciseID: request.exerciseID, slots: slots, swap: swap,
            undoes: undoes, currentExerciseID: current, priorExerciseID: shown, changedAtMs: nowMs)
    }

    /// Where an undo leads: to the exercise that was on screen before the change, if it has a set to
    /// do. A change that had left the screen where it was does not move it when it is undone either.
    private static func back(from shown: UUID, undoing made: ChangeWorkoutBody?, _ after: WorkoutLayout) -> UUID {
        let staysHere = after.order.contains(shown)
        if staysHere, made?.currentExerciseID == made?.priorExerciseID { return shown }
        if let prior = made?.priorExerciseID, after.order.contains(prior), after.hasOpenSlots(prior) { return prior }
        return staysHere ? shown : made?.exerciseID ?? shown
    }

    private static func swapRow(_ db: Database, workoutID: UUID, _ option: SwapOption, setCount: Int) throws -> SwapRow {
        let last = try Int64.fetchOne(
            db, sql: "SELECT COALESCE(MAX(position), 0) FROM performed_exercise WHERE workout_id = ?",
            arguments: [workoutID.uuidString]) ?? 0
        let occurrences = (1...setCount).map { number -> OccurrenceRow in
            OccurrenceRow(id: UUID(), ordinal: Int64(number), kind: .working)
        }
        return SwapRow(
            exercise: PerformedExerciseRow(
                id: UUID(), plannedExerciseID: nil, position: last + 1, exerciseKey: option.id,
                equipmentKey: option.equipmentKey, loadConvention: option.loadConvention,
                implementCount: option.loadConvention.libraryImplementCount, restSeconds: option.restSeconds,
                occurrences: occurrences),
            name: option.name, loadStepGrams: option.loadStepGrams, repTargetLow: option.repTargetLow,
            repTargetHigh: option.repTargetHigh)
    }

    /// The last swap, skip, move or leaving out that was not undone, while no set logged after it is
    /// still there. "After" is the watch's own order of operations, never the clock.
    public func undoableChange(workoutID: UUID) throws -> UndoableChange? {
        try dbQueue.read { db -> UndoableChange? in try Self.undoableChange(db, workoutID: workoutID) }
    }

    static func undoableChange(_ db: Database, workoutID: UUID) throws -> UndoableChange? {
        let bodies = try changeBodies(db, workoutID: workoutID)
        guard let last = WorkoutLayout.lastUndoable(bodies) else { return nil }
        let loggedAfter = try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM workout_change c
                    JOIN operation_outbox made ON made.operation_id = c.operation_id
                    JOIN operation_outbox o ON o.workout_id = c.workout_id AND o.sequence > made.sequence
                    JOIN confirm_rest r ON r.operation_id = o.operation_id
                    JOIN set_attempt a ON a.occurrence_id = r.occurrence_id AND a.status = 'live'
                    WHERE c.workout_id = ? AND c.number = ?)
                """,
            arguments: [workoutID.uuidString, last.number]) ?? false
        guard !loggedAfter else { return nil }
        return UndoableChange(number: last.number, action: last.action, exerciseID: last.exerciseID)
    }

    /// The exercise the last commit left on screen, for a restart of the app: the one the last
    /// change names, or the one the last set was logged on (or the next with a set to do, when that
    /// was its last). Sets removed since did not move the screen, so they count as still there. Nil
    /// when nothing was logged or changed yet.
    public func currentExerciseID(workoutID: UUID) throws -> UUID? {
        try dbQueue.read { db -> UUID? in
            let last = try Self.outboxOperations(
                db, sql: """
                    SELECT wire FROM operation_outbox
                    WHERE workout_id = ? AND kind IN ('confirmSet', 'changeWorkout') ORDER BY sequence DESC LIMIT 1
                    """,
                [workoutID.uuidString])
            guard let operation = last.first else { return nil }
            if operation.kind == .changeWorkout {
                return BodyCoding.decode(ChangeWorkoutBody.self, operation)?.currentExerciseID
            }
            guard let confirm = BodyCoding.decode(ConfirmSetBody.self, operation),
                  let text = try String.fetchOne(
                      db, sql: "SELECT performed_exercise_id FROM set_occurrence WHERE id = ?",
                      arguments: [confirm.occurrenceID.uuidString]),
                  let id = UUID(uuidString: text)
            else { return nil }
            let removed = try Self.outboxOperations(
                db, sql: "SELECT wire FROM operation_outbox WHERE workout_id = ? AND kind = 'voidSet' AND sequence > ?",
                [workoutID.uuidString, operation.sequence]
            ).compactMap { later -> UUID? in BodyCoding.decode(VoidSetBody.self, later)?.occurrenceID }
            let then = try Self.layoutExercises(db, workoutID: workoutID, alsoLive: Set(removed))
            let layout = WorkoutLayout(then, try Self.changeBodies(db, workoutID: workoutID))
            return layout.next(from: id, in: layout.order)
        }
    }

    private static func outboxOperations(
        _ db: Database, sql: String, _ arguments: StatementArguments
    ) throws -> [WorkoutOperation] {
        try Data.fetchAll(db, sql: sql, arguments: arguments).map { wire -> WorkoutOperation in
            guard case .operation(let operation) = try LinkWire.decode(wire) else {
                throw StoreError.corruptRecord("operation_outbox.wire")
            }
            return operation
        }
    }

    /// `entries` without what a phone that has not said it takes `changeWorkout` must not be sent: the
    /// changes, and every operation on an exercise a swap added (its sets, their corrections and
    /// removals, its extra sets), which that phone would refuse or never settle. They keep their place
    /// in the outbox and go out once the phone says so. Everything else goes on.
    static func sendable(_ db: Database, _ entries: [OutboxEntry]) throws -> [OutboxEntry] {
        let added = try addedBySwaps(db)
        return entries.filter { entry -> Bool in !waitsForSupport(entry.operation, added) }
    }

    /// The exercises swaps added, and their slots.
    private static func addedBySwaps(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: """
            SELECT performed_exercise_id FROM swapped_exercise
            UNION ALL
            SELECT o.id FROM set_occurrence o JOIN swapped_exercise s ON s.performed_exercise_id = o.performed_exercise_id
            """))
    }

    private static func waitsForSupport(_ operation: WorkoutOperation, _ added: Set<String>) -> Bool {
        let subject: UUID?
        switch operation.kind {
        case .changeWorkout: return true
        case .startWorkout, .finishWorkout, .sessionFigures: return false
        case .addSet: subject = BodyCoding.decode(AddSetBody.self, operation)?.performedExerciseID
        case .confirmSet: subject = BodyCoding.decode(ConfirmSetBody.self, operation)?.occurrenceID
        case .correctSet: subject = BodyCoding.decode(CorrectSetBody.self, operation)?.occurrenceID
        case .voidSet: subject = BodyCoding.decode(VoidSetBody.self, operation)?.occurrenceID
        }
        return subject.map { id -> Bool in added.contains(id.uuidString) } ?? false
    }

    /// The watch heard from this phone. Another phone's word about changes, and that it returns sets (F3-08), no
    /// longer counts.
    static func heard(_ db: Database, phone: UUID) throws {
        try db.execute(
            sql: "DELETE FROM phone_support WHERE kind IN ('changeWorkout', ?) AND phone_installation_id <> ?",
            arguments: [PhoneSupport.returnedSets, phone.uuidString])
    }

    /// The phone takes changes, and something that is held back without that is pending: a change, or
    /// only a set whose change arrived before. There is something to offer now.
    static func changesWait(_ db: Database) throws -> Bool {
        let supported = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM phone_support WHERE kind = 'changeWorkout')") ?? false
        guard supported else { return false }
        let added = try addedBySwaps(db)
        let pending = try outboxOperations(db, sql: "SELECT wire FROM operation_outbox WHERE status = 'pending'", [])
        return pending.contains { operation -> Bool in waitsForSupport(operation, added) }
    }

    // MARK: Reads and records, shared by both devices

    /// Nil for a workout that was not changed, which then reads as it always did.
    static func workoutLayout(_ db: Database, workoutID: UUID) throws -> WorkoutLayout? {
        let bodies = try changeBodies(db, workoutID: workoutID)
        guard !bodies.isEmpty else { return nil }
        return WorkoutLayout(try layoutExercises(db, workoutID: workoutID), bodies)
    }

    static func changeBodies(_ db: Database, workoutID: UUID) throws -> [ChangeWorkoutBody] {
        try Data.fetchAll(
            db, sql: "SELECT body FROM workout_change WHERE workout_id = ? ORDER BY number",
            arguments: [workoutID.uuidString]
        ).map { data -> ChangeWorkoutBody in
            guard let body = try? JSONDecoder().decode(ChangeWorkoutBody.self, from: data) else {
                throw StoreError.corruptRecord("workout_change.body")
            }
            return body
        }
    }

    /// The slots in `alsoLive` count as if their set were there.
    static func layoutExercises(
        _ db: Database, workoutID: UUID, alsoLive: Set<UUID> = []
    ) throws -> [WorkoutLayout.Exercise] {
        var order: [UUID] = []
        var slots: [UUID: [WorkoutLayout.Slot]] = [:]
        for row in try Row.fetchAll(
            db, sql: """
                SELECT e.id AS exercise_id, o.id, o.kind,
                       EXISTS (SELECT 1 FROM set_occurrence_added x WHERE x.occurrence_id = o.id) AS is_extra,
                       EXISTS (SELECT 1 FROM set_attempt a WHERE a.occurrence_id = o.id AND a.status = 'live') AS is_live
                FROM performed_exercise e JOIN set_occurrence o ON o.performed_exercise_id = e.id
                WHERE e.workout_id = ? ORDER BY e.position, o.ordinal
                """,
            arguments: [workoutID.uuidString])
        {
            let exerciseID = try uuid(row, "exercise_id")
            let slotID = try uuid(row, "id")
            let kindText: String = row["kind"]
            let isExtra: Bool = row["is_extra"]
            let isLive: Bool = row["is_live"]
            guard let kind = SlotKind(rawValue: kindText) else { throw StoreError.corruptRecord("set_occurrence.kind") }
            if slots[exerciseID] == nil { order.append(exerciseID) }
            slots[exerciseID, default: []].append(WorkoutLayout.Slot(
                id: slotID, kind: kind, isExtra: isExtra, isLive: isLive || alsoLive.contains(slotID)))
        }
        return order.map { id -> WorkoutLayout.Exercise in WorkoutLayout.Exercise(id: id, slots: slots[id] ?? []) }
    }

    static func applyChange(_ db: Database, _ operation: WorkoutOperation, _ body: ChangeWorkoutBody) throws {
        if let swap = body.swap {
            let exercise = swap.exercise
            let values: [(any DatabaseValueConvertible)?] = [
                exercise.id.uuidString, operation.workoutID.uuidString, exercise.position, exercise.exerciseKey,
                exercise.equipmentKey, exercise.loadConvention.rawValue, exercise.implementCount, exercise.restSeconds,
            ]
            try db.execute(
                sql: """
                    INSERT INTO performed_exercise (id, workout_id, planned_exercise_id, position, exercise_key,
                        equipment_key, load_convention, implement_count, rest_seconds)
                    VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: StatementArguments(values))
            for slot in exercise.occurrences {
                try db.execute(
                    sql: "INSERT INTO set_occurrence (id, performed_exercise_id, ordinal, kind) VALUES (?, ?, ?, ?)",
                    arguments: [slot.id.uuidString, exercise.id.uuidString, slot.ordinal, slot.kind.rawValue])
            }
            try db.execute(
                sql: """
                    INSERT INTO swapped_exercise (performed_exercise_id, name, load_step_grams, rep_target_low,
                        rep_target_high)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [exercise.id.uuidString, swap.name, swap.loadStepGrams, swap.repTargetLow, swap.repTargetHigh])
        }
        try db.execute(
            sql: "INSERT INTO workout_change (workout_id, number, operation_id, body) VALUES (?, ?, ?, ?)",
            arguments: [operation.workoutID.uuidString, body.number, operation.operationID.uuidString, operation.body])
        try WorkoutRecords.bumpRevisions(db, workoutID: operation.workoutID)
    }

    static func applyChange(_ db: Database, _ operation: WorkoutOperation) throws {
        guard let body = BodyCoding.decode(ChangeWorkoutBody.self, operation) else { throw StoreError.invalid("malformed body") }
        try applyChange(db, operation, body)
    }

    // MARK: The phone's decision

    /// Every exercise and slot the change names must be here. One that a swap or an added set still
    /// on its way would bring is waited for, so a change that is only early is never refused.
    static func decideChange(_ db: Database, _ operation: WorkoutOperation) throws -> ReceiptReason {
        guard let body = BodyCoding.decode(ChangeWorkoutBody.self, operation), body.isValid else { return .invalid }
        if let reason = try checkWriter(db, operation) { return reason }
        let numberTaken = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM workout_change WHERE workout_id = ? AND number = ?)",
            arguments: [operation.workoutID.uuidString, body.number]) ?? false
        if numberTaken { return .staleOrCompeting }
        if let id = body.exerciseID, let reason = try awaitExercise(db, operation, id) { return reason }
        for id in body.slots {
            if try slot(db, id, isIn: operation.workoutID) { continue }
            if try exists(db, "set_occurrence", id) { return .invalid }
            return try awaitAddedSlot(db, operation, id)
        }
        guard let swap = body.swap else { return .committed }
        if try exists(db, "performed_exercise", swap.exercise.id) { return .idReusedWithDifferentContent }
        for item in swap.exercise.occurrences {
            if try exists(db, "set_occurrence", item.id) { return .idReusedWithDifferentContent }
        }
        let placeTaken = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM performed_exercise WHERE workout_id = ? AND position = ?)",
            arguments: [operation.workoutID.uuidString, swap.exercise.position]) ?? false
        return placeTaken ? .staleOrCompeting : .committed
    }

    /// Nil when the exercise is in the operation's workout. Otherwise as for an added slot: it waits
    /// while the swap that adds it can still arrive, and is refused once that swap was refused.
    static func awaitExercise(_ db: Database, _ operation: WorkoutOperation, _ exerciseID: UUID) throws -> ReceiptReason? {
        let owner = try String.fetchOne(
            db, sql: "SELECT workout_id FROM performed_exercise WHERE id = ?", arguments: [exerciseID.uuidString])
        guard let owner else { return try awaitAddedSlot(db, operation, exerciseID) }
        return owner == operation.workoutID.uuidString ? nil : .invalid
    }

    /// A swap from this sender, for this workout, held deferred here, that would add `id` (an
    /// exercise or a slot).
    static func deferredSwap(_ db: Database, _ operation: WorkoutOperation, adding id: UUID) throws -> Bool {
        let bodies = try Data.fetchAll(
            db, sql: """
                SELECT body FROM operation_inbox
                WHERE sender_installation_id = ? AND sender_epoch = ? AND workout_id = ? AND kind = 'changeWorkout'
                  AND disposition = 'deferred'
                """,
            arguments: [
                operation.senderInstallationID.uuidString, operation.senderEpoch.uuidString,
                operation.workoutID.uuidString,
            ])
        let decoder = JSONDecoder()
        for data in bodies {
            if let body = try? decoder.decode(ChangeWorkoutBody.self, from: data), body.added.contains(id) { return true }
        }
        return false
    }

    /// Marks what a refused swap would have added, so that the sets on it are refused too
    /// (`recordRefusedParent`). Any other refused change leaves no mark: nothing depends on it.
    static func recordRefusedSwap(_ db: Database, _ operation: WorkoutOperation) throws {
        guard let body = BodyCoding.decode(ChangeWorkoutBody.self, operation),
              try checkWriter(db, operation) == nil
        else { return }
        for id in body.added {
            try db.execute(
                sql: """
                    INSERT INTO refused_parent (entity, workout_id, sender_installation_id, sender_epoch,
                        writer_generation, entity_id, operation_id)
                    VALUES ('occurrence', ?, ?, ?, ?, ?, ?)
                    ON CONFLICT DO NOTHING
                    """,
                arguments: [
                    operation.workoutID.uuidString, operation.senderInstallationID.uuidString,
                    operation.senderEpoch.uuidString, operation.writerGeneration, id.uuidString,
                    operation.operationID.uuidString,
                ])
        }
    }

    // MARK: Migration

    /// Migration `v12-workout-changes`. Additive: every stored row keeps its values. It does not
    /// depend on v11 or v13.
    /// - `operation_outbox` and `operation_inbox` take the new kind `changeWorkout`.
    /// - `workout_change`: the changes of a workout, on both devices, with the bytes they came in.
    /// - `swapped_exercise`: what a planned exercise has in its plan, for one a swap added.
    /// - `received_alternatives` and `workout_time_limit`: used by the watch only.
    static func createWorkoutChangesSchema(_ db: Database) throws {
        for table in ["operation_outbox", "operation_inbox"] {
            try allowOperationKind(db, .changeWorkout, in: table)
        }
        try db.execute(sql: """
            CREATE TABLE workout_change (
                workout_id TEXT NOT NULL REFERENCES workout(id),
                number INTEGER NOT NULL CHECK (number > 0),
                operation_id TEXT NOT NULL UNIQUE,
                body BLOB NOT NULL,
                PRIMARY KEY (workout_id, number)
            ) STRICT;
            CREATE TRIGGER workout_change_no_update BEFORE UPDATE ON workout_change
            BEGIN SELECT RAISE(ABORT, 'a change to a workout never changes'); END;
            CREATE TRIGGER workout_change_no_delete BEFORE DELETE ON workout_change
            BEGIN SELECT RAISE(ABORT, 'a change to a workout never changes'); END;

            CREATE TABLE swapped_exercise (
                performed_exercise_id TEXT PRIMARY KEY REFERENCES performed_exercise(id),
                name TEXT NOT NULL CHECK (length(name) > 0),
                load_step_grams INTEGER NOT NULL CHECK (load_step_grams BETWEEN 100 AND 50000),
                rep_target_low INTEGER NOT NULL CHECK (rep_target_low >= 1),
                rep_target_high INTEGER NOT NULL CHECK (rep_target_high BETWEEN rep_target_low AND 100)
            ) STRICT;
            CREATE TRIGGER swapped_exercise_no_update BEFORE UPDATE ON swapped_exercise
            BEGIN SELECT RAISE(ABORT, 'a swapped-in exercise never changes'); END;
            CREATE TRIGGER swapped_exercise_no_delete BEFORE DELETE ON swapped_exercise
            BEGIN SELECT RAISE(ABORT, 'a swapped-in exercise never changes'); END;

            CREATE TABLE received_alternatives (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                body BLOB NOT NULL
            ) STRICT;

            CREATE TABLE workout_time_limit (
                workout_id TEXT PRIMARY KEY REFERENCES workout(id),
                minutes INTEGER NOT NULL CHECK (minutes BETWEEN 1 AND 600)
            ) STRICT;
            """)
    }
}
