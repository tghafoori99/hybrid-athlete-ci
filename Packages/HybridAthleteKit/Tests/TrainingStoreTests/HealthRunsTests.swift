import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F4-01 and F4-02 host tests for the store: runs from Health, their anchor and the owner's answers,
/// which runs count, runs per week, and the v8 migration. Synthetic runs only; no HealthKit.
final class HealthRunsTests: XCTestCase {
    private var dir: URL!

    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private let apple = "com.apple.health.SYNTHETIC"
    private let other = "com.example.runner"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-runs-\(UUID().uuidString)")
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

    private func sample(
        _ id: UUID = UUID(), bundle: String? = nil, at startedAtMs: Int64, minutes: Int64 = 30, seconds: Double? = 1_661,
        distance: Double? = 5_012.4, heartRate: Double? = 151.6, energy: Double? = 402.2, indoor: Bool? = false,
        activity: HealthActivity = .running
    ) -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: activity, sourceName: bundle == other ? "Runner" : "Apple Watch",
            sourceBundle: bundle ?? apple, device: "Watch", startedAtMs: startedAtMs,
            endedAtMs: startedAtMs + minutes * minute, durationSeconds: seconds, distanceMeters: distance,
            averageHeartRate: heartRate, activeEnergyKilocalories: energy, isIndoor: indoor)
    }

    /// A stored run, for the pure functions.
    private func run(
        _ id: UUID = UUID(), bundle: String? = nil, from startedAtMs: Int64, to endedAtMs: Int64,
        duration: Int64? = 1_800_000, distance: Int64? = 5_000, heartRate: Int64? = 150, energy: Int64? = 400
    ) -> HealthRun {
        HealthRun(
            healthUUID: id, sourceName: "Source", sourceBundle: bundle ?? apple, device: nil, startedAtMs: startedAtMs,
            endedAtMs: endedAtMs, durationMs: duration, distanceMeters: distance, averageHeartRateBpm: heartRate,
            activeEnergyKcal: energy, isIndoor: nil)
    }

    private func page(_ added: [HealthRunSample] = [], deleted: [UUID] = [], anchor: String) -> HealthRunPage {
        HealthRunPage(added: added, deleted: deleted, anchor: Data(anchor.utf8))
    }

    private func anchor(_ store: AppDatabase) throws -> String? {
        try store.healthRunImportStatus().anchor.map { data -> String in String(decoding: data, as: UTF8.self) }
    }

    private func rows(_ store: AppDatabase) throws -> [Row] {
        try store.dbQueue.read { db -> [Row] in try Row.fetchAll(db, sql: "SELECT * FROM health_run ORDER BY health_uuid") }
    }

    private func ledger(_ store: AppDatabase) throws -> RunLedger {
        let read = try store.healthRunsRead()
        return RunLedger(runs: read.runs, decisions: read.decisions)
    }

    // MARK: Rows and measures

    func testARunIsStoredInWholeUnitsWithItsSourceAndAnchor() throws {
        let store = try openPhone()
        let id = UUID()
        XCTAssertEqual(
            try store.commitHealthRuns(page([sample(id, at: monday)], anchor: "a1"), nowMs: 10),
            HealthRunCommit(added: 1, removed: 0))
        XCTAssertEqual(try store.healthRunsRead().runs, [HealthRun(
            healthUUID: id, sourceName: "Apple Watch", sourceBundle: apple, device: "Watch", startedAtMs: monday,
            endedAtMs: monday + 30 * minute, durationMs: 1_661_000, distanceMeters: 5_012, averageHeartRateBpm: 152,
            activeEnergyKcal: 402, isIndoor: false)])
        XCTAssertEqual(try anchor(store), "a1")
    }

    func testAMissingMeasureIsNilAndNeverZero() throws {
        let store = try openPhone()
        try store.commitHealthRuns(page([
            sample(at: monday, seconds: nil, distance: nil, heartRate: nil, energy: nil, indoor: nil),
            sample(at: monday + hour, seconds: 0, distance: 0, heartRate: Double.nan, energy: -1),
        ], anchor: "a1"), nowMs: 10)
        let runs = try store.healthRunsRead().runs
        XCTAssertEqual(runs.count, 2)
        for run in runs {
            XCTAssertNil(run.durationMs)
            XCTAssertNil(run.distanceMeters)
            XCTAssertNil(run.averageHeartRateBpm)
            XCTAssertNil(run.activeEnergyKcal)
            XCTAssertNil(run.paceSecondsPerKm)
        }
        XCTAssertEqual(runs.map(\.isIndoor), [false, nil])
        XCTAssertThrowsError(try store.rawWrite("UPDATE health_run SET distance_m = 0"), "the schema refuses a zero too")
    }

    func testPaceNeedsBothDistanceAndTime() {
        // 27:41 over 5,012 m is 331.4 s per km.
        XCTAssertEqual(run(from: 0, to: 1, duration: 1_661_000, distance: 5_012).paceSecondsPerKm, 331)
        XCTAssertNil(run(from: 0, to: 1, duration: nil).paceSecondsPerKm)
        XCTAssertNil(run(from: 0, to: 1, distance: nil).paceSecondsPerKm)
    }

    // MARK: R1. The same history again

    func testTheSameHistoryAgainGivesTheSameRowsAndTotals() throws {
        let store = try openPhone()
        let history = [
            sample(at: monday), sample(at: monday + 24 * hour),
            sample(bundle: other, at: monday + 24 * hour + minute, distance: 5_100),
        ]
        try store.commitHealthRuns(page(history, anchor: "a1"), nowMs: 10)
        let before = try rows(store)
        let counted = try ledger(store).countedRuns
        XCTAssertEqual(before.count, 3)
        XCTAssertEqual(counted.count, 2)
        for (round, again) in [history, Array(history.reversed())].enumerated() {
            XCTAssertEqual(
                try store.commitHealthRuns(page(again, anchor: "a1"), nowMs: 1_000 + Int64(round)),
                HealthRunCommit(added: 0, removed: 0))
            XCTAssertEqual(try rows(store), before)
            XCTAssertEqual(try ledger(store).countedRuns, counted)
        }
    }

    func testAMeasureIsFilledInLaterAndNeverTakenAway() throws {
        let store = try openPhone()
        let id = UUID()
        try store.commitHealthRuns(page([sample(id, at: monday, heartRate: nil)], anchor: "a1"), nowMs: 10)
        try store.commitHealthRuns(page([sample(id, at: monday, heartRate: 140)], anchor: "a1"), nowMs: 20)
        XCTAssertEqual(try store.healthRunsRead().runs.first?.averageHeartRateBpm, 140)
        try store.commitHealthRuns(page([sample(id, at: monday, distance: nil, heartRate: nil)], anchor: "a1"), nowMs: 30)
        XCTAssertEqual(try store.healthRunsRead().runs.first?.averageHeartRateBpm, 140)
        XCTAssertEqual(try store.healthRunsRead().runs.first?.distanceMeters, 5_012)
    }

    // MARK: R2. The anchor and its rows

    func testAFailedWriteLeavesRowsAndAnchorAsTheyWere() throws {
        let fault = FaultSwitch(on: false)
        let store = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1) { _, operation in
            if operation == "commitHealthRuns", fault.isOn { throw StoreError.storage("injected failure") }
        }
        let first = UUID()
        try store.commitHealthRuns(page([sample(first, at: monday)], anchor: "a1"), nowMs: 10)
        let before = try rows(store)
        let next = page([sample(at: monday + hour)], deleted: [first], anchor: "a2")
        fault.set(true)
        XCTAssertThrowsError(try store.commitHealthRuns(next, nowMs: 20))
        XCTAssertEqual(try rows(store), before, "no new run and no deletion")
        XCTAssertEqual(try anchor(store), "a1", "and no anchor that would skip them")
        fault.set(false)
        XCTAssertEqual(try store.commitHealthRuns(next, nowMs: 30), HealthRunCommit(added: 1, removed: 1))
        XCTAssertEqual(try anchor(store), "a2")
    }

    /// The anchor's own update fails, after the page's addition and deletion were written: they go
    /// back too. With the anchor in a second transaction they would stay.
    func testAnAnchorThatCannotBeStoredTakesItsRowsBack() throws {
        let store = try openPhone()
        let first = UUID()
        try store.commitHealthRuns(page([sample(first, at: monday)], anchor: "a1"), nowMs: 10)
        let before = try rows(store)
        try store.rawWrite("""
            CREATE TRIGGER refuse_anchor BEFORE UPDATE OF anchor ON health_run_import
            BEGIN SELECT RAISE(ABORT, 'injected failure'); END
            """)
        let next = page([sample(at: monday + hour)], deleted: [first], anchor: "a2")
        XCTAssertThrowsError(try store.commitHealthRuns(next, nowMs: 20))
        XCTAssertEqual(try rows(store), before)
        XCTAssertEqual(try anchor(store), "a1")
        try store.rawWrite("DROP TRIGGER refuse_anchor")
        XCTAssertEqual(try store.commitHealthRuns(next, nowMs: 30), HealthRunCommit(added: 1, removed: 1))
        XCTAssertEqual(try anchor(store), "a2")
    }

    // MARK: R3. Removal

    func testOnlyADeletionRemovesARunAndAnEmptyAnswerMovesNothing() throws {
        let store = try openPhone()
        let first = UUID()
        let second = UUID()
        try store.commitHealthRuns(page([sample(first, at: monday), sample(second, at: monday + hour)], anchor: "a1"), nowMs: 10)
        let before = try rows(store)
        XCTAssertEqual(try store.commitHealthRuns(page(anchor: "a2"), nowMs: 20), HealthRunCommit(added: 0, removed: 0))
        XCTAssertEqual(try rows(store), before)
        XCTAssertEqual(try anchor(store), "a1", "an empty answer can mean no access: its anchor is not trusted")
        try store.commitHealthRuns(page(deleted: [UUID()], anchor: "a3"), nowMs: 30)
        XCTAssertEqual(try rows(store), before, "a deletion of something else")
        XCTAssertEqual(try anchor(store), "a1")
        XCTAssertEqual(try store.commitHealthRuns(page(deleted: [first], anchor: "a4"), nowMs: 40), HealthRunCommit(added: 0, removed: 1))
        XCTAssertEqual(try store.healthRunsRead().runs.map(\.healthUUID), [second])
        XCTAssertEqual(try anchor(store), "a4")
        // After a restore a run can be deleted before it was read again: only the link to its plan is here.
        try store.rawWrite("INSERT INTO health_run_plan VALUES (?, '', 0)", [first.uuidString])
        XCTAssertEqual(
            try store.commitHealthRuns(page(deleted: [first], anchor: "a5"), nowMs: 50),
            HealthRunCommit(added: 0, removed: 0), "no run went")
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM health_run_plan"), 0)
        XCTAssertEqual(try anchor(store), "a5")
    }

    // MARK: R6. Only runs

    func testAStrengthWorkoutIsNeverStoredAsARun() throws {
        let store = try openPhone()
        let running = UUID()
        XCTAssertEqual(
            try store.commitHealthRuns(page([
                sample(bundle: "com.example.gym", at: monday, distance: nil, activity: .other), sample(running, at: monday + hour),
            ], anchor: "a1"), nowMs: 10),
            HealthRunCommit(added: 1, removed: 0))
        XCTAssertEqual(try store.healthRunsRead().runs.map(\.healthUUID), [running])
    }

    func testOnlyThePhoneImportsRuns() throws {
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1)
        XCTAssertThrowsError(try watch.commitHealthRuns(page([sample(at: monday)], anchor: "a1"), nowMs: 10))
        XCTAssertThrowsError(try watch.recordHealthRunsConnected(nowMs: 10))
        XCTAssertThrowsError(try watch.recordHealthRunImport(nowMs: 10))
        XCTAssertThrowsError(try watch.settleRunPair(RunPair(UUID(), UUID()), as: .same, nowMs: 10))
        XCTAssertEqual(try watch.healthRunsRead().runs, [])
    }

    // MARK: R4. Possible duplicates

    func testTheOverlapRule() {
        let long = run(from: 0, to: 60 * minute)
        func pairs(_ second: HealthRun) -> Int { RunLedger(runs: [long, second], decisions: [:]).openPairCount }
        XCTAssertEqual(pairs(run(bundle: other, from: minute, to: 61 * minute)), 1, "two recordings of one run")
        XCTAssertEqual(pairs(run(bundle: other, from: 10 * minute, to: 20 * minute)), 1, "one inside the other")
        XCTAssertEqual(pairs(run(bundle: other, from: 45 * minute, to: 75 * minute)), 1, "exactly half of the shorter")
        XCTAssertEqual(pairs(run(bundle: other, from: 45 * minute + 1, to: 75 * minute + 1)), 0, "just under half")
        XCTAssertEqual(pairs(run(bundle: other, from: 60 * minute, to: 90 * minute)), 0, "one after the other")
        XCTAssertEqual(pairs(run(from: minute, to: 61 * minute)), 0, "the same source does not record a run twice")
    }

    func testAPossibleDuplicateIsKeptCountsOnceAndIsSettledByTheOwner() throws {
        let store = try openPhone()
        let watch = UUID()
        let copy = UUID()
        try store.commitHealthRuns(page([
            sample(copy, bundle: other, at: monday), sample(watch, at: monday + minute),
        ], anchor: "a1"), nowMs: 10)
        let pair = RunPair(copy, watch)

        var now = try ledger(store)
        XCTAssertEqual(now.runs.count, 2, "both are kept")
        XCTAssertEqual(now.countedRuns.map(\.healthUUID), [watch], "one counts: Apple's recording")
        XCTAssertEqual(now.matches(copy), [RunMatch(otherID: watch, state: .possible)])
        XCTAssertEqual(now.openPairCount, 1)

        try store.settleRunPair(pair, as: .separate, nowMs: 20)
        now = try ledger(store)
        XCTAssertEqual(now.countedRuns.count, 2)
        XCTAssertEqual(now.matches(watch), [RunMatch(otherID: copy, state: .separate)])
        XCTAssertEqual(now.openPairCount, 0)

        try store.settleRunPair(RunPair(watch, copy), as: .same, nowMs: 30)
        now = try ledger(store)
        XCTAssertEqual(now.runs.count, 2, "still both kept")
        XCTAssertEqual(now.countedRuns.map(\.healthUUID), [watch])
        XCTAssertEqual(now.matches(watch), [RunMatch(otherID: copy, state: .same)])
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM health_run_decision"), 1, "one answer per pair, however it is named")
        XCTAssertThrowsError(try store.settleRunPair(RunPair(watch, UUID()), as: .same, nowMs: 40), "not two stored runs")
    }

    func testTheOwnersAnswerSurvivesAReimport() throws {
        let store = try openPhone()
        let history = [sample(at: monday), sample(bundle: other, at: monday + minute)]
        let pair = RunPair(history[0].healthUUID, history[1].healthUUID)
        try store.commitHealthRuns(page(history, anchor: "a1"), nowMs: 10)
        try store.settleRunPair(pair, as: .separate, nowMs: 20)
        try store.commitHealthRuns(page(history, anchor: "b1"), nowMs: 30)
        XCTAssertEqual(try store.healthRunsRead().decisions, [pair: .separate])
        XCTAssertEqual(try ledger(store).countedRuns.count, 2)
        // Also when one of them was gone for a while.
        try store.commitHealthRuns(page(deleted: [history[1].healthUUID], anchor: "b2"), nowMs: 40)
        XCTAssertEqual(try ledger(store).matches(history[0].healthUUID), [])
        try store.commitHealthRuns(page(history, anchor: "b3"), nowMs: 50)
        XCTAssertEqual(try ledger(store).countedRuns.count, 2)
    }

    func testWhichRunCountsDoesNotDependOnTheOrder() {
        let end = monday + 30 * minute
        let noDistance = run(from: monday, to: end, distance: nil)
        let full = run(bundle: other, from: monday + minute, to: end)
        let appleRun = run(from: monday + 2 * minute, to: end, heartRate: nil)
        let third = run(bundle: "com.example.third", from: monday, to: end, energy: nil)
        func counted(_ runs: [HealthRun]) -> [UUID] { RunLedger(runs: runs, decisions: [:]).countedRuns.map(\.healthUUID) }
        for pair in [[noDistance, full], [full, noDistance]] { XCTAssertEqual(counted(pair), [full.healthUUID], "distance first") }
        for pair in [[appleRun, full], [full, appleRun]] { XCTAssertEqual(counted(pair), [appleRun.healthUUID], "then Apple's") }
        for pair in [[third, full], [full, third]] { XCTAssertEqual(counted(pair), [full.healthUUID], "then the fuller one") }
    }

    func testARunBetweenTwoOthersLeavesBothCounting() {
        // One long recording spans two runs that do not touch each other, whoever recorded which.
        for (short, long) in [(apple, other), (other, apple)] {
            let first = run(bundle: short, from: 0, to: 20 * minute)
            let second = run(bundle: short, from: 30 * minute, to: 50 * minute)
            let spanning = run(bundle: long, from: 0, to: 50 * minute)
            for runs in [[first, second, spanning], [spanning, second, first]] {
                let ledger = RunLedger(runs: runs, decisions: [:])
                XCTAssertEqual(Set(ledger.countedRuns.map(\.healthUUID)), [first.healthUUID, second.healthUUID])
                XCTAssertEqual(ledger.matches(spanning.healthUUID).count, 2)
                XCTAssertEqual(ledger.openPairCount, 2)
            }
        }
    }

    func testRecordingsJoinedBySameRunCountOnce() {
        // Two Apple recordings, which the rule never matches, and a third-party one that overlaps both.
        let a = run(from: 0, to: 30 * minute)
        let b = run(bundle: other, from: minute, to: 31 * minute)
        let c = run(from: 2 * minute, to: 32 * minute)
        let answers: [RunPair: RunPairDecision] = [
            RunPair(a.healthUUID, b.healthUUID): .same, RunPair(b.healthUUID, c.healthUUID): .same,
        ]
        for runs in [[a, b, c], [c, b, a], [b, c, a]] {
            let ledger = RunLedger(runs: runs, decisions: answers)
            XCTAssertEqual(ledger.runs.count, 3, "all three are kept")
            XCTAssertEqual(ledger.countedRuns.map(\.healthUUID), [a.healthUUID], "one run, joined through the other recording")
            XCTAssertEqual(ledger.openPairCount, 0)
            XCTAssertFalse(ledger.answersDisagree(b.healthUUID))
        }
    }

    func testAnswersThatContradictEachOtherCountOnceAndAreReported() {
        let a = run(from: 0, to: 30 * minute)
        let b = run(bundle: other, from: minute, to: 31 * minute)
        let c = run(bundle: "com.example.third", from: 2 * minute, to: 32 * minute)
        let apart = run(from: 48 * hour, to: 49 * hour)
        let ledger = RunLedger(runs: [a, b, c, apart], decisions: [
            RunPair(a.healthUUID, b.healthUUID): .same, RunPair(b.healthUUID, c.healthUUID): .same,
            RunPair(a.healthUUID, c.healthUUID): .separate,
        ])
        XCTAssertEqual(ledger.countedRuns.map(\.healthUUID), [a.healthUUID, apart.healthUUID])
        XCTAssertTrue(ledger.matches(a.healthUUID).contains(RunMatch(otherID: c.healthUUID, state: .conflicting)))
        XCTAssertEqual([a, b, c, apart].map { run -> Bool in ledger.answersDisagree(run.healthUUID) }, [true, true, true, false])
        XCTAssertEqual(ledger.openPairCount, 1)
    }

    func testAnAnswerAlsoSettlesTheOtherRecordingsOfTheSameRun() {
        let a = run(from: 0, to: 30 * minute)
        let b = run(bundle: other, from: minute, to: 31 * minute)
        let c = run(bundle: "com.example.third", from: 2 * minute, to: 32 * minute)
        let ab = RunPair(a.healthUUID, b.healthUUID)
        let apart = RunLedger(runs: [a, b, c], decisions: [ab: .same, RunPair(a.healthUUID, c.healthUUID): .separate])
        XCTAssertEqual(apart.countedRuns.map(\.healthUUID), [a.healthUUID, c.healthUUID], "A is B and not C, so B is not C")
        XCTAssertEqual(apart.openPairCount, 0)
        let joined = RunLedger(runs: [a, b, c], decisions: [ab: .same, RunPair(b.healthUUID, c.healthUUID): .same])
        XCTAssertEqual(joined.countedRuns.map(\.healthUUID), [a.healthUUID])
        XCTAssertEqual(joined.openPairCount, 0, "A and C need no question")
    }

    /// `count` runs of 30 minutes, one every 15, each sharing half with the next and nothing with the
    /// one after. The even ones are Apple's, so precedence alone would start with them.
    private func chain(_ count: Int) -> [HealthRun] {
        (1...count).map { number -> HealthRun in
            let start = Int64(number) * 15 * minute
            return run(bundle: number.isMultiple(of: 2) ? apple : other, from: start, to: start + 30 * minute)
        }
    }

    func testTheMostDistinctRunsCountAndALargeGroupStillNeverCountsTwice() {
        let five = chain(5)
        let expected = Set([five[0], five[2], five[4]].map(\.healthUUID))
        for runs in [five, Array(five.reversed())] {
            XCTAssertEqual(Set(RunLedger(runs: runs, decisions: [:]).countedRuns.map(\.healthUUID)), expected)
        }
        XCTAssertEqual(RunLedger(runs: chain(19), decisions: [:]).countedRuns.count, 10, "below the limit: the most")

        // Past the limit: the single pass, in order of precedence.
        let many = chain(RunLedger.exactGroupLimit + 1)
        let ledger = RunLedger(runs: many, decisions: [:])
        XCTAssertEqual(ledger.countedRuns.count, 10)
        for run in ledger.countedRuns {
            XCTAssertFalse(ledger.matches(run.healthUUID).contains { match -> Bool in ledger.counts(match.otherID) })
        }
        XCTAssertEqual(
            Set(RunLedger(runs: many.reversed(), decisions: [:]).countedRuns.map(\.healthUUID)),
            Set(ledger.countedRuns.map(\.healthUUID)))
    }

    // MARK: Runs per week

    func testRunsPerWeekCountEachRunOnceAndSayWhatIsMissing() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        let runs = [
            run(from: monday + 48 * hour, to: monday + 49 * hour, duration: 1_500_000, distance: nil, heartRate: nil),
            run(bundle: other, from: monday + minute, to: monday + 30 * minute, distance: 5_100),
            run(from: monday, to: monday + 30 * minute, duration: 1_800_000, distance: 5_000, energy: nil),
            // Sunday 29 November, 23:59.
            run(from: monday - minute, to: monday - 1, duration: nil, distance: nil, heartRate: nil, energy: nil),
        ]
        let ledger = RunLedger(runs: runs, decisions: [:])
        XCTAssertEqual(ledger.weeks(calendar: calendar), [
            RunWeek(
                weekStartMs: monday, count: 2, distanceMeters: 5_000, durationMs: 3_300_000, withoutDistance: 1,
                withoutDuration: 0, withoutHeartRate: 1, withoutEnergy: 1),
            RunWeek(
                weekStartMs: monday - 7 * 24 * hour, count: 1, distanceMeters: nil, durationMs: nil, withoutDistance: 1,
                withoutDuration: 1, withoutHeartRate: 1, withoutEnergy: 1),
        ])
        // Nine hours east, that Sunday evening is already Monday.
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        XCTAssertEqual(ledger.weeks(calendar: calendar).map(\.count), [3])
        XCTAssertEqual(RunLedger(runs: [], decisions: [:]).weeks(calendar: calendar), [])
    }

    // MARK: The v8 migration

    func testTheV8MigrationNeedsNoOtherTable() throws {
        let queue = try DatabaseQueue(path: path("alone"))
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v8-health-runs") { db in try AppDatabase.createHealthRunsSchema(db) }
        try migrator.migrate(queue)
        XCTAssertEqual(try queue.read { db -> Int? in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM health_run_import") }, 1)
    }

    /// A phone at v5 that holds a received workout is upgraded: every row of v1 to v5 is unchanged,
    /// and nothing is connected or imported.
    func testTheV8MigrationOfAV5PhoneChangesNoRow() throws {
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 10)
        let source = try openPhone("source")
        for operation in try workout.pending() { _ = try source.ingest(operation, nowMs: 2_000) }

        // The fixture: only v1 to v5, then every row the source holds in those tables.
        let queue = try DatabaseQueue(path: path("fixture"))
        try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
        // Each table with its v5 columns: a later migration may add a column, never change these.
        let columnsByTable = try queue.writeWithoutTransaction { db -> [String: String] in
            var columnsByTable: [String: String] = [:]
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [path("source")])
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
        XCTAssertNil(columnsByTable["health_run"])
        let dump = { (queue: any StoreAccess) throws -> [String: [Row]] in
            try queue.read { db -> [String: [Row]] in
                var rows: [String: [Row]] = [:]
                for (table, columns) in columnsByTable {
                    rows[table] = try Row.fetchAll(db, sql: "SELECT \(columns) FROM \"\(table)\" ORDER BY rowid")
                }
                return rows
            }
        }
        let before = try dump(queue)
        XCTAssertEqual(before["workout"]?.count, 1)
        XCTAssertEqual(before["operation_inbox"]?.count, 2)
        try queue.close()

        let migrated = try openPhone("fixture")
        XCTAssertTrue(try migrated.launchSummary().appliedMigrations.contains("v8-health-runs"))
        XCTAssertEqual(try dump(migrated.dbQueue), before, "every row of v1 to v5 is unchanged")
        XCTAssertEqual(migrated.identity, source.identity)
        XCTAssertEqual(try migrated.phoneStoreRead(), try source.phoneStoreRead())
        XCTAssertEqual(try migrated.healthRunsRead(), HealthRunsRead(
            runs: [], decisions: [:], status: HealthRunImportStatus(connectedAtMs: nil, anchor: nil, lastImportAtMs: nil)))
        try migrated.commitHealthRuns(page([sample(at: monday)], anchor: "a1"), nowMs: 10)
        XCTAssertEqual(try migrated.phoneStoreRead(), try source.phoneStoreRead(), "an import changes no workout")
    }
}
