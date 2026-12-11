import Foundation
import XCTest
@testable import TrainingStore

/// UI2-1, planned load `load.planned.v1` (D-V2-01): known answers worked out by hand and written as sums (PL-T1), and
/// no plan outside a block (PL-T2). Synthetic plans only. Every expected load is typed: a sum of literals against an
/// optional does not type-check in reasonable time.
final class PlannedLoadTests: XCTestCase {
    private let monday = BlockSample.monday
    private let gymA = UUID()
    private let gymB = UUID()
    private let typical = TypicalEffort.defaults

    /// The minutes `GymEstimate` gives the two workouts, as Today shows them.
    private var minutes: [UUID: Int64] { [gymA: 45, gymB: 50] }

    // The sessions of `week` at the default efforts, each worked out by hand.
    private let gymALoad: Int64 = 45 * 6
    private let gymBLoad: Int64 = 50 * 6
    private let bjjLoad: Int64 = 60 * 4 + 30 * 7
    private let easyLoad: Int64 = 20 * 3
    private let longLoad: Int64 = 40 * 4

    /// Mon gym A, Tue BJJ 60 + 30, Wed easy run 20, Thu gym B, Fri an optional easy run of 25, Sat long run 40,
    /// Sun free.
    private var week: [Int: [BlockSession]] {
        [
            0: [BlockSample.gym(gymA)], 1: [BlockSample.bjj()], 2: [BlockSample.easy()], 3: [BlockSample.gym(gymB)],
            4: [BlockSample.easy(25, isCore: false)], 5: [BlockSample.long()],
        ]
    }

    /// The whole of `week` with the default efforts: gym 570, running 220, BJJ 450.
    private var wholeWeek: SportLoads {
        SportLoads(gym: gymALoad + gymBLoad, running: easyLoad + longLoad, bjj: bjjLoad)
    }

    /// Monday to Wednesday of `week`.
    private var toWednesday: SportLoads { SportLoads(gym: gymALoad, running: easyLoad, bjj: bjjLoad) }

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
        PlannedLoad.plannedLoad(
            week: monday.adding(day), block: block, moves: [], efforts: efforts ?? typical, gymMinutes: minutes)
    }

    private func byToday(_ block: TrainingBlock?, today day: Int) -> SportLoads? {
        PlannedLoad.planByToday(monday.adding(day), block: block, moves: [], efforts: typical, gymMinutes: minutes)
    }

    private func ofDay(_ block: TrainingBlock, _ day: Int) -> [Int64] {
        PlannedLoad.day(monday.adding(day), block: block, efforts: typical, gymMinutes: minutes)
    }

    private func now(_ block: TrainingBlock?, _ ms: Int64, _ calendar: Calendar) -> PlannedWeek? {
        PlannedLoad.week(block, moves: [], nowMs: ms, calendar: calendar, efforts: typical, gymMinutes: minutes)
    }

    // MARK: PL-T1, known answers

    func testANormalWeekIsMinutesTimesTypicalEffortOverTheCoreSessions() {
        XCTAssertEqual(PlannedLoad.method, "load.planned.v1")
        XCTAssertEqual(
            TypicalEffort.defaults, TypicalEffort(gym: 6, easyRun: 3, longRun: 4, bjjClass: 4, bjjSparring: 7))
        let block = self.block(BlockSample.plan(week))
        XCTAssertEqual(planned(block, week: 0), wholeWeek)
        let total: Int64 = 570 + 220 + 450
        XCTAssertEqual(wholeWeek.total, total)
        XCTAssertEqual(planned(block, week: 6), wholeWeek, "any day of the week gives the same week")
        XCTAssertEqual(planned(block, week: 7), wholeWeek, "and the next week has the same plan")
        XCTAssertEqual(ofDay(block, 0), [gymALoad])
        XCTAssertEqual(ofDay(block, 6), [], "a free day")
    }

    func testTheLighterWeekHasEachEffortOneLowerAndNeverBelowOne() {
        let block = self.block(BlockSample.plan(week, weeks: 6))
        XCTAssertFalse(PlannedLoad.isLighter(monday.adding(20), in: block))
        XCTAssertTrue(PlannedLoad.isLighter(monday.adding(21), in: block), "week 4, as the block review says")
        XCTAssertTrue(PlannedLoad.isLighter(monday.adding(27), in: block))
        XCTAssertFalse(PlannedLoad.isLighter(monday.adding(28), in: block))
        let lighterGym: Int64 = 45 * 5 + 50 * 5
        let lighterRunning: Int64 = 20 * 2 + 40 * 3
        let lighterBJJ: Int64 = 60 * 3 + 30 * 6
        XCTAssertEqual(planned(block, week: 21), SportLoads(gym: lighterGym, running: lighterRunning, bjj: lighterBJJ))
        let lighterGymA: Int64 = 45 * 5
        XCTAssertEqual(ofDay(block, 21), [lighterGymA])
        XCTAssertEqual(planned(block, week: 28), wholeWeek, "week 5 is a normal week again")

        let low = TypicalEffort(gym: 1, easyRun: 1, longRun: 2, bjjClass: 1, bjjSparring: 10)
        XCTAssertEqual(low.lighter, TypicalEffort(gym: 1, easyRun: 1, longRun: 1, bjjClass: 1, bjjSparring: 9))
        let lowGym: Int64 = 45 * 1 + 50 * 1
        let lowRunning: Int64 = 20 * 1 + 40 * 1
        let lowBJJ: Int64 = 60 * 1 + 30 * 9
        XCTAssertEqual(planned(block, week: 21, efforts: low), SportLoads(gym: lowGym, running: lowRunning, bjj: lowBJJ))
    }

    func testAnOptionalSessionIsNotPlannedButItsCardSaysWhatItAdds() {
        let block = self.block(BlockSample.plan(week))
        let running: Int64 = easyLoad + longLoad
        XCTAssertEqual(planned(block, week: 0)?.running, running, "not the optional 25 minutes")
        XCTAssertEqual(byToday(block, today: 4)?.running, easyLoad)
        let optional: Int64 = 25 * 3
        XCTAssertEqual(ofDay(block, 4), [optional])
    }

    func testABJJDayIsClassAndSparringEachWithItsOwnEffort() {
        let block = self.block(BlockSample.plan([
            1: [BlockSession(.bjj(classMinutes: 45, sparringMinutes: 20))],
            3: [BlockSession(.bjj(classMinutes: 0, sparringMinutes: 30))],
        ]))
        let tuesday: Int64 = 45 * 4 + 20 * 7
        let thursday: Int64 = 0 * 4 + 30 * 7
        XCTAssertEqual(ofDay(block, 1), [tuesday])
        XCTAssertEqual(ofDay(block, 3), [thursday])
        XCTAssertEqual(planned(block, week: 0), SportLoads(bjj: tuesday + thursday))
        let parts: [[PlannedPart]] = [[
            PlannedPart(kind: .bjjClass, minutes: 45, effort: 4), PlannedPart(kind: .bjjSparring, minutes: 20, effort: 7),
        ]]
        XCTAssertEqual(PlannedLoad.dayParts(monday.adding(1), block: block, efforts: typical, gymMinutes: minutes), parts)
    }

    func testALongRunHasItsOwnEffort() {
        let block = self.block(BlockSample.plan([2: [BlockSample.easy(30)], 5: [BlockSample.long(60)]]))
        let easy: Int64 = 30 * 3
        let long: Int64 = 60 * 4
        XCTAssertEqual(ofDay(block, 2), [easy])
        XCTAssertEqual(ofDay(block, 5), [long])
        XCTAssertEqual(planned(block, week: 0), SportLoads(running: easy + long))
    }

    func testAMovedSessionCountsOnItsNewDay() {
        let plan = BlockSample.plan(week)
        var moved = plan
        // From Wednesday on, gym B is on Friday instead of Thursday.
        moved.days[3] = []
        moved.days[4] = [BlockSample.gym(gymB)] + moved.days[4]
        let block = self.block(plan, later: [version(moved, 2, from: 2)])
        XCTAssertEqual(planned(block, week: 0), wholeWeek, "the week's plan is the same")
        XCTAssertEqual(byToday(block, today: 3)?.gym, gymALoad, "not on Thursday any more")
        let both: Int64 = gymALoad + gymBLoad
        XCTAssertEqual(byToday(block, today: 4)?.gym, both, "on Friday")
        XCTAssertEqual(ofDay(block, 3), [])
        let optional: Int64 = 25 * 3
        XCTAssertEqual(ofDay(block, 4), [gymBLoad, optional])
    }

    func testAMissedSessionStaysInThePlan() {
        let block = self.block(BlockSample.plan(week))
        let results = BlockResults.days(block, records: [], today: monday.adding(2), timeZone: BlockSample.utc)
        XCTAssertEqual(results[0].sessions.map(\.state), [.missed])
        XCTAssertEqual(results[1].sessions.map(\.state), [.missed])
        XCTAssertEqual(byToday(block, today: 2), toWednesday)
        XCTAssertEqual(planned(block, week: 2), wholeWeek)
    }

    /// Through the approval of the suggestion, as on the phone: a missed session that was planned again is one
    /// commitment and counts once, on its new day (F5-02). An ordinary miss stays, and so does a missed session whose
    /// new one was taken out again.
    func testAnApprovedMoveOfAMissedSessionCountsOnceOnItsNewDay() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 2) }
        let own = WorkoutDetails.own()
        try phone.saveWorkout(own, nowMs: 3)
        // Mon gym, Thu easy run 20, Sat long run 40 and optional BJJ.
        try phone.approve(BlockSample.draft(BlockSample.plan([
            0: [BlockSample.gym(own.id)], 3: [BlockSample.easy()],
            5: [BlockSample.long(), BlockSample.bjj(isCore: false)],
        ])))
        let ownMinutes: [UUID: Int64] = [own.id: 45]
        let gym: Int64 = 45 * 6
        let running: Int64 = 20 * 3 + 40 * 4
        let wholePlan = SportLoads(gym: gym, running: running)
        func plan(_ day: Int) throws -> PlannedWeek? {
            // What Today reads: the active block and its moves, in one read.
            let read = try phone.readBlocks(day: day)
            return PlannedLoad.week(
                read.active(on: monday.adding(day)), moves: read.moves, nowMs: BlockSample.noon(day), calendar: utc,
                efforts: typical, gymMinutes: ownMinutes)
        }

        // Tuesday, and Monday's gym was missed: it stays in the plan by today.
        let missed = try XCTUnwrap(try plan(1))
        XCTAssertEqual(missed.byToday, SportLoads(gym: gym))
        XCTAssertEqual(missed.planned, wholePlan)

        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(found.rule, .missedSession)
        XCTAssertEqual(found.movedTo, monday.adding(1))
        XCTAssertTrue(try phone.approve(found, day: 1))
        let read = try phone.readBlocks(day: 1)
        XCTAssertEqual(
            read.moves,
            [BlockMove(versionID: found.draft.versionID, from: monday, to: monday.adding(1), wasMissed: true)])
        XCTAssertEqual(read.moves, try phone.facts(day: 1).moves, "the moves the suggestions have")
        let block = try XCTUnwrap(read.block)
        XCTAssertEqual(block.sessions(on: monday).count, 1, "the missed session is still on Monday")
        XCTAssertEqual(block.sessions(on: monday.adding(1)).count, 1, "and its new one is on Tuesday")

        let moved = try XCTUnwrap(try plan(1))
        XCTAssertEqual(moved.planned, wholePlan, "once, not twice")
        XCTAssertEqual(moved.byToday, SportLoads(gym: gym), "on Tuesday")
        XCTAssertEqual(
            PlannedLoad.planByToday(monday, block: block, moves: read.moves, efforts: typical, gymMinutes: ownMinutes),
            SportLoads(), "not on Monday any more")
        XCTAssertEqual(
            PlannedLoad.plannedLoad(week: monday, block: block, moves: [], efforts: typical, gymMinutes: ownMinutes),
            SportLoads(gym: gym + gym, running: running), "without its move the block has it twice")

        // Its new session taken out again: the missed one counts by itself, on Monday.
        XCTAssertTrue(try phone.approve(
            BlockSample.change(try phone.onlyBlock(), from: 1) { plan in plan.days[1] = [] }, day: 1))
        let back = try XCTUnwrap(try plan(1))
        XCTAssertEqual(back.planned, wholePlan)
        XCTAssertEqual(back.byToday, SportLoads(gym: gym))
    }

    func testTodayCountsInFullOnMondayMidweekAndSunday() throws {
        let block = self.block(BlockSample.plan(week))
        XCTAssertEqual(byToday(block, today: 0), SportLoads(gym: gymALoad))
        XCTAssertEqual(byToday(block, today: 2), toWednesday)
        XCTAssertEqual(byToday(block, today: 6), wholeWeek)
        XCTAssertEqual(byToday(block, today: 7), SportLoads(gym: gymALoad), "the next Monday starts again")

        let midnight = try XCTUnwrap(now(block, BlockSample.mondayMs, utc))
        XCTAssertEqual(midnight.byToday, SportLoads(gym: gymALoad), "from the first minute, today in full")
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
        XCTAssertEqual(first.byToday, SportLoads(gym: gymALoad))
        XCTAssertEqual(first.planned, wholeWeek)
        XCTAssertNil(now(block, firstHalfHour, utc), "in UTC it is still Sunday, before the block")

        // Sunday 4 April, 23:30 BST: the first week, all of it. An hour later it is Monday of week 2.
        let sunday = try XCTUnwrap(now(block, 1_806_877_800_000, calendar))
        XCTAssertEqual(sunday.today, start.adding(6))
        XCTAssertEqual(sunday.byToday, wholeWeek)
        let next = try XCTUnwrap(now(block, 1_806_881_400_000, calendar))
        XCTAssertEqual(next.monday, start.adding(7))
        XCTAssertEqual(next.byToday, SportLoads(gym: gymALoad))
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
        XCTAssertNotNil(byToday(block, today: 27), "its last day")
        XCTAssertNotNil(now(block, BlockSample.noon(27), utc))
        XCTAssertNil(planned(block, week: 28), "the week after the block")
        XCTAssertNil(byToday(block, today: 28))
        XCTAssertNil(now(block, BlockSample.noon(28), utc))

        // A week of the block without a core session is planned, at 0: it is in the block.
        let rest = self.block(BlockSample.plan([4: [BlockSample.easy(isCore: false)]]))
        XCTAssertEqual(planned(rest, week: 0), SportLoads())
    }

    /// Once a block is ended there is no plan at once, on its last day too, as the read of the active block has none.
    /// Plan by today is nil whenever the week's plan is. What the week had planned up to the end stays a known answer.
    func testAnEndedBlockHasNoPlanFromTheMomentItIsEnded() {
        let ended = self.block(
            BlockSample.plan(week), end: BlockEnd(lastDay: monday.adding(2), endedAtMs: BlockSample.noon(2)))
        XCTAssertNil(now(ended, BlockSample.noon(1), utc), "ended on Wednesday: none on Tuesday either")
        XCTAssertNil(now(ended, BlockSample.noon(2), utc), "nor on its last day")
        XCTAssertNil(now(ended, BlockSample.noon(3), utc))
        for day in 0...3 {
            XCTAssertNil(byToday(ended, today: day), "plan by today, day \(day)")
        }
        XCTAssertEqual(planned(ended, week: 0), toWednesday, "the days after the end are not the block's")
        XCTAssertEqual(ofDay(ended, 2), [easyLoad])
        XCTAssertEqual(ofDay(ended, 3), [])
        XCTAssertNil(planned(ended, week: 7))
    }

    /// The editor starts blocks on a Monday only; the kit takes any day. Before the first day there is no plan, also
    /// in the same week, and plan by today is nil with it.
    func testABlockThatStartsMidweekHasNoPlanBeforeItsFirstDay() throws {
        let wednesday = monday.adding(2)
        // Wed gym A, Thu easy run 20, Sun long run 40.
        let block = self.block(BlockSample.plan(
            [0: [BlockSample.gym(gymA)], 1: [BlockSample.easy()], 4: [BlockSample.long()]], start: wednesday))
        let firstWeek = SportLoads(gym: gymALoad, running: easyLoad + longLoad)
        XCTAssertNil(now(block, BlockSample.noon(0), utc), "Monday of its first week")
        XCTAssertNil(now(block, BlockSample.noon(1), utc), "Tuesday")
        XCTAssertNil(byToday(block, today: 0))
        XCTAssertNil(byToday(block, today: 1))
        XCTAssertEqual(planned(block, week: 0), firstWeek, "the week's plan is the block's days of it")

        let first = try XCTUnwrap(now(block, BlockSample.noon(2), utc))
        XCTAssertEqual(first.today, wednesday)
        XCTAssertEqual(first.monday, monday)
        XCTAssertEqual(first.byToday, SportLoads(gym: gymALoad))
        XCTAssertEqual(first.planned, firstWeek)
        XCTAssertEqual(byToday(block, today: 3), SportLoads(gym: gymALoad, running: easyLoad))
    }
}
