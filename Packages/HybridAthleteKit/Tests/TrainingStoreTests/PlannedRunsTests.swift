import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F4-05 host tests: which runs the Workout app should hold, what to change there, and what a run does that
/// Apple links to a plan.
final class PlannedRunsTests: XCTestCase {
    private let monday = BlockSample.monday

    private func version(_ plan: BlockPlan, _ number: Int64, from day: Int, atMs: Int64) -> BlockVersion {
        BlockVersion(
            id: UUID(), number: number, effectiveDay: plan.startDay.adding(day), name: plan.name, goal: plan.goal,
            gymLimits: plan.gymLimits, efforts: Array(plan.efforts.dropFirst(day / 7)), days: Array(plan.days.dropFirst(day)),
            approvedAtMs: atMs)
    }

    /// Version 1 of `plan`, approved at noon on the first day, and the versions after it.
    private func block(_ plan: BlockPlan, _ more: [BlockVersion] = [], first: BlockVersion? = nil) -> TrainingBlock {
        TrainingBlock(
            id: UUID(), startDay: plan.startDay, weekCount: plan.weekCount,
            versions: [first ?? version(plan, 1, from: 0, atMs: BlockSample.noon(0))] + more, end: nil)
    }

    private func results(_ block: TrainingBlock, _ records: [BlockRecord], today: Int) -> [BlockDayResult] {
        BlockResults.days(block, records: records, today: monday.adding(today), timeZone: BlockSample.utc)
    }

    /// The plan ID of the only session on `day`, as the first version that has the day gives it.
    private func planID(_ version: BlockVersion, day: Int) -> UUID {
        PlannedRun.planID(versionID: version.id, day: monday.adding(day), place: 0)
    }

    private func run(_ day: Int, plan: UUID? = nil, readOn readDay: Int? = nil) -> BlockRecord {
        let link = plan.map { id -> RunPlanLink in RunPlanLink(planID: id, readAtMs: BlockSample.noon(readDay ?? day) + 1) }
        return BlockRecord(id: UUID(), sport: .running, startedAtMs: BlockSample.noon(day), plan: link)
    }

    /// The days of which the one session is done.
    private func done(_ days: [BlockDayResult]) -> [Int] {
        days.filter { day -> Bool in day.sessions.contains { item -> Bool in item.state == .done } }
            .map { day -> Int in day.day.days(since: monday) }
    }

    // MARK: P2. The plan ID

    func testAPlanIDIsFixedByVersionDayAndPlace() throws {
        let versionID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))
        // 20787 * 2 is A266 in hexadecimal.
        XCTAssertEqual(
            PlannedRun.planID(versionID: versionID, day: monday, place: 0).uuidString, "00000000-0000-4000-8000-00000000A266")
        XCTAssertEqual(
            PlannedRun.planID(versionID: versionID, day: monday, place: 1).uuidString, "00000000-0000-4000-8000-00000000A267")
        let plan = BlockSample.plan([1: [BlockSample.easy(), BlockSample.easy()], 3: [BlockSample.bjj(), BlockSample.long()]])
        let block = self.block(plan)
        let sessions = results(block, [], today: 0).flatMap(\.sessions)
        let ids = sessions.compactMap(\.planID)
        XCTAssertEqual(sessions.count, 16)
        XCTAssertEqual(Set(ids).count, 12, "each run its own, BJJ none")
        XCTAssertEqual(results(block, [], today: 9).flatMap(\.sessions).compactMap(\.planID), ids)
        XCTAssertTrue(Set(ids).isDisjoint(with: results(self.block(plan), [], today: 0).flatMap(\.sessions).compactMap(\.planID)))
    }

    // MARK: P2, P3. What to change

    func testOnlyTheDifferenceIsChanged() {
        let runs = (0..<4).map { day -> PlannedRun in PlannedRun(id: UUID(), day: monday.adding(day), minutes: 20) }
        func held(_ run: PlannedRun) -> HeldRun { HeldRun(planID: run.id, date: run.date) }
        XCTAssertEqual(PlannedRunChanges(held: [], wanted: runs).add, runs)
        let same = PlannedRunChanges(held: runs.reversed().map(held), wanted: runs)
        XCTAssertEqual(same.add, [])
        XCTAssertEqual(same.remove, [])
        // One is not wanted, one is on another day, one is there twice.
        let gone = HeldRun(planID: UUID(), date: runs[0].date)
        let moved = HeldRun(planID: runs[1].id, date: runs[3].date)
        let changes = PlannedRunChanges(
            held: [held(runs[0]), gone, moved, held(runs[2]), held(runs[2])], wanted: runs)
        XCTAssertEqual(changes.remove, [gone, moved, held(runs[2]), held(runs[2])])
        XCTAssertEqual(changes.add, [runs[1], runs[2], runs[3]])
        // Apple may give back more than it was given.
        var more = runs[0].date
        more.second = 0
        more.timeZone = BlockSample.utc
        XCTAssertEqual(PlannedRunChanges(held: [HeldRun(planID: runs[0].id, date: more)], wanted: [runs[0]]).add, [])
    }

    func testTheRunsToDoOfTheNextTwoWeeksAreWanted() {
        let plan = BlockSample.plan([1: [BlockSample.easy(20, isCore: false)], 3: [BlockSample.bjj()], 5: [BlockSample.long(40)]])
        let block = self.block(plan)
        func wanted(_ today: Int, _ records: [BlockRecord] = [], limit: Int = 50) -> [PlannedRun] {
            BlockStoreRead(block: block, lastEndedDay: nil, records: records, startable: [:])
                .plannedRuns(today: monday.adding(today), timeZone: BlockSample.utc, limit: limit)
        }
        func days(_ runs: [PlannedRun]) -> [Int] { runs.map { run -> Int in run.day.days(since: monday) } }
        XCTAssertEqual(days(wanted(1)), [1, 5, 8, 12], "today is one of them")
        XCTAssertEqual(wanted(1).map(\.minutes), [20, 40, 20, 40])
        XCTAssertEqual(days(wanted(2)), [5, 8, 12, 15], "a day that is over is not scheduled again")
        XCTAssertEqual(days(wanted(5)), [5, 8, 12, 15], "fourteen days, so not day 19")
        XCTAssertEqual(days(wanted(5, [run(5)])), [8, 12, 15], "done")
        XCTAssertEqual(days(wanted(-3)), [1, 5, 8], "a block that has not begun")
        XCTAssertEqual(days(wanted(1, limit: 2)), [1, 5])
        XCTAssertEqual(days(wanted(27)), [])
        XCTAssertEqual(days(wanted(28)), [], "over")
        let none = BlockStoreRead(block: nil, lastEndedDay: nil, records: [], startable: [:])
        XCTAssertEqual(none.plannedRuns(today: monday, timeZone: BlockSample.utc, limit: 50), [])
    }

    // MARK: P8. Days

    func testARunIsAtNoonOnItsDayWithoutATimeZone() {
        func date(_ number: Int64) -> DateComponents { PlannedRun(id: UUID(), day: TrainingDay(number: number), minutes: 20).date }
        XCTAssertEqual(date(20_787), DateComponents(year: 2026, month: 11, day: 30, hour: 12, minute: 0))
        XCTAssertEqual(date(20_818), DateComponents(year: 2026, month: 12, day: 31, hour: 12, minute: 0))
        XCTAssertEqual(date(20_819), DateComponents(year: 2027, month: 1, day: 1, hour: 12, minute: 0))
        XCTAssertNil(date(20_787).timeZone)
    }

    // MARK: P4. A linked run

    func testALinkedRunFulfilsItsSessionBeforeTheNearestDay() {
        let block = self.block(BlockSample.plan([1: [BlockSample.easy()], 3: [BlockSample.easy()]]))
        let thursday = planID(block.versions[0], day: 3)
        XCTAssertEqual(done(results(block, [run(1)], today: 6)), [1])
        let linked = run(1, plan: thursday)
        let one = results(block, [linked], today: 6)
        XCTAssertEqual(done(one), [3])
        XCTAssertEqual(one[3].sessions[0].record, linked)
        XCTAssertEqual(one[3].sessions[0].recordDay, monday.adding(1))
        // The other session is fulfilled by the rule, as before.
        let both = results(block, [linked, run(3)], today: 6)
        XCTAssertEqual(done(both), [1, 3])
        XCTAssertEqual(both[3].sessions[0].record, linked)
        XCTAssertEqual(both.flatMap(\.extras), [])
        // A plan of something else says nothing.
        XCTAssertEqual(done(results(block, [run(1, plan: UUID())], today: 6)), [1])
    }

    func testTwoRunsFromOnePlanAreOneSessionAndEachRunCountsOnce() {
        let single = block(BlockSample.plan([3: [BlockSample.easy()]]))
        let plan = planID(single.versions[0], day: 3)
        let runs = [run(2, plan: plan), run(3, plan: plan), run(4, plan: plan)]
        let days = results(single, runs, today: 6)
        XCTAssertEqual(done(days), [3])
        XCTAssertEqual(days[3].sessions[0].record, runs[1], "the one on the day")
        XCTAssertEqual(days.flatMap(\.extras), [runs[0], runs[2]])

        let two = block(BlockSample.plan([1: [BlockSample.easy()], 3: [BlockSample.easy()]]))
        let later = planID(two.versions[0], day: 3)
        let same = [run(3, plan: later), run(4, plan: later)]
        let used = results(two, same, today: 6).flatMap(\.sessions).compactMap(\.record)
        XCTAssertEqual(used, [same[1], same[0]], "the second one is a run like any other")
    }

    func testALinkedRunOfTheNextDayCanBeInAnotherWeek() {
        let block = self.block(BlockSample.plan([6: [BlockSample.long()]]))
        XCTAssertEqual(done(results(block, [run(7)], today: 8)), [13])
        XCTAssertEqual(done(results(block, [run(7, plan: planID(block.versions[0], day: 6))], today: 8)), [6])
    }

    func testAPlanThatWasReplacedGivesNoPreference() {
        let plan = BlockSample.plan([1: [BlockSample.easy()], 3: [BlockSample.easy()], 5: [BlockSample.easy()]])
        let first = version(plan, 1, from: 0, atMs: BlockSample.noon(0))
        let second = version(plan, 2, from: 2, atMs: BlockSample.noon(2))
        let block = self.block(plan, [second], first: first)
        XCTAssertEqual(done(results(block, [run(3, plan: planID(first, day: 5))], today: 6)), [3], "as the rules say")
        XCTAssertEqual(done(results(block, [run(3, plan: planID(second, day: 5))], today: 6)), [5])
        XCTAssertEqual(done(results(block, [run(3, plan: planID(first, day: 1))], today: 6)), [1], "still in force")
    }

    // MARK: P5. Past days

    func testALinkReadAfterAnApprovalChangesNoDayBeforeIt() {
        let plan = BlockSample.plan([0: [BlockSample.easy()], 2: [BlockSample.easy()]])
        let first = version(plan, 1, from: 0, atMs: BlockSample.noon(0) - 1)
        let wednesday = planID(first, day: 2)
        // Tuesday's run is as near to Monday as to Wednesday; Monday goes first.
        let open = block(plan, first: first)
        XCTAssertEqual(done(results(open, [run(1)], today: 3)), [0])
        XCTAssertEqual(done(results(open, [run(1, plan: wednesday)], today: 3)), [2])
        // Approved on Thursday, for Friday on.
        let changed = block(plan, [version(plan, 2, from: 4, atMs: BlockSample.noon(3))], first: first)
        XCTAssertEqual(done(results(changed, [run(1, plan: wednesday)], today: 5)), [2], "known by then")
        XCTAssertEqual(done(results(changed, [run(1, plan: wednesday, readOn: 5)], today: 5)), [0], "read later")
        // A session that was still open takes a run that started after the approval.
        XCTAssertEqual(done(results(changed, [run(1), run(4, plan: wednesday)], today: 5)), [0, 2])
    }

    func testALateLinkFulfilsNoSessionOfAWeekThatWasSettled() {
        // The run of Monday in week 2 was started from Sunday's plan; on Tuesday the block changes from Wednesday.
        func week2(_ plan: BlockPlan, readOn day: Int) -> [BlockDayResult] {
            let first = version(plan, 1, from: 0, atMs: BlockSample.noon(0))
            let changed = block(plan, [version(plan, 2, from: 9, atMs: BlockSample.noon(8))], first: first)
            return results(changed, [run(7, plan: planID(first, day: 6), readOn: day)], today: 9)
        }
        let weekly = BlockSample.plan([6: [BlockSample.long()]])
        XCTAssertEqual(done(week2(weekly, readOn: 7)), [6])
        XCTAssertEqual(done(week2(weekly, readOn: 10)), [13], "as the rules said without the link")
        var once = BlockSample.plan([:])
        once.days[6] = [BlockSample.long()]
        XCTAssertEqual(done(week2(once, readOn: 7)), [6])
        let late = week2(once, readOn: 10)
        XCTAssertEqual(done(late), [])
        XCTAssertEqual(late[7].extras.count, 1, "it was extra at the approval and stays it")
    }

    // MARK: The store

    private func sample(_ id: UUID, day: Int, from bundle: String = "com.example.one", distance: Double? = 5_000)
        -> HealthRunSample
    {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: bundle, sourceBundle: bundle, device: nil,
            startedAtMs: BlockSample.noon(day), endedAtMs: BlockSample.noon(day) + 1_800_000, durationSeconds: 1_800,
            distanceMeters: distance, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
    }

    private func add(_ phone: AppDatabase, _ samples: [HealthRunSample]) throws {
        try phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([1])), nowMs: BlockSample.noon(6))
    }

    func testTheSwitchIsOffUntilItIsTurnedOnAndRemembersTheFirstTime() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertNil(try phone.plannedRunSetting())
        try phone.turnPlannedRuns(on: false, nowMs: 5)
        XCTAssertNil(try phone.plannedRunSetting(), "turning it off is no first time")
        try phone.turnPlannedRuns(on: true, nowMs: 10)
        XCTAssertEqual(try phone.plannedRunSetting(), PlannedRunSetting(isOn: true, firstOnAtMs: 10))
        try phone.turnPlannedRuns(on: false, nowMs: 20)
        XCTAssertEqual(try phone.plannedRunSetting(), PlannedRunSetting(isOn: false, firstOnAtMs: 10))
        try phone.turnPlannedRuns(on: true, nowMs: 30)
        XCTAssertEqual(try phone.plannedRunSetting(), PlannedRunSetting(isOn: true, firstOnAtMs: 10))
        let watch = try folder.open("watch", .watch)
        XCTAssertThrowsError(try watch.turnPlannedRuns(on: true, nowMs: 10))
        XCTAssertThrowsError(try watch.recordRunPlans([UUID(): UUID()], nowMs: 10))
    }

    func testTheFirstLinkIsKeptAndIsLaterThanTheApprovalsBeforeIt() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()]])))
        let ids = [UUID(), UUID(), UUID()]
        try add(phone, [sample(ids[0], day: 1), sample(ids[1], day: 2), sample(ids[2], day: 3)])
        XCTAssertEqual(try phone.runsWithoutPlan(sinceMs: BlockSample.noon(2)), [ids[2], ids[1]])
        let plan = UUID()
        // The clock was set back since the approval.
        try phone.recordRunPlans([ids[2]: plan], nowMs: 1)
        try phone.recordRunPlans([ids[2]: UUID()], nowMs: BlockSample.noon(5))
        XCTAssertEqual(try phone.runsWithoutPlan(sinceMs: BlockSample.noon(2)), [ids[1]])
        let record = try phone.readBlocks(day: 6).records.first { record -> Bool in record.id == ids[2] }
        XCTAssertEqual(record?.plan, RunPlanLink(planID: plan, readAtMs: BlockSample.noon(0) + 1))
        let block = try phone.onlyBlock()
        try phone.endBlock(block.id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(4))
        try phone.recordRunPlans([ids[1]: plan], nowMs: 1)
        XCTAssertEqual(
            try phone.rawCount("SELECT COUNT(*) FROM health_run_plan WHERE read_at_ms = \(BlockSample.noon(4) + 1)"), 1)
    }

    func testALinkNeverRevivesADuplicateThatDoesNotCount() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()], 5: [BlockSample.long()]])))
        let block = try phone.onlyBlock()
        let counted = UUID()
        let copy = UUID()
        try add(phone, [sample(counted, day: 3), sample(copy, day: 3, from: "com.example.two", distance: nil)])
        func records() throws -> [Int: UUID?] {
            let days = results(block, try phone.readBlocks(day: 6).records, today: 6)
            return [3: days[3].sessions[0].record?.id, 5: days[5].sessions[0].record?.id]
        }
        let before = try records()
        XCTAssertEqual(before, [3: counted, 5: nil])
        try phone.recordRunPlans([copy: planID(block.versions[0], day: 5)], nowMs: BlockSample.noon(6))
        XCTAssertEqual(try records(), before)
        // Once the owner says that they are two runs, it is a run with a plan.
        try phone.settleRunPair(RunPair(counted, copy), as: .separate, nowMs: BlockSample.noon(6))
        XCTAssertEqual(try records(), [3: counted, 5: copy])
    }

    func testTheV14MigrationChangesNoRowAndStartsEmpty() throws {
        let folder = try PlanFolder()
        let queue = try DatabaseQueue(path: folder.path("phone"))
        try AppDatabase.migrator.migrate(queue, upTo: "v12-workout-changes")
        func rows(_ queue: DatabaseQueue) throws -> [[DumpRow]] {
            try queue.read { db -> [[DumpRow]] in
                try ["health_run", "health_run_decision", "health_run_import", "training_block", "training_block_session"]
                    .map { table -> [DumpRow] in try DumpRow.fetchAll(db, "SELECT * FROM \"\(table)\" ORDER BY rowid") }
            }
        }
        let draft = BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()]]))
        try queue.write { db -> Void in
            try db.execute(sql: """
                INSERT INTO health_run (health_uuid, source_name, source_bundle, started_at_ms, ended_at_ms, first_imported_at_ms)
                    VALUES ('00000000-0000-0000-0000-0000000000A1', 'Runner', 'com.example.runner', 1000, 2000, 7);
                INSERT INTO health_run_decision (first_uuid, second_uuid, decision, decided_at_ms) VALUES
                    ('00000000-0000-0000-0000-0000000000A1', '00000000-0000-0000-0000-0000000000B2', 'same', 9);
                UPDATE health_run_import SET connected_at_ms = 5, anchor = X'6131', last_import_at_ms = 6;
                """)
            try BlockRecords.insert(db, draft, words: (name: "Block", goal: nil), nowMs: 1)
        }
        let before = try rows(queue)
        XCTAssertEqual(before.map(\.count), [1, 1, 1, 1, 4])
        try queue.close()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(try rows(phone.dbQueue), before)
        XCTAssertNil(try phone.plannedRunSetting())
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM health_run_plan"), 0)
    }
}
