import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-01b host tests for the store: the watch's settings, the warm-up rest (D5), the facts the
/// watch's screens show beside its sets, and the v3-to-v4 migration. Linux and macOS; no device.
final class WatchSettingsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-watch-\(UUID().uuidString)")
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

    /// Gym A started on a watch store: the bench press has one warm-up (rest 120 s for its
    /// working sets), the row none (rest 90 s).
    private func gymA(_ store: AppDatabase) throws -> StartedWorkout {
        let seeded = try store.seedSyntheticPlan(token: UUID(), plan: .gymA)
        return try store.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 500)
    }

    private func slot(_ started: StartedWorkout, exercise: Int, kind: SlotKind, _ index: Int = 0) -> UUID {
        started.exercises[exercise].slots.filter { slot -> Bool in slot.kind == kind }[index].occurrenceID
    }

    // MARK: Settings

    func testSettingsStartAtTheApprovedDefaultsAndAreStoredInOneWrite() throws {
        let store = try open("watch", .watch)
        XCTAssertEqual(try store.watchSettings(), .defaults)
        XCTAssertEqual(WatchSettings.defaults, WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 60, askEffort: false))

        let changed = WatchSettings(defaultRestSeconds: 90, warmupRestSeconds: 45, askEffort: true)
        try store.setWatchSettings(changed, nowMs: 10)
        XCTAssertEqual(try store.watchSettings(), changed)
        let reopened = try AppDatabase(path: path("watch"), role: .watch, nowMs: 2)
        XCTAssertEqual(try reopened.watchSettings(), changed, "kept across a relaunch")

        XCTAssertThrowsError(try store.setWatchSettings(
            WatchSettings(defaultRestSeconds: 90, warmupRestSeconds: 10, askEffort: true)))
        XCTAssertThrowsError(try store.setWatchSettings(
            WatchSettings(defaultRestSeconds: 601, warmupRestSeconds: 60, askEffort: true)))
        XCTAssertEqual(try store.watchSettings(), changed, "a refused value changes nothing")
        XCTAssertThrowsError(try store.rawWrite("UPDATE watch_setting SET warmup_rest_seconds = 5 WHERE id = 1"),
                             "the schema refuses it too")
        XCTAssertThrowsError(try store.rawWrite(
            "INSERT INTO watch_setting (id, default_rest_seconds, warmup_rest_seconds, ask_effort, updated_at_ms) VALUES (2, 60, 60, 0, 0)"))

        let phone = try open("phone", .phone)
        XCTAssertThrowsError(try phone.setWatchSettings(changed, nowMs: 10), "only the watch holds these")
    }

    // MARK: D5. The warm-up rest

    func testAWarmUpRestsForTheWarmUpRestAndAWorkingSetForItsExercisesRest() throws {
        let store = try open("watch", .watch)
        let started = try gymA(store)
        let workoutID = started.workoutID

        let warmup = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 0, kind: .warmup),
            values: SetValues(weightGrams: 14_000, reps: 10, rir: nil), nowMs: 1_000_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_060_000, "1:00 after a warm-up")
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.occurrenceID, warmup.occurrenceID)

        // "+30 s" adds to the warm-up's rest, once.
        _ = try store.extendRest(token: UUID(), workoutID: workoutID, attemptID: warmup.attemptID, deadlineMs: 1_060_000, nowMs: 1_010_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_090_000)

        _ = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 0, kind: .working),
            values: SetValues(weightGrams: 28_000, reps: 8, rir: nil), nowMs: 2_000_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 2_120_000, "the bench's own 2:00")

        _ = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 1, kind: .working),
            values: SetValues(weightGrams: 26_000, reps: 10, rir: nil), nowMs: 3_000_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 3_090_000, "the row's own 1:30")

        // A changed setting applies from the next warm-up logged; the rest running keeps its end.
        let added = try store.addSet(token: UUID(), performedExerciseID: started.exercises[1].performedExerciseID, kind: .warmup, nowMs: 3_100_000)
        try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 45, askEffort: false), nowMs: 3_200_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 3_090_000)
        _ = try store.confirmSet(
            token: UUID(), occurrenceID: added.occurrenceID, values: SetValues(weightGrams: 12_000, reps: 10, rir: nil), nowMs: 4_000_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 4_045_000)

        // A void of the warm-up clears the rest as before; a finish leaves no rest.
        let live = try XCTUnwrap(try store.workoutState(workoutID: workoutID).exercises[1].slots
            .first { slot -> Bool in slot.occurrenceID == added.occurrenceID }?.live)
        _ = try store.voidSet(token: UUID(), attemptID: live.attemptID, expectedRevision: live.revision, nowMs: 4_010_000)
        XCTAssertNil(try store.restTimer(workoutID: workoutID))
        _ = try store.finishWorkout(token: UUID(), workoutID: workoutID, nowMs: 5_000_000)
        XCTAssertNil(try store.restTimer(workoutID: workoutID))
    }

    func testAWarmUpLoggedAfterFinishingStartsNoRest() throws {
        let store = try open("watch", .watch)
        let started = try gymA(store)
        _ = try store.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 1_000)
        _ = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 0, kind: .warmup),
            values: SetValues(weightGrams: 14_000, reps: 10, rir: nil), nowMs: 2_000)
        XCTAssertNil(try store.restTimer(workoutID: started.workoutID))
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM workout WHERE rest_deadline_ms IS NOT NULL"), 0)
    }

    // MARK: Section 9 facts

    func testFactsMarkCorrectedSetsButNotAnEffortAnswerAndCountWhatThePhoneHas() throws {
        let store = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let started = try gymA(store)
        let first = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 1, kind: .working, 0),
            values: SetValues(weightGrams: 26_000, reps: 10, rir: nil), nowMs: 1_000)
        let second = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 1, kind: .working, 1),
            values: SetValues(weightGrams: 26_000, reps: 9, rir: nil), nowMs: 2_000)

        var facts = try store.watchWorkoutFacts(workoutID: started.workoutID)
        XCTAssertEqual(facts.sessionName, "Gym A (synthetic)")
        XCTAssertEqual(facts.startedAtMs, 500)
        XCTAssertNil(facts.finishedAtMs)
        XCTAssertEqual(facts.correctedAttemptIDs, [])
        XCTAssertEqual(facts.attemptsOnPhone, [])
        XCTAssertEqual(facts.pendingOperationCount, 3, "the start and two sets wait for the phone")

        // An effort answer alone is a correction of the RIR: not "corrected".
        let effort = try store.correctSet(
            token: UUID(), attemptID: second.attemptID, expectedRevision: second.revision,
            values: SetValues(weightGrams: 26_000, reps: 9, rir: 2), nowMs: 3_000)
        // A changed number is.
        _ = try store.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: first.revision,
            values: SetValues(weightGrams: 26_000, reps: 11, rir: nil), nowMs: 4_000)
        facts = try store.watchWorkoutFacts(workoutID: started.workoutID)
        XCTAssertEqual(facts.correctedAttemptIDs, [first.attemptID])
        XCTAssertEqual(effort.attemptID, second.attemptID)

        // Delivered and acknowledged: on the phone.
        for entry in try store.pendingOperations() {
            try store.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
        }
        facts = try store.watchWorkoutFacts(workoutID: started.workoutID)
        XCTAssertEqual(facts.attemptsOnPhone, [first.attemptID, second.attemptID])
        XCTAssertEqual(facts.pendingOperationCount, 0)
        XCTAssertEqual(facts.blockedOperationCount, 0)

        // A removed set is no longer listed; the set logged again on its slot is "corrected".
        let live = try XCTUnwrap(try store.workoutState(workoutID: started.workoutID).exercises[1].slots[0].live)
        _ = try store.voidSet(token: UUID(), attemptID: live.attemptID, expectedRevision: live.revision, nowMs: 5_000)
        let again = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 1, kind: .working, 0),
            values: SetValues(weightGrams: 24_000, reps: 10, rir: nil), nowMs: 6_000)
        facts = try store.watchWorkoutFacts(workoutID: started.workoutID)
        XCTAssertEqual(facts.correctedAttemptIDs, [again.attemptID])
        XCTAssertEqual(facts.attemptsOnPhone, [second.attemptID])
        XCTAssertEqual(facts.pendingOperationCount, 2)

        _ = try store.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 7_000)
        XCTAssertEqual(try store.watchWorkoutFacts(workoutID: started.workoutID).finishedAtMs, 7_000)
        XCTAssertThrowsError(try store.watchWorkoutFacts(workoutID: UUID()))
    }

    // MARK: The v3-to-v4 migration

    /// Every row of every v1 to v3 table, in rowid order.
    private func dump(_ store: AppDatabase) throws -> [String: [Row]] {
        try store.dbQueue.read { db -> [String: [Row]] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table'
                AND name NOT IN ('grdb_migrations', 'watch_setting') AND name NOT LIKE 'sqlite_%'
                ORDER BY name
                """)
            var rows: [String: [Row]] = [:]
            for table in tables {
                rows[table] = try Row.fetchAll(db, sql: "SELECT rowid AS _rowid, * FROM \(table) ORDER BY rowid")
            }
            return rows
        }
    }

    /// Fix round, item 11. A store at v3, built by the v3 migrations and holding what a v3 watch
    /// holds while a warm-up's rest runs (v3 gave a warm-up its exercise's 2:00), is upgraded:
    /// every v1 to v3 row (outbox bytes included), the identity and the running deadline are
    /// unchanged, a retry of that warm-up's confirmation still returns its deadline, and a new
    /// warm-up rests for the new default, 1:00.
    func testTheV4MigrationOfAV3StoreWithARunningWarmUpRestChangesNoRowAndTheNextWarmUpRestsOneMinute() throws {
        // The source: written by this build with the warm-up rest at 2:00, so its rows are what v3 wrote.
        let source = try open("source", .watch)
        try source.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 120, askEffort: false), nowMs: 2)
        let started = try gymA(source)
        let warmupToken = UUID()
        let warmupSlot = slot(started, exercise: 0, kind: .warmup)
        let warmupValues = SetValues(weightGrams: 14_000, reps: 10, rir: nil)
        let warmup = try source.confirmSet(token: warmupToken, occurrenceID: warmupSlot, values: warmupValues, nowMs: 1_000_000)
        XCTAssertEqual(warmup.restDeadlineMs, 1_120_000)

        // The fixture: only the v1 to v3 migrations, then every v1 to v3 row of the source.
        let fixture = path("fixture")
        let queue = try DatabaseQueue(path: fixture)
        try AppDatabase.migrator.migrate(queue, upTo: "v3-sessions-extra-sets-rest")
        let tables = try queue.writeWithoutTransaction { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            XCTAssertFalse(tables.contains("watch_setting"))
            XCTAssertFalse(tables.contains("confirm_rest"))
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
                    // A table whose key is its rowid copies it as that column; others copy the rowid.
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
        let before = try queue.read { db -> [String: [Row]] in
            var rows: [String: [Row]] = [:]
            for table in tables {
                rows[table] = try Row.fetchAll(db, sql: "SELECT rowid AS _rowid, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
        XCTAssertEqual(before["operation_outbox"]?.count, 2, "the start and the warm-up, as bytes")
        let runningDeadline: Int64? = before["workout"]?.first?["rest_deadline_ms"]
        XCTAssertEqual(runningDeadline, 1_120_000)
        try queue.close()

        let migrated = try AppDatabase(path: fixture, role: .watch, nowMs: 3)
        XCTAssertEqual(try dump(migrated).filter { entry -> Bool in tables.contains(entry.key) }, before,
                       "every v1 to v3 row, outbox bytes included, unchanged")
        XCTAssertEqual(migrated.identity, source.identity, "the same installation and epoch")
        XCTAssertEqual(try migrated.watchSettings(), .defaults)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM confirm_rest"), 0)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM sqlite_master WHERE name = 'workout_warmup_rest'"), 0, "no trigger works out a rest")
        XCTAssertEqual(try migrated.restTimer(workoutID: started.workoutID)?.deadlineMs, 1_120_000, "the running rest is kept")
        XCTAssertEqual(
            try migrated.confirmSet(token: warmupToken, occurrenceID: warmupSlot, values: warmupValues, nowMs: 1_500_000).restDeadlineMs,
            1_120_000, "a retry of the v3 confirmation returns its deadline")
        XCTAssertEqual(try migrated.pendingOperations().count, 2, "and writes nothing")

        // A new warm-up rests for the new default.
        let added = try migrated.addSet(
            token: UUID(), performedExerciseID: started.exercises[1].performedExerciseID, kind: .warmup, nowMs: 2_500_000)
        let next = try migrated.confirmSet(
            token: UUID(), occurrenceID: added.occurrenceID, values: SetValues(weightGrams: 12_000, reps: 10, rir: nil), nowMs: 3_000_000)
        XCTAssertEqual(next.restDeadlineMs, 3_060_000)
        XCTAssertEqual(try migrated.restTimer(workoutID: started.workoutID)?.deadlineMs, 3_060_000)
    }

    // MARK: Fix round, items 1 and 2

    /// Item 1: an extra set or warm-up from Actions is one transaction. A failure before COMMIT
    /// leaves no slot, attempt, operation or rest; the retry with the same tokens adds and logs once.
    func testAddAndConfirmCommitsTogetherOrNotAtAll() throws {
        let fault = StoreFault()
        let store = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1) { _, operation in
            if fault.isOn, operation == "addAndConfirmSet" { throw StoreError.storage("injected failure") }
        }
        let started = try gymA(store)
        let row = started.exercises[1].performedExerciseID
        let counts = { () throws -> [Int] in
            try ["set_occurrence", "set_attempt", "operation_outbox", "confirm_rest"].map { table -> Int in
                try store.rawCount("SELECT COUNT(*) FROM \(table)")
            }
        }
        let before = try counts()
        let addToken = UUID()
        let confirmToken = UUID()
        let values = SetValues(weightGrams: 12_000, reps: 10, rir: nil)
        fault.isOn = true
        XCTAssertThrowsError(try store.addAndConfirmSet(
            addToken: addToken, confirmToken: confirmToken, performedExerciseID: row, kind: .warmup, values: values, nowMs: 1_000_000))
        XCTAssertEqual(try counts(), before, "nothing kept")
        XCTAssertNil(try store.restTimer(workoutID: started.workoutID))

        fault.isOn = false
        let first = try store.addAndConfirmSet(
            addToken: addToken, confirmToken: confirmToken, performedExerciseID: row, kind: .warmup, values: values, nowMs: 1_000_000)
        XCTAssertEqual(first.restDeadlineMs, 1_060_000, "a warm-up: 1:00")
        let after = [before[0] + 1, before[1] + 1, before[2] + 2, before[3] + 1]
        XCTAssertEqual(try counts(), after)
        let again = try store.addAndConfirmSet(
            addToken: addToken, confirmToken: confirmToken, performedExerciseID: row, kind: .warmup, values: values, nowMs: 1_100_000)
        XCTAssertEqual(again, first, "the same tokens: the first result")
        XCTAssertEqual(try counts(), after, "written once")
        XCTAssertThrowsError(
            try store.addAndConfirmSet(
                addToken: addToken, confirmToken: confirmToken, performedExerciseID: row, kind: .working, values: values,
                nowMs: 1_100_000),
            "the same tokens for another command")
        XCTAssertEqual(try counts(), after)
    }

    /// Item 2: the deadline is worked out inside confirmSet. Returned and stored agree, and a
    /// retry with the same token returns the first deadline after "+30 s", a changed setting or
    /// the finish.
    func testTheReturnedDeadlineIsTheStoredOneAndARetryReturnsTheFirst() throws {
        let store = try open("watch", .watch)
        let started = try gymA(store)
        let workoutID = started.workoutID
        let token = UUID()
        let slotID = slot(started, exercise: 0, kind: .warmup)
        let values = SetValues(weightGrams: 14_000, reps: 10, rir: nil)
        let first = try store.confirmSet(token: token, occurrenceID: slotID, values: values, nowMs: 1_000_000)
        XCTAssertEqual(first.restDeadlineMs, 1_060_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, first.restDeadlineMs)
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM confirm_rest WHERE deadline_ms = 1060000 AND rest_seconds = 60"), 1)

        _ = try store.extendRest(token: UUID(), workoutID: workoutID, attemptID: first.attemptID, deadlineMs: 1_060_000, nowMs: 1_010_000)
        try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 45, askEffort: false), nowMs: 1_020_000)
        XCTAssertEqual(try store.confirmSet(token: token, occurrenceID: slotID, values: values, nowMs: 1_030_000), first)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_090_000, "the retry moved nothing")

        // A working set: its exercise's rest, whatever the warm-up setting.
        let working = try store.confirmSet(
            token: UUID(), occurrenceID: slot(started, exercise: 0, kind: .working),
            values: SetValues(weightGrams: 28_000, reps: 8, rir: nil), nowMs: 2_000_000)
        XCTAssertEqual(working.restDeadlineMs, 2_120_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 2_120_000)

        // After the finish: a set logged then starts no rest, and its retry says so too; the
        // warm-up's retry still answers its first deadline.
        _ = try store.finishWorkout(token: UUID(), workoutID: workoutID, nowMs: 3_000_000)
        let lateToken = UUID()
        let lateSlot = slot(started, exercise: 1, kind: .working)
        let lateValues = SetValues(weightGrams: 26_000, reps: 10, rir: nil)
        XCTAssertNil(try store.confirmSet(token: lateToken, occurrenceID: lateSlot, values: lateValues, nowMs: 3_100_000).restDeadlineMs)
        XCTAssertNil(try store.confirmSet(token: lateToken, occurrenceID: lateSlot, values: lateValues, nowMs: 3_200_000).restDeadlineMs)
        XCTAssertEqual(try store.confirmSet(token: token, occurrenceID: slotID, values: values, nowMs: 3_300_000).restDeadlineMs, 1_060_000)
    }
}

/// A switch the store's seam reads from its own queue.
private final class StoreFault: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}
