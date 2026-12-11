import Foundation
import XCTest
@testable import TrainingStore

/// UI2-1, planned load `load.planned.v1` (D-V2-01): known answers worked out by hand and written as sums (PL-T1), and
/// no plan outside a block (PL-T2). Synthetic plans only.
final class PlannedLoadTests: XCTestCase {
    private let monday = BlockSample.monday
    private let gymA = UUID()
    private let gymB = UUID()
    private let typical = TypicalEffort.defaults

    /// The minutes `GymEstimate` gives the two workouts, as Today shows them.
    private var minutes: [UUID: Int64] { [gymA: 45, gymB: 50] }

    /// Mon gym A, Tue BJJ 60 + 30, Wed easy run 20, Thu gym B, Fri an optional easy run of 25, Sat long run 40,
    /// Sun free.
    private var week: [Int: [BlockSession]] {
        [
            0: [BlockSample.gym(gymA)], 1: [BlockSample.bjj()], 2: [BlockSample.easy()], 3: [BlockSample.gym(gymB)],
            4: [BlockSample.easy(25, isCore: false)], 5: [BlockSample.long()],
        ]
    }

    /// The whole of `week` with the default efforts.
    private let wholeWeek = SportLoads(gym: 45 * 6 + 50 * 6, running: 20 * 3 + 40 * 4, bjj: 60 * 4 + 30 * 7)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = BlockSample.utc
        return calendar
    }

    private func block(_ plan: BlockPlan, later: [BlockVersion] = [], end: BlockEnd? = nil) -> TrainingBlock {
        TrainingBlock(
            id: UUID(), startDay: plan.startDay, weekCount: plan.weekCount, versions: [version(plan, 1, from: 0)] + later,
            end: end)
    }

    private func version(_ plan: BlockPlan, _ number: Int64, from day: Int) -> BlockVersion {
        BlockVersion(
            id: UUID(), number: number, effectiveDay: plan.startDay.adding(day), name: plan.name, goal: plan.goal,
            gymLimits: plan.gymLimits, efforts: Array(plan.efforts.dropFirst(day / 7)), days: Array(plan.days.dropFirst(day)),
            approvedAtMs: BlockSample.noon(day))
    }

    private func planned(_ block: TrainingBlock?, week day: Int, efforts: TypicalEffort? = nil) -> SportLoads? {
        PlannedLoad.plannedLoad(week: monday.adding(day), block: block, efforts: efforts ?? typical, gymMinutes: minutes)
    }

    private func byToday(_ block: TrainingBlock?, today day: Int) -> SportLoads? {
        PlannedLoad.planByToday(
            week: monday.adding(day), today: monday.adding(day), block: block, efforts: typical, gymMinutes: minutes)
    }

    private func ofDay(_ block: TrainingBlock, _ day: Int) -> [Int64] {
        PlannedLoad.day(monday.adding(day), block: block, efforts: typical, gymMinutes: minutes)
    }

    private func now(_ block: TrainingBlock?, _ ms: Int64, _ calendar: Calendar) -> PlannedWeek? {
        PlannedLoad.week(block, nowMs: ms, calendar: calendar, efforts: typical, gymMinutes: minutes)
    }

    // MARK: PL-T1, known answers

    func testANormalWeekIsMinutesTimesTypicalEffortOverTheCoreSessions() {
        XCTAssertEqual(PlannedLoad.method, "load.planned.v1")
        XCTAssertEqual(
            TypicalEffort.defaults, TypicalEffort(gym: 6, easyRun: 3, longRun: 4, bjjClass: 4, bjjSparring: 7))
        let block = self.block(BlockSample.plan(week))
        XCTAssertEqual(planned(block, week: 0), wholeWeek)
        XCTAssertEqual(wholeWeek.total, 570 + 220 + 450)
        XCTAssertEqual(planned(block, week: 6), wholeWeek, "any day of the week gives the same week")
        XCTAssertEqual(planned(block, week: 7), wholeWeek, "and the next week has the same plan")
        XCTAssertEqual(ofDay(block, 0), [45 * 6])
        XCTAssertEqual(ofDay(block, 6), [], "a free day")
    }

    func testTheLighterWeekHasEachEffortOneLowerAndNeverBelowOne() {
        let block = self.block(BlockSample.plan(week, weeks: 6))
        XCTAssertFalse(PlannedLoad.isLighter(monday.adding(20), in: block))
        XCTAssertTrue(PlannedLoad.isLighter(monday.adding(21), in: block), "week 4, as the block review says")
        XCTAssertTrue(PlannedLoad.isLighter(monday.adding(27), in: block))
        XCTAssertFalse(PlannedLoad.isLighter(monday.adding(28), in: block))
        XCTAssertEqual(
            planned(block, week: 21), SportLoads(gym: 45 * 5 + 50 * 5, running: 20 * 2 + 40 * 3, bjj: 60 * 3 + 30 * 6))
        XCTAssertEqual(ofDay(block, 21), [45 * 5])
        XCTAssertEqual(planned(block, week: 28), wholeWeek, "week 5 is a normal week again")

        let low = TypicalEffort(gym: 1, easyRun: 1, longRun: 2, bjjClass: 1, bjjSparring: 10)
        XCTAssertEqual(low.lighter, TypicalEffort(gym: 1, easyRun: 1, longRun: 1, bjjClass: 1, bjjSparring: 9))
        XCTAssertEqual(
            planned(block, week: 21, efforts: low),
            SportLoads(gym: 45 * 1 + 50 * 1, running: 20 * 1 + 40 * 1, bjj: 60 * 1 + 30 * 9))
    }

    func testAnOptionalSessionIsNotPlannedButItsCardSaysWhatItAdds() {
        let block = self.block(BlockSample.plan(week))
        XCTAssertEqual(planned(block, week: 0)?.running, 20 * 3 + 40 * 4, "not the optional 25 minutes")
        XCTAssertEqual(byToday(block, today: 4)?.running, 20 * 3)
        XCTAssertEqual(ofDay(block, 4), [25 * 3])
    }

    func testABJJDayIsClassAndSparringEachWithItsOwnEffort() {
        let block = self.block(BlockSample.plan([
            1: [BlockSession(.bjj(classMinutes: 45, sparringMinutes: 20))],
            3: [BlockSession(.bjj(classMinutes: 0, sparringMinutes: 30))],
        ]))
        XCTAssertEqual(ofDay(block, 1), [45 * 4 + 20 * 7])
        XCTAssertEqual(ofDay(block, 3), [0 * 4 + 30 * 7])
        XCTAssertEqual(planned(block, week: 0), SportLoads(bjj: 45 * 4 + 20 * 7 + 30 * 7))
    }

    func testALongRunHasItsOwnEffort() {
        let block = self.block(BlockSample.plan([2: [BlockSample.easy(30)], 5: [BlockSample.long(60)]]))
        XCTAssertEqual(ofDay(block, 2), [30 * 3])
        XCTAssertEqual(ofDay(block, 5), [60 * 4])
        XCTAssertEqual(planned(block, week: 0), SportLoads(running: 30 * 3 + 60 * 4))
    }

    func testAMovedSessionCountsOnItsNewDay() {
        let plan = BlockSample.plan(week)
        var moved = plan
        // From Wednesday on, gym B is on Friday instead of Thursday.
        moved.days[3] = []
        moved.days[4] = [BlockSample.gym(gymB)] + moved.days[4]
        let block = self.block(plan, later: [version(moved, 2, from: 2)])
        XCTAssertEqual(planned(block, week: 0), wholeWeek, "the week's plan is the same")
        XCTAssertEqual(byToday(block, today: 3)?.gym, 45 * 6, "not on Thursday any more")
        XCTAssertEqual(byToday(block, today: 4)?.gym, 45 * 6 + 50 * 6, "on Friday")
        XCTAssertEqual(ofDay(block, 3), [])
        XCTAssertEqual(ofDay(block, 4), [50 * 6, 25 * 3])
    }

    func testAMissedSessionStaysInThePlan() {
        let block = self.block(BlockSample.plan(week))
        let results = BlockResults.days(block, records: [], today: monday.adding(2), timeZone: BlockSample.utc)
        XCTAssertEqual(results[0].sessions.map(\.state), [.missed])
        XCTAssertEqual(results[1].sessions.map(\.state), [.missed])
        XCTAssertEqual(byToday(block, today: 2), SportLoads(gym: 45 * 6, running: 20 * 3, bjj: 60 * 4 + 30 * 7))
        XCTAssertEqual(planned(block, week: 2), wholeWeek)
    }

    func testTodayCountsInFullOnMondayMidweekAndSunday() throws {
        let block = self.block(BlockSample.plan(week))
        XCTAssertEqual(byToday(block, today: 0), SportLoads(gym: 45 * 6))
        XCTAssertEqual(byToday(block, today: 2), SportLoads(gym: 45 * 6, running: 20 * 3, bjj: 60 * 4 + 30 * 7))
        XCTAssertEqual(byToday(block, today: 6), wholeWeek)
        XCTAssertEqual(byToday(block, today: 7), SportLoads(gym: 45 * 6), "the next Monday starts again")

        let midnight = try XCTUnwrap(now(block, BlockSample.mondayMs, utc))
        XCTAssertEqual(midnight.byToday, SportLoads(gym: 45 * 6), "from the first minute, today in full")
        XCTAssertEqual(midnight.planned, wholeWeek)
        let sunday = try XCTUnwrap(now(block, BlockSample.mondayMs + 7 * BlockSample.dayMs - 1, utc))
        XCTAssertEqual(sunday.monday, monday)
        XCTAssertEqual(sunday.today, monday.adding(6))
        XCTAssertEqual(sunday.byToday, wholeWeek)
        XCTAssertFalse(sunday.isLighter)
        XCTAssertEqual(sunday.method, "load.planned.v1")
    }

    func testABlockThatStartsOnTheMondayAfterTheClocksGoForwardCountsTodayOnTheLondonCalendar() throws {
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        // Monday 29 March 2027. The clocks went forward on Sunday 28 March, so 00:30 BST is 23:30 UTC on Sunday.
        let start = TrainingDay(number: 20_906)
        XCTAssertEqual(start.weekday, 0)
        let block = self.block(BlockSample.plan(week, start: start))
        let firstHalfHour: Int64 = 1_806_276_600_000

        let first = try XCTUnwrap(now(block, firstHalfHour, calendar))
        XCTAssertEqual(first.today, start)
        XCTAssertEqual(first.byToday, SportLoads(gym: 45 * 6))
        XCTAssertEqual(first.planned, wholeWeek)
        XCTAssertNil(now(block, firstHalfHour, utc), "in UTC it is still Sunday, before the block")

        // Sunday 4 April, 23:30 BST: the first week, all of it. An hour later it is Monday of week 2.
        let sunday = try XCTUnwrap(now(block, 1_806_877_800_000, calendar))
        XCTAssertEqual(sunday.today, start.adding(6))
        XCTAssertEqual(sunday.byToday, wholeWeek)
        let next = try XCTUnwrap(now(block, 1_806_881_400_000, calendar))
        XCTAssertEqual(next.monday, start.adding(7))
        XCTAssertEqual(next.byToday, SportLoads(gym: 45 * 6))
    }

    // MARK: PL-T2, no block, no plan

    func testOutsideABlockThereIsNoPlannedLoadNeverZero() {
        XCTAssertNil(planned(nil, week: 0))
        XCTAssertNil(byToday(nil, today: 0))
        XCTAssertNil(now(nil, BlockSample.noon(0), utc))

        let block = self.block(BlockSample.plan(week))
        XCTAssertNil(planned(block, week: -1), "the week before the block")
        XCTAssertNil(byToday(block, today: -1))
        XCTAssertNil(now(block, BlockSample.noon(-1), utc))
        XCTAssertNotNil(planned(block, week: 27), "its last week")
        XCTAssertNil(planned(block, week: 28), "the week after the block")
        XCTAssertNil(now(block, BlockSample.noon(28), utc))

        // Ended early on Wednesday: the days after the end are not counted, and from Thursday there is no plan.
        let ended = self.block(
            BlockSample.plan(week), end: BlockEnd(lastDay: monday.adding(2), endedAtMs: BlockSample.noon(2)))
        XCTAssertEqual(
            now(ended, BlockSample.noon(2), utc)?.planned,
            SportLoads(gym: 45 * 6, running: 20 * 3, bjj: 60 * 4 + 30 * 7))
        XCTAssertNil(now(ended, BlockSample.noon(3), utc))
        XCTAssertEqual(ofDay(ended, 3), [])
        XCTAssertNil(planned(ended, week: 7))

        // A week of the block without a core session is planned, at 0: it is in the block.
        let rest = self.block(BlockSample.plan([4: [BlockSample.easy(isCore: false)]]))
        XCTAssertEqual(planned(rest, week: 0), SportLoads())
    }
}
