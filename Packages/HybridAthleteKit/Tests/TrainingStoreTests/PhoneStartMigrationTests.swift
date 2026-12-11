import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-07b: migration `v6-session-figures` of a build 10 store (v1 to v5), and of a build 11 store,
/// which has v7 to v9 already. Synthetic rows. Linux and macOS; no device.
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

    private func dump(_ queue: any StoreAccess, _ tables: [String]) throws -> [String: [Row]] {
        try queue.read { db -> [String: [Row]] in
            var rows: [String: [Row]] = [:]
            for table in tables {
                rows[table] = try Row.fetchAll(db, sql: "SELECT rowid AS _rowid, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }

    /// The indexes and triggers of `table`, as their own SQL. Without the one guard `v13-recovery`
    /// replaces (`PhoneReplacementTests`).
    private func guards(_ queue: any StoreAccess, _ table: String) throws -> [String] {
        try queue.read { db -> [String] in
            try String.fetchAll(
                db, sql: """
                    SELECT name || ': ' || sql FROM sqlite_master
                    WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL
                      AND name <> 'operation_outbox_settled_is_final' ORDER BY name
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
    /// With `upgrade`, the migrations that one runs too, and the rows of their tables. Returns its
    /// tables.
    private func buildTenCopy(
        of source: String, as name: String, upgrade: (DatabaseQueue) throws -> Void = { _ in }
    ) throws -> [String] {
        let queue = try DatabaseQueue(path: path(name))
        try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
        try upgrade(queue)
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
            XCTAssertEqual(outboxGuards.count, 1)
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

    // The rebuild copies the stored definition, so what another migration added to the outbox stays:
    // here a column and an index, beside a table of its own.
    func testV6KeepsWhatAnotherMigrationAddedToTheOutbox() throws {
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
                """)
        }
        let rows = try dump(old, tables)
        let outboxGuards = try guards(old, "operation_outbox")
        XCTAssertEqual(outboxGuards.count, 2)
        try old.close()

        let migrated = try AppDatabase(path: path("later"), role: .watch, nowMs: 3)
        XCTAssertEqual(try dump(migrated.dbQueue, tables), rows)
        XCTAssertEqual(try guards(migrated.dbQueue, "operation_outbox"), outboxGuards)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM operation_outbox WHERE later_note = 'kept'"), 1)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM session_figures"), 0)
    }

    // MARK: Build 11, which has v7 to v9 and not v6

    private struct Build11 {
        let watch: AppDatabase
        let phone: AppDatabase
        let doneID: UUID
        let runningID: UUID
    }

    /// What a build 11 pair can hold: a plan from the phone, a finished workout with a corrected set,
    /// an open one whose operations wait, a run and an edited BJJ session; with `effort` an answer too.
    /// And the case of 7 December: the watch lost set #4, which the phone has, and gave its number to
    /// the next set, which the phone refused and the watch holds as blocked.
    private func build11Sources(_ suffix: String, effort: Bool) throws -> Build11 {
        let watch = try open("source-watch\(suffix)", .watch)
        let phone = try open("source-phone\(suffix)", .phone)
        try phone.saveExercise(PlanSample.press, nowMs: 10)
        try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]), nowMs: 11)
        try deliverPlan(phone, watch)
        let done = try startNext(watch, nowMs: 1_000)
        let slots = done.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
        let first = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
        _ = try watch.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: first.revision, values: lift(9), nowMs: 2_100)
        let confirmed = try XCTUnwrap(try watch.pendingOperations().map(\.operation).first { operation -> Bool in
            operation.kind == .confirmSet
        })
        try syncOperations(watch, phone)

        let lost = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: slots[1], priorAttemptID: nil, values: lift(8), confirmedAtMs: 3_000)
        let lostSet = forge(confirmed, operationID: UUID(), sequence: 4, body: try encoded(lost))
        XCTAssertEqual(try phone.ingest(lostSet, nowMs: 3_100).disposition, .applied)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(7), nowMs: 4_000)
        let reused = try XCTUnwrap(try watch.pendingOperations().first).operation
        let receipt = try phone.ingest(reused, nowMs: 4_100)
        XCTAssertEqual(receipt.reason, .sequenceReused)
        try watch.acknowledge(receipt, nowMs: 4_200)
        _ = try watch.finishWorkout(token: UUID(), workoutID: done.workoutID, nowMs: 5_000)
        _ = try watch.prepareHealthWorkout(workoutID: done.workoutID, nowMs: 5_100)
        try syncOperations(watch, phone)

        let running = try startNext(watch, nowMs: 6_000)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: running.exercises[0].slots[0].occurrenceID, values: lift(6), nowMs: 7_000)

        let run = HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: "Runner", sourceBundle: "com.example.runner",
            device: nil, startedAtMs: 1_000_000, endedAtMs: 2_800_000, durationSeconds: 1_800, distanceMeters: 5_000,
            averageHeartRate: 151, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: 3_000_000)
        let session = UUID()
        let logged = BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 20)
        let edited = BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 30)
        _ = try phone.logBJJSession(session, logged, nowMs: 10_000_000)
        _ = try phone.editBJJSession(session, from: 1, to: edited, nowMs: 10_001_000)
        if effort { try phone.rateWorkout(done.workoutID, effort: 7, nowMs: 10_002_000) }
        return Build11(watch: watch, phone: phone, doneID: done.workoutID, runningID: running.workoutID)
    }

    /// Every table, index and trigger with its SQL.
    private func schema(_ queue: any StoreAccess) throws -> [String] {
        try queue.read { db -> [String] in
            try String.fetchAll(
                db, sql: "SELECT type || ' ' || name || ': ' || sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type, name")
        }
    }

    private func time(_ ms: Int64) -> String { "t\(ms)" }

    func testABuild11WatchAndPhoneGetV6LastAndReadTheSame() throws {
        for effort in [false, true] {
            let suffix = effort ? "-effort" : ""
            let source = try build11Sources(suffix, effort: effort)
            for role in [DeviceRole.watch, DeviceRole.phone] {
                let isPhone = role == .phone
                let original = isPhone ? source.phone : source.watch
                let name = "copy-\(role.rawValue)\(suffix)"
                let tables = try buildTenCopy(of: "source-\(role.rawValue)\(suffix)", as: name) { queue in
                    try upgradeToBuild11(queue, effort: effort)
                }
                let old = try DatabaseQueue(path: path(name))
                let rows = try dump(old, tables)
                let outboxGuards = try guards(old, "operation_outbox")
                let inboxGuards = try guards(old, "operation_inbox")
                XCTAssertEqual(rows["operation_outbox"]?.count, isPhone ? 0 : 7)
                XCTAssertEqual(rows["operation_inbox"]?.count, isPhone ? 6 : 0)
                XCTAssertEqual(rows["plan_version"]?.count, isPhone ? 1 : 0)
                XCTAssertEqual(rows["received_plan_workout"]?.count, isPhone ? 0 : 1)
                XCTAssertEqual(rows["health_run"]?.count, isPhone ? 1 : 0)
                XCTAssertEqual(rows["bjj_session_revision"]?.count, isPhone ? 2 : 0)
                XCTAssertEqual(rows["session_effort"] != nil, effort)
                try old.close()

                let migrated = try AppDatabase(path: path(name), role: role, nowMs: 3)
                XCTAssertEqual(
                    try lastMigrations(migrated.dbQueue, 10),
                    effort ? ["v9-bjj-sessions", "v10-session-effort", "v6-session-figures", "v11-training-block", "v12-workout-changes", "v13-recovery", "v14-planned-runs", "v15-adapting-plan", "v16-block-review", "v17-typical-effort"]
                        : ["v9-bjj-sessions", "v6-session-figures", "v10-session-effort", "v11-training-block", "v12-workout-changes", "v13-recovery", "v14-planned-runs", "v15-adapting-plan", "v16-block-review", "v17-typical-effort"])
                XCTAssertEqual(try dump(migrated.dbQueue, tables), rows, "every row and rowid of \(name)")
                XCTAssertEqual(try guards(migrated.dbQueue, "operation_outbox"), outboxGuards)
                XCTAssertEqual(try guards(migrated.dbQueue, "operation_inbox"), inboxGuards)
                XCTAssertEqual(try schema(migrated.dbQueue), try schema(original.dbQueue), "as on a new install")
                XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0)
                XCTAssertEqual(migrated.identity, original.identity)

                XCTAssertEqual(try migrated.phoneStoreRead(), try original.phoneStoreRead())
                XCTAssertEqual(try migrated.pendingOperations(), try original.pendingOperations())
                XCTAssertEqual(try migrated.blockedOperations(), try original.blockedOperations())
                let blocked = try migrated.lastBlockedOperations().map { item -> String in item.line(time: time) }
                let refused = try migrated.lastRefusedUpdates().map { item -> String in item.line(time: time) }
                if isPhone {
                    XCTAssertEqual(
                        refused, ["confirmSet #4 · sequenceReused · received t4100 · #4 already confirmSet, received t3100"])
                    XCTAssertEqual(try migrated.planLibrary(), try original.planLibrary())
                    XCTAssertEqual(try migrated.healthRunsRead(), try original.healthRunsRead())
                    XCTAssertEqual(try migrated.bjjSessions(), try original.bjjSessions())
                    XCTAssertEqual(try migrated.sessionEfforts(), try original.sessionEfforts())
                    XCTAssertEqual(try migrated.sessionEfforts().workouts[source.doneID]?.effort, effort ? 7 : nil)
                } else {
                    XCTAssertEqual(blocked, ["confirmSet #4 · sequenceReused · created t4000"])
                    XCTAssertEqual(try migrated.watchPlan(), try original.watchPlan())
                    XCTAssertEqual(try migrated.activeWorkoutID(), source.runningID)
                    XCTAssertEqual(
                        try migrated.workoutState(workoutID: source.runningID),
                        try original.workoutState(workoutID: source.runningID))
                    XCTAssertEqual(
                        try migrated.healthWorkout(workoutID: source.doneID), try original.healthWorkout(workoutID: source.doneID))
                }
            }

            // Both go on: the open workout with its figures, then a start from the phone. The blocked
            // set stays blocked.
            let watch = try open("copy-watch\(suffix)", .watch)
            let phone = try open("copy-phone\(suffix)", .phone)
            _ = try watch.finishWorkout(token: UUID(), workoutID: source.runningID, nowMs: 10_000)
            try watch.recordSessionFigures(workoutID: source.runningID, figures, nowMs: 11_000)
            XCTAssertTrue(try watch.recordPhoneSupport(
                PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 11_500))
            try syncOperations(watch, phone)
            XCTAssertEqual(try phone.sessionFigures(workoutID: source.runningID), figures)
            let planned = try XCTUnwrap(try phone.phoneStoreRead().plans.first).plannedSessionID
            let request = try phone.makeStartRequest(plannedSessionID: planned, nowMs: 100_000)
            guard case .started = try watch.answerStartRequest(request, nowMs: 101_000) else {
                return XCTFail("the request was refused")
            }
            try syncOperations(watch, phone)
            XCTAssertTrue(try phone.hasCommittedStart(askID: request.askID))
            XCTAssertEqual(try watch.blockedOperations().map(\.operation.sequence), [4])
            XCTAssertEqual(try phone.lastRefusedUpdates().count, 1)
        }
    }
}
