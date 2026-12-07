import Foundation
import GRDB

/// F3-05, part B: one `AppDatabase.takeBack`, inside its transaction. Throwing undoes all of it.
///
/// At the end the watch holds what the phone holds plus its own operations that have new numbers, and
/// those are valid on exactly that. Both devices count each of them once, the workout's revision included.
struct TakingBack {
    private struct Redone {
        let operation: WorkoutOperation
        let wire: Data
    }

    private struct Move {
        let operationID: UUID
        let slot: AddSetBody
    }

    private let me: InstallationIdentity
    private let returned: ReturnedOperations
    /// In their order.
    private let lost: [WorkoutOperation]
    private let nowMs: Int64
    /// The watch's own operations that get new numbers, in their order.
    private var redone: [Redone] = []
    /// The operation of `redone` that logged a set, by the set.
    private var sets: [UUID: WorkoutOperation] = [:]
    /// The slots `redone` adds.
    private var slots = Set<UUID>()
    private var moves: [UUID: Move] = [:]
    private var ordinals: [UUID: Int64] = [:]

    init(me: InstallationIdentity, returned: ReturnedOperations, lost: [WorkoutOperation], nowMs: Int64) {
        self.me = me
        self.returned = returned
        self.lost = lost
        self.nowMs = nowMs
    }

    mutating func run(_ db: Database) throws -> TakenBack {
        let last = try AppDatabase.lastSequence(db)
        let numbers = lost.map { operation -> Int64 in operation.sequence }
        let taken = Set(numbers.filter { number -> Bool in number <= last })
        // No number twice, and none left out after the last one given.
        let next = numbers.filter { number -> Bool in number > last }
        let expected = next.indices.map { index -> Int64 in last + 1 + Int64(index) }
        guard next == expected, taken.count + next.count == numbers.count else {
            throw StoreError.conflict("the returned operations are not the next ones")
        }
        if let first = taken.min() { try findRedone(db, from: first, taken: taken) }
        var finished: [UUID] = []
        for operation in lost {
            try fit(db, operation)
            if operation.kind == .finishWorkout { finished.append(operation.workoutID) }
        }
        try renumber(db)
        for operation in lost { try record(db, operation) }
        return TakenBack(operations: lost.count, finished: finished)
    }

    /// Everything the watch did from the first number given twice on must have its answer. What the phone
    /// applied stays; what it refused because of the lost operations is done again.
    private mutating func findRedone(_ db: Database, from first: Int64, taken: Set<Int64>) throws {
        var waiting = Set<UUID>()
        var seen = Set<Int64>()
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT o.sequence, o.wire, o.status, o.receipt_reason, o.receiver_epoch,
                       EXISTS (SELECT 1 FROM blocked_before_recovery b WHERE b.operation_id = o.operation_id) AS stays
                FROM operation_outbox o WHERE o.sequence >= ? ORDER BY o.sequence
                """,
            arguments: [first])
        for row in rows {
            let sequence: Int64 = row["sequence"]
            let wire: Data = row["wire"]
            let status: String = row["status"]
            let reason: String? = row["receipt_reason"]
            let receiver: String? = row["receiver_epoch"]
            let stays: Bool = row["stays"]
            guard case .operation(let operation) = try LinkWire.decode(wire) else {
                throw StoreError.corruptRecord("operation_outbox.wire")
            }
            seen.insert(sequence)
            let isReused = status == OutboxStatus.blocked.rawValue && reason == ReceiptReason.sequenceReused.rawValue
            guard taken.contains(sequence) == (isReused && !stays) else {
                throw StoreError.conflict("a number is not free for the operation that had it")
            }
            if status == OutboxStatus.acknowledged.rawValue || stays { continue }
            guard receiver == returned.phoneEpoch.uuidString else {
                throw StoreError.conflict("an operation still waits for its answer")
            }
            if status == OutboxStatus.pending.rawValue {
                // The phone holds it until the one before it arrives. Only a change of an older set can wait so.
                guard let changed = Self.changedSet(operation) else {
                    throw StoreError.conflict("an operation still waits for its answer")
                }
                waiting.insert(changed)
                continue
            }
            guard isReused || reason == ReceiptReason.parentRefused.rawValue
                    || reason == ReceiptReason.staleOrCompeting.rawValue
            else { throw StoreError.conflict("an operation was refused for another reason") }
            redone.append(Redone(operation: operation, wire: wire))
            if let body = Self.body(ConfirmSetBody.self, operation, .confirmSet) { sets[body.attemptID] = operation }
            if let body = Self.body(AddSetBody.self, operation, .addSet) { slots.insert(body.occurrenceID) }
        }
        guard taken.isSubset(of: seen) else { throw StoreError.conflict("this watch never gave that number") }
        guard waiting.isDisjoint(with: Set(sets.keys)) else {
            throw StoreError.conflict("an operation still waits for its answer")
        }
    }

    // MARK: The workout

    /// Applies one lost operation by the phone's own rules. Only a set or an added slot of the watch's own
    /// that stands where the lost one was gives way.
    private mutating func fit(_ db: Database, _ operation: WorkoutOperation) throws {
        if operation.kind == .startWorkout {
            let isOpen = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM workout WHERE status = 'active')") ?? false
            guard !isOpen else { throw StoreError.conflict("another workout is open") }
        }
        // Figures and their operation can be two commits: the figures may still be here.
        if let figures = Self.body(SessionFigures.self, operation, .sessionFigures),
           try AppDatabase.sessionFigures(db, workoutID: operation.workoutID) == figures { return }
        var decision = try AppDatabase.decide(db, operation)
        if decision == .staleOrCompeting {
            if let body = Self.body(ConfirmSetBody.self, operation, .confirmSet) {
                try moveSet(db, from: body.occurrenceID, workoutID: operation.workoutID)
            } else if let body = Self.body(AddSetBody.self, operation, .addSet) {
                try moveSlot(db, body)
            }
            decision = try AppDatabase.decide(db, operation)
        }
        guard decision == .committed else {
            throw StoreError.conflict("a returned operation does not fit: \(decision.rawValue)")
        }
        try AppDatabase.apply(db, operation)
        if let body = Self.body(VoidSetBody.self, operation, .voidSet) {
            // As `voidSet` does.
            try db.execute(
                sql: """
                    UPDATE workout SET rest_occurrence_id = NULL, rest_deadline_ms = NULL
                    WHERE id = ? AND rest_occurrence_id = ?
                    """,
                arguments: [operation.workoutID.uuidString, body.occurrenceID.uuidString])
        }
    }

    /// The watch's own set on the lost set's slot becomes an extra set of the same kind.
    private mutating func moveSet(_ db: Database, from occurrenceID: UUID, workoutID: UUID) throws {
        let liveRow = try Row.fetchOne(
            db, sql: "SELECT id FROM set_attempt WHERE occurrence_id = ? AND status = 'live'",
            arguments: [occurrenceID.uuidString])
        let slotRow = try Row.fetchOne(
            db, sql: "SELECT performed_exercise_id, kind FROM set_occurrence WHERE id = ?",
            arguments: [occurrenceID.uuidString])
        guard let liveRow, let slotRow else { throw StoreError.conflict("the slot of a lost set is taken") }
        let attemptID = try uuid(liveRow, "id")
        let exerciseID = try uuid(slotRow, "performed_exercise_id")
        let kindText: String = slotRow["kind"]
        guard let kind = SlotKind(rawValue: kindText) else { throw StoreError.corruptRecord("set_occurrence.kind") }
        guard let confirmed = sets[attemptID], moves[attemptID] == nil else {
            throw StoreError.conflict("the slot of a lost set is taken")
        }
        let added = AddSetBody(
            occurrenceID: UUID(), performedExerciseID: exerciseID, ordinal: try freeOrdinal(db, exerciseID), kind: kind)
        guard added.isValid else { throw StoreError.conflict("the exercise has too many sets") }
        let move = Move(operationID: UUID(), slot: added)
        // The rows take only the operation's ID and workout. It gets its number in `renumber`.
        let addition = makeOperation(move.operationID, 1, like: confirmed, .addSet, try BodyCoding.encode(added))
        try WorkoutRecords.applyAddSet(db, addition, added)
        try db.execute(
            sql: "INSERT INTO moved_set (attempt_id, from_occurrence_id, to_occurrence_id) VALUES (?, ?, ?)",
            arguments: [attemptID.uuidString, occurrenceID.uuidString, added.occurrenceID.uuidString])
        try db.execute(
            sql: "UPDATE set_attempt SET occurrence_id = ?, prior_attempt_id = NULL WHERE id = ?",
            arguments: [added.occurrenceID.uuidString, attemptID.uuidString])
        // A rest that runs on this slot is this set's.
        try db.execute(
            sql: "UPDATE workout SET rest_occurrence_id = ? WHERE id = ? AND rest_occurrence_id = ?",
            arguments: [added.occurrenceID.uuidString, workoutID.uuidString, occurrenceID.uuidString])
        try db.execute(
            sql: "UPDATE confirm_rest SET occurrence_id = ? WHERE operation_id = ?",
            arguments: [added.occurrenceID.uuidString, confirmed.operationID.uuidString])
        moves[attemptID] = move
    }

    /// The watch's own added slot goes after every other one of the exercise.
    private mutating func moveSlot(_ db: Database, _ wanted: AddSetBody) throws {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT id FROM set_occurrence WHERE performed_exercise_id = ? AND ordinal = ?",
            arguments: [wanted.performedExerciseID.uuidString, wanted.ordinal])
        else { throw StoreError.conflict("a lost slot does not fit") }
        let occurrenceID = try uuid(row, "id")
        let ordinal = try freeOrdinal(db, wanted.performedExerciseID)
        guard slots.contains(occurrenceID), ordinal <= AddSetBody.maximumOrdinal else {
            throw StoreError.conflict("the place of a lost slot is taken")
        }
        try db.execute(
            sql: "UPDATE set_occurrence SET ordinal = ? WHERE id = ?", arguments: [ordinal, occurrenceID.uuidString])
        ordinals[occurrenceID] = ordinal
    }

    /// After every slot that is here and every one that comes back.
    private func freeOrdinal(_ db: Database, _ exerciseID: UUID) throws -> Int64 {
        let here = try Int64.fetchOne(
            db, sql: "SELECT COALESCE(MAX(ordinal), 0) FROM set_occurrence WHERE performed_exercise_id = ?",
            arguments: [exerciseID.uuidString]) ?? 0
        let coming = lost.compactMap { operation -> Int64? in
            guard let body = Self.body(AddSetBody.self, operation, .addSet), body.performedExerciseID == exerciseID else {
                return nil
            }
            return body.ordinal
        }
        return max(here, coming.max() ?? 0) + 1
    }

    // MARK: The outbox

    /// Each of the watch's own operations again, in its order, with a new ID and a number after every other.
    /// The phone refused the old ID for good.
    private func renumber(_ db: Database) throws {
        var number = max(try AppDatabase.lastSequence(db), lost.last?.sequence ?? 0)
        for old in redone {
            if let set = Self.body(ConfirmSetBody.self, old.operation, .confirmSet), let move = moves[set.attemptID] {
                number += 1
                let slot = try BodyCoding.encode(move.slot)
                let addition = makeOperation(move.operationID, number, like: old.operation, .addSet, slot)
                try AppDatabase.insertOutbox(db, addition, nowMs: nowMs)
            }
            number += 1
            let body = try newBody(old.operation)
            try replace(db, old, with: makeOperation(UUID(), number, like: old.operation, old.operation.kind, body))
        }
    }

    /// The same bytes, unless the set or the slot it names has moved.
    private func newBody(_ old: WorkoutOperation) throws -> Data {
        if let set = Self.body(ConfirmSetBody.self, old, .confirmSet), let move = moves[set.attemptID] {
            return try BodyCoding.encode(ConfirmSetBody(
                attemptID: set.attemptID, occurrenceID: move.slot.occurrenceID, priorAttemptID: nil, values: set.values,
                confirmedAtMs: set.confirmedAtMs))
        }
        if let change = Self.body(CorrectSetBody.self, old, .correctSet), let move = moves[change.attemptID] {
            return try BodyCoding.encode(CorrectSetBody(
                attemptID: change.attemptID, occurrenceID: move.slot.occurrenceID,
                expectedRevision: change.expectedRevision, values: change.values))
        }
        if let slot = Self.body(AddSetBody.self, old, .addSet), let ordinal = ordinals[slot.occurrenceID] {
            return try BodyCoding.encode(AddSetBody(
                occurrenceID: slot.occurrenceID, performedExerciseID: slot.performedExerciseID, ordinal: ordinal,
                kind: slot.kind))
        }
        // A removal never names a moved set: only a live set moves.
        return old.body
    }

    private func replace(_ db: Database, _ old: Redone, with new: WorkoutOperation) throws {
        let wire = try LinkWire.encode(.operation(new))
        guard wire.count <= LinkWire.maximumOperationBytes else {
            throw StoreError.conflict("the operation is too large to send")
        }
        let values: [(any DatabaseValueConvertible)?] = [
            old.operation.operationID.uuidString, old.operation.sequence, old.wire, new.operationID.uuidString,
            new.sequence, nowMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO renumbered_operation (old_operation_id, old_sequence, old_wire, new_operation_id, new_sequence,
                    renumbered_at_ms)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
        try db.execute(
            sql: """
                UPDATE operation_outbox SET operation_id = ?, sequence = ?, wire = ?, status = 'pending',
                    receiver_installation_id = NULL, receiver_epoch = NULL, receipt_reason = NULL, settled_at_ms = NULL
                WHERE operation_id = ?
                """,
            arguments: [new.operationID.uuidString, new.sequence, wire, old.operation.operationID.uuidString])
        guard db.changesCount == 1 else { throw StoreError.storage("the operation did not get its number") }
        try db.execute(
            sql: "UPDATE confirm_rest SET operation_id = ? WHERE operation_id = ?",
            arguments: [new.operationID.uuidString, old.operation.operationID.uuidString])
    }

    /// The lost operation under its own number, acknowledged by the phone that returned it.
    private func record(_ db: Database, _ operation: WorkoutOperation) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            operation.operationID.uuidString, operation.sequence, operation.kind.rawValue,
            operation.workoutID.uuidString, try LinkWire.encode(.operation(operation)), nowMs,
            returned.phoneInstallationID.uuidString, returned.phoneEpoch.uuidString, nowMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO operation_outbox (operation_id, sequence, kind, workout_id, wire, created_at_ms, status,
                    receiver_installation_id, receiver_epoch, receipt_reason, settled_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, 'acknowledged', ?, ?, 'committed', ?)
                """,
            arguments: StatementArguments(values))
    }

    // MARK: Operations

    private func makeOperation(
        _ id: UUID, _ sequence: Int64, like old: WorkoutOperation, _ kind: OperationKind, _ body: Data
    ) -> WorkoutOperation {
        WorkoutOperation(
            operationID: id, senderInstallationID: me.installationID, senderEpoch: me.databaseEpoch, sequence: sequence,
            writerGeneration: old.writerGeneration, workoutID: old.workoutID, kind: kind, body: body)
    }

    private static func body<T: Decodable>(_ type: T.Type, _ operation: WorkoutOperation, _ kind: OperationKind) -> T? {
        operation.kind == kind ? BodyCoding.decode(type, operation) : nil
    }

    /// The set a correction or a removal changes.
    private static func changedSet(_ operation: WorkoutOperation) -> UUID? {
        body(CorrectSetBody.self, operation, .correctSet)?.attemptID ?? body(VoidSetBody.self, operation, .voidSet)?.attemptID
    }
}
