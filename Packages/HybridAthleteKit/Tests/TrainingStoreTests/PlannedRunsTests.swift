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

    /// `after`: how many approvals there were when the link was stored.
    private func run(_ day: Int, plan: UUID? = nil, after changes: Int = 1) -> BlockRecord {
        let link = plan.map { id -> RunPlanLink in RunPlanLink(planID: id, changesBefore: changes) }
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

    private func held(_ planID: UUID, _ date: DateComponents) -> HeldRun { HeldRun(planID: planID, date: date) {} }

    private func changes(_ held: [HeldRun], _ wanted: [PlannedRun], in zone: TimeZone = BlockSample.utc) -> PlannedRunChanges {
        PlannedRunChanges(held: held, wanted: wanted, timeZone: zone)
    }

    func testOnlyTheDifferenceIsChanged() {
        // One run a week.
        let runs = (0..<5).map { week -> PlannedRun in PlannedRun(id: UUID(), day: monday.adding(7 * week), minutes: 20) }
        func entry(_ run: PlannedRun) -> HeldRun { held(run.id, run.date) }
        XCTAssertEqual(changes([], runs).add, runs)
        let same = changes(runs.reversed().map(entry), runs)
        XCTAssertEqual(same.kept, Set(runs.map(\.id)))
        XCTAssertEqual(same.add, [])
        XCTAssertEqual(same.remove.count, 0)
        // One is there twice, one is on the day of the next one, and the last one is not there.
        let mixed = changes(
            [entry(runs[0]), entry(runs[1]), entry(runs[1]), held(runs[2].id, runs[3].date)], runs)
        XCTAssertEqual(mixed.kept, [runs[0].id])
        XCTAssertEqual(mixed.remove.map(\.planID), [runs[1].id, runs[1].id, runs[2].id])
        XCTAssertEqual(mixed.add, [runs[4]], "for the others an entry has to go first")
        // The run was moved from Tuesday to Monday of the week.
        let old = held(UUID(), PlannedRun(id: UUID(), day: monday.adding(1), minutes: 20).date)
        XCTAssertEqual(changes([old], [runs[0], runs[1]]).add, [runs[1]])
    }

    func testADateWithATimeZoneIsTheOwnersDayThen() throws {
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 14 * 3_600))
        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -11 * 3_600))
        let run = PlannedRun(id: UUID(), day: monday, minutes: 20)
        func kept(_ date: DateComponents, _ owner: TimeZone) -> Bool {
            changes([held(run.id, date)], [run], in: owner).kept == [run.id]
        }
        for owner in [east, west] {
            XCTAssertTrue(kept(run.date, owner), "without a time zone it is the day as written")
            let noonMs = BlockSample.noon(0) - Int64(owner.secondsFromGMT()) * 1_000
            for zone in [BlockSample.utc, east, west] {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                func date(_ atMs: Int64) -> DateComponents {
                    var parts = calendar.dateComponents(
                        [.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: Double(atMs) / 1_000))
                    parts.timeZone = zone
                    return parts
                }
                XCTAssertTrue(kept(date(noonMs), owner))
                XCTAssertFalse(kept(date(noonMs + BlockSample.dayMs), owner))
                XCTAssertFalse(kept(date(noonMs - BlockSample.dayMs), owner))
            }
        }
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

    func testALinkNeverTakesARunToAnotherWeek() {
        let plan = BlockSample.plan([6: [BlockSample.long()]])
        let first = version(plan, 1, from: 0, atMs: BlockSample.noon(0))
        let sunday = planID(first, day: 6)
        XCTAssertEqual(done(results(block(plan, first: first), [run(7, plan: sunday)], today: 8)), [13])
        // Sunday was missed. A change on Tuesday, from Wednesday on; on Thursday the run from Sunday's plan.
        let changed = block(plan, [version(plan, 2, from: 9, atMs: BlockSample.noon(8))], first: first)
        let days = results(changed, [run(10, plan: sunday, after: 2)], today: 10)
        XCTAssertEqual(days[6].sessions.map(\.state), [.missed])
        XCTAssertEqual(done(days), [13], "as without the link")
    }

    func testARunLinkedToTheNextBlockCountsInExactlyOneBlock() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let hour: Int64 = 3_600_000
        // The first block ends on Sunday morning, with that day's run still to do. The next one starts on Monday.
        try phone.approve(BlockSample.draft(BlockSample.plan([6: [BlockSample.easy()]])))
        let ended = try phone.onlyBlock()
        XCTAssertTrue(try phone.endBlock(ended.id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(6) - 2 * hour))
        let next = BlockSample.draft(BlockSample.plan([0: [BlockSample.easy()]], start: monday.adding(7)))
        try phone.approveBlock(next, timeZone: BlockSample.utc, nowMs: BlockSample.noon(6) - hour)
        try phone.turnPlannedRuns(on: true)
        let id = UUID()
        try add(phone, [sample(id, day: 6)])
        XCTAssertTrue(try link(phone, [id: PlannedRun.planID(versionID: next.versionID, day: monday.adding(7), place: 0)]))
        let records = try phone.readBlocks(day: 6).records
        XCTAssertNotNil(records.first?.plan)
        var found: [UUID: [Int]] = [:]
        for block in try phone.allBlocks() { found[block.id] = done(results(block, records, today: 7)) }
        XCTAssertEqual(found, [ended.id: [6], next.blockID: []], "in the week in which it was run")
    }

    func testAPlanThatWasReplacedGivesNoPreference() {
        let plan = BlockSample.plan([1: [BlockSample.easy()], 3: [BlockSample.easy()], 5: [BlockSample.easy()]])
        let first = version(plan, 1, from: 0, atMs: BlockSample.noon(0))
        let second = version(plan, 2, from: 2, atMs: BlockSample.noon(2))
        let block = self.block(plan, [second], first: first)
        XCTAssertEqual(done(results(block, [run(3, plan: planID(first, day: 5))], today: 6)), [3], "as the rules say")
        XCTAssertEqual(done(results(block, [run(3, plan: planID(second, day: 5), after: 2)], today: 6)), [5])
        XCTAssertEqual(done(results(block, [run(3, plan: planID(first, day: 1))], today: 6)), [1], "still in force")
    }

    // MARK: P5. Past days

    func testALinkStoredAfterAnApprovalChangesNoDayBeforeIt() {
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
        XCTAssertEqual(done(results(changed, [run(1, plan: wednesday, after: 2)], today: 5)), [0], "stored later")
        // A session that was still open takes a run that started after the approval.
        XCTAssertEqual(done(results(changed, [run(1), run(4, plan: wednesday, after: 2)], today: 5)), [0, 2])
    }

    func testWhatWasKnownAtAnApprovalFollowsFromTheOrderOfCommits() throws {
        let folder = try PlanFolder()
        let minute: Int64 = 60_000
        // Tuesday's run was started from Thursday's plan. On Friday the block changes from Saturday on, with the
        // clock set back five minutes since the link, or forward.
        for (isLinkedFirst, approvedAtMs, expected) in [
            (true, BlockSample.noon(4) - 5 * minute, [3]), (true, BlockSample.noon(4) + 5 * minute, [3]),
            (false, BlockSample.noon(4) - 5 * minute, [1]), (false, BlockSample.noon(4) + 5 * minute, [1]),
        ] {
            let phone = try folder.open(UUID().uuidString, .phone)
            try phone.approve(BlockSample.draft(BlockSample.plan([1: [BlockSample.easy()], 3: [BlockSample.easy()]])))
            try phone.turnPlannedRuns(on: true)
            let block = try phone.onlyBlock()
            let id = UUID()
            try add(phone, [sample(id, day: 1)])
            let plans = [id: planID(block.versions[0], day: 3)]
            if isLinkedFirst { XCTAssertTrue(try link(phone, plans)) }
            try phone.approveBlock(
                BlockSample.change(block, from: 5) { plan in plan.name = "Changed" }, timeZone: BlockSample.utc,
                nowMs: approvedAtMs)
            if !isLinkedFirst { XCTAssertTrue(try link(phone, plans)) }
            let days = results(try phone.onlyBlock(), try phone.readBlocks(day: 4).records, today: 4)
            XCTAssertEqual(done(days), expected)
        }
    }

    func testALinkToAnEarlierBlockChangesNothingThatWasSettledThere() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let minute: Int64 = 60_000
        // Two runs on Sunday. The second one is done at 23:05, and Apple has no link yet.
        try phone.approve(BlockSample.draft(BlockSample.plan([6: [BlockSample.easy(), BlockSample.easy()]])))
        let first = try phone.onlyBlock()
        try phone.turnPlannedRuns(on: true)
        let id = UUID()
        let startedAtMs = BlockSample.noon(6) + 665 * minute
        try add(phone, [sample(id, day: 6, atMs: startedAtMs)])
        func sunday() throws -> [UUID?] {
            let block = try XCTUnwrap(try phone.allBlocks().first { block -> Bool in block.id == first.id })
            return results(block, try phone.readBlocks(day: 6).records, today: 6)[6].sessions
                .map { item -> UUID? in item.record?.id }
        }
        XCTAssertEqual(try sunday(), [id, nil])
        // The block ends, and the next one starts on Monday. Two hours to the east it is Monday, also for the run.
        try phone.endBlock(first.id, timeZone: BlockSample.utc, nowMs: startedAtMs + 10 * minute)
        let next = BlockSample.draft(BlockSample.plan([0: [BlockSample.easy()]], start: monday.adding(7)))
        try phone.approveBlock(next, timeZone: BlockSample.utc, nowMs: startedAtMs + 15 * minute)
        XCTAssertEqual(try sunday(), [id, nil])
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 7_200))
        let read = try phone.trainingBlocks(timeZone: east, nowMs: startedAtMs + 20 * minute)
        XCTAssertEqual(read.runsWithoutPlan(today: monday.adding(7), timeZone: east), [id])
        let second = PlannedRun.planID(versionID: first.versions[0].id, day: monday.adding(6), place: 1)
        XCTAssertTrue(try phone.recordRunPlans([id: second], while: try XCTUnwrap(read.block)))
        XCTAssertEqual(try phone.readBlocks(day: 6).records.first?.plan, RunPlanLink(planID: second, changesBefore: 2))
        XCTAssertEqual(try sunday(), [id, nil], "back in the first time zone")
    }

    // MARK: The store

    /// Stores links as a sync does while the newest block runs.
    private func link(_ phone: AppDatabase, _ plans: [UUID: UUID]) throws -> Bool {
        try phone.recordRunPlans(plans, while: try XCTUnwrap(try phone.allBlocks().last))
    }

    private func sample(
        _ id: UUID, day: Int, atMs: Int64? = nil, from bundle: String = "com.example.one", distance: Double? = 5_000
    ) -> HealthRunSample {
        let startedAtMs = atMs ?? BlockSample.noon(day)
        return HealthRunSample(
            healthUUID: id, activity: .running, sourceName: bundle, sourceBundle: bundle, device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 1_800_000, durationSeconds: 1_800,
            distanceMeters: distance, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
    }

    private func add(_ phone: AppDatabase, _ samples: [HealthRunSample]) throws {
        try phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([1])), nowMs: BlockSample.noon(6))
    }

    func testTheSwitchIsOffUntilItIsTurnedOn() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertNil(try phone.plannedRunsAreOn())
        try phone.turnPlannedRuns(on: false)
        XCTAssertNil(try phone.plannedRunsAreOn(), "turning it off is no first time")
        try phone.turnPlannedRuns(on: true)
        XCTAssertEqual(try phone.plannedRunsAreOn(), true)
        try phone.turnPlannedRuns(on: false)
        XCTAssertEqual(try phone.plannedRunsAreOn(), false)
        try phone.turnPlannedRuns(on: true)
        XCTAssertEqual(try phone.plannedRunsAreOn(), true)
        let watch = try folder.open("watch", .watch)
        XCTAssertThrowsError(try watch.turnPlannedRuns(on: true))
        XCTAssertThrowsError(try watch.recordRunPlans([:], while: block(BlockSample.plan([:]))))
    }

    func testALinkIsStoredOnceAndOnlyForWhatIsRunningAndCounts() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()]])))
        let earlier = try phone.onlyBlock()
        try phone.endBlock(earlier.id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(1))
        try phone.approve(BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()]], start: monday.adding(7))), day: 2)
        let ids = [UUID(), UUID(), UUID(), UUID()]
        try add(phone, [sample(ids[0], day: 6), sample(ids[1], day: 7), sample(ids[2], day: 8), sample(ids[3], day: 9)])
        func unlinked() throws -> [UUID] {
            try phone.readBlocks(day: 9).runsWithoutPlan(today: monday.adding(9), timeZone: BlockSample.utc)
        }
        XCTAssertEqual(try unlinked(), [ids[1], ids[2], ids[3]], "since the start of the block")
        let running = try XCTUnwrap(try phone.readBlocks(day: 9).block)
        let plan = planID(running.versions[0], day: 10)
        XCTAssertFalse(try link(phone, [ids[1]: plan]), "never on")
        try phone.turnPlannedRuns(on: true)
        XCTAssertFalse(try link(phone, [ids[1]: UUID()]), "no block has this plan")
        XCTAssertFalse(try link(phone, [UUID(): plan]), "no such run")
        XCTAssertTrue(try link(phone, [ids[1]: plan]))
        XCTAssertFalse(try link(phone, [ids[1]: planID(earlier.versions[0], day: 3)]), "the first one is kept")
        XCTAssertEqual(try unlinked(), [ids[2], ids[3]])

        // Each of these was stored after the block was read.
        try phone.approve(BlockSample.change(running, from: 7) { plan in plan.name = "Changed" }, day: 9)
        XCTAssertFalse(try phone.recordRunPlans([ids[2]: plan], while: running), "another version")
        let replaced = planID(running.versions[0], day: 17)
        XCTAssertTrue(try link(phone, [ids[2]: replaced]), "also the plan of a version that was replaced")
        let changed = try XCTUnwrap(try phone.readBlocks(day: 9).block)
        try phone.turnPlannedRuns(on: false)
        XCTAssertFalse(try phone.recordRunPlans([ids[3]: plan], while: changed), "off")
        try phone.turnPlannedRuns(on: true)
        try phone.endBlock(running.id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(9))
        XCTAssertFalse(try phone.recordRunPlans([ids[3]: plan], while: changed), "ended")
        XCTAssertFalse(try link(phone, [ids[3]: plan]), "an ended block does not run")
        let stored = try phone.dbQueue.read { db -> [UUID: RunPlanLink] in try AppDatabase.runPlans(db) }
        XCTAssertEqual(
            stored,
            [ids[1]: RunPlanLink(planID: plan, changesBefore: 1), ids[2]: RunPlanLink(planID: replaced, changesBefore: 2)])
    }

    func testALinkNeverRevivesADuplicateThatDoesNotCount() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()], 5: [BlockSample.long()]])))
        let block = try phone.onlyBlock()
        try phone.turnPlannedRuns(on: true)
        let counted = UUID()
        let copy = UUID()
        try add(phone, [sample(counted, day: 3), sample(copy, day: 3, from: "com.example.two", distance: nil)])
        func records() throws -> [Int: UUID?] {
            let days = results(block, try phone.readBlocks(day: 6).records, today: 6)
            return [3: days[3].sessions[0].record?.id, 5: days[5].sessions[0].record?.id]
        }
        let before = try records()
        XCTAssertEqual(before, [3: counted, 5: nil])
        let plans = [copy: planID(block.versions[0], day: 5)]
        XCTAssertFalse(try link(phone, plans))
        XCTAssertEqual(try records(), before)
        // Once the owner says that they are two runs, it is a run with a plan. If it is one run after all, the plan
        // goes with the recording that does not count.
        try phone.settleRunPair(RunPair(counted, copy), as: .separate, nowMs: BlockSample.noon(6))
        XCTAssertTrue(try link(phone, plans))
        XCTAssertEqual(try records(), [3: counted, 5: copy])
        try phone.settleRunPair(RunPair(counted, copy), as: .same, nowMs: BlockSample.noon(6))
        XCTAssertEqual(try records(), before)
    }

    /// Every row of every table, with its rowid.
    private func rows(_ store: AppDatabase) throws -> [String: [DumpRow]] {
        let tables = try dumpAll(store).keys
        return try store.dbQueue.read { db -> [String: [DumpRow]] in
            var rows: [String: [DumpRow]] = [:]
            for table in tables {
                rows[table] = try DumpRow.fetchAll(db, "SELECT rowid AS row_number, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }

    private func schema(_ queue: any StoreAccess) throws -> [DumpRow] {
        try queue.read { db -> [DumpRow] in
            try DumpRow.fetchAll(db, "SELECT type, name, sql FROM sqlite_master ORDER BY type, name")
        }
    }

    func testTheV14MigrationChangesNoRowOfAFilledPhoneOrWatchAndStartsEmpty() throws {
        let folder = try PlanFolder()
        let (phone, _) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        // A plan with an alternative on the watch, and an open workout: one set on the phone, a swap not yet, and a
        // time limit.
        try phone.saveExercise(ExerciseDetails(id: "fly", name: "Fly"), nowMs: 12)
        var press = PlanSample.press
        press.alternatives = ["fly"]
        try phone.saveExercise(press, nowMs: 13)
        try deliverPlan(phone, watch)
        let started = try startNext(watch)
        let slot = try XCTUnwrap(started.exercises[0].slots.first { slot -> Bool in slot.kind == .working })
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slot.occurrenceID, values: lift(8), nowMs: 200)
        try syncOperations(watch, phone)
        let shown = started.exercises[0].performedExerciseID
        let choice = try XCTUnwrap(try watch.swapChoices(workoutID: started.workoutID, exerciseID: shown).first)
        _ = try watch.changeWorkout(
            token: UUID(), workoutID: started.workoutID, .swap(exerciseID: shown, option: choice.option),
            shownExerciseID: shown, nowMs: 300)
        try watch.setTimeLimit(workoutID: started.workoutID, minutes: 45)
        // A block, and two recordings of one run.
        try phone.approve(BlockSample.draft(BlockSample.plan([3: [BlockSample.easy()]])))
        let ids = [UUID(), UUID()]
        try add(phone, [sample(ids[0], day: 3), sample(ids[1], day: 3, from: "com.example.two")])
        try phone.settleRunPair(RunPair(ids[0], ids[1]), as: .same, nowMs: BlockSample.noon(6))

        let v13 = try DatabaseQueue(path: folder.path("v13"))
        try AppDatabase.migrator.migrate(v13, upTo: "v13-recovery")
        let filled = [
            "phone": ["health_run", "health_run_decision", "health_run_import", "training_block_session", "operation_inbox"],
            "watch": [
                "received_plan", "received_alternatives", "workout_change", "swapped_exercise", "workout_time_limit",
                "operation_outbox", "set_attempt",
            ],
        ]
        for (name, store, role) in [("phone", phone, DeviceRole.phone), ("watch", watch, DeviceRole.watch)] {
            // Back to v13, which the schema confirms.
            try store.rawWrite("DROP TABLE block_suggestion_answer")
            try store.rawWrite("DROP TABLE block_day_mark")
            try store.rawWrite("DELETE FROM grdb_migrations WHERE identifier = 'v15-adapting-plan'")
            try store.rawWrite("DROP TABLE planned_run_setting")
            try store.rawWrite("DROP TABLE health_run_plan")
            try store.rawWrite("DROP TABLE block_review_answer")
            try store.rawWrite("DROP TABLE block_review_line")
            try store.rawWrite("DROP TABLE typical_effort")
            try store.rawWrite(
                "DELETE FROM grdb_migrations WHERE identifier IN ('v14-planned-runs', 'v16-block-review', 'v17-typical-effort')")
            XCTAssertEqual(try schema(store.dbQueue), try schema(v13))
            let before = try rows(store)
            for table in filled[name] ?? [] { XCTAssertNotEqual(before[table]?.count ?? 0, 0, table) }
            store.closeForGood()
            let upgraded = try folder.open(name, role)
            var after = try rows(upgraded)
            XCTAssertEqual(after.removeValue(forKey: "planned_run_setting"), [])
            XCTAssertEqual(after.removeValue(forKey: "health_run_plan"), [])
            XCTAssertEqual(after.removeValue(forKey: "block_day_mark"), [])
            XCTAssertEqual(after.removeValue(forKey: "block_suggestion_answer"), [])
            XCTAssertEqual(after.removeValue(forKey: "block_review_line"), [])
            XCTAssertEqual(after.removeValue(forKey: "block_review_answer"), [])
            XCTAssertEqual(after.removeValue(forKey: "typical_effort"), [])
            XCTAssertEqual(after, before)
        }
    }
}
