import Foundation
import XCTest
@testable import TrainingStore

/// F5-02 host tests for the rules that suggest a change: what is offered, and what never is.
final class BlockSuggestionsTests: XCTestCase {
    private let monday = BlockSample.monday
    private var folder: PlanFolder!
    private var phone: AppDatabase!

    override func setUpWithError() throws {
        folder = try PlanFolder()
        phone = try folder.open("phone", .phone)
    }

    override func tearDownWithError() throws {
        phone = nil
        folder = nil
    }

    private func change(_ day: Int) throws -> BlockSuggestionChange? { try phone.suggestion(day: day)?.change }

    private func approve(_ week: [Int: [BlockSession]]) throws {
        try phone.approve(BlockSample.draft(BlockSample.plan(week)))
    }

    /// Two runs a week, on Tuesday and Saturday, that follow the table: 90, 100, 110, 90, 110 and 120 minutes.
    private func growing(_ others: [Int: [BlockSession]] = [:]) -> BlockPlan {
        var plan = BlockSample.plan(others, weeks: 6)
        for (week, minutes) in [Int64(45), 50, 55, 45, 55, 60].enumerated() {
            plan.days[7 * week + 1] = [BlockSample.easy(minutes)]
            plan.days[7 * week + 5] = [BlockSample.long(minutes)]
        }
        return plan
    }

    private func running(_ plan: BlockPlan) -> [[Int64]] {
        (0..<plan.weekCount).map { week -> [Int64] in
            plan.days[(7 * week)..<(7 * week + 7)].joined().map { session -> Int64 in session.runMinutes }
                .filter { minutes -> Bool in minutes > 0 }
        }
    }

    // MARK: S1. A day falls away

    func testCoreSessionsMoveToTheNearestFreeDayAndOptionalOnesAreDropped() throws {
        try approve([
            1: [BlockSample.bjj(), BlockSample.easy(isCore: false)], 3: [BlockSample.easy(isCore: false)],
            5: [BlockSample.long()],
        ])
        XCTAssertNil(try phone.suggestion(day: 0))
        try phone.mark(1, .cannotTrain, on: 0)
        let found = try XCTUnwrap(try phone.suggestion(day: 0))
        XCTAssertEqual(found.rule, .dayFallsAway)
        XCTAssertEqual(found.change, .move([BlockSample.bjj()], to: monday.adding(2)), "the later one of two as near")
        XCTAssertEqual(found.draft.effectiveDay, monday.adding(1), "the first day that differs")
        var expected = try phone.onlyBlock().plan
        expected.days[1] = []
        expected.days[2] = [BlockSample.bjj()]
        XCTAssertEqual(found.draft.plan, expected)

        // A marked day takes nothing, and a day that is over neither.
        try phone.mark(2, .cannotTrain, on: 0)
        XCTAssertEqual(try change(0), .move([BlockSample.bjj()], to: monday))
        XCTAssertEqual(try change(1), .move([BlockSample.bjj()], to: monday.adding(4)))
        try phone.mark(1, nil, on: 0)
        XCTAssertNil(try phone.suggestion(day: 0), "a free day can fall away without a change")

        try phone.mark(3, .cannotTrain, on: 0)
        XCTAssertEqual(try change(0), .drop([BlockSample.easy(isCore: false)], on: monday.adding(3)))
    }

    func testATemplateGetsShorterByItsOwnRuleAndIsMadeOnce() throws {
        var setup = BlockSetup(startDay: monday)
        setup.gymDays = [0, 2]
        try phone.approve(try BlockRules.draft(
            setup, library: try phone.planLibrary(), blockID: UUID(), versionID: UUID()))
        let before = try phone.onlyBlock().plan
        try phone.mark(0, .gymTime(60), on: 0)
        XCTAssertNil(try phone.suggestion(day: 0), "it fits")
        try phone.mark(0, .gymTime(45), on: 0)
        let found = try XCTUnwrap(try phone.suggestion(day: 0))
        XCTAssertEqual(found.change, .shorterGym(on: monday))
        let workout = try XCTUnwrap(found.draft.newWorkouts.first)
        XCTAssertEqual(workout.details.name, "Gym A 2")
        XCTAssertEqual(workout.details.lines, BlockTemplate.gymA.short)
        var expected = before
        expected.days[0] = [BlockSample.gym(workout.details.id)]
        XCTAssertEqual(found.draft.plan, expected, "that day only")
        XCTAssertTrue(try phone.approve(found, day: 0))
        XCTAssertNil(try phone.suggestion(day: 0))

        // Gym B in 30 minutes: without its last sets, and with its rests.
        try phone.mark(2, .gymTime(30), on: 0)
        let shorter = try XCTUnwrap(try phone.suggestion(day: 0)?.draft.newWorkouts.first)
        XCTAssertEqual(shorter.droppedSets, 7)
        XCTAssertEqual(shorter.details.lines.map(\.workingSets), [2, 3, 2])
        XCTAssertEqual(shorter.details.lines.map(\.restSeconds), [120, 90, 75])
        try phone.mark(2, nil, on: 0)

        try phone.mark(7, .gymTime(45), on: 0)
        let again = try XCTUnwrap(try phone.suggestion(day: 0))
        XCTAssertEqual(again.draft.newWorkouts, [], "the library has it already")
        XCTAssertEqual(again.draft.plan.days[7], [BlockSample.gym(workout.details.id)])
    }

    func testAnOwnWorkoutMovesOrMakesRoomForATemplateAndIsNeverCut() throws {
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 10) }
        // About 38 minutes.
        var own = WorkoutDetails(name: "Own", lines: [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)])
        for index in own.lines.indices { own.lines[index].workingSets = 5 }
        try phone.saveWorkout(own, nowMs: 11)
        try approve([0: [BlockSample.gym(own.id)], 1: [BlockSample.bjj()]])
        try phone.mark(0, .gymTime(30), on: 0)
        XCTAssertEqual(try change(0), .move([BlockSample.gym(own.id)], to: monday.adding(2)))
        try phone.mark(2, .gymTime(30), on: 0)
        XCTAssertEqual(
            try change(0), .move([BlockSample.gym(own.id)], to: monday.adding(3)), "there is no time for it on Wednesday")

        for day in 3...6 { try phone.mark(day, .cannotTrain, on: 0) }
        let found = try XCTUnwrap(try phone.suggestion(day: 0))
        XCTAssertEqual(found.change, .shorterGym(on: monday))
        let template = try XCTUnwrap(found.draft.newWorkouts.first?.details)
        XCTAssertEqual(template.name, "Gym A")
        XCTAssertLessThanOrEqual(GymEstimate.seconds(template.lines), 1_800)
        XCTAssertEqual(found.draft.plan.days[0], [BlockSample.gym(template.id)])
        XCTAssertEqual(found.draft.plan.days[7], [BlockSample.gym(own.id)])
        XCTAssertTrue(try phone.approve(found, day: 0))
        XCTAssertEqual(try phone.planLibrary().workouts.first?.details, own)
    }

    // MARK: S2. A missed session

    func testAMissedSessionGoesToAFreeDayOfItsWeekAndStaysMissedOnItsOwn() throws {
        try approve([0: [BlockSample.bjj()], 5: [BlockSample.long()]])
        XCTAssertNil(try phone.suggestion(day: 0), "today is not over")
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(found.rule, .missedSession)
        XCTAssertEqual(found.change, .move([BlockSample.bjj()], to: monday.adding(1)))
        XCTAssertEqual(found.missed, BlockPlace(day: monday, place: 0))
        XCTAssertTrue(try phone.approve(found, day: 1))
        XCTAssertEqual(try phone.facts(day: 1).results[0].sessions.map(\.state), [.missed])
        XCTAssertNil(try phone.suggestion(day: 1))

        // Missed there too: it is still one session, not two.
        let again = try XCTUnwrap(try phone.suggestion(day: 2))
        XCTAssertEqual(again.missed, BlockPlace(day: monday.adding(1), place: 0))
        XCTAssertEqual(again.change, .move([BlockSample.bjj()], to: monday.adding(2)))
    }

    func testMissedWorkIsNeverStackedAndNeverGoesToAnotherWeek() throws {
        try approve([0: [BlockSample.bjj()], 6: [BlockSample.easy()]])
        XCTAssertEqual(try change(5), .move([BlockSample.bjj()], to: monday.adding(5)))
        XCTAssertNil(try phone.suggestion(day: 6), "Sunday has a session, and Tuesday is next week")
        XCTAssertNil(try phone.suggestion(day: 7))
    }

    func testASessionTheOwnerAddedTakesThePlaceOfTheMissedOne() throws {
        try approve([0: [BlockSample.bjj()], 5: [BlockSample.long()]])
        try phone.approve(
            BlockSample.change(try phone.onlyBlock(), from: 2) { plan in plan.days[2] = [BlockSample.bjj()] }, day: 1)
        XCTAssertNil(try phone.suggestion(day: 1))
    }

    func testAMissedRunNeedsAReadOfHealthAfterItsDay() throws {
        try approve([0: [BlockSample.easy()], 5: [BlockSample.long()]])
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        XCTAssertNil(try phone.suggestion(day: 2), "runs are not connected")
        try phone.readRuns(day: 0)
        XCTAssertNil(try phone.suggestion(day: 2), "the run may be there by now")
        try phone.readRuns(day: 2)
        XCTAssertEqual(try change(2), .move([BlockSample.easy()], to: monday.adding(2)))
    }

    // MARK: S3. Running was not kept up

    func testRunningHoldsAndGoesOnByTheTable() throws {
        try phone.approve(BlockSample.draft(growing()))
        try phone.addRun(atMs: BlockSample.noon(1), minutes: 44)
        XCTAssertNil(try phone.suggestion(day: 7), "runs are not connected")
        try phone.readRuns(day: 6)
        XCTAssertNil(try phone.suggestion(day: 7), "Sunday's run may be missing")
        try phone.readRuns(day: 7)
        let found = try XCTUnwrap(try phone.suggestion(day: 7))
        XCTAssertEqual(found.rule, .runningNotKeptUp)
        XCTAssertEqual(found.change, .holdRunning(minutes: 90))
        // 90, then 99, 81, 99 and 108, each rounded down to 5.
        XCTAssertEqual(running(found.draft.plan), [[45, 45], [45, 45], [50, 45], [40, 40], [50, 45], [55, 50]])
        XCTAssertTrue(try phone.approve(found, day: 7))
        XCTAssertNil(try phone.suggestion(day: 7))
    }

    func testHalfOfTheRunningIsEnough() throws {
        try phone.approve(BlockSample.draft(growing()))
        try phone.addRun(atMs: BlockSample.noon(1), minutes: 45)
        try phone.readRuns(day: 7)
        XCTAssertNil(try phone.suggestion(day: 7))
    }

    func testNoRunsOrARunWithoutATimeSayNothing() throws {
        try phone.approve(BlockSample.draft(growing()))
        try phone.readRuns(day: 7)
        XCTAssertNil(try phone.suggestion(day: 7), "Health may not give access")
        try phone.addRun(atMs: BlockSample.noon(1), minutes: nil)
        XCTAssertNil(try phone.suggestion(day: 7))
    }

    func testARunThatIsDoneStaysAndNoWeekGetsMore() throws {
        var plan = growing()
        plan.days[15] = [BlockSample.easy(30)]
        plan.days[19] = [BlockSample.long(30)]
        try phone.approve(BlockSample.draft(plan))
        try phone.addRun(atMs: BlockSample.noon(1), minutes: 44)
        try phone.addRun(atMs: BlockSample.noon(8), minutes: 50)
        try phone.readRuns(day: 9)
        let found = try XCTUnwrap(try phone.suggestion(day: 9))
        XCTAssertEqual(running(found.draft.plan), [[45, 45], [50, 40], [30, 30], [40, 40], [50, 45], [55, 50]])
        XCTAssertEqual(found.draft.effectiveDay, monday.adding(12))
    }

    // MARK: S4. Take it easier

    func testSevenEasierDays() throws {
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 10) }
        let workout = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)])
        try phone.saveWorkout(workout, nowMs: 11)
        let gym = BlockSample.gym(workout.id)
        let plan = growing([0: [gym], 3: [BlockSample.bjj(isCore: false)], 4: [gym]])
        try phone.approve(BlockSample.draft(plan))
        let found = try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 7)))
        var expected = plan
        expected.days[8] = [BlockSample.easy(45)]
        expected.days[10] = []
        expected.days[12] = [BlockSample.long(45)]
        expected.efforts[1] = BlockEffort(3, 4)
        XCTAssertEqual(found.draft.plan, expected)
        XCTAssertTrue(try phone.approve(found, day: 7))
        XCTAssertNil(BlockSuggestions.easier(try phone.facts(day: 7)), "there is nothing left to make easier")

        // A day later the 7 days reach Monday of week 3. Week 2 is not made easier twice.
        let next = try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 8)))
        expected.efforts[2] = BlockEffort(3, 3)
        XCTAssertEqual(next.draft.plan, expected)
    }

    // MARK: A3. The hard limits

    func testNoSuggestionBreaksAHardLimit() throws {
        // L3: after Sunday comes Monday's long run.
        try approve([0: [BlockSample.long(20)], 5: [BlockSample.long()]])
        try phone.mark(5, .cannotTrain, on: 4)
        XCTAssertEqual(try change(4), .move([BlockSample.long()], to: monday.adding(4)))
        XCTAssertNil(try phone.suggestion(day: 5), "Sunday is the only day left")
        try phone.mark(26, .cannotTrain, on: 26)
        XCTAssertEqual(try change(26), .move([BlockSample.long()], to: monday.adding(27)), "the block's last Sunday")

        // L1: the only free day stays free.
        let full = try folder.open("full", .phone)
        let bjj = [BlockSample.bjj()]
        try full.approve(BlockSample.draft(BlockSample.plan([0: bjj, 1: bjj, 2: bjj, 3: bjj, 4: bjj, 5: bjj])))
        XCTAssertNil(try full.suggestion(day: 1))

        // L5: 90 minutes is the most in week 1, the missed run included.
        let runner = try folder.open("runner", .phone)
        try runner.approve(BlockSample.draft(BlockSample.plan([0: [BlockSample.easy(40)], 5: [BlockSample.long(50)]])))
        try runner.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try runner.readRuns(day: 2)
        XCTAssertNil(try runner.suggestion(day: 2))
    }

    /// L3 across two blocks.
    func testALongRunNeverMovesToTheDayAfterAnotherBlocksLongRun() throws {
        for hasEarlierBlock in [false, true] {
            let store = try folder.open("two blocks \(hasEarlierBlock)", .phone)
            if hasEarlierBlock { try store.approve(BlockSample.draft(BlockSample.plan([6: [BlockSample.long()]]))) }
            let start = monday.adding(28)
            try store.approve(BlockSample.draft(BlockSample.plan([1: [BlockSample.long()]], start: start)), day: 28)
            for day in 29...34 { try store.mark(day, .cannotTrain, on: 28) }
            XCTAssertEqual(
                try store.suggestion(day: 28)?.change, hasEarlierBlock ? nil : .move([BlockSample.long()], to: start))
        }
    }

    // MARK: A4. What is done

    func testWhatIsDoneTodayStays() throws {
        try approve([1: [BlockSample.bjj(), BlockSample.easy()], 5: [BlockSample.long()]])
        try phone.trainBJJ(atMs: BlockSample.noon(1) - 7_200_000)
        try phone.mark(1, .cannotTrain, on: 1)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(found.change, .move([BlockSample.easy()], to: monday.adding(2)))
        XCTAssertEqual(found.draft.plan.days[1], [BlockSample.bjj()])
        XCTAssertTrue(try phone.approve(found, day: 1))
        XCTAssertEqual(try phone.facts(day: 1).results[1].sessions.map(\.state), [.done])
        XCTAssertNil(try phone.suggestion(day: 1))
    }

    /// The run of Wednesday was started from Saturday's plan. A run moved to Thursday or Friday would be nearer
    /// to it than Saturday, and take it.
    func testNoMoveTakesARecordAwayFromItsSession() throws {
        try approve([2: [BlockSample.easy()], 5: [BlockSample.long()]])
        try phone.turnPlannedRuns(on: true)
        let block = try phone.onlyBlock()
        let run = try phone.addRun(atMs: BlockSample.noon(2) - 14_400_000, minutes: 40)
        let saturday = PlannedRun.planID(versionID: block.versions[0].id, day: monday.adding(5), place: 0)
        XCTAssertTrue(try phone.recordRunPlans([run: saturday], while: block))
        XCTAssertEqual(try phone.facts(day: 2).results[5].sessions.map(\.state), [.done])
        try phone.mark(2, .cannotTrain, on: 2)
        let found = try XCTUnwrap(try phone.suggestion(day: 2))
        XCTAssertEqual(found.change, .move([BlockSample.easy()], to: monday.adding(6)))
        XCTAssertTrue(try phone.approve(found, day: 2))
        XCTAssertEqual(try phone.facts(day: 2).results[5].sessions.map(\.state), [.done])
    }

    // MARK: A7. A week as planned

    func testAWeekAsPlannedSuggestsNothing() throws {
        try phone.approve(BlockSample.draft(growing([3: [BlockSample.bjj()]])))
        for day in 0...7 {
            if day == 1 || day == 5 { try phone.addRun(atMs: BlockSample.noon(day) - 7_200_000, minutes: 45) }
            if day == 3 { try phone.trainBJJ(atMs: BlockSample.noon(day) - 7_200_000) }
            try phone.readRuns(day: day)
            let read = try phone.readBlocks(day: day)
            let stored = try dumpAll(phone)
            XCTAssertNil(try phone.suggestion(day: day), "day \(day)")
            XCTAssertEqual(try phone.readBlocks(day: day), read)
            XCTAssertEqual(try dumpAll(phone), stored)
        }
    }

    // MARK: A8. The owner's calendar

    func testDaysAndWeeksEndAtLocalMidnightAlsoWhenTheClockChanges() throws {
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        // Monday 19 October 2026, 00:00 BST; the week has 169 hours.
        let start: Int64 = 1_792_364_400_000
        let hour: Int64 = 3_600_000
        let first = TrainingDay(start, timeZone: london)
        try phone.approveBlock(
            BlockSample.draft(BlockSample.plan([0: [BlockSample.bjj()]], start: first)), timeZone: london, nowMs: start)
        func offered(_ nowMs: Int64) throws -> BlockSuggestionChange? {
            BlockSuggestions.next(try XCTUnwrap(try phone.blockFacts(timeZone: london, nowMs: nowMs)))?.change
        }
        XCTAssertNil(try offered(start + 24 * hour - 1))
        XCTAssertEqual(try offered(start + 24 * hour), .move([BlockSample.bjj()], to: first.adding(1)))
        XCTAssertEqual(try offered(start + 169 * hour - 1), .move([BlockSample.bjj()], to: first.adding(6)))
        XCTAssertNil(try offered(start + 169 * hour), "a new week")
    }

    func testLastWeeksRunningIsThatOfTheLocalWeek() throws {
        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3_600))
        try phone.approve(BlockSample.draft(growing()))
        try phone.addRun(atMs: BlockSample.noon(1), minutes: 30)
        // Monday 02:00 in UTC is Sunday evening there.
        try phone.addRun(atMs: BlockSample.mondayMs + 7 * BlockSample.dayMs + 7_200_000, minutes: 30)
        try phone.readRuns(day: 8)
        XCTAssertEqual(try phone.suggestion(day: 8)?.rule, .runningNotKeptUp)
        let there = try XCTUnwrap(try phone.blockFacts(timeZone: west, nowMs: BlockSample.noon(8)))
        XCTAssertEqual(there.lastWeekRunMs, 3_600_000)
        XCTAssertNil(BlockSuggestions.next(there))
    }

    // MARK: Any week

    private func pick(_ count: Int, _ random: inout SplitMix64) -> Int { Int.random(in: 0..<count, using: &random) }

    private func anySession(_ workouts: [LibraryWorkout], _ random: inout SplitMix64) -> BlockSession {
        let isCore = pick(4, &random) > 0
        switch pick(4, &random) {
        case 0: return BlockSample.gym(workouts[pick(workouts.count, &random)].id, isCore: isCore)
        case 1: return BlockSample.bjj(isCore: isCore)
        case 2: return BlockSample.easy(Int64(10 + 5 * pick(4, &random)), isCore: isCore)
        default: return BlockSample.long(30)
        }
    }

    /// Any block that can be approved, with any training, marks and running. Nil when the plan breaks a limit.
    private func anyFacts(_ library: PlanLibrary, _ random: inout SplitMix64) -> BlockFacts? {
        var week: [Int: [BlockSession]] = [:]
        for _ in 0..<5 {
            let count = 1 + pick(2, &random)
            week[pick(7, &random)] = (0..<count).map { _ -> BlockSession in anySession(library.workouts, &random) }
        }
        let plan = BlockSample.plan(week, weeks: 4 + pick(3, &random))
        let draft = BlockSample.draft(plan)
        guard BlockRules.problems(plan, from: monday, seconds: draft.gymSeconds(library)).isEmpty else { return nil }
        let version = BlockRecords.makeVersion(
            draft, words: (name: plan.name, goal: plan.goal), approvedAtMs: BlockSample.mondayMs)
        let block = TrainingBlock(
            id: draft.blockID, startDay: monday, weekCount: plan.weekCount, versions: [version], end: nil)
        let today = pick(plan.days.count, &random)
        var records: [BlockRecord] = []
        for day in 0...today where pick(2, &random) == 0 {
            let sport = [Sport.gym, .running, .bjj][pick(3, &random)]
            records.append(BlockRecord(
                id: UUID(), sport: sport, startedAtMs: BlockSample.noon(day),
                libraryWorkoutID: sport == .gym ? library.workouts[pick(library.workouts.count, &random)].id : nil))
        }
        var marks: [BlockMarkedDay] = []
        for day in today..<min(today + 14, plan.days.count) where pick(5, &random) == 0 {
            let mark = pick(2, &random) == 0 ? BlockDayMark.cannotTrain : .gymTime(BlockDayMark.gymTimes[pick(3, &random)])
            marks.append(BlockMarkedDay(day: monday.adding(day), mark: mark, markedAtMs: 1))
        }
        return BlockFacts(
            today: monday.adding(today), timeZone: BlockSample.utc, block: block,
            results: BlockResults.days(block, records: records, today: monday.adding(today), timeZone: BlockSample.utc),
            marks: marks, library: library, runsReadOn: monday.adding(today),
            lastWeekRunMs: Int64(pick(60, &random)) * 60_000, followsLongRun: false, declined: [], moved: [], eased: [])
    }

    func testEverySuggestionKeepsTheLimitsThePastWhatIsDoneAndTheRunning() {
        let lines = [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)]
        let library = PlanLibrary(
            exercises: [], gyms: [],
            workouts: [
                LibraryWorkout(details: WorkoutDetails(name: "Own", lines: lines), isArchived: false),
                LibraryWorkout(details: WorkoutDetails(name: "Gym A", lines: BlockTemplate.gymA.long), isArchived: false),
            ],
            revision: 0, acknowledgedRevision: 0)
        var random = SplitMix64(state: 52)
        var found = 0
        for round in 0..<600 {
            guard let facts = anyFacts(library, &random) else { continue }
            let plan = facts.block.plan
            let today = facts.today.days(since: monday)
            let versionID = UUID()
            let next = BlockSuggestions.next(facts, versionID: versionID)
            XCTAssertEqual(BlockSuggestions.next(facts, versionID: versionID), next, "A6")
            XCTAssertEqual(BlockSuggestions.next(facts)?.key, next?.key, "A6")
            for suggestion in [next, BlockSuggestions.easier(facts)].compactMap({ item -> BlockSuggestion? in item }) {
                found += 1
                let changed = suggestion.draft.plan
                let problems = BlockRules.problems(
                    changed, from: suggestion.draft.effectiveDay, seconds: suggestion.draft.gymSeconds(library))
                XCTAssertEqual(problems, [], "A3, round \(round)")
                XCTAssertGreaterThanOrEqual(suggestion.draft.effectiveDay, facts.today)
                XCTAssertEqual(Array(changed.days.prefix(today)), Array(plan.days.prefix(today)), "A4, round \(round)")
                for (index, result) in facts.results.enumerated() {
                    for item in result.sessions where item.state == .done {
                        XCTAssertTrue(changed.days[index].contains(item.session), "A4, round \(round)")
                    }
                }
                if case .move(_, to: let day) = suggestion.change {
                    XCTAssertEqual(plan.days[day.days(since: monday)], [], "A5, round \(round)")
                }
                let missedIndex = suggestion.missed.map { place -> Int in place.day.days(since: monday) }
                for week in 0..<plan.weekCount {
                    let days = (7 * week)..<(7 * week + 7)
                    var most = plan.days[days].joined().reduce(Int64(0)) { sum, session -> Int64 in sum + session.runMinutes }
                    var count = plan.days[days].joined().count
                    // The missed one stays on its day: it counts once.
                    if let missed = suggestion.missed, let index = missedIndex, days.contains(index) {
                        most += plan.days[index][missed.place].runMinutes
                        count += 1
                    }
                    let running = changed.days[days].joined().reduce(Int64(0)) { sum, session -> Int64 in
                        sum + session.runMinutes
                    }
                    XCTAssertLessThanOrEqual(running, most, "A5, round \(round)")
                    XCTAssertLessThanOrEqual(changed.days[days].joined().count, count, "A5, round \(round)")
                }
            }
        }
        XCTAssertGreaterThan(found, 100)
    }
}
