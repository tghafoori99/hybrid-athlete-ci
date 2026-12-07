import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-07b: migration `v6-session-figures` of a build 10 store (v1 to v5), alone and after a
/// migration numbered later. Synthetic rows. Linux and macOS; no device.
final class PhoneStartMigrationTests: XCTestCase {
    private var dir: URL!
    private let figures = SessionFigures(durationSeconds: 2_820, averageHeartRate: 131.6, activeKilocalories: nil)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-v6-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func path(_ name: String) -> String {
        dir.appendingPathComponent("\(name).sqlite").path
    }

    private func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1)
    }

    private func dump(_ queue: DatabaseQueue, _ tables: [String]) throws -> [String: [Row]] {
        try queue.read { db -> [String: [Row]] in
            var rows: [String: [Row]] = [:]
            for table in tables {
                rows[table] = try Row.fetchAll(db, sql: "SELECT rowid AS _rowid, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }

    /// The indexes and triggers of `table`, as their own SQL.
    private func guards(_ queue: DatabaseQueue, _ table: String) throws -> [String] {
        try queue.read { db -> [String] in
            try String.fetchAll(
                db, sql: """
                    SELECT name || ': ' || sql FROM sqlite_master
                    WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL ORDER BY name
                    """,
                arguments: [table])
        }
    }

    private func deliver(_ watch: AppDatabase, _ phone: AppDatabase) throws {
        for entry in try watch.pendingOperations() {
            try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
        }
    }

    /// A watch mid-workout with an acknowledged and a pending operation, and a phone with an
    /// applied, a refused and a deferred one.
    private func sources() throws -> UUID {
        let watch = try open("source-watch", .watch)
        let phone = try open("source-phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let start = try XCTUnwrap(try workout.pending().first)
        try deliver(watch, phone)
        try workout.confirm(0, reps: 10)
        let refused = forge(start, operationID: UUID(), sequence: 7, kind: .confirmSet, body: Data("x".utf8))
        XCTAssertEqual(try phone.ingest(refused, nowMs: 70).disposition, .refused)
        let stray = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: UUID(), priorAttemptID: nil, values: lift(9), confirmedAtMs: 2_000)
        let deferred = forge(start, operationID: UUID(), sequence: 9, kind: .confirmSet, body: try encoded(stray))
        XCTAssertEqual(try phone.ingest(deferred, nowMs: 80).disposition, .deferred)
        return workout.workoutID
    }

    /// A store as build 10 left it: the v1 to v5 migrations, then every v1 to v5 row of `source`.
    /// Returns its tables.
    private func buildTenCopy(of source: String, as name: String) throws -> [String] {
        let queue = try DatabaseQueue(path: path(name))
        try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
        let tables = try queue.writeWithoutTransaction { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            XCTAssertTrue(tables.contains("health_workout"))
            XCTAssertFalse(tables.contains("session_figures"))
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [path(source)])
            try db.inTransaction {
                for table in tables {
                    try db.execute(sql: "DELETE FROM main.\"\(table)\"")
                    let columns = try Row.fetchAll(db, sql: "PRAGMA main.table_info(\"\(table)\")")
                    let names = columns
                        .map { column -> String in
                            let name: String = column["name"]
                            return "\"\(name)\""
                        }
                        .joined(separator: ", ")
                    let keys = columns.filter { column -> Bool in (column["pk"] as Int) > 0 }
                    let keyIsRowid = keys.count == 1 && (keys[0]["type"] as String).uppercased() == "INTEGER"
                    let listed = keyIsRowid ? names : "rowid, " + names
                    try db.execute(sql: """
                        INSERT INTO main."\(table)" (\(listed)) SELECT \(listed) FROM source."\(table)" ORDER BY rowid
                        """)
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            return tables
        }
        try queue.close()
        return tables
    }

    func testTheV6MigrationOfAV5StoreChangesNoRowAndKeepsTheGuards() throws {
        let workoutID = try sources()
        for role in [DeviceRole.watch, DeviceRole.phone] {
            let name = "copy-\(role.rawValue)"
            let tables = try buildTenCopy(of: "source-\(role.rawValue)", as: name)
            let old = try DatabaseQueue(path: path(name))
            let rows = try dump(old, tables)
            let outboxGuards = try guards(old, "operation_outbox")
            let inboxGuards = try guards(old, "operation_inbox")
            XCTAssertEqual(outboxGuards.count, 2)
            XCTAssertEqual(inboxGuards.count, 2)
            XCTAssertEqual(rows["operation_outbox"]?.count, role == .watch ? 2 : 0)
            XCTAssertEqual(rows["operation_inbox"]?.count, role == .watch ? 0 : 3)
            try old.close()

            let migrated = try AppDatabase(path: path(name), role: role, nowMs: 3)
            XCTAssertEqual(try dump(migrated.dbQueue, tables), rows, "every v1 to v5 row of the \(role.rawValue), bytes included")
            XCTAssertEqual(try guards(migrated.dbQueue, "operation_outbox"), outboxGuards)
            XCTAssertEqual(try guards(migrated.dbQueue, "operation_inbox"), inboxGuards)
            XCTAssertEqual(try migrated.launchSummary().appliedMigrations.contains("v6-session-figures"), true)
            XCTAssertThrowsError(try migrated.rawWrite("""
                INSERT INTO operation_inbox (operation_id, sender_installation_id, sender_epoch, sequence,
                    writer_generation, workout_id, kind, body, disposition, reason, received_at_ms, decided_at_ms)
                VALUES ('a', 'b', 'c', 99, 1, 'd', 'unknownKind', x'00', 'applied', 'committed', 1, 1)
                """), "only the known kinds")
        }

        // The open workout goes on, and its figures reach the migrated phone.
        let watch = try open("copy-watch", .watch)
        let phone = try open("copy-phone", .phone)
        XCTAssertEqual(try watch.activeWorkoutID(), workoutID)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workoutID, nowMs: 10_000)
        try watch.recordSessionFigures(workoutID: workoutID, figures, nowMs: 11_000)
        let support = PhoneSupport(senderInstallationID: phone.identity.installationID)
        XCTAssertTrue(try watch.recordPhoneSupport(support, nowMs: 11_500))
        try deliver(watch, phone)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
        XCTAssertEqual(try phone.sessionFigures(workoutID: workoutID), figures)
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM operation_outbox"), "the outbox still keeps every operation")
    }

    // The plan library (v7) and the runs (v8) are built in parallel, so v6 may run after either.
    // This stands in for them: a table of its own, and a column and an index on the outbox.
    func testV6RunsAfterALaterMigrationAndKeepsWhatItAdded() throws {
        _ = try sources()
        let tables = try buildTenCopy(of: "source-watch", as: "later") + ["later_table"]
        let old = try DatabaseQueue(path: path("later"))
        try old.write { db -> Void in
            try db.execute(sql: """
                CREATE TABLE later_table (id TEXT PRIMARY KEY, workout_id TEXT REFERENCES workout(id)) STRICT;
                INSERT INTO later_table (id) VALUES ('kept');
                ALTER TABLE operation_outbox ADD COLUMN later_note TEXT;
                CREATE INDEX later_index ON operation_outbox (later_note);
                UPDATE operation_outbox SET later_note = 'kept' WHERE status = 'pending';
                INSERT INTO grdb_migrations (identifier) VALUES ('v7-plan-library');
                """)
        }
        let rows = try dump(old, tables)
        let outboxGuards = try guards(old, "operation_outbox")
        XCTAssertEqual(outboxGuards.count, 3)
        try old.close()

        let migrated = try AppDatabase(path: path("later"), role: .watch, nowMs: 3)
        XCTAssertEqual(try dump(migrated.dbQueue, tables), rows)
        XCTAssertEqual(try guards(migrated.dbQueue, "operation_outbox"), outboxGuards)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM operation_outbox WHERE later_note = 'kept'"), 1)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM session_figures"), 0)
    }
}
