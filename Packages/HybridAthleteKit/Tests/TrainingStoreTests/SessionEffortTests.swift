import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F4-04 host tests for the store: the effort of workouts and runs, one effort per run, and the v10
/// migration. Synthetic sessions only.
final class SessionEffortTests: XCTestCase {
    private var dir: URL!

    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private var now: Int64 { monday + 72 * hour }
    private let apple = "com.apple.health.SYNTHETIC"
    private let other = "com.example.runner"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-effort-\(UUID().uuidString)")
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

    /// Two workouts in `phone`, one set each: a finished one and one still open.
    private func addWorkouts(to phone: AppDatabase, watch name: String = "watch") throws -> (finished: UUID, open: UUID) {
        let watch = try AppDatabase(path: path(name), role: .watch, nowMs: 1)
        let finished = try WatchWorkout.start(watch, nowMs: monday)
        try finished.confirm(0, reps: 10, nowMs: monday + minute)
        _ = try watch.finishWorkout(token: UUID(), workoutID: finished.workoutID, nowMs: monday + 50 * minute)
        let open = WatchWorkout(store: watch, plan: finished.plan, started: try watch.startWorkout(
            token: UUID(), plannedSessionID: finished.plan.plannedSessionID, nowMs: monday + hour))
        try open.confirm(0, reps: 8, nowMs: monday + 61 * minute)
        for operation in try open.pending() {
            XCTAssertEqual(try phone.ingest(operation, nowMs: now).disposition, .applied)
        }
        return (finished: finished.workoutID, open: open.workoutID)
    }

    private func sample(_ id: UUID, _ bundle: String, from start: Int64, minutes: Int64) -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Source", sourceBundle: bundle, device: nil,
            startedAtMs: start, endedAtMs: start + minutes * minute, durationSeconds: Double(minutes * 60),
            distanceMeters: 5_000, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
    }

    private func importRuns(_ phone: AppDatabase, _ added: [HealthRunSample], deleted: [UUID] = []) throws {
        try phone.commitHealthRuns(HealthRunPage(added: added, deleted: deleted, anchor: Data([1])), nowMs: now)
    }

    private func runEfforts(_ phone: AppDatabase) throws -> RunEfforts {
        let read = try phone.healthRunsRead()
        return RunEfforts(
            ledger: RunLedger(runs: read.runs, decisions: read.decisions), decisions: read.decisions,
            answers: try phone.sessionEfforts().recordings)
    }

    /// As the run's screen does it: for every recording of the run.
    private func rate(_ phone: AppDatabase, _ runID: UUID, _ effort: Int64?) throws {
        let recordings = try XCTUnwrap(try runEfforts(phone).recordings(runID))
        try phone.rateRun(runID, recordings: recordings, effort: effort, nowMs: now)
    }

    private func efforts(_ phone: AppDatabase, _ ids: [UUID]) throws -> [Int64?] {
        let resolved = try runEfforts(phone)
        return ids.map { id -> Int64? in resolved.effort(id) }
    }

    // MARK: A workout

    func testAWorkoutsEffortIsStoredChangedAndClearedAndSurvivesReopening() throws {
        var finished = UUID()
        do {
            let phone = try openPhone()
            finished = try addWorkouts(to: phone).finished
            XCTAssertEqual(try phone.sessionEfforts(), SessionEfforts())
            try phone.rateWorkout(finished, effort: 7, nowMs: now)
            XCTAssertEqual(try phone.sessionEfforts().workouts[finished]?.effort, 7)
            try phone.rateWorkout(finished, effort: 5, nowMs: now - hour)
        }
        let phone = try openPhone()
        XCTAssertEqual(
            try phone.sessionEfforts(),
            SessionEfforts(workouts: [finished: EffortAnswer(number: 2, ratedID: finished, effort: 5)]),
            "the last answer stands, whatever the clock said")
        try phone.rateWorkout(finished, effort: nil, nowMs: now)
        XCTAssertEqual(
            try phone.sessionEfforts().workouts, [finished: EffortAnswer(number: 3, ratedID: finished, effort: nil)])
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_effort"), 3, "every answer is kept")
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_effort WHERE effort IS NULL"), 1, "never 0")
    }

    func testWhatCannotBeRatedIsRefusedAndStoresNothing() throws {
        let phone = try openPhone()
        let workouts = try addWorkouts(to: phone)
        let run = UUID()
        try importRuns(phone, [sample(run, apple, from: monday, minutes: 30)])
        XCTAssertThrowsError(try phone.rateWorkout(workouts.open, effort: 5, nowMs: now), "still open")
        XCTAssertThrowsError(try phone.rateWorkout(UUID(), effort: 5, nowMs: now))
        XCTAssertThrowsError(try phone.rateRun(UUID(), recordings: [run], effort: 5, nowMs: now))
        for effort in [Int64(0), 11, -1] {
            XCTAssertThrowsError(try phone.rateWorkout(workouts.finished, effort: effort, nowMs: now))
            XCTAssertThrowsError(try phone.rateRun(run, recordings: [run], effort: effort, nowMs: now))
        }
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_effort"), 0)
        for effort in [Int64(1), 10] { try phone.rateWorkout(workouts.finished, effort: effort, nowMs: now) }

        let watch = try AppDatabase(path: path("other-watch"), role: .watch, nowMs: 1)
        let onWatch = try WatchWorkout.start(watch)
        _ = try watch.finishWorkout(token: UUID(), workoutID: onWatch.workoutID, nowMs: 2_000)
        XCTAssertThrowsError(try watch.rateWorkout(onWatch.workoutID, effort: 5, nowMs: now), "phone only")
    }

    func testAFailedWriteLeavesTheEffortAsItWas() throws {
        let fault = FaultSwitch(on: false)
        let phone = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1) { _, operation in
            if operation == "rateWorkout" || operation == "rateRun", fault.isOn {
                throw StoreError.storage("injected failure")
            }
        }
        let finished = try addWorkouts(to: phone).finished
        let run = UUID()
        try importRuns(phone, [sample(run, apple, from: monday, minutes: 30)])
        try phone.rateWorkout(finished, effort: 7, nowMs: now)
        let before = try phone.sessionEfforts()
        fault.set(true)
        XCTAssertThrowsError(try phone.rateWorkout(finished, effort: 5, nowMs: now))
        XCTAssertThrowsError(try phone.rateRun(run, recordings: [run], effort: 5, nowMs: now))
        XCTAssertEqual(try phone.sessionEfforts(), before)
    }

    func testTheSchemaRefusesToChangeLoseOrReplaceAnAnswer() throws {
        let phone = try openPhone()
        let finished = try addWorkouts(to: phone).finished
        try phone.rateWorkout(finished, effort: 7, nowMs: now)
        let insert = """
            INTO session_effort (answer, sport, session_id, rated_id, effort, answered_at_ms) VALUES (?, ?, ?, ?, ?, 1)
            """
        func refused(_ reason: String?, _ sql: String, _ arguments: StatementArguments = StatementArguments()) {
            XCTAssertThrowsError(try phone.rawWrite(sql, arguments), sql) { error in
                if let reason { XCTAssertEqual((error as? DatabaseError)?.message, reason) }
            }
        }
        let id = finished.uuidString
        refused("an answer never changes", "UPDATE session_effort SET effort = 1")
        refused("an answer stays on record", "DELETE FROM session_effort")
        refused("an answer is added once", "INSERT OR REPLACE " + insert, [1, "gym", id, id, 1])
        refused(nil, "INSERT " + insert, [2, "gym", id, id, 0])
        refused(nil, "INSERT " + insert, [2, "bjj", id, id, 5])
        refused(nil, "INSERT " + insert, [2, "gym", id, UUID().uuidString, 5])
        XCTAssertEqual(try phone.sessionEfforts().workouts[finished]?.effort, 7)

        // Rows with one number are one answer: the same sport, rated recording, effort and time.
        let one = UUID().uuidString
        let two = UUID().uuidString
        let three = UUID().uuidString
        try phone.rawWrite("INSERT " + insert, [2, "run", one, one, 7])
        try phone.rawWrite("INSERT " + insert, [2, "run", two, one, 7])
        try phone.rawWrite("INSERT " + insert, [3, "run", one, one, nil])
        try phone.rawWrite("INSERT " + insert, [3, "run", two, one, nil])
        let reason = "an answer says one thing"
        refused(reason, "INSERT " + insert, [2, "run", three, one, 3])
        refused(reason, "INSERT " + insert, [2, "run", three, one, nil])
        refused(reason, "INSERT " + insert, [3, "run", three, one, 7])
        refused(reason, "INSERT " + insert, [2, "run", three, three, 7])
        refused(reason, "INSERT " + insert, [2, "gym", three, three, 7])
        refused(reason, """
            INSERT INTO session_effort (answer, sport, session_id, rated_id, effort, answered_at_ms)
            VALUES (2, 'run', ?, ?, 7, 2)
            """, [three, one])
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_effort"), 5)
    }

    // MARK: P3. One effort per run

    /// The same run, recorded twice.
    private func twoRecordings(_ phone: AppDatabase) throws -> (UUID, UUID) {
        let one = UUID()
        let two = UUID()
        try importRuns(phone, [
            sample(one, apple, from: monday, minutes: 30), sample(two, other, from: monday + minute, minutes: 30),
        ])
        return (one, two)
    }

    func testARunHasOneEffortWhicheverRecordingIsRated() throws {
        let phone = try openPhone()
        let (one, two) = try twoRecordings(phone)
        XCTAssertEqual(try efforts(phone, [one, two]), [nil, nil])
        // Not answered yet whether they are the same: they count once.
        try rate(phone, two, 7)
        XCTAssertEqual(try efforts(phone, [one, two]), [7, 7])
        try phone.settleRunPair(RunPair(one, two), as: .same, nowMs: now)
        XCTAssertEqual(try efforts(phone, [one, two]), [7, 7])
        try rate(phone, one, 5)
        XCTAssertEqual(try efforts(phone, [one, two]), [5, 5])
        try rate(phone, two, nil)
        XCTAssertEqual(try efforts(phone, [one, two]), [nil, nil], "cleared for the run, not for a recording")
    }

    func testWhenARunBecomesTwoItsEffortStaysWithTheRecordingItWasGivenOn() throws {
        let phone = try openPhone()
        let (one, two) = try twoRecordings(phone)
        let pair = RunPair(one, two)
        try rate(phone, two, 7)
        try phone.settleRunPair(pair, as: .separate, nowMs: now)
        XCTAssertEqual(try efforts(phone, [one, two]), [nil, 7], "one answer, one run")
        // Another answer about one of them never brings the first one back on the other.
        try rate(phone, two, 6)
        XCTAssertEqual(try efforts(phone, [one, two]), [nil, 6])
        try rate(phone, one, 7)
        XCTAssertEqual(try efforts(phone, [one, two]), [7, 6])
        try phone.settleRunPair(pair, as: .same, nowMs: now)
        XCTAssertEqual(try efforts(phone, [one, two]), [7, 7], "two become one: the newest answer")
        try phone.settleRunPair(pair, as: .separate, nowMs: now)
        XCTAssertEqual(try efforts(phone, [one, two]), [7, 6])
    }

    func testARunKeepsItsEffortWhenOneOfItsRecordingsIsDeletedOrAdded() throws {
        let phone = try openPhone()
        let (one, two) = try twoRecordings(phone)
        try rate(phone, two, 7)
        try importRuns(phone, [], deleted: [two])
        XCTAssertEqual(try efforts(phone, [one, two]), [7, nil], "the rated recording is gone, the run is not")
        let three = UUID()
        try importRuns(phone, [sample(three, "com.example.third", from: monday, minutes: 29)])
        XCTAssertEqual(try efforts(phone, [one, three]), [7, 7])
    }

    func testAnEffortNeverMovesToARunTheOwnerSaidWasAnotherOne() throws {
        let phone = try openPhone()
        let (one, two) = try twoRecordings(phone)
        try rate(phone, two, 7)
        try phone.settleRunPair(RunPair(one, two), as: .separate, nowMs: now)
        try importRuns(phone, [], deleted: [two])
        XCTAssertEqual(try efforts(phone, [one]), [nil])
    }

    func testARecordingAcrossTwoRunsHasNoEffortOfItsOwnUntilTheOwnerAnswers() throws {
        let phone = try openPhone()
        let first = UUID()
        let second = UUID()
        let long = UUID()
        try importRuns(phone, [sample(long, apple, from: monday, minutes: 60)])
        try rate(phone, long, 9)
        XCTAssertEqual(try efforts(phone, [long]), [9])
        try importRuns(phone, [
            sample(first, other, from: monday, minutes: 25), sample(second, other, from: monday + 30 * minute, minutes: 25),
        ])
        XCTAssertNil(try runEfforts(phone).recordings(long))
        XCTAssertEqual(try efforts(phone, [long, first, second]), [nil, nil, nil], "neither of the two was rated")
        try phone.settleRunPair(RunPair(long, first), as: .same, nowMs: now)
        XCTAssertEqual(try runEfforts(phone).recordings(first), [long, first, second], "the second may still be it too")
        try phone.settleRunPair(RunPair(long, second), as: .separate, nowMs: now)
        XCTAssertEqual(try runEfforts(phone).recordings(first), [long, first])
        XCTAssertEqual(try efforts(phone, [long, first, second]), [9, 9, nil])
    }

    // MARK: Fix round 1. An effort follows the recording it was given on

    private func three(_ phone: AppDatabase) throws -> (UUID, UUID, UUID) {
        let ids = (UUID(), UUID(), UUID())
        try importRuns(phone, [
            sample(ids.0, apple, from: monday, minutes: 60), sample(ids.1, other, from: monday, minutes: 58),
            sample(ids.2, "com.example.third", from: monday, minutes: 56),
        ])
        return ids
    }

    /// Codex finding 3, the first sequence.
    func testAConfirmedRunKeepsItsEffortWhenTheRatedRecordingIsDeleted() throws {
        let phone = try openPhone()
        let one = UUID()
        let two = UUID()
        try importRuns(phone, [sample(one, apple, from: monday, minutes: 30)])
        try rate(phone, one, 7)
        try importRuns(phone, [sample(two, other, from: monday, minutes: 30)])
        try phone.settleRunPair(RunPair(one, two), as: .same, nowMs: now)
        XCTAssertEqual(try efforts(phone, [one, two]), [7, 7])
        try importRuns(phone, [], deleted: [one])
        XCTAssertEqual(try efforts(phone, [two]), [7])
    }

    /// Codex finding 3, the second sequence: also when the owner never said they were the same run.
    func testAClearedEffortNeverComesBackWithADeletedRecording() throws {
        for isConfirmed in [false, true] {
            let phone = try openPhone("phone \(isConfirmed)")
            let one = UUID()
            let two = UUID()
            let samples = [sample(one, apple, from: monday, minutes: 30), sample(two, other, from: monday, minutes: 30)]
            try importRuns(phone, samples)
            if isConfirmed { try phone.settleRunPair(RunPair(one, two), as: .same, nowMs: now) }
            try rate(phone, one, 7)
            try importRuns(phone, [], deleted: [one])
            XCTAssertEqual(try efforts(phone, [two]), [7])
            try rate(phone, two, nil)
            XCTAssertEqual(try efforts(phone, [two]), [nil])
            try importRuns(phone, [samples[0]])
            XCTAssertEqual(try efforts(phone, [one, two]), [nil, nil])
            try importRuns(phone, [], deleted: [two])
            XCTAssertEqual(try efforts(phone, [one]), [nil], "confirmed: \(isConfirmed)")
        }
    }

    /// Codex finding 4: which of two runs an effort belongs to is the owner's answer, never a UUID's.
    func testAnEffortOnARecordingThatMayBeEitherRunCountsForNeither() throws {
        let phone = try openPhone()
        let (rated, one, two) = try three(phone)
        XCTAssertEqual(try runEfforts(phone).recordings(rated), [rated, one, two])
        try rate(phone, rated, 7)
        XCTAssertEqual(try efforts(phone, [rated, one, two]), [7, 7, 7])
        try phone.settleRunPair(RunPair(one, two), as: .separate, nowMs: now)
        XCTAssertNil(try runEfforts(phone).recordings(rated))
        XCTAssertEqual(try efforts(phone, [rated, one, two]), [nil, nil, nil])
        // Deleted before the owner answered: two runs are left, and it was given on neither.
        try importRuns(phone, [], deleted: [rated])
        XCTAssertEqual(try efforts(phone, [one, two]), [nil, nil])
        try importRuns(phone, [sample(rated, apple, from: monday, minutes: 60)])
        try phone.settleRunPair(RunPair(rated, two), as: .same, nowMs: now)
        XCTAssertEqual(try efforts(phone, [rated, one, two]), [7, nil, 7])
    }

    /// Codex finding 4: `Two runs` holds for every recording joined with the one it was said about.
    func testADeletedRecordingsEffortNeverReachesASeparatedRunThroughAThirdRecording() throws {
        let phone = try openPhone()
        let (rated, one, two) = try three(phone)
        try rate(phone, rated, 7)
        try phone.settleRunPair(RunPair(rated, one), as: .separate, nowMs: now)
        try phone.settleRunPair(RunPair(one, two), as: .same, nowMs: now)
        XCTAssertEqual(try efforts(phone, [rated, one, two]), [7, nil, nil])
        try importRuns(phone, [], deleted: [rated])
        XCTAssertEqual(try efforts(phone, [one, two]), [nil, nil])
    }

    /// The rated recording is gone, and one of the two that speak for it may now be either of two runs.
    func testADeletedRecordingsEffortWaitsWhileOneThatSpeaksForItIsUnclear() throws {
        let phone = try openPhone()
        let rated = UUID()
        let short = UUID()
        let long = UUID()
        let next = UUID()
        try importRuns(phone, [
            sample(rated, apple, from: monday, minutes: 60), sample(short, other, from: monday, minutes: 25),
            sample(long, "com.example.third", from: monday, minutes: 60),
        ])
        try rate(phone, rated, 7)
        try importRuns(phone, [], deleted: [rated])
        XCTAssertEqual(try efforts(phone, [short, long]), [7, 7], "one run is left")
        try importRuns(phone, [sample(next, other, from: monday + 30 * minute, minutes: 25)])
        XCTAssertEqual(try efforts(phone, [short, long, next]), [nil, nil, nil])
        try phone.settleRunPair(RunPair(short, long), as: .same, nowMs: now)
        try phone.settleRunPair(RunPair(next, long), as: .separate, nowMs: now)
        XCTAssertEqual(try efforts(phone, [short, long, next]), [7, 7, nil])
    }

    /// Codex finding 8: an import stored other recordings after the screen was drawn.
    func testAnEffortForARunThatChangedSinceIsRefusedAndStoresNothing() throws {
        let phone = try openPhone()
        let long = UUID()
        try importRuns(phone, [sample(long, apple, from: monday, minutes: 60)])
        let shown = try XCTUnwrap(try runEfforts(phone).recordings(long))
        func assertRefused(_ message: String) {
            XCTAssertThrowsError(try phone.rateRun(long, recordings: shown, effort: 7, nowMs: now), message) { error in
                XCTAssertEqual(error as? StoreError, .conflict("the run changed"))
            }
        }
        let twin = UUID()
        try importRuns(phone, [sample(twin, other, from: monday, minutes: 60)])
        assertRefused("another recording of it")
        try importRuns(phone, [
            sample(UUID(), "com.example.third", from: monday, minutes: 25),
            sample(UUID(), "com.example.third", from: monday + 30 * minute, minutes: 25),
        ], deleted: [twin])
        assertRefused("it may be either of two runs")
        try importRuns(phone, [], deleted: [long])
        assertRefused("it is gone")
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_effort"), 0)
    }

    // MARK: P7. Effort stays in its table

    func testEffortReachesNoOtherTableNoErrorAndNothingForTheWatch() throws {
        let phone = try openPhone()
        try phone.saveExercise(PlanSample.squat, nowMs: 10)
        try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.squat)]), nowMs: 11)
        let finished = try addWorkouts(to: phone).finished
        let run = UUID()
        try importRuns(phone, [sample(run, apple, from: monday, minutes: 30)])
        let planState = try phone.planState()
        var before = try dumpAll(phone)
        XCTAssertEqual(before.removeValue(forKey: "session_effort")?.count, 0)
        try phone.rateWorkout(finished, effort: 7, nowMs: now)
        try rate(phone, run, 8)
        var after = try dumpAll(phone)
        XCTAssertEqual(after.removeValue(forKey: "session_effort")?.count, 2)
        XCTAssertEqual(after, before)
        XCTAssertEqual(try phone.planState(), planState, "the state published to the watch is the same")
        XCTAssertEqual(try phone.pendingOperations(), [])
        let attempts: [() throws -> Void] = [
            { try phone.rateWorkout(finished, effort: 4_711, nowMs: self.now) },
            { try phone.rateRun(run, recordings: [run], effort: 4_711, nowMs: self.now) },
            { try phone.rateWorkout(UUID(), effort: 4_711, nowMs: self.now) },
        ]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) { error in XCTAssertFalse("\(error)".contains("4711")) }
        }
    }

    // MARK: P7. The v10 migration

    private func migrateToV10Alone(_ queue: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v10-session-effort") { db in try AppDatabase.createSessionEffortSchema(db) }
        try migrator.migrate(queue)
    }

    func testTheV10MigrationNeedsNoOtherTable() throws {
        let queue = try DatabaseQueue(path: path("alone"))
        try migrateToV10Alone(queue)
        XCTAssertEqual(try queue.read { db -> Int? in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM session_effort") }, 0)
    }

    /// A phone at v5 with two received workouts goes through v7 to v10, or had v10 before v7 to v9; and one at
    /// v9 also holds a run and a BJJ session. Every row stays as it was, and workouts, runs and BJJ read the
    /// same, also after each change of an effort.
    func testTheV10MigrationAndEffortsChangeNoWorkoutNoRunAndNoBJJ() throws {
        for (version, effortFirst) in [
            ("v5-watch-health-workout", false), ("v5-watch-health-workout", true), ("v9-bjj-sessions", false),
        ] {
            let name = "\(version) \(effortFirst)"
            let source = try openPhone("source \(name)")
            let finished = try addWorkouts(to: source, watch: "watch \(name)").finished
            let run = UUID()
            let hasRuns = version == "v9-bjj-sessions"
            if hasRuns {
                try importRuns(source, [sample(run, apple, from: monday, minutes: 30)])
                try source.logBJJSession(UUID(), BJJEntry(
                    startedAtMs: monday, style: .gi, classMinutes: 45, sparringMinutes: 30, effort: 6), nowMs: now)
            }
            let queue = try DatabaseQueue(path: path("fixture \(name)"))
            try AppDatabase.migrator.migrate(queue, upTo: version)
            let columns = try copyRows(from: path("source \(name)"), into: queue)
            XCTAssertNil(columns["session_effort"])
            let before = try rows(queue, columns)
            XCTAssertEqual(before["workout"]?.count, 2, name)
            XCTAssertEqual(before["health_run"]?.count, hasRuns ? 1 : nil, name)
            XCTAssertEqual(before["bjj_session_revision"]?.count, hasRuns ? 1 : nil, name)
            if effortFirst { try migrateToV10Alone(queue) }
            try queue.close()

            let migrated = try openPhone("fixture \(name)")
            XCTAssertEqual(
                try migrated.launchSummary().appliedMigrations.suffix(11),
                ["v7-plan-library", "v8-health-runs", "v9-bjj-sessions", "v10-session-effort", "v11-training-block", "v12-workout-changes", "v13-recovery", "v14-planned-runs", "v15-adapting-plan", "v16-block-review", "v17-typical-effort"], name)
            XCTAssertEqual(try migrated.sessionEfforts(), SessionEfforts(), name)
            var steps: [() throws -> Void] = [{}]
            let answers: [Int64?] = [7, 5, nil]
            for effort in answers {
                steps.append { try migrated.rateWorkout(finished, effort: effort, nowMs: self.now) }
                if hasRuns { steps.append { try self.rate(migrated, run, effort) } }
            }
            for (index, step) in steps.enumerated() {
                try step()
                XCTAssertEqual(try rows(migrated.dbQueue, columns), before, "\(name), step \(index)")
                XCTAssertEqual(try migrated.phoneStoreRead(), try source.phoneStoreRead(), "\(name), step \(index)")
                XCTAssertEqual(try migrated.healthRunsRead(), try source.healthRunsRead(), "\(name), step \(index)")
                XCTAssertEqual(try migrated.bjjSessions(), try source.bjjSessions(), "\(name), step \(index)")
            }
            XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM session_effort"), hasRuns ? 6 : 3, name)
        }
    }

    /// Fills the tables `queue` has now with the rows of the database at `source`. Returns each table with
    /// its columns: a later migration may add a column, never change these.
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

    private func rows(_ queue: any StoreAccess, _ columnsByTable: [String: String]) throws -> [String: [Row]] {
        try queue.read { db -> [String: [Row]] in
            var rows: [String: [Row]] = [:]
            for (table, columns) in columnsByTable {
                rows[table] = try Row.fetchAll(db, sql: "SELECT \(columns) FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }
}
