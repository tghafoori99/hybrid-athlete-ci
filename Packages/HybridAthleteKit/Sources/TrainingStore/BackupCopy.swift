import Foundation
import GRDB

// F3-05: the database inside a backup. A whole copy of the phone's store, without what came from Health
// or from its sensors: Apple does not allow that in iCloud, and the owner may keep the file there.
//
// Left out: the imported runs and how far the import came (with Health's own anchor), and the figures
// of a workout (duration, average heart rate, active energy), both as stored and as the watch sent them.
// The figures stay together because the watch sends them as one: a phone that kept only the duration
// would refuse the rest for good. A watch that still has them sends them again after a restore.
//
// Kept: everything the owner entered. The answers about duplicate runs and the efforts of runs name the
// Health UUID of a run and refer to no row, so they apply again once the run is imported again.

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
    static let withHealthValues: Set<String> = ["health_run", "health_run_import", "session_figures", "operation_inbox"]

    /// Copied whole.
    static let copied: Set<String> = [
        "installation", "launch", "probe_outbound", "probe_inbound", "store_state", "grdb_migrations",
        "planned_session", "planned_exercise", "planned_warmup_suggestion", "planned_exercise_detail",
        "workout", "performed_exercise", "set_occurrence", "set_occurrence_added", "set_attempt",
        "operation_outbox", "refused_start", "refused_parent", "sender_progress",
        "start_wish_request", "watch_health_access", "replaced_phone_epoch",
        "library_exercise", "library_alternative", "gym", "gym_exercise", "library_workout", "library_workout_exercise",
        "plan_version", "plan_outgoing", "plan_watch",
        "health_run_decision", "bjj_session", "bjj_session_revision", "session_effort",
        // The watch's own; empty on the phone.
        "rest_extension", "watch_setting", "confirm_rest", "health_workout", "phone_support", "start_request",
        "heard_phone", "received_plan", "received_plan_workout", "renumbered_operation", "moved_set",
        "blocked_before_recovery",
    ]
}

extension AppDatabase {
    /// Writes one consistent copy of this store, the write-ahead log included, to a new file. SQLite
    /// writes only what is in the tables: no freed page and no log comes along.
    static func copy(_ queue: DatabaseQueue, to url: URL) throws {
        try queue.writeWithoutTransaction { db -> Void in
            try db.execute(sql: "VACUUM INTO ?", arguments: [url.path])
        }
    }

    /// Removes from a copy what came from Health. The deleted bytes are still in the copy's freed pages, so
    /// the copy must be copied once more (`copy`) before it goes into a file.
    static func removeHealthValues(_ db: Database) throws {
        try withoutTriggers(db, of: ["session_figures", "operation_inbox"]) {
            try db.execute(sql: """
                DELETE FROM health_run;
                UPDATE health_run_import SET connected_at_ms = NULL, anchor = NULL, last_import_at_ms = NULL;
                DELETE FROM session_figures;
                UPDATE operation_inbox SET body = X'' WHERE kind = 'sessionFigures';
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

    /// The phone, for an operation it already has: true when that is figures whose content a backup left
    /// out, and this is the same operation with its content. Its row is then gone, and the operation is
    /// decided as a new one. Figures always have content, so an empty body marks nothing else.
    static func forgetWithheldFigures(_ db: Database, _ stored: Row, _ operation: WorkoutOperation) throws -> Bool {
        let withheld = WorkoutOperation(
            operationID: operation.operationID, senderInstallationID: operation.senderInstallationID,
            senderEpoch: operation.senderEpoch, sequence: operation.sequence,
            writerGeneration: operation.writerGeneration, workoutID: operation.workoutID, kind: operation.kind,
            body: Data())
        guard operation.kind == .sessionFigures, inboxRow(stored, matches: withheld) else { return false }
        try db.execute(
            sql: "DELETE FROM operation_inbox WHERE operation_id = ?", arguments: [operation.operationID.uuidString])
        return true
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

    /// Every table, index and trigger a new store has, with the same words in its definition. The order
    /// of the words is not compared: two migrations can add to one definition in either order. Nor are
    /// comments.
    static func requireGuards(_ db: Database) throws {
        let fresh = try DatabaseQueue()
        try migrator.migrate(fresh)
        let expected = try fresh.read { db -> [String: [String]] in try definitions(db) }
        let found = try definitions(db)
        for (name, words) in expected {
            guard found[name] == words else { throw BackupProblem.damaged }
        }
    }

    private static func definitions(_ db: Database) throws -> [String: [String]] {
        var definitions: [String: [String]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL") {
            let type: String = row["type"]
            let name: String = row["name"]
            let sql: String = row["sql"]
            definitions["\(type) \(name)"] = sql
                .split(separator: "\n")
                .map { line -> String in line.components(separatedBy: "--")[0] }
                .joined(separator: " ")
                .split(whereSeparator: { character -> Bool in character.isWhitespace || "\"(),;".contains(character) })
                .map { word -> String in String(word) }
                .sorted()
        }
        return definitions
    }
}
