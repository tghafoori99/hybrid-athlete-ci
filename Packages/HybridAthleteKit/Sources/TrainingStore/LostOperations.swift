import Foundation
import GRDB

// F3-05, part B: a watch that lost its newest commits. The phone may have received those operations
// before the watch lost them. The watch then holds fewer numbers than the phone has from it, or it gave a
// lost number to something else, which the phone refused (`sequenceReused`, seen on a device).
//
// At each connection the watch says how far its numbers go (`WatchHoldings`). The phone sends back what
// the watch lacks, as it received it (`ReturnedOperations`), and the watch takes it in one transaction
// (`TakingBack`). For a number given twice, the original takes its number back and the watch's own
// operation gets a new one.
//
// Everything is checked against the store as it is when the answer arrives, so a late or repeated answer
// changes nothing. Whatever does not fit exactly changes nothing either: it stays blocked, as before.

/// What a watch says about its own numbers. A phone without this declines it whole.
public struct WatchHoldings: Codable, Equatable, Sendable {
    public let watchInstallationID: UUID
    public let watchEpoch: UUID
    /// The highest number this watch gave out, as far as it knows.
    public let through: Int64
    /// The numbers under which the phone has another operation. Named once nothing waits for an answer.
    public let reused: [Int64]
}

/// Operations of one watch, as the phone received and applied them. Only a watch that asked gets them.
public struct ReturnedOperations: Codable, Equatable, Sendable {
    public let phoneInstallationID: UUID
    public let phoneEpoch: UUID
    public let operations: [WorkoutOperation]
}

/// What `takeBack` did.
public struct TakenBack: Equatable, Sendable {
    /// How many operations this watch has again.
    public let operations: Int
    /// Workouts that were open here and are finished now.
    public let finished: [UUID]
}

extension AppDatabase {
    /// Part of migration `v13-recovery`.
    ///
    /// - `renumbered_operation`: an operation whose number the phone had for another one, as it was, and
    ///   its new ID and number. Only such a row lets a blocked operation change.
    /// - `moved_set`: a set whose slot was taken by the set that was lost. Only such a row lets a set
    ///   change its slot, with every value as it was.
    /// - `blocked_before_recovery`: what was blocked when this migration ran. It stays as it is: those
    ///   workouts are over, and a set that turns up in one as an extra set could be wrong.
    static func createReturnSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE renumbered_operation (
                old_operation_id TEXT PRIMARY KEY,
                old_sequence INTEGER NOT NULL,
                old_wire BLOB NOT NULL,
                new_operation_id TEXT NOT NULL UNIQUE,
                new_sequence INTEGER NOT NULL UNIQUE CHECK (new_sequence > old_sequence),
                renumbered_at_ms INTEGER NOT NULL
            ) STRICT;
            CREATE TRIGGER renumbered_operation_no_update BEFORE UPDATE ON renumbered_operation
            BEGIN SELECT RAISE(ABORT, 'a new number never changes'); END;
            CREATE TRIGGER renumbered_operation_no_delete BEFORE DELETE ON renumbered_operation
            BEGIN SELECT RAISE(ABORT, 'a new number never changes'); END;

            CREATE TABLE moved_set (
                attempt_id TEXT PRIMARY KEY REFERENCES set_attempt(id),
                from_occurrence_id TEXT NOT NULL REFERENCES set_occurrence(id),
                to_occurrence_id TEXT NOT NULL UNIQUE REFERENCES set_occurrence(id),
                CHECK (from_occurrence_id <> to_occurrence_id)
            ) STRICT;
            CREATE TRIGGER moved_set_no_update BEFORE UPDATE ON moved_set
            BEGIN SELECT RAISE(ABORT, 'a moved set never changes'); END;
            CREATE TRIGGER moved_set_no_delete BEFORE DELETE ON moved_set
            BEGIN SELECT RAISE(ABORT, 'a moved set never changes'); END;

            CREATE TABLE blocked_before_recovery (
                operation_id TEXT PRIMARY KEY
            ) STRICT;
            INSERT INTO blocked_before_recovery (operation_id)
                SELECT operation_id FROM operation_outbox WHERE status = 'blocked' ORDER BY sequence;

            DROP TRIGGER set_attempt_revision_steps_by_one;
            CREATE TRIGGER set_attempt_revision_steps_by_one BEFORE UPDATE ON set_attempt
                WHEN NEW.revision <> OLD.revision + 1 AND NOT (
                    NEW.revision = OLD.revision AND NEW.id = OLD.id AND NEW.status = OLD.status
                    AND NEW.weight_grams = OLD.weight_grams AND NEW.reps = OLD.reps AND NEW.rir IS OLD.rir
                    AND NEW.confirmed_at_ms = OLD.confirmed_at_ms AND NEW.prior_attempt_id IS NULL
                    AND EXISTS (SELECT 1 FROM moved_set m WHERE m.attempt_id = OLD.id
                        AND m.from_occurrence_id = OLD.occurrence_id AND m.to_occurrence_id = NEW.occurrence_id))
            BEGIN SELECT RAISE(ABORT, 'an attempt revision advances by exactly one'); END;
            """)
    }

    // MARK: The phone

    /// At most this many in one answer. The watch asks again after each.
    private static let returnedAtOnce = 50

    /// What the watch lacks: the operation under each number it gave twice, and those after its last
    /// number up to the first that is missing or not applied here. Nil when there is none. Nothing is
    /// written, and nothing of another watch or another store of this watch is read.
    public func lostOperations(_ asked: WatchHoldings) throws -> ReturnedOperations? {
        let me = identity
        guard me.role == .phone else { throw StoreError.invalid("only the phone returns operations") }
        guard asked.watchInstallationID != me.installationID, asked.through >= 0, asked.through < Int64.max / 2 else {
            throw StoreError.invalid("not a watch's numbers")
        }
        return try dbQueue.read { db -> ReturnedOperations? in
            var found: [WorkoutOperation] = []
            for sequence in Set(asked.reused).sorted().prefix(Self.returnedAtOnce) where sequence <= asked.through {
                if let operation = try Self.appliedOperation(db, asked, sequence) { found.append(operation) }
            }
            var next = asked.through + 1
            while found.count < Self.returnedAtOnce, let operation = try Self.appliedOperation(db, asked, next) {
                found.append(operation)
                next += 1
            }
            // As many as one message carries, the first ones first.
            while !found.isEmpty {
                let answer = ReturnedOperations(
                    phoneInstallationID: me.installationID, phoneEpoch: me.databaseEpoch, operations: found)
                if (try? LinkWire.encode(.returnedOperations(answer))) != nil { return answer }
                found.removeLast()
            }
            return nil
        }
    }

    /// Figures whose content a backup left out are not returned.
    private static func appliedOperation(
        _ db: Database, _ asked: WatchHoldings, _ sequence: Int64
    ) throws -> WorkoutOperation? {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT operation_id, writer_generation, workout_id, kind, body FROM operation_inbox
                WHERE sender_installation_id = ? AND sender_epoch = ? AND sequence = ? AND disposition = 'applied'
                  AND length(body) > 0
                """,
            arguments: [asked.watchInstallationID.uuidString, asked.watchEpoch.uuidString, sequence])
        else { return nil }
        let generation: Int64 = row["writer_generation"]
        let kindText: String = row["kind"]
        let body: Data = row["body"]
        guard let kind = OperationKind(rawValue: kindText) else { throw StoreError.corruptRecord("operation_inbox.kind") }
        return WorkoutOperation(
            operationID: try uuid(row, "operation_id"), senderInstallationID: asked.watchInstallationID,
            senderEpoch: asked.watchEpoch, sequence: sequence, writerGeneration: generation,
            workoutID: try uuid(row, "workout_id"), kind: kind, body: body)
    }

    // MARK: The watch

    /// What to tell the phone. Nil on the phone.
    public func watchHoldings() throws -> WatchHoldings? {
        let me = identity
        guard me.role == .watch else { return nil }
        return try dbQueue.read { db -> WatchHoldings? in
            let unanswered = try Bool.fetchOne(
                db, sql: """
                    SELECT EXISTS (SELECT 1 FROM operation_outbox WHERE status = 'pending' AND receiver_epoch IS NULL)
                    """) ?? false
            let reused = try Int64.fetchAll(
                db, sql: """
                    SELECT sequence FROM operation_outbox
                    WHERE status = 'blocked' AND receipt_reason = 'sequenceReused'
                      AND operation_id NOT IN (SELECT operation_id FROM blocked_before_recovery)
                    ORDER BY sequence LIMIT ?
                    """,
                arguments: [Self.returnedAtOnce])
            return WatchHoldings(
                watchInstallationID: me.installationID, watchEpoch: me.databaseEpoch,
                through: try Self.lastSequence(db), reused: unanswered ? [] : reused)
        }
    }

    static func lastSequence(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(sequence), 0) FROM operation_outbox") ?? 0
    }

    /// Takes back operations this watch lost, in their order and in one transaction, each as the phone
    /// applied it and already acknowledged. What the watch did since under one of their numbers keeps its
    /// values and gets a new number, so the phone takes it too; a set whose slot is taken becomes an extra
    /// set. Operations the watch still has are passed over.
    ///
    /// Throws, with nothing written: for operations of another watch or another store, for an answer of a
    /// phone this watch does not know, and when anything does not fit exactly.
    @discardableResult
    public func takeBack(_ returned: ReturnedOperations, nowMs: Int64 = WallClock.nowMs()) throws -> TakenBack {
        try requireWatch()
        let me = identity
        guard returned.phoneInstallationID != me.installationID,
              returned.operations.allSatisfy({ operation -> Bool in
                  operation.senderInstallationID == me.installationID && operation.senderEpoch == me.databaseEpoch
                      && operation.sequence > 0 && operation.writerGeneration > 0
              })
        else { throw StoreError.invalid("not this watch's operations") }
        return try transaction("takeBack") { db -> TakenBack in
            try Self.requireKnownPhone(db, returned.phoneEpoch)
            var lost: [WorkoutOperation] = []
            for operation in returned.operations {
                if let stored = try Self.outboxOperation(db, operation.operationID) {
                    guard stored == operation else { throw StoreError.conflict("this watch wrote that operation differently") }
                } else {
                    lost.append(operation)
                }
            }
            guard !lost.isEmpty else { return TakenBack(operations: 0, finished: []) }
            lost.sort { one, other -> Bool in one.sequence < other.sequence }
            var taking = TakingBack(me: me, returned: returned, lost: lost, nowMs: nowMs)
            return try taking.run(db)
        }
    }

    /// The phone whose receipts or plan this watch holds. One that was replaced is never heard.
    private static func requireKnownPhone(_ db: Database, _ epoch: UUID) throws {
        let known = try String.fetchAll(db, sql: """
            SELECT epoch FROM (
                SELECT receiver_epoch AS epoch FROM operation_outbox WHERE receiver_epoch IS NOT NULL
                UNION SELECT phone_epoch FROM received_plan)
            WHERE epoch NOT IN (SELECT r.epoch FROM replaced_phone_epoch r)
            """)
        guard try !isReplacedPhoneEpoch(db, epoch), known.isEmpty || known.contains(epoch.uuidString) else {
            throw StoreError.conflict("the answer is another phone's")
        }
    }

    /// The new ID of an operation that got a new number, so a repeat of its command finds it.
    static func renumberedOperationID(_ db: Database, _ operationID: UUID) throws -> UUID? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT new_operation_id FROM renumbered_operation WHERE old_operation_id = ?",
            arguments: [operationID.uuidString])
        else { return nil }
        return try uuid(row, "new_operation_id")
    }
}
