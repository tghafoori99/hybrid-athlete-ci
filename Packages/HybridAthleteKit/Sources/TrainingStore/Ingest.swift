import Foundation
import GRDB

// F2 slice 2: the phone commits the watch's operations and the watch records the receipts.
//
// The phone decides every operation once, in one transaction, and keeps the outcome durably:
// applied, deferred (something it depends on is not here yet) or refused (it never will be).
// A replay of an applied or refused operation returns the stored receipt and writes nothing; a
// deferred one is decided again. Nothing is applied without its parents and no parent is
// invented. "Same operation" is decided by comparing stored column values and stored body bytes
// with what arrived, never by re-encoding (finding R1).

public struct SenderProgress: Equatable, Sendable {
    public let installationID: UUID
    public let epoch: UUID
    /// Every sequence from 1 up to this one has arrived.
    public let contiguousThrough: Int64
    public let highestSeen: Int64
    /// Sequences at or below `highestSeen` that have not arrived. Operations after the highest
    /// one seen cannot be known about until something newer arrives.
    public let missingCount: Int64
}

/// Whether the phone's view may be behind the watch (finding R4).
public struct SyncStatus: Equatable, Sendable {
    public let senders: [SenderProgress]
    public let missingCount: Int64
    public let deferredCount: Int64
    public let refusedCount: Int64

    /// True when a summary shown on the phone should be marked pending or stale.
    public var isStale: Bool { missingCount > 0 || deferredCount > 0 }
}

extension AppDatabase {
    /// Commits an operation from the watch and returns the durable receipt. Only after this
    /// transaction has committed may the receipt be sent back.
    public func ingest(_ operation: WorkoutOperation, nowMs: Int64 = WallClock.nowMs()) throws -> OperationReceipt {
        let me = identity
        guard me.role == .phone else { throw StoreError.invalid("only the phone ingests operations") }
        guard operation.sequence > 0, operation.writerGeneration > 0 else {
            throw StoreError.invalid("sequence and writer generation must be positive")
        }
        guard operation.senderInstallationID != me.installationID else {
            throw StoreError.invalid("operation came from this installation")
        }
        return try transaction("ingest") { db -> OperationReceipt in
            if let stored = try Row.fetchOne(
                db, sql: """
                    SELECT sender_installation_id, sender_epoch, sequence, writer_generation, workout_id, kind,
                           body, reason
                    FROM operation_inbox WHERE operation_id = ?
                    """,
                arguments: [operation.operationID.uuidString]),
                // F3-05: figures a backup left out are decided as if they had never arrived.
                try !Self.forgetWithheldFigures(db, stored, operation)
            {
                guard Self.inboxRow(stored, matches: operation) else {
                    // The stored row stays as it is; the same refusal follows from it every time.
                    // What the refused operation would have created is refused too.
                    try Self.recordRefusedStart(db, operation, .idReusedWithDifferentContent)
                    try Self.recordRefusedParent(db, operation, .idReusedWithDifferentContent)
                    return Self.receipt(operation, .idReusedWithDifferentContent, me)
                }
                let storedText: String = stored["reason"]
                guard let storedReason = ReceiptReason(rawValue: storedText) else {
                    throw StoreError.corruptRecord("operation_inbox.reason")
                }
                if storedReason.disposition != .deferred {
                    return Self.receipt(operation, storedReason, me)
                }
                let decision = try Self.decide(db, operation)
                if decision == .committed {
                    try Self.apply(db, operation)
                }
                if decision != storedReason {
                    try db.execute(
                        sql: "UPDATE operation_inbox SET disposition = ?, reason = ?, decided_at_ms = ? WHERE operation_id = ?",
                        arguments: [decision.disposition.rawValue, decision.rawValue, nowMs, operation.operationID.uuidString])
                }
                // A deferred operation refused now: what depends on it is refused too.
                try Self.recordRefusedParent(db, operation, decision)
                return Self.receipt(operation, decision, me)
            }

            let sequenceTaken = try Bool.fetchOne(
                db, sql: """
                    SELECT EXISTS (SELECT 1 FROM operation_inbox
                        WHERE sender_installation_id = ? AND sender_epoch = ? AND sequence = ?
                          AND reason <> 'sequenceReused')
                    """,
                arguments: [operation.senderInstallationID.uuidString, operation.senderEpoch.uuidString, operation.sequence]
            ) ?? false
            let decision: ReceiptReason
            if sequenceTaken {
                decision = .sequenceReused
            } else {
                decision = try Self.decide(db, operation)
            }
            if decision == .committed {
                try Self.apply(db, operation)
            }
            let values: [(any DatabaseValueConvertible)?] = [
                operation.operationID.uuidString, operation.senderInstallationID.uuidString,
                operation.senderEpoch.uuidString, operation.sequence, operation.writerGeneration,
                operation.workoutID.uuidString, operation.kind.rawValue, operation.body,
                decision.disposition.rawValue, decision.rawValue, nowMs, nowMs,
            ]
            try db.execute(
                sql: """
                    INSERT INTO operation_inbox (operation_id, sender_installation_id, sender_epoch, sequence,
                        writer_generation, workout_id, kind, body, disposition, reason, received_at_ms, decided_at_ms)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: StatementArguments(values))
            if decision != .sequenceReused {
                try Self.advanceProgress(db, operation)
            }
            try Self.recordRefusedStart(db, operation, decision)
            try Self.recordRefusedParent(db, operation, decision)
            return Self.receipt(operation, decision, me)
        }
    }

    /// Records the phone's receipt for one of this watch's operations. Accepted only if the
    /// operation it carries equals one this database wrote: same ID, installation, epoch,
    /// sequence, generation, workout, kind and body bytes. `applied`
    /// acknowledges it, `refused` blocks it (it stays listed), `deferred` leaves it pending but
    /// records the receiver. A settled operation never changes, and once a receiver is recorded a
    /// receipt from any other receiver is refused.
    /// Returns true when the operation's status changed.
    @discardableResult
    public func acknowledge(_ receipt: OperationReceipt, nowMs: Int64 = WallClock.nowMs()) throws -> Bool {
        let me = identity
        guard me.role == .watch else { throw StoreError.invalid("only the watch acknowledges operations") }
        guard receipt.receiverInstallationID != me.installationID else {
            throw StoreError.invalid("receipt was issued by this installation")
        }
        guard receipt.reason.disposition == receipt.disposition else {
            throw StoreError.invalid("receipt reason does not match its disposition")
        }
        return try transaction("acknowledgeOperation") { db -> Bool in
            // F3-05: however late it arrives, it says nothing about the store that is there now.
            guard try !Self.isReplacedPhoneEpoch(db, receipt.receiverEpoch) else {
                throw StoreError.conflict("the receipt is from a store that was replaced")
            }
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT wire, status, receiver_installation_id, receiver_epoch, receipt_reason
                    FROM operation_outbox WHERE operation_id = ?
                    """,
                arguments: [receipt.operationID.uuidString])
            else { throw StoreError.conflict("receipt is for an operation this database never wrote") }
            // The stored bytes are decoded, never re-encoded; the comparison is of values.
            let wire: Data = row["wire"]
            guard case .operation(let stored) = try LinkWire.decode(wire) else {
                throw StoreError.corruptRecord("operation_outbox.wire")
            }
            guard stored == receipt.operation else {
                throw StoreError.conflict("receipt does not match the durable operation")
            }
            let status: String = row["status"]
            // The first receiver to answer, even with `deferred`, is the only one heard from then on.
            let installation: String? = row["receiver_installation_id"]
            let epoch: String? = row["receiver_epoch"]
            if installation != nil || epoch != nil {
                guard installation == receipt.receiverInstallationID.uuidString,
                      epoch == receipt.receiverEpoch.uuidString
                else { throw StoreError.conflict("a different receiver is already recorded for this operation") }
            }
            if status != OutboxStatus.pending.rawValue {
                let reason: String? = row["receipt_reason"]
                guard receipt.disposition == .deferred || reason == receipt.reason.rawValue else {
                    throw StoreError.conflict("a different outcome is already recorded for this operation")
                }
                return false
            }
            let settled: OutboxStatus
            switch receipt.disposition {
            case .applied:
                settled = .acknowledged
            case .refused:
                settled = .blocked
            case .deferred:
                if installation == nil {
                    try db.execute(
                        sql: """
                            UPDATE operation_outbox SET receiver_installation_id = ?, receiver_epoch = ?
                            WHERE operation_id = ? AND status = 'pending'
                            """,
                        arguments: [
                            receipt.receiverInstallationID.uuidString, receipt.receiverEpoch.uuidString,
                            receipt.operationID.uuidString,
                        ])
                }
                return false
            }
            let values: [(any DatabaseValueConvertible)?] = [
                settled.rawValue, receipt.receiverInstallationID.uuidString, receipt.receiverEpoch.uuidString,
                receipt.reason.rawValue, nowMs, receipt.operationID.uuidString,
            ]
            try db.execute(
                sql: """
                    UPDATE operation_outbox
                    SET status = ?, receiver_installation_id = ?, receiver_epoch = ?, receipt_reason = ?, settled_at_ms = ?
                    WHERE operation_id = ? AND status = 'pending'
                    """,
                arguments: StatementArguments(values))
            return true
        }
    }

    /// The phone's view of what it may be missing from each sender.
    public func syncStatus() throws -> SyncStatus {
        try dbQueue.read { db -> SyncStatus in try Self.syncStatus(db) }
    }

    static func syncStatus(_ db: Database) throws -> SyncStatus {
        let senders = try Row.fetchAll(db, sql: """
            SELECT p.sender_installation_id, p.sender_epoch, p.contiguous_through, p.highest_seen,
                   (SELECT COUNT(*) FROM operation_inbox i
                    WHERE i.sender_installation_id = p.sender_installation_id
                      AND i.sender_epoch = p.sender_epoch
                      AND i.reason <> 'sequenceReused') AS received
            FROM sender_progress p
            ORDER BY p.sender_installation_id, p.sender_epoch
            """
        ).map { row -> SenderProgress in
            let through: Int64 = row["contiguous_through"]
            let highest: Int64 = row["highest_seen"]
            let received: Int64 = row["received"]
            return SenderProgress(
                installationID: try uuid(row, "sender_installation_id"), epoch: try uuid(row, "sender_epoch"),
                contiguousThrough: through, highestSeen: highest, missingCount: highest - received)
        }
        var missing: Int64 = 0
        for sender in senders { missing += sender.missingCount }
        let deferred = try Int64.fetchOne(
            db, sql: "SELECT COUNT(*) FROM operation_inbox WHERE disposition = 'deferred'") ?? 0
        let refused = try Int64.fetchOne(
            db, sql: "SELECT COUNT(*) FROM operation_inbox WHERE disposition = 'refused'") ?? 0
        return SyncStatus(senders: senders, missingCount: missing, deferredCount: deferred, refusedCount: refused)
    }

    // MARK: Deciding

    static func receipt(_ operation: WorkoutOperation, _ reason: ReceiptReason, _ me: InstallationIdentity) -> OperationReceipt {
        OperationReceipt(
            operation: operation, disposition: reason.disposition, reason: reason,
            receiverInstallationID: me.installationID, receiverEpoch: me.databaseEpoch)
    }

    /// Compares what arrived with the stored row, column by column and body byte for byte.
    static func inboxRow(_ row: Row, matches operation: WorkoutOperation) -> Bool {
        let sender: String = row["sender_installation_id"]
        let epoch: String = row["sender_epoch"]
        let sequence: Int64 = row["sequence"]
        let generation: Int64 = row["writer_generation"]
        let workout: String = row["workout_id"]
        let kind: String = row["kind"]
        let body: Data = row["body"]
        guard sender == operation.senderInstallationID.uuidString else { return false }
        guard epoch == operation.senderEpoch.uuidString else { return false }
        guard sequence == operation.sequence else { return false }
        guard generation == operation.writerGeneration else { return false }
        guard workout == operation.workoutID.uuidString else { return false }
        guard kind == operation.kind.rawValue else { return false }
        guard body == operation.body else { return false }
        return true
    }

    static func decide(_ db: Database, _ operation: WorkoutOperation) throws -> ReceiptReason {
        switch operation.kind {
        case .startWorkout:
            guard let body = BodyCoding.decode(StartWorkoutBody.self, operation), body.isValid else { return .invalid }
            return try decideStart(db, operation, body)
        case .confirmSet:
            guard let body = BodyCoding.decode(ConfirmSetBody.self, operation), body.isValid else { return .invalid }
            if let reason = try checkWriter(db, operation) { return reason }
            return try decideConfirm(db, operation, body)
        case .correctSet:
            guard let body = BodyCoding.decode(CorrectSetBody.self, operation), body.isValid else { return .invalid }
            if let reason = try checkWriter(db, operation) { return reason }
            guard try loadIsAllowed(db, body.values, occurrenceID: body.occurrenceID) else { return .invalid }
            return try decideRevision(db, operation, attemptID: body.attemptID, occurrenceID: body.occurrenceID,
                                      expectedRevision: body.expectedRevision)
        case .voidSet:
            guard let body = BodyCoding.decode(VoidSetBody.self, operation), body.isValid else { return .invalid }
            if let reason = try checkWriter(db, operation) { return reason }
            return try decideRevision(db, operation, attemptID: body.attemptID, occurrenceID: body.occurrenceID,
                                      expectedRevision: body.expectedRevision)
        case .finishWorkout:
            guard let body = BodyCoding.decode(FinishWorkoutBody.self, operation), body.isValid else { return .invalid }
            if let reason = try checkWriter(db, operation) { return reason }
            let status = try String.fetchOne(
                db, sql: "SELECT status FROM workout WHERE id = ?", arguments: [operation.workoutID.uuidString])
            guard status == WorkoutStatus.active.rawValue else { return .staleOrCompeting }
            return .committed
        case .addSet:
            guard let body = BodyCoding.decode(AddSetBody.self, operation), body.isValid else { return .invalid }
            if let reason = try checkWriter(db, operation) { return reason }
            return try decideAddSet(db, operation, body)
        case .sessionFigures:
            return try decideSessionFigures(db, operation)
        }
    }

    /// Remembers a refused start so that the rest of its workout is refused rather than deferred
    /// for ever. Writes nothing for any other operation or outcome, or if already recorded.
    static func recordRefusedStart(_ db: Database, _ operation: WorkoutOperation, _ reason: ReceiptReason) throws {
        guard operation.kind == .startWorkout, reason.disposition == .refused else { return }
        try db.execute(
            sql: """
                INSERT INTO refused_start (workout_id, sender_installation_id, sender_epoch, operation_id)
                VALUES (?, ?, ?, ?)
                ON CONFLICT (workout_id, sender_installation_id, sender_epoch) DO NOTHING
                """,
            arguments: [
                operation.workoutID.uuidString, operation.senderInstallationID.uuidString,
                operation.senderEpoch.uuidString, operation.operationID.uuidString,
            ])
    }

    /// F3-01a: remembers the slot of a refused `addSet` ("occurrence"), the set of a refused
    /// `confirmSet` ("attempt") and the set a refused `voidSet` would have voided ("void"), so that
    /// what depends on it from the same writer is refused (`parentRefused`) rather than deferred
    /// for ever. Only an operation of the workout's own writer (installation, epoch and
    /// generation), refused on its own merits, leaves a mark: one refused for who sent it never
    /// does, so it cannot cost the writer's own operations anything. Writes nothing for any other
    /// kind or outcome, or if already recorded. The marks are keyed by kind, workout, writer and ID.
    static func recordRefusedParent(_ db: Database, _ operation: WorkoutOperation, _ reason: ReceiptReason) throws {
        guard reason.disposition == .refused else { return }
        let entityID: UUID
        let entity: String
        switch operation.kind {
        case .addSet:
            guard let body = BodyCoding.decode(AddSetBody.self, operation) else { return }
            entityID = body.occurrenceID
            entity = "occurrence"
        case .confirmSet:
            guard let body = BodyCoding.decode(ConfirmSetBody.self, operation) else { return }
            entityID = body.attemptID
            entity = "attempt"
        case .voidSet:
            guard let body = BodyCoding.decode(VoidSetBody.self, operation) else { return }
            entityID = body.attemptID
            entity = "void"
        case .startWorkout, .correctSet, .finishWorkout, .sessionFigures:
            return
        }
        guard try checkWriter(db, operation) == nil else { return }
        try db.execute(
            sql: """
                INSERT INTO refused_parent (entity, workout_id, sender_installation_id, sender_epoch, writer_generation,
                    entity_id, operation_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT DO NOTHING
                """,
            arguments: [
                entity, operation.workoutID.uuidString, operation.senderInstallationID.uuidString,
                operation.senderEpoch.uuidString, operation.writerGeneration, entityID.uuidString,
                operation.operationID.uuidString,
            ])
    }

    /// F3-01a, run once by migration `v3-sessions-extra-sets-rest`: the marks a build 5 phone
    /// would have left. Every operation it holds refused is passed to `recordRefusedParent`, so the
    /// same rule decides (the workout's own writer, refused on its own merits). A row that cannot
    /// be read as an operation leaves no mark: what depends on it waits, as it did before.
    static func backfillRefusedParents(_ db: Database) throws {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT operation_id, sender_installation_id, sender_epoch, sequence, writer_generation, workout_id,
                       kind, body, reason
                FROM operation_inbox WHERE disposition = 'refused' ORDER BY rowid
                """)
        for row in rows {
            let reasonText: String = row["reason"]
            let kindText: String = row["kind"]
            let operationText: String = row["operation_id"]
            let senderText: String = row["sender_installation_id"]
            let epochText: String = row["sender_epoch"]
            let workoutText: String = row["workout_id"]
            let sequence: Int64 = row["sequence"]
            let generation: Int64 = row["writer_generation"]
            let body: Data = row["body"]
            guard let reason = ReceiptReason(rawValue: reasonText), let kind = OperationKind(rawValue: kindText),
                  let operationID = UUID(uuidString: operationText), let sender = UUID(uuidString: senderText),
                  let epoch = UUID(uuidString: epochText), let workoutID = UUID(uuidString: workoutText)
            else { continue }
            let operation = WorkoutOperation(
                operationID: operationID, senderInstallationID: sender, senderEpoch: epoch, sequence: sequence,
                writerGeneration: generation, workoutID: workoutID, kind: kind, body: body)
            try recordRefusedParent(db, operation, reason)
        }
    }

    /// Nil when the workout is here and the operation comes from its writer.
    static func checkWriter(_ db: Database, _ operation: WorkoutOperation) throws -> ReceiptReason? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT writer_installation_id, writer_epoch, writer_generation FROM workout WHERE id = ?",
            arguments: [operation.workoutID.uuidString])
        else {
            // The workout is not here. If this sender's start for it was refused, it never will be.
            let parentRefused = try Bool.fetchOne(
                db, sql: """
                    SELECT EXISTS (SELECT 1 FROM refused_start
                        WHERE workout_id = ? AND sender_installation_id = ? AND sender_epoch = ?
                          AND \(markCounts("refused_start")))
                    """,
                arguments: [
                    operation.workoutID.uuidString, operation.senderInstallationID.uuidString,
                    operation.senderEpoch.uuidString, try earlierOperationsDecided(db, operation),
                ]) ?? false
            return parentRefused ? .parentRefused : .missingWorkout
        }
        let installation: String = row["writer_installation_id"]
        let epoch: String = row["writer_epoch"]
        let generation: Int64 = row["writer_generation"]
        guard installation == operation.senderInstallationID.uuidString,
              epoch == operation.senderEpoch.uuidString,
              generation == operation.writerGeneration
        else { return .wrongWriter }
        return nil
    }

    static func decideStart(_ db: Database, _ operation: WorkoutOperation, _ body: StartWorkoutBody) throws -> ReceiptReason {
        let workoutTaken = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM workout WHERE id = ?)", arguments: [operation.workoutID.uuidString]) ?? false
        guard !workoutTaken else { return .idReusedWithDifferentContent }
        // The plan may already be here from an earlier workout. It must then be identical.
        if let plan = body.plan {
            if let stored = try WorkoutRecords.loadPlan(db, sessionID: plan.session.id) {
                guard stored == plan else { return .idReusedWithDifferentContent }
            } else {
                for exercise in plan.exercises {
                    if try exists(db, "planned_exercise", exercise.id) { return .idReusedWithDifferentContent }
                }
            }
        }
        for exercise in body.exercises {
            if try exists(db, "performed_exercise", exercise.id) { return .idReusedWithDifferentContent }
            for occurrence in exercise.occurrences {
                if try exists(db, "set_occurrence", occurrence.id) { return .idReusedWithDifferentContent }
            }
        }
        return .committed
    }

    static func decideConfirm(_ db: Database, _ operation: WorkoutOperation, _ body: ConfirmSetBody) throws -> ReceiptReason {
        if try !slot(db, body.occurrenceID, isIn: operation.workoutID) {
            // A slot of another workout is never this one's.
            if try exists(db, "set_occurrence", body.occurrenceID) { return .invalid }
            return try awaitAddedSlot(db, operation, body.occurrenceID)
        }
        guard try loadIsAllowed(db, body.values, occurrenceID: body.occurrenceID) else { return .invalid }
        if try exists(db, "set_attempt", body.attemptID) { return .idReusedWithDifferentContent }
        if let priorID = body.priorAttemptID {
            // A re-log: the attempt it follows must be here and voided first. Once the void it
            // waits for was refused, it never will be.
            guard let prior = try attemptState(db, priorID) else { return try awaitAttempt(db, operation, priorID) }
            guard prior.occurrenceID == body.occurrenceID else { return .invalid }
            guard prior.status == .voided else {
                return try parentWasRefused(db, operation, "void", priorID) ? .parentRefused : .missingPriorRevision
            }
            let superseded = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM set_attempt WHERE prior_attempt_id = ?)",
                arguments: [priorID.uuidString]) ?? false
            if superseded { return .staleOrCompeting }
        } else {
            let slotUsed = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM set_attempt WHERE occurrence_id = ?)",
                arguments: [body.occurrenceID.uuidString]) ?? false
            if slotUsed { return .staleOrCompeting }
        }
        let live = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM set_attempt WHERE occurrence_id = ? AND status = 'live')",
            arguments: [body.occurrenceID.uuidString]) ?? false
        if live { return .staleOrCompeting }
        return .committed
    }

    /// F3-01a: an added slot. Its exercise must be in the workout; its ID and its ordinal must be new.
    static func decideAddSet(_ db: Database, _ operation: WorkoutOperation, _ body: AddSetBody) throws -> ReceiptReason {
        let exerciseInWorkout = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM performed_exercise WHERE id = ? AND workout_id = ?)",
            arguments: [body.performedExerciseID.uuidString, operation.workoutID.uuidString]) ?? false
        guard exerciseInWorkout else { return .invalid }
        if try exists(db, "set_occurrence", body.occurrenceID) { return .idReusedWithDifferentContent }
        let ordinalTaken = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM set_occurrence WHERE performed_exercise_id = ? AND ordinal = ?)",
            arguments: [body.performedExerciseID.uuidString, body.ordinal]) ?? false
        if ordinalTaken { return .staleOrCompeting }
        return .committed
    }

    /// F3-01a: the slot a set names is not here. It may be an added slot whose `addSet` (sent
    /// earlier by the same writer) is held here deferred, or has not arrived: the set waits
    /// (`missingSlot`) while that `addSet` is deferred or an earlier operation from this sender is
    /// missing. Once that `addSet` was refused, the set is refused too (`parentRefused`); once
    /// nothing that could still add the slot is deferred or missing, it is `invalid`.
    static func awaitAddedSlot(_ db: Database, _ operation: WorkoutOperation, _ occurrenceID: UUID) throws -> ReceiptReason {
        if try deferredAddSet(db, operation, adding: occurrenceID) { return .missingSlot }
        if try parentWasRefused(db, operation, "occurrence", occurrenceID) { return .parentRefused }
        return try earlierOperationsArrived(db, operation) ? .invalid : .missingSlot
    }

    /// The set a correction, a void or a re-log follows is not here. Refused (`parentRefused`)
    /// once the `confirmSet` that would create it was refused; otherwise it waits
    /// (`missingAttempt`), as in F2.
    static func awaitAttempt(_ db: Database, _ operation: WorkoutOperation, _ attemptID: UUID) throws -> ReceiptReason {
        if try parentWasRefused(db, operation, "attempt", attemptID) { return .parentRefused }
        return .missingAttempt
    }

    /// An `addSet` from this sender, for this workout, held deferred here, that would add the slot
    /// `occurrenceID`. Its stored body is decoded.
    static func deferredAddSet(_ db: Database, _ operation: WorkoutOperation, adding occurrenceID: UUID) throws -> Bool {
        let bodies = try Data.fetchAll(
            db, sql: """
                SELECT body FROM operation_inbox
                WHERE sender_installation_id = ? AND sender_epoch = ? AND workout_id = ? AND kind = 'addSet'
                  AND disposition = 'deferred'
                """,
            arguments: [
                operation.senderInstallationID.uuidString, operation.senderEpoch.uuidString,
                operation.workoutID.uuidString,
            ])
        let decoder = JSONDecoder()
        return bodies.contains { body -> Bool in
            (try? decoder.decode(AddSetBody.self, from: body))?.occurrenceID == occurrenceID
        }
    }

    /// The operation of this operation's own writer (installation, epoch, generation) that would
    /// have created (or, for "void", voided) the `entity` `id` in this workout was refused. A mark
    /// left by any other sender is never consulted.
    static func parentWasRefused(_ db: Database, _ operation: WorkoutOperation, _ entity: String, _ id: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM refused_parent
                    WHERE entity = ? AND workout_id = ? AND sender_installation_id = ? AND sender_epoch = ?
                      AND \(markCounts("refused_parent"))
                      AND writer_generation = ? AND entity_id = ?)
                """,
            arguments: [
                entity, operation.workoutID.uuidString, operation.senderInstallationID.uuidString,
                operation.senderEpoch.uuidString, try earlierOperationsDecided(db, operation),
                operation.writerGeneration, id.uuidString,
            ]) ?? false
    }

    /// F3-05: what was refused because a lost operation had its number, its slot or its parent may come
    /// again under a new number (`takeBack`). Its mark counts once nothing earlier can bring it any more
    /// (`earlierOperationsDecided`), which the argument says.
    private static func markCounts(_ table: String) -> String {
        """
        (? OR NOT EXISTS (SELECT 1 FROM operation_inbox i
            WHERE i.operation_id = \(table).operation_id
              AND i.reason IN ('sequenceReused', 'staleOrCompeting', 'parentRefused')))
        """
    }

    /// Every operation this sender numbered before this one has arrived (decided in any way).
    static func earlierOperationsArrived(_ db: Database, _ operation: WorkoutOperation) throws -> Bool {
        let through = try Int64.fetchOne(
            db, sql: "SELECT contiguous_through FROM sender_progress WHERE sender_installation_id = ? AND sender_epoch = ?",
            arguments: [operation.senderInstallationID.uuidString, operation.senderEpoch.uuidString]) ?? 0
        return through >= operation.sequence - 1
    }

    /// Every one of them arrived and none of them still waits for another.
    private static func earlierOperationsDecided(_ db: Database, _ operation: WorkoutOperation) throws -> Bool {
        guard try earlierOperationsArrived(db, operation) else { return false }
        let waits = try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM operation_inbox
                    WHERE sender_installation_id = ? AND sender_epoch = ? AND sequence < ? AND disposition = 'deferred')
                """,
            arguments: [
                operation.senderInstallationID.uuidString, operation.senderEpoch.uuidString, operation.sequence,
            ]) ?? false
        return !waits
    }

    /// For a correction or a void of an existing attempt.
    static func decideRevision(
        _ db: Database, _ operation: WorkoutOperation, attemptID: UUID, occurrenceID: UUID, expectedRevision: Int64
    ) throws -> ReceiptReason {
        guard let attempt = try attemptState(db, attemptID) else { return try awaitAttempt(db, operation, attemptID) }
        guard attempt.occurrenceID == occurrenceID, try slot(db, occurrenceID, isIn: operation.workoutID) else {
            return .invalid
        }
        if attempt.status == .voided { return .voidedSet }
        if attempt.revision < expectedRevision { return .missingPriorRevision }
        if attempt.revision > expectedRevision { return .staleOrCompeting }
        return .committed
    }

    struct AttemptState {
        let occurrenceID: UUID
        let revision: Int64
        let status: AttemptStatus
    }

    static func attemptState(_ db: Database, _ attemptID: UUID) throws -> AttemptState? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT occurrence_id, revision, status FROM set_attempt WHERE id = ?",
            arguments: [attemptID.uuidString])
        else { return nil }
        let revision: Int64 = row["revision"]
        let statusText: String = row["status"]
        guard let status = AttemptStatus(rawValue: statusText) else { throw StoreError.corruptRecord("set_attempt.status") }
        return AttemptState(occurrenceID: try uuid(row, "occurrence_id"), revision: revision, status: status)
    }

    static func slot(_ db: Database, _ occurrenceID: UUID, isIn workoutID: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM set_occurrence o
                    JOIN performed_exercise e ON e.id = o.performed_exercise_id
                    WHERE o.id = ? AND e.workout_id = ?)
                """,
            arguments: [occurrenceID.uuidString, workoutID.uuidString]) ?? false
    }

    /// `table` is always one of this file's literal table names, never input.
    static func exists(_ db: Database, _ table: String, _ id: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id.uuidString]) ?? false
    }

    static func apply(_ db: Database, _ operation: WorkoutOperation) throws {
        switch operation.kind {
        case .startWorkout:
            guard let body = BodyCoding.decode(StartWorkoutBody.self, operation) else { throw StoreError.invalid("malformed body") }
            try WorkoutRecords.applyStart(db, operation, body)
        case .confirmSet:
            guard let body = BodyCoding.decode(ConfirmSetBody.self, operation) else { throw StoreError.invalid("malformed body") }
            try WorkoutRecords.applyConfirm(db, workoutID: operation.workoutID, body)
        case .correctSet:
            guard let body = BodyCoding.decode(CorrectSetBody.self, operation) else { throw StoreError.invalid("malformed body") }
            try WorkoutRecords.applyCorrect(db, workoutID: operation.workoutID, body)
        case .voidSet:
            guard let body = BodyCoding.decode(VoidSetBody.self, operation) else { throw StoreError.invalid("malformed body") }
            try WorkoutRecords.applyVoid(db, workoutID: operation.workoutID, body)
        case .finishWorkout:
            guard let body = BodyCoding.decode(FinishWorkoutBody.self, operation) else { throw StoreError.invalid("malformed body") }
            try WorkoutRecords.applyFinish(db, workoutID: operation.workoutID, body)
        case .addSet:
            guard let body = BodyCoding.decode(AddSetBody.self, operation) else { throw StoreError.invalid("malformed body") }
            try WorkoutRecords.applyAddSet(db, operation, body)
        case .sessionFigures:
            try applySessionFigures(db, operation)
        }
    }

    /// Records the sequence as seen and moves the contiguous mark past every sequence now present.
    static func advanceProgress(_ db: Database, _ operation: WorkoutOperation) throws {
        let sender = operation.senderInstallationID.uuidString
        let epoch = operation.senderEpoch.uuidString
        try db.execute(
            sql: """
                INSERT INTO sender_progress (sender_installation_id, sender_epoch, contiguous_through, highest_seen)
                VALUES (?, ?, 0, ?)
                ON CONFLICT (sender_installation_id, sender_epoch)
                DO UPDATE SET highest_seen = MAX(highest_seen, excluded.highest_seen)
                """,
            arguments: [sender, epoch, operation.sequence])
        var through = try Int64.fetchOne(
            db, sql: "SELECT contiguous_through FROM sender_progress WHERE sender_installation_id = ? AND sender_epoch = ?",
            arguments: [sender, epoch]) ?? 0
        while try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM operation_inbox
                    WHERE sender_installation_id = ? AND sender_epoch = ? AND sequence = ?
                      AND reason <> 'sequenceReused')
                """,
            arguments: [sender, epoch, through + 1]) ?? false
        {
            through += 1
        }
        try db.execute(
            sql: "UPDATE sender_progress SET contiguous_through = ? WHERE sender_installation_id = ? AND sender_epoch = ?",
            arguments: [through, sender, epoch])
    }
}
