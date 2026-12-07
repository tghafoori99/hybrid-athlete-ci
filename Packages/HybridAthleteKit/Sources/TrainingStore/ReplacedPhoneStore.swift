import Foundation
import GRDB

// F3-05: what a restore means to the pair. A restored store is another database than the one the
// watch knew: it gets a new epoch and keeps the epochs it replaces. It may lack what the watch sent
// after the backup was made, so no receipt of a replaced store counts any more.
//
// The phone tells the watch with `PhoneHoldings`. The watch then offers again what the new store does
// not say it holds, and takes the new store's plan. A store that was replaced is never heard again,
// however late its messages arrive.

/// What a restored phone says about its store, after every connection. Nothing waits for an answer to
/// it: the same message twice changes nothing, and a lost one is sent at the next connection. A build
/// without it declines it whole.
public struct PhoneHoldings: Codable, Equatable, Sendable {
    /// What the store holds from one watch store.
    public struct Held: Codable, Equatable, Sendable {
        public let watchInstallationID: UUID
        public let watchEpoch: UUID
        /// Every operation from number 1 to this one is here and decided for good.
        public let through: Int64
        /// Their numbers and IDs in one value (`OperationDigest`), so the watch can tell that they are
        /// its own operations and not others with the same numbers.
        public let digest: String
    }

    public let phoneInstallationID: UUID
    public let phoneEpoch: UUID
    /// The epochs of the stores this one replaces.
    public let replacedEpochs: [UUID]
    /// False when this store has no plan to send.
    public let hasPlan: Bool
    public let held: [Held]
}

/// FNV-1a, 64 bits, over numbers and operation IDs. It compares two stores of one owner; it is no
/// protection against a forger.
struct OperationDigest {
    private var value: UInt64 = 0xCBF2_9CE4_8422_2325

    mutating func add(sequence: Int64, operationID: String) {
        for byte in "\(sequence):\(operationID)\n".utf8 {
            value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
    }

    var text: String { String(value, radix: 16) }

    /// Over the rows of `sql`, which gives `sequence` and `operation_id`.
    static func of(_ db: Database, sql: String, arguments: StatementArguments) throws -> String {
        var digest = OperationDigest()
        let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
        while let row = try rows.next() {
            let sequence: Int64 = row["sequence"]
            let operationID: String = row["operation_id"]
            digest.add(sequence: sequence, operationID: operationID)
        }
        return digest.text
    }
}

extension AppDatabase {
    /// Migration `v13-recovery`, F3-05. Additive and independent of `v6` to `v12`: no row changes.
    ///
    /// - `replaced_phone_epoch`: on the phone, the stores this one replaces; on the watch, the phone
    ///   stores it must not hear any more.
    /// - The guard of a settled operation allows two changes more: back to pending, with nothing else
    ///   changed, when the store that settled it was replaced; and a new number for a blocked one
    ///   (`createReturnSchema`).
    static func createRecoverySchema(_ db: Database) throws {
        try createReturnSchema(db)
        try db.execute(sql: """
            CREATE TABLE replaced_phone_epoch (
                epoch TEXT PRIMARY KEY
            ) STRICT;
            CREATE TRIGGER replaced_phone_epoch_no_update BEFORE UPDATE ON replaced_phone_epoch
            BEGIN SELECT RAISE(ABORT, 'a replaced store stays replaced'); END;
            CREATE TRIGGER replaced_phone_epoch_no_delete BEFORE DELETE ON replaced_phone_epoch
            BEGIN SELECT RAISE(ABORT, 'a replaced store stays replaced'); END;

            DROP TRIGGER operation_outbox_settled_is_final;
            CREATE TRIGGER operation_outbox_settled_is_final BEFORE UPDATE ON operation_outbox
                WHEN OLD.status <> 'pending' AND NOT (
                    NEW.status = 'pending' AND NEW.receiver_epoch IS NULL AND NEW.kind = OLD.kind
                    AND NEW.workout_id = OLD.workout_id AND NEW.created_at_ms = OLD.created_at_ms
                    AND ((NEW.operation_id = OLD.operation_id AND NEW.sequence = OLD.sequence AND NEW.wire = OLD.wire
                            AND EXISTS (SELECT 1 FROM replaced_phone_epoch r WHERE r.epoch = OLD.receiver_epoch))
                        OR (OLD.status = 'blocked' AND EXISTS (SELECT 1 FROM renumbered_operation n
                            WHERE n.old_operation_id = OLD.operation_id AND n.old_sequence = OLD.sequence
                              AND n.old_wire = OLD.wire AND n.new_operation_id = NEW.operation_id
                              AND n.new_sequence = NEW.sequence))))
            BEGIN SELECT RAISE(ABORT, 'a settled operation never changes'); END;
            """)
    }

    static func replacedPhoneEpochs(_ db: Database) throws -> [UUID] {
        try Row.fetchAll(db, sql: "SELECT epoch FROM replaced_phone_epoch ORDER BY rowid")
            .map { row -> UUID in try uuid(row, "epoch") }
    }

    static func addReplacedPhoneEpoch(_ db: Database, _ epoch: UUID) throws {
        try db.execute(
            sql: "INSERT INTO replaced_phone_epoch (epoch) VALUES (?) ON CONFLICT (epoch) DO NOTHING",
            arguments: [epoch.uuidString])
    }

    static func isReplacedPhoneEpoch(_ db: Database, _ epoch: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM replaced_phone_epoch WHERE epoch = ?)",
            arguments: [epoch.uuidString]) ?? false
    }

    // MARK: The phone

    /// The epochs named in one message: the newest ones, far more than anyone restores.
    private static let namedEpochs = 200
    private static let namedSenders = 8

    /// What to tell the watch. Nil on the watch, and on a phone whose store was never restored.
    public func phoneHoldings() throws -> PhoneHoldings? {
        let me = identity
        guard me.role == .phone else { return nil }
        return try dbQueue.read { db -> PhoneHoldings? in
            let replaced = try Self.replacedPhoneEpochs(db)
            guard !replaced.isEmpty else { return nil }
            let senders = try Row.fetchAll(
                db, sql: """
                    SELECT p.sender_installation_id, p.sender_epoch, p.contiguous_through,
                           (SELECT MIN(i.sequence) FROM operation_inbox i
                            WHERE i.sender_installation_id = p.sender_installation_id
                              AND i.sender_epoch = p.sender_epoch AND i.disposition = 'deferred') AS first_deferred
                    FROM sender_progress p ORDER BY p.rowid DESC LIMIT ?
                    """,
                arguments: [Self.namedSenders])
            return PhoneHoldings(
                phoneInstallationID: me.installationID, phoneEpoch: me.databaseEpoch,
                replacedEpochs: Array(replaced.suffix(Self.namedEpochs)),
                hasPlan: try PlanPublishing.current(db) != nil,
                held: try senders.map { row -> PhoneHoldings.Held in
                    let installation = try uuid(row, "sender_installation_id")
                    let epoch = try uuid(row, "sender_epoch")
                    let contiguous: Int64 = row["contiguous_through"]
                    let firstDeferred: Int64? = row["first_deferred"]
                    let through = min(contiguous, (firstDeferred ?? Int64.max) - 1)
                    return PhoneHoldings.Held(
                        watchInstallationID: installation, watchEpoch: epoch, through: through,
                        digest: try OperationDigest.of(
                            db, sql: """
                                SELECT sequence, operation_id FROM operation_inbox
                                WHERE sender_installation_id = ? AND sender_epoch = ? AND sequence <= ?
                                  AND reason <> 'sequenceReused'
                                ORDER BY sequence
                                """,
                            arguments: [installation.uuidString, epoch.uuidString, through]))
                })
        }
    }

    // MARK: The watch

    /// The phone has another store than the one this watch knew. In one transaction: the stores it
    /// replaces are never heard again, every operation settled by one of them is pending again unless
    /// the new store says it holds that same operation, and a plan the new store does not have is let go.
    /// No workout, set or rest changes, so an open workout goes on.
    ///
    /// Refused, with nothing written: a store that was itself replaced, and one that replaces nothing
    /// this watch ever heard of (another owner's phone, say).
    ///
    /// Returns true when something is to be offered again or a plan is to be taken in.
    @discardableResult
    public func adoptPhone(_ holdings: PhoneHoldings) throws -> Bool {
        try requireWatch()
        let me = identity
        guard holdings.phoneInstallationID != me.installationID, !holdings.replacedEpochs.contains(holdings.phoneEpoch)
        else { throw StoreError.invalid("not another device's store") }
        guard !holdings.replacedEpochs.isEmpty else { return false }
        return try transaction("adoptPhone") { db -> Bool in
            guard try !Self.isReplacedPhoneEpoch(db, holdings.phoneEpoch) else {
                throw StoreError.conflict("the phone's store was replaced")
            }
            let heard = try Row.fetchAll(db, sql: """
                SELECT receiver_epoch AS epoch FROM operation_outbox WHERE receiver_epoch IS NOT NULL
                UNION SELECT phone_epoch FROM received_plan
                """
            ).map { row -> UUID in try uuid(row, "epoch") }
            let others = Set(heard).subtracting([holdings.phoneEpoch])
            let known = others.union(try Self.replacedPhoneEpochs(db))
            guard others.isEmpty || !known.isDisjoint(with: holdings.replacedEpochs) else {
                throw StoreError.conflict("the store is another phone's")
            }
            for epoch in holdings.replacedEpochs { try Self.addReplacedPhoneEpoch(db, epoch) }
            for epoch in others.sorted(by: { one, other -> Bool in one.uuidString < other.uuidString }) {
                try Self.addReplacedPhoneEpoch(db, epoch)
            }

            // Figures are not in a backup (`BackupCopy`), so they are always offered again.
            try db.execute(
                sql: """
                    UPDATE operation_outbox SET status = 'pending', receiver_installation_id = NULL, receiver_epoch = NULL,
                        receipt_reason = NULL, settled_at_ms = NULL
                    WHERE receiver_epoch IN (SELECT epoch FROM replaced_phone_epoch)
                      AND (sequence > ? OR status = 'pending' OR kind = 'sessionFigures')
                    """,
                arguments: [try Self.sameThrough(db, me, holdings)])
            let offered = db.changesCount

            let planEpoch = try String.fetchOne(db, sql: "SELECT phone_epoch FROM received_plan WHERE id = 1")
            guard let planEpoch, planEpoch != holdings.phoneEpoch.uuidString else { return offered > 0 }
            if !holdings.hasPlan {
                // The built-in workouts remain, as before any plan arrived.
                try db.execute(sql: """
                    DELETE FROM received_plan;
                    UPDATE received_plan_workout SET position = NULL;
                    """)
            }
            return true
        }
    }

    /// The number up to which the phone holds exactly this watch's operations. 0 when it says nothing
    /// about this watch, or holds another operation under one of the numbers: everything is then
    /// offered again, and the phone answers what it already has with the same decision.
    private static func sameThrough(_ db: Database, _ me: InstallationIdentity, _ holdings: PhoneHoldings) throws -> Int64 {
        guard let held = holdings.held.first(where: { held -> Bool in
            held.watchInstallationID == me.installationID && held.watchEpoch == me.databaseEpoch
        }) else { return 0 }
        let digest = try OperationDigest.of(
            db, sql: "SELECT sequence, operation_id FROM operation_outbox WHERE sequence <= ? ORDER BY sequence",
            arguments: [held.through])
        return digest == held.digest ? held.through : 0
    }
}
