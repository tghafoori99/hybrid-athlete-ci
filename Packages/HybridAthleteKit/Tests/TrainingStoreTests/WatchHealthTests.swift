import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-07a host tests for the store: the watch's Health save record and the v4-to-v5 migration.
/// Linux and macOS; no device, no HealthKit.
final class WatchHealthTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-health-\(UUID().uuidString)")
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

    private func gymA(_ store: AppDatabase) throws -> StartedWorkout {
        let seeded = try store.seedSyntheticPlan(token: UUID(), plan: .gymA)
        return try store.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 500)
    }

    // MARK: The record

    func testTheRecordCarriesTheWorkoutsIdentityAndIsPreparedOnce() throws {
        let store = try open("watch", .watch)
        let started = try gymA(store)
        XCTAssertNil(try store.healthWorkout(workoutID: started.workoutID))
        let first = try store.prepareHealthWorkout(workoutID: started.workoutID, nowMs: 600)
        XCTAssertEqual(first.syncIdentifier, started.workoutID.uuidString)
        XCTAssertEqual(first.externalID, started.workoutID.uuidString)
        XCTAssertEqual(first.syncVersion, 1)
        XCTAssertEqual(first.saveState, .pending)
        XCTAssertEqual(first.startedAtMs, 500)
        XCTAssertNil(first.finishedAtMs)
        try store.recordHealthSave(workoutID: started.workoutID, state: .notSaved("busy"), nowMs: 700)
        XCTAssertEqual(try store.prepareHealthWorkout(workoutID: started.workoutID, nowMs: 800).saveState, .notSaved("busy"),
                       "preparing again keeps the state")
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM health_workout"), 1)
        XCTAssertThrowsError(try store.prepareHealthWorkout(workoutID: UUID(), nowMs: 900), "an unknown workout")
    }

    func testASaveIsFinalAndNothingOfTheWorkoutChanges() throws {
        let store = try open("watch", .watch)
        let started = try gymA(store)
        let slot = started.exercises[1].slots[0].occurrenceID
        _ = try store.confirmSet(token: UUID(), occurrenceID: slot, values: SetValues(weightGrams: 26_000, reps: 10, rir: 2), nowMs: 1_000)
        _ = try store.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 2_000)
        let summary = try store.summary(workoutID: started.workoutID)
        let operations = try store.pendingOperations().map(\.operation)

        try store.recordHealthSave(workoutID: started.workoutID, state: .notSaved("busy"), nowMs: 2_100)
        XCTAssertEqual(try store.healthWorkout(workoutID: started.workoutID)?.saveState, .notSaved("busy"))
        XCTAssertEqual(try store.healthWorkout(workoutID: started.workoutID)?.finishedAtMs, 2_000)
        try store.recordHealthSave(workoutID: started.workoutID, state: .saved, nowMs: 2_200)
        try store.recordHealthSave(workoutID: started.workoutID, state: .notSaved("late"), nowMs: 2_300)
        try store.recordHealthSave(workoutID: started.workoutID, state: .pending, nowMs: 2_400)
        XCTAssertEqual(try store.healthWorkout(workoutID: started.workoutID)?.saveState, .saved)

        XCTAssertEqual(try store.summary(workoutID: started.workoutID), summary)
        XCTAssertEqual(try store.pendingOperations().map(\.operation), operations, "nothing for the phone")
        XCTAssertNil(try store.activeWorkoutID())
    }

    func testTheNewestPendingFinishedWorkoutSaysASessionMaySurvive() throws {
        let store = try open("watch", .watch)
        let first = try gymA(store)
        try store.prepareHealthWorkout(workoutID: first.workoutID, nowMs: 600)
        XCTAssertNil(try store.newestPendingHealthWorkout(), "an open workout is not finished")
        _ = try store.finishWorkout(token: UUID(), workoutID: first.workoutID, nowMs: 1_000)
        XCTAssertEqual(try store.newestPendingHealthWorkout(), first.workoutID)
        let second = try store.startWorkout(
            token: UUID(), plannedSessionID: try XCTUnwrap(store.newestPlannedSessionID()), nowMs: 2_000)
        try store.prepareHealthWorkout(workoutID: second.workoutID, nowMs: 2_100)
        _ = try store.finishWorkout(token: UUID(), workoutID: second.workoutID, nowMs: 3_000)
        XCTAssertEqual(try store.newestPendingHealthWorkout(), second.workoutID)
        try store.recordHealthSave(workoutID: second.workoutID, state: .saved, nowMs: 3_100)
        XCTAssertEqual(try store.newestPendingHealthWorkout(), first.workoutID)
        try store.recordHealthSave(workoutID: first.workoutID, state: .notSaved("off"), nowMs: 3_200)
        XCTAssertNil(try store.newestPendingHealthWorkout())
    }

    func testTheWorkoutsTimesAreReadWithoutTheHealthRecord() throws {
        // Fix round 1, 7: a finish whose Health record cannot be written still saves these.
        let store = try open("watch", .watch)
        let started = try gymA(store)
        XCTAssertNil(try store.workoutTimes(workoutID: UUID()))
        let open = try XCTUnwrap(try store.workoutTimes(workoutID: started.workoutID))
        XCTAssertEqual(open.startedAtMs, 500)
        XCTAssertNil(open.finishedAtMs)
        _ = try store.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 2_000)
        let finished = try XCTUnwrap(try store.workoutTimes(workoutID: started.workoutID))
        XCTAssertEqual(finished.startedAtMs, 500)
        XCTAssertEqual(finished.finishedAtMs, 2_000)
        XCTAssertNil(try store.healthWorkout(workoutID: started.workoutID), "no record was needed")
    }

    func testOnlyTheWatchWritesTheRecord() throws {
        let phone = try open("phone", .phone)
        XCTAssertThrowsError(try phone.prepareHealthWorkout(workoutID: UUID(), nowMs: 1))
        XCTAssertThrowsError(try phone.recordHealthSave(workoutID: UUID(), state: .saved, nowMs: 1))
    }

    // MARK: The v4-to-v5 migration

    /// A store at v4, built by the v1 to v4 migrations and holding what a build 8 watch holds
    /// mid-workout (Gym A started, a set logged, a rest running), is upgraded: every v1 to v4 row
    /// (outbox bytes included), the identity and the running rest are unchanged, the Health table
    /// is empty, and the open workout can be recorded, logged and finished as before.
    func testTheV5MigrationOfAV4StoreMidWorkoutChangesNoRow() throws {
        let source = try open("source", .watch)
        let started = try gymA(source)
        let slot = started.exercises[1].slots[0].occurrenceID
        let logged = try source.confirmSet(
            token: UUID(), occurrenceID: slot, values: SetValues(weightGrams: 26_000, reps: 10, rir: 2), nowMs: 1_000_000)
        XCTAssertEqual(logged.restDeadlineMs, 1_090_000)

        // The fixture: only the v1 to v4 migrations, then every v1 to v4 row of the source.
        let fixture = path("fixture")
        let queue = try DatabaseQueue(path: fixture)
        try AppDatabase.migrator.migrate(queue, upTo: "v4-watch-settings-warmup-rest")
        let tables = try queue.writeWithoutTransaction { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            XCTAssertFalse(tables.contains("health_workout"))
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [path("source")])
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
        let dump = { (queue: any StoreAccess) throws -> [String: [Row]] in
            try queue.read { db -> [String: [Row]] in
                var rows: [String: [Row]] = [:]
                for table in tables {
                    rows[table] = try Row.fetchAll(db, sql: "SELECT rowid AS _rowid, * FROM \"\(table)\" ORDER BY rowid")
                }
                return rows
            }
        }
        let before = try dump(queue)
        XCTAssertEqual(before["operation_outbox"]?.count, 2, "the start and the set, as bytes")
        XCTAssertEqual(before["watch_setting"]?.count, 1)
        try queue.close()

        let migrated = try AppDatabase(path: fixture, role: .watch, nowMs: 3)
        XCTAssertEqual(try dump(migrated.dbQueue), before, "every v1 to v4 row, outbox bytes included, unchanged")
        XCTAssertEqual(migrated.identity, source.identity, "the same installation and epoch")
        XCTAssertTrue(try migrated.launchSummary().appliedMigrations.contains("v5-watch-health-workout"))
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM health_workout"), 0)
        XCTAssertEqual(try migrated.activeWorkoutID(), started.workoutID)
        XCTAssertEqual(try migrated.restTimer(workoutID: started.workoutID)?.deadlineMs, 1_090_000, "the running rest is kept")

        // The open workout gets its record, logs and finishes as before.
        XCTAssertEqual(try migrated.prepareHealthWorkout(workoutID: started.workoutID, nowMs: 1_100_000).syncIdentifier,
                       started.workoutID.uuidString)
        let next = started.exercises[1].slots[1].occurrenceID
        _ = try migrated.confirmSet(token: UUID(), occurrenceID: next, values: SetValues(weightGrams: 26_000, reps: 9, rir: 2), nowMs: 1_200_000)
        _ = try migrated.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 1_300_000)
        XCTAssertEqual(try migrated.healthWorkout(workoutID: started.workoutID)?.finishedAtMs, 1_300_000)
        XCTAssertEqual(try migrated.pendingOperations().count, 4)
    }
}
