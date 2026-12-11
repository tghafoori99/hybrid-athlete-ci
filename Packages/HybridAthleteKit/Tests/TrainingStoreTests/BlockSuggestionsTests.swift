import Foundation
import XCTest
@testable import TrainingStore

/// F5-02 host tests for the rules that suggest a change: what is offered, and what never is.
final class BlockSuggestionsTests: XCTestCase {
    private let monday = BlockSample.monday
    private let own = WorkoutDetails.own()
    private var gym: BlockSession { BlockSample.gym(own.id) }
    private var folder: PlanFolder!
    private var phone: AppDatabase!

    override func setUpWithError() throws {
        folder = try PlanFolder()
        phone = try folder.open("phone", .phone)
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 10) }
        try phone.saveWorkout(own, nowMs: 11)
    }

    override func tearDownWithError() throws {
        phone = nil
        folder = nil
    }

    private func change(_ day: Int) throws -> BlockSuggestionChange? { try phone.suggestion(day: day)?.change }

    private func move(
        _ sessions: [BlockSession], to day: Int, without dropped: [BlockSession] = []
    ) -> BlockSuggestionChange {
        .move(sessions, to: monday.adding(day), without: dropped)
    }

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
        let optional = BlockSample.easy(isCore: false)
        try approve([1: [gym, optional], 3: [optional], 5: [BlockSample.long()]])
        XCTAssertNil(try phone.suggestion(day: 0))
        try phone.mark(1, .cannotTrain, on: 0)
        let found = try XCTUnwrap(try phone.suggestion(day: 0))
        XCTAssertEqual(found.rule, .dayFallsAway)
        XCTAssertEqual(found.change, move([gym], to: 2, without: [optional]), "the later one of two as near")
        XCTAssertEqual(found.draft.effectiveDay, monday)
        var expected = try phone.onlyBlock().plan
        expected.days[1] = []
        expected.days[2] = [gym]
        XCTAssertEqual(found.draft.plan, expected)

        // A marked day takes nothing, and a day that is over neither.
        try phone.mark(2, .cannotTrain, on: 0)
        XCTAssertEqual(try change(0), move([gym], to: 0, without: [optional]))
        XCTAssertEqual(try change(1), move([gym], to: 4, without: [optional]))
        try phone.mark(1, nil, on: 0)
        XCTAssertNil(try phone.suggestion(day: 0), "a free day can fall away without a change")

        try phone.mark(3, .cannotTrain, on: 0)
        XCTAssertEqual(try change(0), .drop([optional], on: monday.adding(3)))
    }

    /// Classes have fixed times.
    func testBJJIsTakenOutOfAMarkedDayAndNeverMoved() throws {
        let bjj = BlockSample.bjj()
        try approve([1: [gym, bjj], 3: [bjj], 5: [BlockSample.long()]])
        try phone.mark(3, .cannotTrain, on: 0)
        XCTAssertEqual(try change(0), .drop([bjj], on: monday.adding(3)))
        try phone.mark(1, .cannotTrain, on: 0)
        XCTAssertEqual(try change(0), move([gym], to: 2, without: [bjj]))
        for day in [0, 2, 4, 6] { try phone.mark(day, .cannotTrain, on: 0) }
        XCTAssertEqual(try change(0), .drop([bjj], on: monday.adding(1)), "no day is left for the gym session")
        for day in 0...6 { try phone.mark(day, nil, on: 0) }

        XCTAssertEqual(try change(2), move([gym], to: 2), "missed BJJ is not planned again")
        XCTAssertNil(BlockSuggestions.next(try facts(BlockSample.plan([1: [bjj]]), today: 2)))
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

        // Without its last set Gym A still is a form of the template, but the owner made it so.
        let gymA = try XCTUnwrap(before.days[7].first)
        var edited = try XCTUnwrap(
            try phone.planLibrary().workouts.first { item -> Bool in item.id == gymA.workoutID }).details
        edited.lines[edited.lines.count - 1].workingSets -= 1
        XCTAssertEqual(edited.lines, BlockRules.fitted(BlockTemplate.gymA.long, limit: 58).lines)
        try phone.saveWorkout(edited, nowMs: BlockSample.noon(0) + 1)
        XCTAssertEqual(try change(0), move([gymA], to: 8))
    }

    func testAnOwnWorkoutMovesOrMakesRoomForATemplateAndIsNeverCut() throws {
        // About 38 minutes.
        let longer = WorkoutDetails.own(own.id, sets: 5)
        try phone.saveWorkout(longer, nowMs: 12)
        try approve([0: [gym], 1: [BlockSample.bjj()]])
        try phone.mark(0, .gymTime(30), on: 0)
        XCTAssertEqual(try change(0), move([gym], to: 2))
        try phone.mark(2, .gymTime(30), on: 0)
        XCTAssertEqual(try change(0), move([gym], to: 3), "there is no time for it on Wednesday")

        for day in 3...6 { try phone.mark(day, .cannotTrain, on: 0) }
        let found = try XCTUnwrap(try phone.suggestion(day: 0))
        XCTAssertEqual(found.change, .shorterGym(on: monday))
        let template = try XCTUnwrap(found.draft.newWorkouts.first?.details)
        XCTAssertEqual(template.name, "Gym A")
        XCTAssertLessThanOrEqual(GymEstimate.seconds(template.lines), 1_800)
        XCTAssertEqual(found.draft.plan.days[0], [BlockSample.gym(template.id)])
        XCTAssertEqual(found.draft.plan.days[7], [gym])
        XCTAssertTrue(try phone.approve(found, day: 0))
        XCTAssertEqual(try phone.planLibrary().workouts.first?.details, longer)
    }

    // MARK: S2. Missed sessions

    func testMissedSessionsGoToAFreeDayOfTheirWeekAndStayMissedOnTheirOwn() throws {
        try approve([0: [gym], 5: [BlockSample.long()]])
        XCTAssertNil(try phone.suggestion(day: 0), "today is not over")
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(found.rule, .missedSession)
        XCTAssertEqual(found.change, move([gym], to: 1))
        XCTAssertEqual(found.movedFrom, monday)
        XCTAssertTrue(try phone.approve(found, day: 1))
        XCTAssertEqual(try phone.facts(day: 1).results[0].sessions.map(\.state), [.missed])
        XCTAssertNil(try phone.suggestion(day: 1))

        // Missed there too: it is still one session, not two.
        let again = try XCTUnwrap(try phone.suggestion(day: 2))
        XCTAssertEqual(again.movedFrom, monday.adding(1))
        XCTAssertEqual(again.change, move([gym], to: 2))
    }

    func testTheMissedSessionsOfADayGoTogether() throws {
        try approve([0: [BlockSample.easy(), gym], 5: [BlockSample.long()]])
        XCTAssertNil(try phone.suggestion(day: 1), "the run may have been done, and the gym session does not go alone")
        XCTAssertNotNil(BlockSuggestions.easier(try phone.facts(day: 1)))
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try phone.recordHealthRunsConnected(nowMs: BlockSample.noon(1))
        XCTAssertNil(BlockSuggestions.easier(try phone.facts(day: 1)), "the first read has not come to its end")
        try phone.readRuns(day: 1)
        XCTAssertEqual(try change(1), move([BlockSample.easy(), gym], to: 1))
    }

    func testMissedWorkIsNeverStackedAndNeverGoesToAnotherWeek() throws {
        try approve([0: [gym], 6: [BlockSample.easy()]])
        XCTAssertEqual(try change(5), move([gym], to: 5))
        XCTAssertNil(try phone.suggestion(day: 6), "Sunday has a session, and Tuesday is next week")
        XCTAssertNil(try phone.suggestion(day: 7))
    }

    /// Monday's session is planned again for Thursday. Done on Tuesday it counts for Monday, and Thursday's is not missed.
    func testAMakeUpThatIsDoneEarlyIsNotOfferedAgainAndAMissedOneIs() throws {
        let optional = [BlockSample.bjj(isCore: false)]
        let sessions: [(session: BlockSession, sport: Sport)] = [(gym, .gym), (BlockSample.easy(), .running)]
        for (session, sport) in sessions {
            let name = sport.rawValue
            let tuesday = try facts(BlockSample.plan([0: [session], 1: optional, 2: optional]), today: 1)
            let found = try XCTUnwrap(BlockSuggestions.next(tuesday), name)
            XCTAssertEqual(found.change, move([session], to: 3), name)
            let block = TrainingBlock(
                id: tuesday.block.id, startDay: monday, weekCount: 4,
                versions: tuesday.block.versions + [version(found.draft, atMs: BlockSample.noon(1) - 1)], end: nil)
            let moves = [
                BlockMove(versionID: found.draft.versionID, from: monday, to: monday.adding(3), wasMissed: true),
            ]

            let early = facts(block, [training(sport, day: 1)], today: 4, moves: moves)
            let states = [0, 3].map { day -> BlockSessionState? in early.results[day].sessions.first?.state }
            XCTAssertEqual(states, [.done, .missed], name)
            XCTAssertNil(BlockSuggestions.next(early), name)

            let missed = facts(block, [], today: 4, moves: moves)
            XCTAssertEqual(BlockSuggestions.next(missed)?.change, move([session], to: 4), "missed twice, \(name)")
        }
    }

    /// Three runs are planned, then only Monday's. It is missed, and the owner adds Wednesday's again.
    func testAfterALaterApprovalAMissedSessionIsNotOffered() throws {
        let run = [BlockSample.easy()]
        try phone.approve(BlockSample.draft(BlockSample.plan([0: run, 2: run, 4: run])), day: -3)
        try phone.approve(BlockSample.change(try phone.onlyBlock(), from: 0) { plan in
            plan.days[2] = []
            plan.days[4] = []
        }, day: -2)
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try phone.readRuns(day: 1)
        XCTAssertEqual(try change(1), move(run, to: 1))
        try phone.approve(BlockSample.change(try phone.onlyBlock(), from: 1) { plan in plan.days[2] = run }, day: 1)
        XCTAssertNil(try phone.suggestion(day: 1))
    }

    func testAMissedRunNeedsAReadOfHealthAfterItsDay() throws {
        try approve([0: [BlockSample.easy()], 5: [BlockSample.long()]])
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        XCTAssertNil(try phone.suggestion(day: 2), "runs are not connected")
        try phone.readRuns(day: 0)
        XCTAssertNil(try phone.suggestion(day: 2), "the run may be there by now")
        try phone.readRuns(day: 2)
        XCTAssertEqual(try change(2), move([BlockSample.easy()], to: 2))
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
        // 90, then 99, 81, 99 and 108, each rounded down to 5.
        XCTAssertEqual(found.change, .holdRunning([
            BlockWeekMinutes(week: 2, before: 100, after: 90), BlockWeekMinutes(week: 3, before: 110, after: 95),
            BlockWeekMinutes(week: 4, before: 90, after: 80), BlockWeekMinutes(week: 5, before: 110, after: 95),
            BlockWeekMinutes(week: 6, before: 120, after: 105),
        ]))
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

    func testARunThatIsDoneStaysNoWeekGetsMoreAndOtherMinutesAreANewQuestion() throws {
        var plan = growing()
        plan.days[15] = [BlockSample.easy(30)]
        plan.days[19] = [BlockSample.long(30)]
        try phone.approve(BlockSample.draft(plan))
        try phone.addRun(atMs: BlockSample.noon(1), minutes: 44)
        try phone.readRuns(day: 7)
        let first = try XCTUnwrap(try phone.suggestion(day: 7))
        XCTAssertEqual(running(first.draft.plan)[1], [45, 45])
        try phone.declineSuggestion(first, nowMs: BlockSample.noon(7))
        XCTAssertNil(try phone.suggestion(day: 7))

        try phone.addRun(atMs: BlockSample.noon(8), minutes: 50)
        try phone.readRuns(day: 9)
        let found = try XCTUnwrap(try phone.suggestion(day: 9))
        XCTAssertEqual(running(found.draft.plan), [[45, 45], [50, 40], [30, 30], [40, 40], [50, 45], [55, 50]])

        try phone.addRun(atMs: BlockSample.noon(12), minutes: 50)
        try phone.readRuns(day: 13)
        XCTAssertNil(try phone.suggestion(day: 13), "this week's running is done")
    }

    /// The missed run stays on Monday, so it is in the week twice.
    func testAMissedRunThatWasPlannedAgainCountsOnce() throws {
        var plan = BlockSample.plan([0: [BlockSample.easy(10)], 3: [BlockSample.easy(20)], 5: [BlockSample.long(30)]])
        plan.days[10] = [BlockSample.easy(30)]
        plan.days[12] = [BlockSample.long(40)]
        try phone.approve(BlockSample.draft(plan))
        try phone.addRun(atMs: BlockSample.noon(3), minutes: 20)
        try phone.readRuns(day: 8)
        let missed = try XCTUnwrap(try phone.suggestion(day: 8))
        XCTAssertEqual(missed.change, move([BlockSample.easy(10)], to: 8))
        XCTAssertTrue(try phone.approve(missed, day: 8))
        let held = try XCTUnwrap(try phone.suggestion(day: 8))
        XCTAssertEqual(held.change, .holdRunning([
            BlockWeekMinutes(week: 2, before: 80, after: 60), BlockWeekMinutes(week: 4, before: 60, after: 50),
        ]))
        XCTAssertEqual(running(held.draft.plan)[1], [10, 10, 20, 30])
    }

    /// Monday's run is planned again for Wednesday and done on Tuesday, so it counts for Monday. Wednesday's is still
    /// in the plan.
    func testAMakeUpThatIsDoneEarlyCountsOnce() throws {
        var plan = BlockSample.plan([0: [BlockSample.easy(10)], 3: [BlockSample.easy(20)], 5: [BlockSample.long(30)]])
        plan.days[10] = [BlockSample.easy(30)]
        plan.days[12] = [BlockSample.long(40)]
        try phone.approve(BlockSample.draft(plan))
        try phone.addRun(atMs: BlockSample.noon(3), minutes: 20)
        try phone.readRuns(day: 8)
        try phone.mark(8, .cannotTrain, on: 8)
        let missed = try XCTUnwrap(try phone.suggestion(day: 8))
        XCTAssertEqual(missed.change, move([BlockSample.easy(10)], to: 9))
        XCTAssertTrue(try phone.approve(missed, day: 8))
        try phone.addRun(atMs: BlockSample.noon(8) + 3_600_000, minutes: 10)
        try phone.readRuns(day: 9)
        let results = try phone.facts(day: 9).results
        XCTAssertEqual([7, 9].map { day -> BlockSessionState? in results[day].sessions.first?.state }, [.done, .toDo])
        XCTAssertEqual(try change(9), .holdRunning([
            BlockWeekMinutes(week: 2, before: 80, after: 60), BlockWeekMinutes(week: 4, before: 60, after: 50),
        ]))
    }

    /// Monday's gym session was planned again, and the optional run of that day was not.
    func testAnOptionalRunOfThatDayStillCountsAsPlanned() throws {
        var plan = BlockSample.plan([0: [BlockSample.easy(isCore: false), gym], 5: [BlockSample.long(30)]])
        plan.days[12] = [BlockSample.long(50)]
        try phone.approve(BlockSample.draft(plan))
        let missed = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(missed.change, move([gym], to: 1))
        XCTAssertTrue(try phone.approve(missed, day: 1))
        try phone.addRun(atMs: BlockSample.noon(5), minutes: 20)
        try phone.readRuns(day: 7)
        // 20 of the 50 minutes of last week, so under half.
        XCTAssertEqual(try change(7), .holdRunning([
            BlockWeekMinutes(week: 2, before: 70, after: 50), BlockWeekMinutes(week: 4, before: 50, after: 45),
        ]))
    }

    // MARK: S4. Take it easier

    func testSevenEasierDays() throws {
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

    func testEasierChangesNoEffortOfAGymSessionThatIsDone() throws {
        let plan = growing([0: [gym], 4: [gym], 6: [gym]])
        let today = training(.gym, day: 7)
        let first = try XCTUnwrap(BlockSuggestions.easier(try facts(plan, [today], today: 7)))
        XCTAssertEqual(first.draft.effectiveDay, monday.adding(8), "Monday keeps its effort")
        XCTAssertEqual(first.draft.plan.efforts[1], BlockEffort(3, 4))
        // Friday's is done on Tuesday. Sunday's is still to do, in the same week.
        let second = try XCTUnwrap(BlockSuggestions.easier(try facts(plan, [today, training(.gym, day: 8)], today: 8)))
        XCTAssertEqual(second.draft.plan.efforts[1], plan.efforts[1])
        XCTAssertEqual(second.draft.plan.efforts[2], BlockEffort(3, 3))
    }

    func testWithoutRunsInWeekOneEasierTakesTheRunsOut() throws {
        var plan = growing([2: [BlockSample.bjj()]])
        plan.days[1] = []
        plan.days[5] = []
        let found = try XCTUnwrap(BlockSuggestions.easier(try facts(plan, today: 7)))
        XCTAssertEqual(running(found.draft.plan), [[], [], [55, 55], [45, 45], [55, 55], [60, 60]])
        XCTAssertEqual(found.draft.plan.days[9], [BlockSample.bjj()])
    }

    /// Sunday's optional run is the only one of week 1. It goes, and the cap it gave stays.
    func testTheCapComesFromTheFirstVersionAndDoesNotMove() throws {
        var plan = BlockSample.plan([2: [BlockSample.bjj()]])
        plan.days[6] = [BlockSample.easy(30, isCore: false)]
        plan.days[7] = [BlockSample.easy(40)]
        try phone.approve(BlockSample.draft(plan))
        let found = try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 6)))
        XCTAssertEqual(running(found.draft.plan), [[], [30], [], []])
        XCTAssertTrue(try phone.approve(found, day: 6))
        XCTAssertNil(BlockSuggestions.easier(try phone.facts(day: 6)), "a second tap cuts nothing more")
    }

    func testNothingMovesIntoTheEasierDaysFromOutside() throws {
        var plan = BlockSample.plan([0: [gym], 3: [BlockSample.bjj()]])
        plan.days[5] = [BlockSample.easy(20)]
        plan.days[9] = [BlockSample.easy(50)]
        try phone.approve(BlockSample.draft(plan))
        // Wednesday to Tuesday.
        XCTAssertTrue(try phone.approve(try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 2))), day: 2))
        try phone.mark(9, .cannotTrain, on: 3)
        XCTAssertEqual(try change(3), move([BlockSample.easy(50)], to: 11), "Tuesday is nearer")
        try phone.mark(9, nil, on: 3)
        try phone.mark(5, .cannotTrain, on: 3)
        XCTAssertEqual(try change(3), move([BlockSample.easy(20)], to: 6), "from inside")
    }

    /// Something is done on Monday, so the change starts on Tuesday: the 7 days end with the next Monday.
    func testTheSevenDaysCountFromTheFirstDayOfTheChange() throws {
        try approve([0: [BlockSample.bjj(isCore: false)], 2: [gym]])
        try phone.trainBJJ(atMs: BlockSample.noon(7) - 7_200_000)
        let found = try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 7)))
        XCTAssertEqual(found.draft.effectiveDay, monday.adding(8))
        XCTAssertEqual(found.draft.plan.days[14], [])
        XCTAssertEqual(found.draft.plan.days[21], [BlockSample.bjj(isCore: false)])
        XCTAssertTrue(try phone.approve(found, day: 7))

        // Later the same 7 days are closed to a session from outside.
        try phone.mark(16, .cannotTrain, on: 8)
        XCTAssertEqual(try change(8), move([gym], to: 17))
        for day in [15, 17, 18, 19, 20] { try phone.mark(day, .cannotTrain, on: 8) }
        XCTAssertNil(try phone.suggestion(day: 8), "only that Monday is free")
    }

    // MARK: A block or version that has not begun

    func testNothingIsSuggestedBeforeTheBlockHasBegun() throws {
        try phone.approve(BlockSample.draft(BlockSample.plan([1: [gym], 5: [BlockSample.long()]])), day: -3)
        try phone.mark(1, .cannotTrain, on: -1)
        XCTAssertNil(try phone.suggestion(day: -1))
        XCTAssertNil(BlockSuggestions.easier(try phone.facts(day: -1)))
        XCTAssertEqual(try change(0), move([gym], to: 2), "the mark works from the first day")
    }

    func testNothingIsSuggestedWhileAVersionWaits() throws {
        try approve([4: [gym], 5: [BlockSample.long()], 6: [BlockSample.easy(isCore: false)]])
        try phone.mark(4, .cannotTrain, on: 1)
        XCTAssertEqual(try change(1), move([gym], to: 3))
        XCTAssertNotNil(BlockSuggestions.easier(try phone.facts(day: 1)))
        try phone.approve(
            BlockSample.change(try phone.onlyBlock(), from: 3) { plan in plan.efforts[0] = BlockEffort(1, 1) }, day: 1)
        for day in 1...2 {
            XCTAssertNil(try phone.suggestion(day: day), "its effort would begin too early")
            XCTAssertNil(BlockSuggestions.easier(try phone.facts(day: day)))
        }
        XCTAssertEqual(try change(3), move([gym], to: 3))
    }

    // MARK: A3. The hard limits

    func testNoTwoLongRunsInARow() throws {
        try approve([0: [BlockSample.long(20)], 5: [BlockSample.long()]])
        try phone.mark(5, .cannotTrain, on: 4)
        XCTAssertEqual(try change(4), move([BlockSample.long()], to: 4))
        XCTAssertNil(try phone.suggestion(day: 5), "only Sunday is left, and Monday has a long run")
        try phone.mark(26, .cannotTrain, on: 26)
        XCTAssertEqual(try change(26), move([BlockSample.long()], to: 27), "the block's last Sunday")
    }

    func testTheOnlyFreeDayStaysFree() throws {
        let bjj = [BlockSample.bjj()]
        try approve([0: [gym], 1: bjj, 2: bjj, 3: bjj, 4: bjj, 5: bjj])
        XCTAssertNil(try phone.suggestion(day: 1))
    }

    func testTheCeilingCountsTheMissedRun() throws {
        try approve([0: [BlockSample.easy(40)], 5: [BlockSample.long(50)]])
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try phone.readRuns(day: 2)
        XCTAssertNil(try phone.suggestion(day: 2))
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
                try store.suggestion(day: 28)?.change, hasEarlierBlock ? nil : move([BlockSample.long()], to: 28))
        }
    }

    // MARK: A4. What is done

    func testADayWithSomethingDoneIsNotTouched() throws {
        let run = BlockSample.easy()
        try approve([1: [BlockSample.bjj(), run], 3: [run], 5: [BlockSample.long()]])
        try phone.mark(1, .cannotTrain, on: 1)
        XCTAssertEqual(try change(1), move([run], to: 2, without: [BlockSample.bjj()]))
        try phone.trainBJJ(atMs: BlockSample.noon(1) - 7_200_000)
        XCTAssertNil(try phone.suggestion(day: 1))

        try phone.mark(3, .cannotTrain, on: 1)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(found.change, move([run], to: 4))
        XCTAssertEqual(found.draft.effectiveDay, monday.adding(2), "from tomorrow")
        XCTAssertTrue(try phone.approve(found, day: 1))
        XCTAssertEqual(try phone.facts(day: 1).results[1].sessions.map(\.state), [.done, .toDo])
    }

    /// Saturday's long run was done on Wednesday from its plan in the Workout app. A new version ends that link, and
    /// the easy run of the same day would take the record.
    func testARecordKeepsItsExactSession() throws {
        try approve([4: [gym], 5: [BlockSample.easy(), BlockSample.long()]])
        try phone.turnPlannedRuns(on: true)
        let block = try phone.onlyBlock()
        let run = try phone.addRun(atMs: BlockSample.noon(2) - 14_400_000, minutes: 40)
        try phone.mark(4, .cannotTrain, on: 2)
        XCTAssertEqual(try change(2), move([gym], to: 3), "without the link it is the easy run's anyway")
        let long = PlannedRun.planID(versionID: block.versions[0].id, day: monday.adding(5), place: 1)
        XCTAssertTrue(try phone.recordRunPlans([run: long], while: block))
        XCTAssertEqual(try phone.facts(day: 2).results[5].sessions.map(\.state), [.toDo, .done])
        XCTAssertNil(try phone.suggestion(day: 2))
    }

    /// Tuesday's run counts for Monday. The clock is then set back to before it, and a version of that time lets the
    /// record be matched again: Wednesday would be as near as Monday, and core.
    func testRecordsAreCheckedWithTheTimeOfTheVersion() throws {
        let run = BlockSample.easy()
        try approve([0: [BlockSample.easy(isCore: false)], 3: [run], 4: [BlockSample.bjj()]])
        try phone.addRun(atMs: BlockSample.noon(1), minutes: 20)
        try phone.mark(3, .cannotTrain, on: 1)
        func facts(_ nowMs: Int64) throws -> BlockFacts {
            try XCTUnwrap(try phone.blockFacts(timeZone: BlockSample.utc, nowMs: nowMs))
        }
        let later = BlockSample.noon(1) + 3_600_000
        let earlier = BlockSample.noon(1) - 3_600_000
        let shown = try XCTUnwrap(BlockSuggestions.next(try facts(later)))
        XCTAssertEqual(shown.change, move([run], to: 2))
        XCTAssertEqual(
            blockProblem { try phone.approveSuggestion(shown, now: { (ms: earlier, timeZone: BlockSample.utc) }) },
            .factsChanged)

        let before = try facts(earlier)
        let found = try XCTUnwrap(BlockSuggestions.next(before))
        XCTAssertEqual(found.change, move([run], to: 5))
        XCTAssertTrue(try phone.approveSuggestion(found, now: { (ms: earlier, timeZone: BlockSample.utc) }))
        XCTAssertEqual(HeldSession.byRecord(try facts(later).results), HeldSession.byRecord(before.results))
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
            BlockSample.draft(BlockSample.plan([0: [gym]], start: first)), timeZone: london, nowMs: start)
        func offered(_ nowMs: Int64) throws -> BlockSuggestionChange? {
            BlockSuggestions.next(try XCTUnwrap(try phone.blockFacts(timeZone: london, nowMs: nowMs)))?.change
        }
        XCTAssertNil(try offered(start + 24 * hour - 1))
        XCTAssertEqual(try offered(start + 24 * hour), .move([gym], to: first.adding(1), without: []))
        XCTAssertEqual(try offered(start + 169 * hour - 1), .move([gym], to: first.adding(6), without: []))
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

    private func training(_ sport: Sport, day: Int, plan: UUID? = nil) -> BlockRecord {
        BlockRecord(
            id: UUID(), sport: sport, startedAtMs: BlockSample.noon(day), libraryWorkoutID: sport == .gym ? own.id : nil,
            plan: plan.map { id -> RunPlanLink in RunPlanLink(planID: id, changesBefore: 1) })
    }

    /// The owner's workout and Gym A, as a block added it.
    private lazy var library: PlanLibrary = PlanLibrary(
        exercises: [], gyms: [],
        workouts: [
            LibraryWorkout(details: own, isArchived: false),
            LibraryWorkout(details: WorkoutDetails(name: "Gym A", lines: BlockTemplate.gymA.long), isArchived: false),
        ],
        revision: 0, acknowledgedRevision: 0)

    private func version(_ draft: BlockDraft, atMs: Int64) -> BlockVersion {
        BlockRecords.makeVersion(draft, words: (name: draft.plan.name, goal: draft.plan.goal), approvedAtMs: atMs)
    }

    private func facts(
        _ block: TrainingBlock, _ records: [BlockRecord], today: Int, marks: [BlockMarkedDay] = [], ranMs: Int64? = nil,
        nowMs: Int64? = nil, moves: [BlockMove] = []
    ) -> BlockFacts {
        BlockFacts(
            nowMs: nowMs ?? BlockSample.noon(today) + 1, today: monday.adding(today), timeZone: BlockSample.utc, block: block,
            results: BlockResults.days(block, records: records, today: monday.adding(today), timeZone: BlockSample.utc),
            marks: marks, library: library, asApproved: [library.workouts[1].id], runsReadOn: monday.adding(today),
            lastWeekRunMs: ranMs, awaitsRuns: false, followsLongRun: false, declined: [], moves: moves, eased: [],
            typicalEfforts: .defaults)
    }

    /// A block with one version.
    private func facts(_ plan: BlockPlan, _ records: [BlockRecord] = [], today: Int) throws -> BlockFacts {
        let draft = BlockSample.draft(plan)
        return facts(
            TrainingBlock(
                id: draft.blockID, startDay: monday, weekCount: plan.weekCount,
                versions: [version(draft, atMs: BlockSample.mondayMs)], end: nil),
            records, today: today)
    }

    private func pick(_ count: Int, _ random: inout SplitMix64) -> Int { Int.random(in: 0..<count, using: &random) }

    private func anyDay(_ random: inout SplitMix64) -> [BlockSession] {
        var sessions: [BlockSession] = []
        for _ in 0...pick(2, &random) {
            let isCore = pick(4, &random) > 0
            switch pick(4, &random) {
            case 0: sessions.append(BlockSample.gym(library.workouts[pick(2, &random)].id, isCore: isCore))
            case 1: sessions.append(BlockSample.bjj(isCore: isCore))
            case 2: sessions.append(BlockSample.easy(Int64(10 + 5 * pick(4, &random)), isCore: isCore))
            default: sessions.append(BlockSample.long(30))
            }
        }
        return sessions
    }

    private func isAllowed(_ plan: BlockPlan) -> Bool {
        BlockRules.problems(plan, from: monday, seconds: BlockSample.draft(plan).gymSeconds(library)).isEmpty
    }

    /// Any block that can be approved, half of them with a second version that may still wait; any training up to
    /// today, with runs that Apple links to any run of their week; any marks; sometimes a clock that was set back to
    /// before today's training. Nil when a plan breaks a limit.
    private func anyFacts(_ random: inout SplitMix64) -> (facts: BlockFacts, records: [BlockRecord])? {
        var week: [Int: [BlockSession]] = [:]
        for _ in 0..<5 { week[pick(7, &random)] = anyDay(&random) }
        let plan = BlockSample.plan(week, weeks: 4 + pick(3, &random))
        guard isAllowed(plan) else { return nil }
        let draft = BlockSample.draft(plan)
        var versions = [version(draft, atMs: BlockSample.mondayMs)]
        let today = pick(plan.days.count, &random)
        if pick(2, &random) == 0 {
            let approvedOn = max(0, today - pick(7, &random))
            let from = min(approvedOn + pick(5, &random), plan.days.count - 1)
            var changed = plan
            changed.days[min(from + pick(4, &random), plan.days.count - 1)] = anyDay(&random)
            changed.efforts[from / 7] = BlockEffort(1, 1)
            guard isAllowed(changed) else { return nil }
            let second = BlockDraft(
                blockID: draft.blockID, versionID: UUID(), basedOn: 1, effectiveDay: monday.adding(from), plan: changed)
            versions.append(version(second, atMs: BlockSample.noon(approvedOn) - 1))
        }
        let block = TrainingBlock(
            id: draft.blockID, startDay: monday, weekCount: plan.weekCount, versions: versions, end: nil)

        var records: [BlockRecord] = []
        for day in 0...today where pick(3, &random) == 0 {
            let sport = [Sport.gym, .running, .bjj][pick(3, &random)]
            var links: [UUID] = []
            for other in (day / 7 * 7)..<(day / 7 * 7 + 7) {
                let planned = block.version(on: monday.adding(other))
                for (place, session) in block.sessions(on: monday.adding(other)).enumerated() where session.runMinutes > 0 {
                    links.append(PlannedRun.planID(versionID: planned.id, day: monday.adding(other), place: place))
                }
            }
            let isLinked = sport == .running && !links.isEmpty && pick(3, &random) > 0
            records.append(training(sport, day: day, plan: isLinked ? links[pick(links.count, &random)] : nil))
        }
        var marks: [BlockMarkedDay] = []
        for day in today..<min(today + 14, plan.days.count) where pick(4, &random) == 0 {
            let mark = pick(3, &random) > 0 ? BlockDayMark.cannotTrain : .gymTime(BlockDayMark.gymTimes[pick(3, &random)])
            marks.append(BlockMarkedDay(day: monday.adding(day), mark: mark, markedAtMs: 1))
        }
        let ranMs = Int64(pick(60, &random)) * 60_000
        let nowMs = BlockSample.noon(today) + (pick(4, &random) == 0 ? -3_600_000 : 1)
        return (facts: facts(block, records, today: today, marks: marks, ranMs: ranMs, nowMs: nowMs), records: records)
    }

    private func sum(_ sessions: [BlockSession]) -> Int64 {
        sessions.reduce(Int64(0)) { sum, session -> Int64 in sum + session.runMinutes }
    }

    private func count(_ sessions: [BlockSession], _ sport: Sport) -> Int {
        sessions.filter { session -> Bool in session.activity.sport == sport }.count
    }

    /// What every suggestion has to keep, and what is so after its approval.
    private func check(_ found: BlockSuggestion, _ facts: BlockFacts, _ records: [BlockRecord], _ name: String) {
        let plan = facts.block.plan
        let after = found.draft.plan
        let problems = BlockRules.problems(
            after, from: found.draft.effectiveDay, seconds: found.draft.gymSeconds(library))
        XCTAssertEqual(problems, [], "A3, \(name)")
        XCTAssertLessThanOrEqual(facts.block.versions.last?.effectiveDay ?? monday, facts.today, "a version waits, \(name)")
        XCTAssertGreaterThanOrEqual(found.draft.effectiveDay, facts.today, "A4, \(name)")

        let trained = Set(records.map { record -> TrainingDay in
            TrainingDay(record.startedAtMs, timeZone: BlockSample.utc)
        })
        XCTAssertFalse(trained.contains(facts.today) && found.draft.effectiveDay == facts.today, "A4, \(name)")
        for (index, result) in facts.results.enumerated() where after.days[index] != plan.days[index] {
            XCTAssertGreaterThanOrEqual(result.day, found.draft.effectiveDay, "A4, \(name)")
            XCTAssertFalse(trained.contains(result.day), "A4, \(name)")
            XCTAssertTrue(result.sessions.allSatisfy { item -> Bool in item.state == .toDo }, "A4, \(name)")
            XCTAssertLessThanOrEqual(count(after.days[index], .bjj), count(plan.days[index], .bjj), "BJJ, \(name)")
        }
        if case .move(_, to: let day, without: _) = found.change {
            XCTAssertEqual(plan.days[day.days(since: monday)], [], "A5, \(name)")
        }
        for week in 0..<plan.weekCount {
            let days = (7 * week)..<(7 * week + 7)
            let before = Array(plan.days[days].joined())
            let next = Array(after.days[days].joined())
            // What was missed stays on its day, so it counts once.
            var missed: [BlockSession] = []
            if let day = found.movedFrom, days.contains(day.days(since: monday)) {
                missed = facts.results[day.days(since: monday)].sessions.filter { item -> Bool in item.state == .missed }
                    .map { item -> BlockSession in item.session }
            }
            XCTAssertLessThanOrEqual(sum(next), sum(before) + sum(missed), "A5, \(name)")
            XCTAssertLessThanOrEqual(next.count, before.count + missed.count, "A5, \(name)")
            guard after.efforts[week] != plan.efforts[week] else { continue }
            for result in facts.results[days] where result.day >= found.draft.effectiveDay {
                XCTAssertFalse(
                    result.sessions.contains { item -> Bool in item.record?.sport == .gym }, "effort, \(name)")
            }
        }

        let approved = TrainingBlock(
            id: facts.block.id, startDay: monday, weekCount: plan.weekCount,
            versions: facts.block.versions + [version(found.draft, atMs: facts.nowMs)], end: nil)
        let results = BlockResults.days(approved, records: records, today: facts.today, timeZone: BlockSample.utc)
        XCTAssertEqual(HeldSession.byRecord(results), HeldSession.byRecord(facts.results), "each record, \(name)")
    }

    /// The main proof of A3 to A6.
    func testEverySuggestionKeepsTheLimitsThePastAndTheSessionOfEachRecord() {
        var random = SplitMix64(state: 52)
        var found = 0
        for round in 0..<800 {
            guard let (facts, records) = anyFacts(&random) else { continue }
            let versionID = UUID()
            let next = BlockSuggestions.next(facts, versionID: versionID)
            XCTAssertEqual(BlockSuggestions.next(facts, versionID: versionID), next, "A6")
            XCTAssertEqual(BlockSuggestions.next(facts)?.key, next?.key, "A6")
            for suggestion in [next, BlockSuggestions.easier(facts)].compactMap({ item -> BlockSuggestion? in item }) {
                found += 1
                check(suggestion, facts, records, "round \(round), \(suggestion.rule.rawValue)")
            }
        }
        XCTAssertGreaterThan(found, 50)
    }
}
