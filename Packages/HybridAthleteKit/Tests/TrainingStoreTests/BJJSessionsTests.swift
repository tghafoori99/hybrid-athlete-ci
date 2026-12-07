import Foundation
import GRDB
import TrainingSync
import XCTest
@testable import TrainingStore

/// Ready to send, and counts what it is given.
private final class SilentTransport: LinkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var given = 0
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return given
    }

    var isActivated: Bool { true }
    var isReachable: Bool { true }
    var queuedPayloads: [Data] { [] }

    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) { add() }
    func enqueue(_ payload: Data) { add() }

    private func add() {
        lock.lock()
        given += 1
        lock.unlock()
    }
}

/// F4-03 host tests for the store: BJJ sessions, their versions and deletion, session load, BJJ per
/// week, and the v9 migration. Synthetic sessions only.
final class BJJSessionsTests: XCTestCase {
    private var dir: URL!

    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private var now: Int64 { monday + 72 * hour }
    private let secret = "SYNTHETIC-NOTE-7431"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-bjj-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func path(_ name: String) -> String {
        dir.appendingPathComponent("\(name).sqlite").path
    }

    private func openPhone(_ name: String = "phone") throws -> AppDatabase {
        try AppDatabase(path: path(name), role: .phone, nowMs: 1)
    }

    private func entry(
        at startedAtMs: Int64? = nil, style: BJJStyle = .noGi, classMinutes: Int64 = 45, sparring: Int64 = 30,
        effort: Int64? = 7, soreness: BJJSoreness? = nil, notes: String? = nil
    ) -> BJJEntry {
        BJJEntry(
            startedAtMs: startedAtMs ?? monday, style: style, classMinutes: classMinutes, sparringMinutes: sparring,
            effort: effort, soreness: soreness, notes: notes)
    }

    private func versions(_ store: AppDatabase, _ id: UUID) throws -> [BJJRevision] {
        try store.dbQueue.read { db -> [BJJRevision] in try AppDatabase.bjjRevisions(db, id) }
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    // MARK: J1. One save, one session

    func testASessionIsStoredAsLoggedAndSurvivesReopening() throws {
        let id = UUID()
        let logged = entry(style: .gi, soreness: .light, notes: "  guard passing\n")
        let expected = [BJJSession(
            sessionID: id, current: BJJRevision(revision: 1, entry: logged, savedAtMs: now), earlier: [])]
        do {
            let store = try openPhone()
            XCTAssertTrue(try store.logBJJSession(id, logged, nowMs: now))
            XCTAssertEqual(try store.bjjSessions(), expected)
        }
        let reopened = try openPhone()
        XCTAssertEqual(try reopened.bjjSessions(), expected)
        XCTAssertEqual(try reopened.bjjSessions().first?.entry.notes, "guard passing")
    }

    func testTheSameSaveAgainStoresNothingAndAnotherSessionUnderItsIDIsRefused() throws {
        let store = try openPhone()
        let id = UUID()
        XCTAssertTrue(try store.logBJJSession(id, entry(), nowMs: now))
        XCTAssertFalse(try store.logBJJSession(id, entry(), nowMs: now + 1))
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM bjj_session_revision"), 1)
        XCTAssertThrowsError(try store.logBJJSession(id, entry(effort: 8), nowMs: now))
        XCTAssertEqual(try store.bjjSessions().map(\.entry), [entry()])

        // A late repeat neither undoes an edit nor brings a deleted session back.
        XCTAssertTrue(try store.editBJJSession(id, from: 1, to: entry(effort: 5), nowMs: now))
        XCTAssertFalse(try store.logBJJSession(id, entry(), nowMs: now))
        XCTAssertEqual(try store.bjjSessions().map(\.entry), [entry(effort: 5)])
        XCTAssertTrue(try store.deleteBJJSession(id, from: 2, nowMs: now))
        XCTAssertFalse(try store.logBJJSession(id, entry(), nowMs: now))
        XCTAssertEqual(try store.bjjSessions(), [])
    }

    func testAFailedWriteLeavesEverythingAsItWas() throws {
        let fault = FaultSwitch(on: false)
        let store = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1) { _, operation in
            if operation.hasSuffix("BJJSession"), fault.isOn { throw StoreError.storage("injected failure") }
        }
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        let before = try store.bjjSessions()
        fault.set(true)
        XCTAssertThrowsError(try store.logBJJSession(UUID(), entry(), nowMs: now))
        XCTAssertThrowsError(try store.editBJJSession(id, from: 1, to: entry(effort: 2), nowMs: now))
        XCTAssertThrowsError(try store.deleteBJJSession(id, from: 1, nowMs: now))
        XCTAssertEqual(try store.bjjSessions(), before)
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM bjj_session"), 1)
    }

    func testOnlyThePhoneLogsBJJ() throws {
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1)
        XCTAssertThrowsError(try watch.logBJJSession(UUID(), entry(), nowMs: now))
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM bjj_session"), 0)
    }

    // MARK: J2. What was not given stays missing

    func testMissingAnswersAreNullAndHaveNoLoad() throws {
        let store = try openPhone()
        try store.logBJJSession(UUID(), entry(effort: nil, notes: " \n "), nowMs: now)
        let stored = try XCTUnwrap(try store.bjjSessions().first).entry
        XCTAssertNil(stored.effort)
        XCTAssertNil(stored.soreness)
        XCTAssertNil(stored.notes)
        XCTAssertNil(stored.load)
        XCTAssertEqual(stored.totalMinutes, 75)
        XCTAssertEqual(
            try store.rawCount("""
                SELECT COUNT(*) FROM bjj_session_revision WHERE effort IS NULL AND soreness IS NULL AND notes IS NULL
                """), 1)
        // Not sore is an answer, not a missing one.
        try store.logBJJSession(UUID(), entry(at: monday + hour, soreness: .notSore), nowMs: now)
        XCTAssertEqual(try store.bjjSessions().map(\.entry.soreness), [.notSore, nil])
    }

    /// The values of `docs/research-handover.md` 4.7.
    func testSessionLoadIsEffortTimesMinutes() {
        XCTAssertEqual(SessionLoad.make(minutes: 60, effort: 7), SessionLoad(value: 420, method: "load.session_rpe.v1"))
        XCTAssertEqual(SessionLoad.make(minutes: 60, effort: 5)?.value, 300)
        XCTAssertEqual(entry().load?.value, 525, "class and sparring both count")
        XCTAssertNil(SessionLoad.make(minutes: 60, effort: nil))
        XCTAssertNil(SessionLoad.make(minutes: 60, effort: 0))
        XCTAssertNil(SessionLoad.make(minutes: 60, effort: 11))
        XCTAssertNil(SessionLoad.make(minutes: 0, effort: 7))
    }

    // MARK: J3. Edits and deletes keep the earlier values

    func testAnEditKeepsEveryEarlierVersion() throws {
        let store = try openPhone()
        let id = UUID()
        let first = entry(soreness: .strong, notes: "first")
        let second = entry(at: monday + hour, style: .gi, classMinutes: 60, sparring: 0, effort: 5, notes: "second")
        let third = entry(effort: nil)
        try store.logBJJSession(id, first, nowMs: now)
        XCTAssertTrue(try store.editBJJSession(id, from: 1, to: second, nowMs: now + 1))
        XCTAssertTrue(try store.editBJJSession(id, from: 2, to: third, nowMs: now + 2))
        XCTAssertEqual(try store.bjjSessions(), [BJJSession(
            sessionID: id, current: BJJRevision(revision: 3, entry: third, savedAtMs: now + 2),
            earlier: [
                BJJRevision(revision: 1, entry: first, savedAtMs: now),
                BJJRevision(revision: 2, entry: second, savedAtMs: now + 1),
            ])])
        // The same values again are no edit, whichever version they were made from.
        XCTAssertFalse(try store.editBJJSession(id, from: 2, to: third, nowMs: now + 3))
        // Other values from an old version are refused.
        XCTAssertThrowsError(try store.editBJJSession(id, from: 2, to: entry(effort: 1), nowMs: now + 3))
        XCTAssertThrowsError(try store.editBJJSession(UUID(), from: 1, to: third, nowMs: now))
        XCTAssertEqual(try versions(store, id).count, 3)
    }

    func testADeletedSessionLeavesListsAndTotalsAndStaysOnRecord() throws {
        let store = try openPhone()
        let gone = UUID()
        let kept = UUID()
        try store.logBJJSession(gone, entry(), nowMs: now)
        try store.editBJJSession(gone, from: 1, to: entry(effort: 5), nowMs: now + 1)
        try store.logBJJSession(kept, entry(at: monday + hour, effort: 2), nowMs: now)
        XCTAssertEqual(BJJWeek.weeks(try store.bjjSessions(), calendar: utc).map(\.load), [525])
        let before = try versions(store, gone)

        XCTAssertTrue(try store.deleteBJJSession(gone, from: 2, nowMs: now + 2))
        XCTAssertFalse(try store.deleteBJJSession(gone, from: 2, nowMs: now + 3), "deleted once")
        XCTAssertEqual(try store.bjjSessions().map(\.sessionID), [kept])
        XCTAssertEqual(BJJWeek.weeks(try store.bjjSessions(), calendar: utc).map(\.load), [150])
        XCTAssertEqual(before.count, 2)
        XCTAssertEqual(try versions(store, gone), before)
        XCTAssertEqual(try store.rawCount("SELECT deleted_at_ms FROM bjj_session WHERE deleted_at_ms IS NOT NULL"), Int(now + 2))
        XCTAssertThrowsError(try store.editBJJSession(gone, from: 2, to: entry(effort: 9), nowMs: now + 4))
        XCTAssertThrowsError(try store.deleteBJJSession(UUID(), from: 1, nowMs: now))
    }

    func testADeleteAskedAboutAnOlderVersionChangesNothing() throws {
        let store = try openPhone()
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        try store.editBJJSession(id, from: 1, to: entry(effort: 5), nowMs: now + 1)
        let before = try store.bjjSessions()
        XCTAssertThrowsError(try store.deleteBJJSession(id, from: 1, nowMs: now + 2)) { error in
            XCTAssertEqual(error as? StoreError, StoreError.conflict("not the BJJ version asked about"))
        }
        XCTAssertEqual(try store.bjjSessions(), before)
        XCTAssertTrue(try store.deleteBJJSession(id, from: 2, nowMs: now + 3))
    }

    // MARK: J3 in the schema: plain SQL, past the Swift checks

    private func insertVersion(_ store: AppDatabase, _ id: UUID, _ revision: Int64, verb: String = "INSERT INTO") throws {
        try store.rawWrite(
            """
            \(verb) bjj_session_revision (session_id, revision, started_at_ms, style, class_minutes, sparring_minutes,
                effort, notes, saved_at_ms)
            VALUES (?, ?, 1, 'gi', 10, 0, 9, 'overwritten', 2)
            """, [id.uuidString, revision])
    }

    private func assertRefused(_ reason: String, line: UInt = #line, _ write: () throws -> Void) {
        XCTAssertThrowsError(try write(), reason, line: line) { error in
            XCTAssertEqual((error as? DatabaseError)?.message, reason, line: line)
        }
    }

    func testTheSchemaRefusesToLoseOrChangeAVersion() throws {
        let store = try openPhone()
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        try store.editBJJSession(id, from: 1, to: entry(effort: 5), nowMs: now)
        let before = try versions(store, id)
        assertRefused("a saved version never changes") { try store.rawWrite("UPDATE bjj_session_revision SET effort = 1") }
        assertRefused("a saved version stays on record") { try store.rawWrite("DELETE FROM bjj_session_revision") }
        assertRefused("a session stays on record") { try store.rawWrite("DELETE FROM bjj_session") }
        XCTAssertEqual(try versions(store, id), before)
    }

    /// SQLite runs no delete trigger for a row that REPLACE takes away.
    func testTheSchemaRefusesToReplaceAVersion() throws {
        let store = try openPhone()
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        try store.editBJJSession(id, from: 1, to: entry(effort: 5), nowMs: now)
        let before = try versions(store, id)
        for revision in [Int64(1), 2] {
            assertRefused("a version takes the next number") {
                try insertVersion(store, id, revision, verb: "INSERT OR REPLACE INTO")
            }
        }
        // Nor can a valid next version replace an old one by its rowid: there is none.
        XCTAssertThrowsError(try store.rawWrite(
            """
            INSERT OR REPLACE INTO bjj_session_revision (rowid, session_id, revision, started_at_ms, style, class_minutes,
                sparring_minutes, saved_at_ms)
            VALUES (1, ?, 3, 1, 'gi', 10, 0, 2)
            """, [id.uuidString]))
        XCTAssertEqual(try versions(store, id), before)
    }

    func testTheSchemaRefusesAVersionThatSkipsANumber() throws {
        let store = try openPhone()
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        assertRefused("a version takes the next number") { try insertVersion(store, id, 3) }
        try insertVersion(store, id, 2)
        XCTAssertEqual(try versions(store, id).map(\.revision), [1, 2], "the next number is taken")
    }

    func testTheSchemaRefusesAVersionOfADeletedOrUnknownSession() throws {
        let store = try openPhone()
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        try store.deleteBJJSession(id, from: 1, nowMs: now)
        assertRefused("a version needs a session that is not deleted") { try insertVersion(store, id, 2) }
        assertRefused("a version needs a session that is not deleted") { try insertVersion(store, UUID(), 1) }
        XCTAssertEqual(try versions(store, id).count, 1)
    }

    func testTheSchemaNeverBringsADeletedSessionBack() throws {
        let store = try openPhone()
        let gone = UUID()
        try store.logBJJSession(gone, entry(), nowMs: now)
        try store.deleteBJJSession(gone, from: 1, nowMs: now)
        assertRefused("a deleted session never changes") {
            try store.rawWrite("UPDATE bjj_session SET deleted_at_ms = NULL")
        }
        assertRefused("a session is added once") {
            try store.rawWrite(
                "INSERT OR REPLACE INTO bjj_session (session_id, deleted_at_ms) VALUES (?, NULL)", [gone.uuidString])
        }
        // Another session, renamed onto the deleted one.
        let other = UUID()
        try store.rawWrite("INSERT INTO bjj_session (session_id) VALUES (?)", [other.uuidString])
        assertRefused("a session keeps its ID") {
            try store.rawWrite(
                "UPDATE OR REPLACE bjj_session SET session_id = ? WHERE session_id = ?", [gone.uuidString, other.uuidString])
        }
        XCTAssertEqual(try store.bjjSessions(), [])
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM bjj_session WHERE deleted_at_ms IS NOT NULL"), 1)
    }

    // MARK: J4. Refused input

    func testInvalidInputIsRefusedWithItsReasonAndStoresNothing() throws {
        let store = try openPhone()
        let id = UUID()
        try store.logBJJSession(id, entry(), nowMs: now)
        let before = try store.bjjSessions()
        let refused: [(BJJEntry, BJJProblem)] = [
            (entry(classMinutes: 0, sparring: 0), .noMinutes),
            (entry(classMinutes: -1, sparring: 30), .negativeMinutes),
            (entry(classMinutes: 30, sparring: -1), .negativeMinutes),
            (entry(classMinutes: 200, sparring: 101), .tooManyMinutes),
            (entry(classMinutes: .max, sparring: .max), .tooManyMinutes),
            (entry(effort: 0), .effortOutOfRange),
            (entry(effort: 11), .effortOutOfRange),
            (entry(at: now + 1), .startInFuture),
        ]
        for (bad, problem) in refused {
            XCTAssertThrowsError(try store.logBJJSession(UUID(), bad, nowMs: now)) { error in
                XCTAssertEqual(error as? BJJProblem, problem)
            }
            XCTAssertThrowsError(try store.editBJJSession(id, from: 1, to: bad, nowMs: now)) { error in
                XCTAssertEqual(error as? BJJProblem, problem)
            }
        }
        XCTAssertEqual(try store.bjjSessions(), before)
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM bjj_session"), 1)
    }

    func testTheLimitsThemselvesAreAllowed() throws {
        let store = try openPhone()
        for (index, good) in [
            entry(classMinutes: 200, sparring: 100, effort: 10), entry(classMinutes: 0, sparring: 1, effort: 1), entry(at: now),
        ].enumerated() {
            XCTAssertTrue(try store.logBJJSession(UUID(), good, nowMs: now), "entry \(index)")
        }
        XCTAssertEqual(try store.bjjSessions().count, 3)
    }

    // MARK: BJJ per week

    func testBJJPerWeekAddsUpAndSaysWhatLacksEffort() throws {
        let store = try openPhone()
        for logged in [
            entry(), entry(at: monday + 48 * hour, classMinutes: 60, sparring: 0, effort: nil),
            entry(at: monday + 50 * hour, classMinutes: 0, sparring: 20, effort: 9),
            // Sunday 29 November, 23:59.
            entry(at: monday - minute, effort: nil),
        ] { try store.logBJJSession(UUID(), logged, nowMs: now) }
        let sessions = try store.bjjSessions()
        XCTAssertEqual(sessions.map(\.entry.startedAtMs), [monday + 50 * hour, monday + 48 * hour, monday, monday - minute])
        XCTAssertEqual(BJJWeek.weeks(sessions, calendar: utc), [
            BJJWeek(weekStartMs: monday, sessions: 3, minutes: 155, sparringMinutes: 50, load: 705, withoutEffort: 1),
            BJJWeek(
                weekStartMs: monday - 7 * 24 * hour, sessions: 1, minutes: 75, sparringMinutes: 30, load: nil,
                withoutEffort: 1),
        ])
        // Nine hours east, that Sunday evening is already Monday.
        var east = utc
        east.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        XCTAssertEqual(BJJWeek.weeks(sessions, calendar: east).map(\.sessions), [4])
        XCTAssertEqual(BJJWeek.weeks([], calendar: utc), [])
    }

    // MARK: J6. Notes and soreness stay in their table

    func testNotesAndSorenessReachNoOtherTableNoErrorAndNothingForTheWatch() throws {
        let store = try openPhone()
        try store.saveExercise(PlanSample.squat, nowMs: 10)
        try store.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.squat)]), nowMs: 11)
        let planState = try XCTUnwrap(try store.planState())
        let id = UUID()
        // `strong` is a word no other row of this store holds; the schema allows no made-up value.
        try store.logBJJSession(id, entry(soreness: .strong, notes: secret), nowMs: now)
        try store.editBJJSession(id, from: 1, to: entry(soreness: .strong, notes: secret + " again"), nowMs: now)
        try store.recordLaunch(build: "0.1.0 (11)", nowMs: now)

        XCTAssertEqual(try store.planState(), planState, "the state published to the watch is the same")
        XCTAssertEqual(try store.pendingOperations().count, 0)
        let transport = SilentTransport()
        let engine = LinkEngine(store: store, transport: transport)
        engine.flush()
        XCTAssertFalse(engine.hasPendingWork())
        XCTAssertEqual(transport.count, 0, "nothing is offered to the watch")

        for marker in [secret, BJJSoreness.strong.rawValue] {
            let holders = try store.dbQueue.read { db -> [String] in
                let tables = try String.fetchAll(db, sql: """
                    SELECT name FROM sqlite_master
                    WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                    """)
                return try tables.filter { table -> Bool in
                    try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"").contains { row -> Bool in
                        "\(row)".contains(marker)
                    }
                }
            }
            XCTAssertEqual(holders, ["bjj_session_revision"], marker)
        }

        let again = entry(effort: 12, soreness: .strong, notes: secret)
        let attempts: [() throws -> Void] = [
            { _ = try store.logBJJSession(UUID(), again, nowMs: self.now) },
            { _ = try store.logBJJSession(id, again, nowMs: self.now) },
            { _ = try store.editBJJSession(id, from: 1, to: again, nowMs: self.now) },
            { _ = try store.editBJJSession(id, from: 2, to: again, nowMs: self.now) },
            { _ = try store.editBJJSession(UUID(), from: 1, to: again, nowMs: self.now) },
            { _ = try store.deleteBJJSession(id, from: 1, nowMs: self.now) },
        ]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) { error in
                XCTAssertFalse("\(error)".contains(secret))
                XCTAssertFalse("\(error)".contains("strong"))
            }
        }
    }

    // MARK: J5. The v9 migration

    func testTheV9MigrationNeedsNoOtherTable() throws {
        let queue = try DatabaseQueue(path: path("alone"))
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v9-bjj-sessions") { db in try AppDatabase.createBJJSchema(db) }
        try migrator.migrate(queue)
        XCTAssertEqual(try queue.read { db -> Int? in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM bjj_session") }, 0)
    }

    /// A phone at v5 with a received workout, and one at v7 and v8 that also holds a run, are upgraded: every
    /// row is unchanged, and workouts and runs read the same, also after BJJ is logged, edited and deleted.
    func testTheV9MigrationAndBJJChangeNoWorkoutAndNoRun() throws {
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 10)
        for version in ["v5-watch-health-workout", "v8-health-runs"] {
            let source = try openPhone("source-\(version)")
            for operation in try workout.pending() { _ = try source.ingest(operation, nowMs: 2_000) }
            if version == "v8-health-runs" {
                let run = HealthRunSample(
                    healthUUID: UUID(), activity: .running, sourceName: "Runner", sourceBundle: "com.example.runner",
                    device: nil, startedAtMs: monday, endedAtMs: monday + 30 * minute, durationSeconds: 1_661,
                    distanceMeters: 5_012, averageHeartRate: 151, activeEnergyKilocalories: nil, isIndoor: nil)
                try source.recordHealthRunsConnected(nowMs: now)
                try source.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: now)
            }
            let queue = try DatabaseQueue(path: path("fixture-\(version)"))
            try AppDatabase.migrator.migrate(queue, upTo: version)
            let columnsByTable = try copyRows(from: path("source-\(version)"), into: queue)
            XCTAssertNil(columnsByTable["bjj_session"])
            let before = try dump(queue, columnsByTable)
            XCTAssertEqual(before["workout"]?.count, 1)
            XCTAssertEqual(before["health_run"]?.count, version == "v8-health-runs" ? 1 : nil)
            try queue.close()

            let migrated = try openPhone("fixture-\(version)")
            XCTAssertTrue(try migrated.launchSummary().appliedMigrations.contains("v9-bjj-sessions"))
            XCTAssertEqual(try migrated.bjjSessions(), [])
            let id = UUID()
            let steps: [() throws -> Void] = [
                {},
                { _ = try migrated.logBJJSession(id, self.entry(), nowMs: self.now) },
                { _ = try migrated.editBJJSession(id, from: 1, to: self.entry(effort: 3), nowMs: self.now) },
                { _ = try migrated.deleteBJJSession(id, from: 2, nowMs: self.now) },
            ]
            for (index, step) in steps.enumerated() {
                try step()
                XCTAssertEqual(try dump(migrated.dbQueue, columnsByTable), before, "\(version), step \(index)")
                XCTAssertEqual(try migrated.phoneStoreRead(), try source.phoneStoreRead(), "\(version), step \(index)")
                XCTAssertEqual(try migrated.healthRunsRead(), try source.healthRunsRead(), "\(version), step \(index)")
            }
        }
    }

    /// Fills the tables `queue` has now with the rows of the database at `source`. Returns each table
    /// with its columns: a later migration may add a column, never change these.
    private func copyRows(from source: String, into queue: DatabaseQueue) throws -> [String: String] {
        try queue.writeWithoutTransaction { db -> [String: String] in
            var columnsByTable: [String: String] = [:]
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [source])
            try db.inTransaction {
                for table in tables {
                    let columns = try Row.fetchAll(db, sql: "PRAGMA main.table_info(\"\(table)\")")
                        .map { column -> String in
                            let name: String = column["name"]
                            return "\"\(name)\""
                        }
                        .joined(separator: ", ")
                    columnsByTable[table] = columns
                    try db.execute(sql: "DELETE FROM main.\"\(table)\"")
                    try db.execute(sql: """
                        INSERT INTO main."\(table)" (\(columns)) SELECT \(columns) FROM source."\(table)" ORDER BY rowid
                        """)
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            return columnsByTable
        }
    }

    private func dump(_ queue: DatabaseQueue, _ columnsByTable: [String: String]) throws -> [String: [Row]] {
        try queue.read { db -> [String: [Row]] in
            var rows: [String: [Row]] = [:]
            for (table, columns) in columnsByTable {
                rows[table] = try Row.fetchAll(db, sql: "SELECT \(columns) FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }
}
