import Foundation
import GRDB

// F3-05: what a restore means to the pair. A restored store is another database than the one the
// watch knew: it gets a new epoch and keeps the epochs it replaces. It may lack what the watch sent
// after the backup was made, so no receipt of a replaced store counts any more.
//
// The phone tells the watch with `PhoneHoldings`, and marks its receipts and its plan as a restored
// store's. They count only once the watch follows that store, so the order in which they arrive decides
// nothing, and no set is settled by a store the watch does not follow. Two phones can be restored from one
// backup, and a common origin does not say which of them is the owner's: the watch stays with the one it
// follows until a store comes that replaces that one. When it follows a store, it offers again what that
// store does not say it holds, and takes its plan. A phone that never restored sends what it always sent.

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
    /// What it takes, as in `PhoneSupport`. The watch may have had that message before it followed this store,
    /// and then did not count it.
    public let kinds: [String]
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
    ///   stores whose receipts count no more.
    /// - `phone_in_use`: on the watch, the only phone store it hears. Empty until it follows a restored
    ///   one; until then it hears every phone that never restored, as before.
    /// - `withheld_figures`: in a restored store, the figures whose content the backup left out.
    /// - The guard of a settled operation allows one change more: back to pending, with nothing else
    ///   changed, when the store that settled it was replaced.
    static func createRecoverySchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE replaced_phone_epoch (
                epoch TEXT PRIMARY KEY
            ) STRICT;
            CREATE TRIGGER replaced_phone_epoch_no_update BEFORE UPDATE ON replaced_phone_epoch
            BEGIN SELECT RAISE(ABORT, 'a replaced store stays replaced'); END;
            CREATE TRIGGER replaced_phone_epoch_no_delete BEFORE DELETE ON replaced_phone_epoch
            BEGIN SELECT RAISE(ABORT, 'a replaced store stays replaced'); END;

            CREATE TABLE phone_in_use (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                epoch TEXT NOT NULL
            ) STRICT;

            CREATE TABLE withheld_figures (
                operation_id TEXT PRIMARY KEY
            ) STRICT;

            DROP TRIGGER operation_outbox_settled_is_final;
            CREATE TRIGGER operation_outbox_settled_is_final BEFORE UPDATE ON operation_outbox
                WHEN OLD.status <> 'pending' AND NOT (
                    NEW.status = 'pending' AND NEW.receiver_epoch IS NULL
                    AND NEW.operation_id = OLD.operation_id AND NEW.sequence = OLD.sequence AND NEW.kind = OLD.kind
                    AND NEW.workout_id = OLD.workout_id AND NEW.wire = OLD.wire AND NEW.created_at_ms = OLD.created_at_ms
                    AND EXISTS (SELECT 1 FROM replaced_phone_epoch r WHERE r.epoch = OLD.receiver_epoch))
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

    /// The mark of a restored store. Nil for any other, so that its messages stay as they were.
    static func isRestored(_ db: Database) throws -> Bool? {
        try Int64.fetchOne(db, sql: "SELECT 1 FROM replaced_phone_epoch LIMIT 1") == nil ? nil : true
    }

    /// The watch: the store it follows counts and no other, however late something arrives. While it
    /// follows none, every store counts that never was restored.
    static func requirePhoneInUse(_ db: Database, _ epoch: UUID?, isRestored: Bool?) throws {
        let inUse = try String.fetchOne(db, sql: "SELECT epoch FROM phone_in_use WHERE id = 1")
        guard inUse.map({ used -> Bool in used == epoch?.uuidString }) ?? (isRestored != true) else {
            throw StoreError.conflict("it is from a phone's store this watch does not use")
        }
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
                hasPlan: try PlanPublishing.current(db) != nil, kinds: PhoneSupport.allKinds,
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
    /// A watch that follows a store goes on only to one that replaces it. A watch that follows none goes to
    /// a store that it has heard itself or that replaces one it has heard, or to any when it has heard none. It
    /// has heard a restored store only if it took its plan or a receipt before it knew marks: since then it
    /// keeps nothing of a store it does not follow (`requirePhoneInUse`). Everything else is refused
    /// with nothing written: another owner's phone, a second phone restored from the same backup, late news
    /// of an earlier restore.
    ///
    /// Returns true when something is to be offered again or a plan is to be taken in.
    @discardableResult
    public func adoptPhone(_ holdings: PhoneHoldings, nowMs: Int64 = WallClock.nowMs()) throws -> Bool {
        try requireWatch()
        let me = identity
        guard holdings.phoneInstallationID != me.installationID, !holdings.replacedEpochs.contains(holdings.phoneEpoch)
        else { throw StoreError.invalid("not another device's store") }
        guard !holdings.replacedEpochs.isEmpty else { return false }
        let isWorkLeft = try transaction("adoptPhone") { db -> Bool? in
            let inUse = try Row.fetchOne(db, sql: "SELECT epoch FROM phone_in_use WHERE id = 1")
                .map { row -> UUID in try uuid(row, "epoch") }
            let heard = try Self.heardPhoneEpochs(db)
            let others = heard.filter { epoch -> Bool in epoch != holdings.phoneEpoch }
            if let inUse {
                guard inUse == holdings.phoneEpoch || holdings.replacedEpochs.contains(inUse) else { return nil }
            } else if !heard.isEmpty {
                let known = holdings.replacedEpochs + [holdings.phoneEpoch]
                guard heard.contains(where: { epoch -> Bool in known.contains(epoch) }) else { return nil }
            }
            if inUse != holdings.phoneEpoch { try Self.usePhone(db, holdings.phoneEpoch) }
            // The others too: what only they have is to come to this one.
            for epoch in holdings.replacedEpochs + others { try Self.addReplacedPhoneEpoch(db, epoch) }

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
            if inUse != holdings.phoneEpoch {
                // F3-03: from here on only its own word counts for what it takes.
                let support = PhoneSupport(
                    senderInstallationID: holdings.phoneInstallationID, kinds: holdings.kinds,
                    restoredEpoch: holdings.phoneEpoch)
                _ = try Self.takeSupport(db, me, support, nowMs: nowMs)
            }

            let planEpoch = try String.fetchOne(db, sql: "SELECT phone_epoch FROM received_plan WHERE id = 1")
            guard let planEpoch, planEpoch != holdings.phoneEpoch.uuidString else {
                // What it said before this was refused.
                return offered > 0 || inUse != holdings.phoneEpoch
            }
            if !holdings.hasPlan {
                // The built-in workouts remain, as before any plan arrived.
                try db.execute(sql: """
                    DELETE FROM received_plan;
                    DELETE FROM received_alternatives;
                    UPDATE received_plan_workout SET position = NULL;
                    """)
            }
            return true
        }
        guard let isWorkLeft else { throw StoreError.conflict("the store does not replace the one in use") }
        return isWorkLeft
    }

    private static func usePhone(_ db: Database, _ epoch: UUID) throws {
        try db.execute(
            sql: """
                INSERT INTO phone_in_use (id, epoch) VALUES (1, ?)
                ON CONFLICT (id) DO UPDATE SET epoch = excluded.epoch
                """,
            arguments: [epoch.uuidString])
    }

    /// The phone stores whose plan or answers this watch has.
    private static func heardPhoneEpochs(_ db: Database) throws -> [UUID] {
        try Row.fetchAll(db, sql: """
            SELECT phone_epoch AS epoch FROM received_plan
            UNION
            SELECT receiver_epoch FROM operation_outbox WHERE receiver_epoch IS NOT NULL
            """
        ).map { row -> UUID in try uuid(row, "epoch") }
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
