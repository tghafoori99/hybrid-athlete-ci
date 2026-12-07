import Foundation
import GRDB

extension AppDatabase {
    /// Migration `v6-session-figures`, F3-07b. No stored row changes. It needs only `v1` to `v5`, and
    /// also runs after `v7` to `v10`: build 11 was released with `v7` to `v9` and without it.
    ///
    /// - `session_figures`: a workout's duration, average heart rate and active energy, once per
    ///   workout, on both devices. A missing figure is NULL, never zero (B4).
    /// - `phone_support`: on the watch, the operation kinds the phone said it takes, so figures get
    ///   an operation only for a phone that reads them (B6).
    /// - `start_wish_request`: on the phone, every start request it made, with the wish it belongs
    ///   to, so a wish outlives the app (B2).
    /// - `start_request`: on the watch, every start request from the phone that was answered, by its
    ///   ID, so a repeat starts nothing, also after a relaunch (B2).
    /// - `watch_health_access`: on the phone, the watch's Health access as it last reported it (P6).
    /// - `operation_outbox` and `operation_inbox` take the new kind `sessionFigures`. A CHECK cannot
    ///   be altered in SQLite, so both are rebuilt as in `v3`, every row with its rowid and every
    ///   column unchanged (`allowOperationKind`).
    static func createSessionFiguresSchema(_ db: Database) throws {
        try allowOperationKind(db, .sessionFigures, in: "operation_outbox")
        try allowOperationKind(db, .sessionFigures, in: "operation_inbox")
        try db.execute(sql: """
            CREATE TABLE session_figures (
                workout_id TEXT PRIMARY KEY REFERENCES workout(id),
                duration_seconds INTEGER CHECK (duration_seconds BETWEEN 0 AND 604800),
                average_heart_rate REAL CHECK (average_heart_rate BETWEEN 1 AND 400),
                active_kilocalories REAL CHECK (active_kilocalories BETWEEN 0 AND 100000),
                CHECK (duration_seconds IS NOT NULL OR average_heart_rate IS NOT NULL OR active_kilocalories IS NOT NULL)
            ) STRICT;
            CREATE TRIGGER session_figures_no_update BEFORE UPDATE ON session_figures
            BEGIN SELECT RAISE(ABORT, 'session figures never change'); END;
            CREATE TRIGGER session_figures_no_delete BEFORE DELETE ON session_figures
            BEGIN SELECT RAISE(ABORT, 'session figures never change'); END;

            CREATE TABLE phone_support (
                kind TEXT PRIMARY KEY,
                phone_installation_id TEXT NOT NULL,
                advertised_at_ms INTEGER NOT NULL
            ) STRICT;

            CREATE TABLE start_wish_request (
                request_id TEXT PRIMARY KEY,
                ask_id TEXT NOT NULL,
                planned_session_id TEXT NOT NULL,
                made_at_ms INTEGER NOT NULL
            ) STRICT;
            CREATE TRIGGER start_wish_request_no_update BEFORE UPDATE ON start_wish_request
            BEGIN SELECT RAISE(ABORT, 'a start request never changes'); END;
            CREATE TRIGGER start_wish_request_no_delete BEFORE DELETE ON start_wish_request
            BEGIN SELECT RAISE(ABORT, 'a start request never changes'); END;

            CREATE TABLE start_request (
                request_id TEXT PRIMARY KEY,
                ask_id TEXT NOT NULL,
                planned_session_id TEXT NOT NULL,
                made_at_ms INTEGER NOT NULL,
                answered_at_ms INTEGER NOT NULL,
                outcome TEXT NOT NULL CHECK (outcome IN ('started', 'stale', 'workoutOpen', 'superseded', 'busy')),
                workout_id TEXT REFERENCES workout(id),
                CHECK ((outcome = 'started') = (workout_id IS NOT NULL))
            ) STRICT;
            CREATE TRIGGER start_request_no_update BEFORE UPDATE ON start_request
            BEGIN SELECT RAISE(ABORT, 'an answered start request never changes'); END;

            CREATE TABLE watch_health_access (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                sender_installation_id TEXT NOT NULL,
                access TEXT NOT NULL CHECK (access IN ('allowed', 'off')),
                reported_at_ms INTEGER NOT NULL,
                received_at_ms INTEGER NOT NULL
            ) STRICT;
            """)
    }

    /// Rebuilds `table` with `kind` added to its CHECK on `kind`. The new table is made from the
    /// stored definition, not from a copy kept here, so whatever another migration added to it
    /// stays. Its rows (with their rowids), indexes and triggers are kept as they are.
    static func allowOperationKind(_ db: Database, _ kind: OperationKind, in table: String) throws {
        guard let definition = try String.fetchOne(
            db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", arguments: [table]),
            let columnsStart = definition.firstIndex(of: "(")
        else { throw StoreError.corruptRecord(table) }
        let columnsText = String(definition[columnsStart...])
        guard !columnsText.contains("'\(kind.rawValue)'") else { return }
        let anchor = "'\(OperationKind.addSet.rawValue)'"
        let pieces = columnsText.components(separatedBy: anchor)
        guard pieces.count == 2 else { throw StoreError.corruptRecord("\(table).kind") }
        let widened = pieces.joined(separator: "\(anchor), '\(kind.rawValue)'")

        let dependants = try Row.fetchAll(
            db, sql: """
                SELECT type, name, sql FROM sqlite_master
                WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL ORDER BY rowid
                """,
            arguments: [table]
        ).map { row -> (type: String, name: String, sql: String) in
            let type: String = row["type"]
            let name: String = row["name"]
            let sql: String = row["sql"]
            return (type: type, name: name, sql: sql)
        }
        let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\"\(table)\")")
            .map { row -> String in
                let name: String = row["name"]
                return "\"\(name)\""
            }
            .joined(separator: ", ")

        for item in dependants {
            try db.execute(sql: "DROP \(item.type) \"\(item.name)\"")
        }
        try db.execute(sql: "CREATE TABLE \"\(table)_rebuilt\" " + widened)
        try db.execute(sql: """
            INSERT INTO "\(table)_rebuilt" (rowid, \(columns)) SELECT rowid, \(columns) FROM "\(table)" ORDER BY rowid
            """)
        try db.execute(sql: "DROP TABLE \"\(table)\"")
        try db.execute(sql: "ALTER TABLE \"\(table)_rebuilt\" RENAME TO \"\(table)\"")
        for item in dependants {
            try db.execute(sql: item.sql)
        }
    }
}
