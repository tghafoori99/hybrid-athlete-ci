import Foundation
import GRDB

// F3-05: the database inside a backup. A whole copy of the phone's store, without what came from Health
// or from its sensors: Apple does not allow that in iCloud, and the owner may keep the file there.
//
// Left out: the imported runs and how far the import came (with Health's own anchor), and the figures
// of a workout (duration, average heart rate, active energy), both as stored and as the watch sent them.
// Of a run that Health links to a planned run, the plan. That there was a link, and how many approvals its
// block had then, stays: with that the link means the same once it is read again.
// The figures stay together because the watch sends them as one: a phone that kept only the duration
// would refuse the rest for good. A watch that still has them sends them again after a restore.
//
// Kept: everything the owner entered or approved, a training block included. The answers about duplicate
// runs and the efforts of runs name the Health UUID of a run and refer to no row, so they apply again once
// the run is imported again.

/// What a store holds, in the owner's terms.
public struct StoreContents: Equatable, Sendable {
    public let workouts: Int
    /// Without the deleted ones.
    public let bjjSessions: Int

    static func read(_ db: Database) throws -> StoreContents {
        StoreContents(
            workouts: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workout") ?? 0,
            bjjSessions: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM bjj_session WHERE deleted_at_ms IS NULL") ?? 0)
    }
}

/// Every table of the store and what a backup takes of it. A test fails for a table that is in neither
/// list: whoever adds one decides here whether it can hold a value from Health.
enum BackupTables {
    /// Not copied, or copied without some of it: see `AppDatabase.removeHealthValues`.
    static let withHealthValues: Set<String> = [
        "health_run", "health_run_import", "session_figures", "operation_inbox", "health_run_plan",
    ]

    /// Copied whole.
    static let copied: Set<String> = [
        "installation", "launch", "probe_outbound", "probe_inbound", "store_state", "grdb_migrations",
        "planned_session", "planned_exercise", "planned_warmup_suggestion", "planned_exercise_detail",
        "workout", "performed_exercise", "set_occurrence", "set_occurrence_added", "set_attempt",
        "operation_outbox", "refused_start", "refused_parent", "sender_progress",
        "start_wish_request", "watch_health_access", "replaced_phone_epoch", "withheld_figures",
        "library_exercise", "library_alternative", "gym", "gym_exercise", "library_workout", "library_workout_exercise",
        "plan_version", "plan_outgoing", "plan_watch",
        "health_run_decision", "bjj_session", "bjj_session_revision", "session_effort",
        "training_block", "training_block_end", "training_block_version", "training_block_gym_limit",
        "training_block_week", "training_block_session", "planned_run_setting",
        // F5-02: the owner's own marks and answers. No value from Health: the minutes in an answer are planned ones.
        "block_day_mark", "block_suggestion_answer",
        "workout_change", "swapped_exercise",
        "block_review_line", "block_review_answer",
        // UI2-5: the owner's typical efforts (D-V2-01). No value from Health.
        "typical_effort",
        // The watch's own; empty on the phone.
        "rest_extension", "watch_setting", "confirm_rest", "health_workout", "phone_support", "start_request",
        "heard_phone", "received_plan", "received_plan_workout", "phone_in_use", "received_alternatives",
        "workout_time_limit",
    ]
}

extension AppDatabase {
    /// Writes one consistent copy of this store, the write-ahead log included, to a new file. SQLite
    /// writes only what is in the tables: no freed page and no log comes along.
    static func copy(_ queue: any StoreAccess, to url: URL) throws {
        try queue.writeWithoutTransaction { db -> Void in
            try db.execute(sql: "VACUUM INTO ?", arguments: [url.path])
        }
    }

    /// Removes from a copy what came from Health. The deleted bytes are still in the copy's freed pages, so
    /// the copy must be copied once more (`copy`) before it goes into a file.
    ///
    /// F5-02: the link of a run that this phone no longer has goes first. After a restore it would be waited for, and
    /// it was deleted in Health. An empty link already waits for its run, so it stays.
    static func removeHealthValues(_ db: Database) throws {
        try withoutTriggers(db, of: ["session_figures", "operation_inbox"]) {
            try db.execute(sql: """
                DELETE FROM health_run_plan
                    WHERE plan_id <> '' AND health_uuid NOT IN (SELECT health_uuid FROM health_run);
                DELETE FROM health_run;
                UPDATE health_run_import SET connected_at_ms = NULL, anchor = NULL, last_import_at_ms = NULL;
                DELETE FROM session_figures;
                INSERT INTO withheld_figures (operation_id)
                    SELECT operation_id FROM operation_inbox WHERE kind = 'sessionFigures' AND length(body) > 0;
                UPDATE operation_inbox SET body = X'' WHERE kind = 'sessionFigures';
                UPDATE health_run_plan SET plan_id = '';
                """)
        }
    }

    /// Runs `body` with the triggers of `tables` away, and puts the same triggers back.
    private static func withoutTriggers(_ db: Database, of tables: [String], _ body: () throws -> Void) throws {
        var definitions: [String] = []
        for table in tables {
            let triggers = try Row.fetchAll(
                db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = ?", arguments: [table])
            for trigger in triggers {
                let name: String = trigger["name"]
                let sql: String = trigger["sql"]
                definitions.append(sql)
                try db.execute(sql: "DROP TRIGGER \"\(name)\"")
            }
        }
        try body()
        for sql in definitions { try db.execute(sql: sql) }
    }

    /// The phone, for figures whose content a backup left out. Such a row is marked, and it keeps its
    /// decision. Only the same operation is an answer to it: the ID the watch made for it at random, and the
    /// same sender, epoch, number, generation and workout. The content itself cannot be compared, because
    /// the file holds nothing that was made from it.
    ///
    /// Had they been applied, they are stored again, once, under the decision that is there. Had they been
    /// refused, they stay refused and empty. Had they been waiting, they get their content back and are
    /// decided as any waiting operation. Nil when the caller goes on as without a backup.
    static func answerWithheldFigures(_ db: Database, _ operation: WorkoutOperation) throws -> ReceiptReason? {
        guard operation.kind == .sessionFigures, let stored = try Row.fetchOne(
            db, sql: """
                SELECT i.rowid AS row_number, i.* FROM operation_inbox i
                JOIN withheld_figures w ON w.operation_id = i.operation_id
                WHERE i.operation_id = ?
                """,
            arguments: [operation.operationID.uuidString])
        else { return nil }
        let withheld = WorkoutOperation(
            operationID: operation.operationID, senderInstallationID: operation.senderInstallationID,
            senderEpoch: operation.senderEpoch, sequence: operation.sequence,
            writerGeneration: operation.writerGeneration, workoutID: operation.workoutID, kind: operation.kind,
            body: Data())
        guard inboxRow(stored, matches: withheld) else { return nil }
        // A bad copy of it uses up neither the empty place nor its decision: the good one can still come.
        guard let figures = BodyCoding.decode(SessionFigures.self, operation), figures.isValid else { return .invalid }
        let text: String = stored["reason"]
        guard let reason = ReceiptReason(rawValue: text) else { throw StoreError.corruptRecord("operation_inbox.reason") }
        switch reason.disposition {
        case .refused:
            return reason
        case .applied:
            guard try decide(db, operation) == .committed else { return nil }
            try apply(db, operation)
        case .deferred:
            break
        }
        // A decided row never changes, so the same row is written again with its content.
        let rowNumber: Int64 = stored["row_number"]
        let receivedAtMs: Int64 = stored["received_at_ms"]
        let decidedAtMs: Int64 = stored["decided_at_ms"]
        try db.execute(
            sql: "DELETE FROM operation_inbox WHERE operation_id = ?", arguments: [operation.operationID.uuidString])
        let values: [(any DatabaseValueConvertible)?] = [
            rowNumber, operation.operationID.uuidString, operation.senderInstallationID.uuidString,
            operation.senderEpoch.uuidString, operation.sequence, operation.writerGeneration,
            operation.workoutID.uuidString, operation.kind.rawValue, operation.body, reason.disposition.rawValue,
            reason.rawValue, receivedAtMs, decidedAtMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO operation_inbox (rowid, operation_id, sender_installation_id, sender_epoch, sequence,
                    writer_generation, workout_id, kind, body, disposition, reason, received_at_ms, decided_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
        try db.execute(
            sql: "DELETE FROM withheld_figures WHERE operation_id = ?", arguments: [operation.operationID.uuidString])
        return reason.disposition == .applied ? reason : nil
    }

    /// True when the workout had figures from another operation and a backup left them out: their place
    /// is taken, as it was before the restore.
    static func areFiguresWithheld(_ db: Database, from operation: WorkoutOperation) throws -> Bool {
        try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM withheld_figures w JOIN operation_inbox i ON i.operation_id = w.operation_id
                    WHERE i.workout_id = ? AND i.disposition = 'applied' AND i.operation_id <> ?)
                """,
            arguments: [operation.workoutID.uuidString, operation.operationID.uuidString]) ?? false
    }

    // MARK: Checks

    static func rowCounts(_ db: Database) throws -> [String: Int64] {
        let tables = try String.fetchAll(
            db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        var counts: [String: Int64] = [:]
        for table in tables {
            counts[table] = try Int64.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(table)\"") ?? 0
        }
        return counts
    }

    /// SQLite's own check of the file, its indexes and its CHECKs, and every foreign key.
    static func requireIntact(_ db: Database) throws {
        guard try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"],
              try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pragma_foreign_key_check") == 0
        else { throw BackupProblem.damaged }
    }

    /// Every table of the copy must be one whose content was judged (`BackupTables`). An unknown one could
    /// hold values from Health.
    static func requireListedTables(_ db: Database) throws {
        let listed = BackupTables.copied.union(BackupTables.withHealthValues)
        guard try Set(rowCounts(db).keys) == listed else { throw BackupProblem.damaged }
    }

    /// Exactly the tables, indexes and triggers of a new store, each with the same definition word by word.
    /// Every order in which released builds ran the migrations gives these definitions, so there are no
    /// exceptions; one that a later migration needs is to be named here.
    static func requireGuards(_ db: Database) throws {
        let fresh = try DatabaseQueue()
        try migrator.migrate(fresh)
        let expected = try fresh.read { db -> [String: [[UInt8]]] in try definitions(db) }
        guard try definitions(db) == expected else { throw BackupProblem.damaged }
    }

    private static func definitions(_ db: Database) throws -> [String: [[UInt8]]] {
        let tables = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
        var definitions: [String: [[UInt8]]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL") {
            let type: String = row["type"]
            let name: String = row["name"]
            let sql: String = row["sql"]
            definitions["\(type) \(name)"] = words(sql, unquoting: tables)
        }
        return definitions
    }

    /// In their order, each bracket, comma and semicolon by itself, without spacing and comments. What is in
    /// quotes is one word, exactly as it is there. Only the double quotes around the name of a table go:
    /// SQLite adds them when it renames one. Bytes, as SQLite reads them: a comment ends at a line feed and at
    /// nothing else, and two spellings of one character are two.
    static func words(_ sql: String, unquoting tables: Set<String>) -> [[UInt8]] {
        let text = Array(sql.utf8)
        let single = UInt8(ascii: "'")
        let double = UInt8(ascii: "\"")
        let dash = UInt8(ascii: "-")
        let lineFeed = UInt8(ascii: "\n")
        // Space, tab, line feed, form feed, carriage return.
        let spaces: [UInt8] = [32, 9, 10, 12, 13]
        let marks = Array("(),;".utf8)
        var words: [[UInt8]] = []
        var word: [UInt8] = []
        func endWord() {
            if !word.isEmpty { words.append(word) }
            word = []
        }
        var index = 0
        while index < text.count {
            let byte = text[index]
            if byte == single || byte == double {
                endWord()
                var end = index + 1
                // A doubled quote is part of the value.
                while end < text.count, text[end] != byte || (end + 1 < text.count && text[end + 1] == byte) {
                    end += text[end] == byte ? 2 : 1
                }
                let quoted = Array(text[index..<min(end + 1, text.count)])
                let name = Array(quoted.dropFirst().dropLast())
                let isTable = byte == double && tables.contains(String(decoding: name, as: UTF8.self))
                words.append(isTable ? name : quoted)
                index = end + 1
            } else if byte == dash, index + 1 < text.count, text[index + 1] == dash {
                endWord()
                while index < text.count, text[index] != lineFeed { index += 1 }
            } else {
                if spaces.contains(byte) {
                    endWord()
                } else if marks.contains(byte) {
                    endWord()
                    words.append([byte])
                } else {
                    word.append(byte)
                }
                index += 1
            }
        }
        endWord()
        return words
    }
}
