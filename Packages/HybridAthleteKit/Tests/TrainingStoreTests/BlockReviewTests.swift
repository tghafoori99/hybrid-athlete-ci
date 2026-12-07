import Foundation
import XCTest
@testable import TrainingStore

/// F5-05: a block review worked out by hand, from made-up records. The days count from the Monday the block
/// starts on.
final class BlockReviewTests: XCTestCase {
    private let monday = BlockSample.monday
    private let minute: Int64 = 60_000
    private let workoutID = UUID()

    // MARK: Made-up training

    private struct Training {
        var records: [BlockRecord] = []
        var workouts: [PhoneWorkoutRead] = []
        var runs: [HealthRun] = []
        var efforts = SessionEfforts()
        var bjj: [BJJSession] = []
        var awaitsRuns = false

        var facts: BlockReviewFacts {
            let newest = workouts.sorted { one, other -> Bool in one.startedAtMs > other.startedAtMs }
            let status = HealthRunImportStatus(connectedAtMs: 1, anchor: nil, lastImportAtMs: 2)
            return BlockReviewFacts(
                records: records, workouts: newest, runs: HealthRunsRead(runs: runs, decisions: [:], status: status),
                awaitsRuns: awaitsRuns, efforts: efforts, bjj: bjj)
        }
    }

    private struct Lifted {
        let id: LiftID
        let sets: [SummarySet]
    }

    private func liftID(_ key: String, _ equipment: String = "barbell") -> LiftID {
        LiftID(exerciseKey: key, equipmentKey: equipment, loadConvention: .barTotal, implementCount: 1)
    }

    private func made(_ kilograms: Int64, _ reps: Int64, rir: Int64? = nil) -> SummarySet {
        SummarySet(
            attemptID: UUID(), occurrenceID: UUID(), ordinal: 1, number: 1, isExtra: false, revision: 1,
            weightGrams: kilograms * 1_000, reps: reps, rir: rir)
    }

    private func lifted(_ id: LiftID, _ sets: [SummarySet]) -> Lifted { Lifted(id: id, sets: sets) }

    /// One hour of gym from noon.
    private func addGym(_ training: inout Training, _ day: Int, _ lifts: [Lifted], effort: Int64? = nil) {
        let id = UUID()
        let startedAtMs = BlockSample.noon(day)
        var summaries: [ExerciseSummary] = []
        var performed: [PhoneExerciseRead] = []
        for lift in lifts {
            let exerciseID = UUID()
            summaries.append(ExerciseSummary(
                performedExerciseID: exerciseID, exerciseKey: lift.id.exerciseKey, loadConvention: lift.id.loadConvention,
                implementCount: lift.id.implementCount, plannedSetCount: 3, sets: lift.sets, loggedPlannedSetCount: 1,
                extraSets: [], warmups: [], totalReps: 0, volumeGramReps: nil, isComplete: false, methodID: "",
                dataRevision: 1, progression: ""))
            performed.append(PhoneExerciseRead(
                performedExerciseID: exerciseID, exerciseKey: lift.id.exerciseKey, equipmentKey: lift.id.equipmentKey,
                loadConvention: lift.id.loadConvention, implementCount: lift.id.implementCount, slots: [],
                lastWorkingSetAtMs: startedAtMs))
        }
        training.workouts.append(PhoneWorkoutRead(
            workoutID: id, planName: nil, startedAtMs: startedAtMs, finishedAtMs: startedAtMs + 60 * minute,
            summary: WorkoutSummary(
                workoutID: id, status: .finished, dataRevision: 1, exercises: summaries, totalReps: 0,
                volumeGramReps: nil, isComplete: false),
            exercises: performed, lastUpdatedAtMs: nil, missingCount: 0, deferredCount: 0, refusedCount: 0))
        training.records.append(BlockRecord(
            id: id, sport: .gym, startedAtMs: startedAtMs, libraryWorkoutID: workoutID))
        if let effort { training.efforts.workouts[id] = EffortAnswer(number: 1, ratedID: id, effort: effort) }
    }

    private func addRun(
        _ training: inout Training, _ day: Int, minutes: Int64?, meters: Int64? = nil, effort: Int64? = nil
    ) {
        let id = UUID()
        let startedAtMs = BlockSample.noon(day)
        training.runs.append(HealthRun(
            healthUUID: id, sourceName: "Source", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 60 * minute,
            durationMs: minutes.map { value -> Int64 in value * 60_000 }, distanceMeters: meters,
            averageHeartRateBpm: nil, activeEnergyKcal: nil, isIndoor: nil))
        training.records.append(BlockRecord(id: id, sport: .running, startedAtMs: startedAtMs))
        if let effort {
            let number = Int64(training.efforts.recordings.count + 1)
            training.efforts.recordings[id] = EffortAnswer(number: number, ratedID: id, effort: effort)
        }
    }

    /// An hour of class and half an hour of sparring.
    private func addBJJ(_ training: inout Training, _ day: Int, effort: Int64? = nil) {
        let id = UUID()
        let entry = BJJEntry(
            startedAtMs: BlockSample.noon(day), style: .gi, classMinutes: 60, sparringMinutes: 30, effort: effort)
        training.bjj.append(BJJSession(
            sessionID: id, current: BJJRevision(revision: 1, entry: entry, savedAtMs: 1), earlier: []))
        training.records.append(BlockRecord(id: id, sport: .bjj, startedAtMs: entry.startedAtMs))
    }

    private func version(_ plan: BlockPlan) -> BlockVersion {
        BlockVersion(
            id: UUID(), number: 1, effectiveDay: plan.startDay, name: plan.name, goal: plan.goal,
            gymLimits: plan.gymLimits, efforts: plan.efforts, days: plan.days, approvedAtMs: 1)
    }

    private func block(_ week: [Int: [BlockSession]], endedOn end: Int? = nil) -> TrainingBlock {
        TrainingBlock(
            id: UUID(), startDay: monday, weekCount: 4, versions: [version(BlockSample.plan(week))],
            end: end.map { day -> BlockEnd in
                BlockEnd(lastDay: monday.adding(day), endedAtMs: BlockSample.noon(day) + minute)
            })
    }

    private func review(_ block: TrainingBlock, _ training: Training, today: Int) throws -> BlockReview {
        try XCTUnwrap(BlockReview.make(block, training.facts, today: monday.adding(today), timeZone: BlockSample.utc))
    }

    /// Gym on Monday, runs of 20 and 40 minutes on Wednesday and Saturday; BJJ on Thursday is optional.
    private var week: [Int: [BlockSession]] {
        [
            0: [BlockSample.gym(workoutID)], 2: [BlockSample.easy()], 3: [BlockSample.bjj(isCore: false)],
            5: [BlockSample.long()],
        ]
    }

    private var press: LiftID { liftID("press") }
    private var squat: LiftID { liftID("squat") }

    /// Four weeks of `week`. The third gym day and the second long run are missed; there is one more gym day and
    /// one more BJJ session than planned.
    private func fourWeeks() -> Training {
        var training = Training()
        let first = [made(28, 7, rir: 0), made(28, 8, rir: 3)]
        addGym(&training, 0, [lifted(press, first), lifted(squat, [made(60, 5)])], effort: 7)
        addGym(&training, 7, [lifted(press, [made(29, 8)]), lifted(liftID("fly"), [made(10, 12)])])
        addGym(&training, 11, [lifted(press, [made(28, 9)])])
        addGym(&training, 21, [lifted(press, [made(30, 8, rir: 2)]), lifted(squat, [made(55, 5, rir: 2)])])
        addRun(&training, 2, minutes: 25, meters: 4_000, effort: 3)
        addRun(&training, 5, minutes: 40, meters: 6_000, effort: 4)
        addRun(&training, 9, minutes: 20, meters: 3_200, effort: 3)
        addRun(&training, 16, minutes: nil, meters: 5_000, effort: 3)
        addRun(&training, 19, minutes: 45, meters: 7_000)
        addRun(&training, 23, minutes: 30, meters: 5_000, effort: 4)
        addRun(&training, 26, minutes: 50, meters: 8_000, effort: 4)
        addBJJ(&training, 3, effort: 6)
        addBJJ(&training, 4)
        addBJJ(&training, 10)
        return training
    }

    /// Core done, core planned, optional done, extra.
    private func sports(_ review: BlockReview) -> [[Int]] {
        review.sports.map { sport -> [Int] in [sport.coreDone, sport.corePlanned, sport.optionalDone, sport.extra] }
    }

    private func runMinutes(_ review: BlockReview) -> [Int64?] {
        review.weeks.map { week -> Int64? in week.training.totals(.running).minutes }
    }

    private func plannedMinutes(_ review: BlockReview) -> [Int64] {
        review.weeks.map { week -> Int64 in week.plannedRunMinutes }
    }

    // MARK: Part 2, done

    func testCoreOptionalAndExtraSessionsAreCountedApart() throws {
        let found = try review(block(week), fourWeeks(), today: 28)
        XCTAssertEqual(found.sports.map { sport -> Sport in sport.sport }, [.gym, .running, .bjj])
        // Gym 3 of 4 and one extra. Runs 7 of 8. BJJ: no core, 2 of 4 optional, one extra.
        XCTAssertEqual(sports(found), [[3, 4, 0, 1], [7, 8, 0, 0], [0, 0, 2, 1]])
        XCTAssertFalse(found.isSoFar)
        XCTAssertFalse(found.isEndedEarly)
        XCTAssertEqual(found.lastDay, monday.adding(27))
        XCTAssertEqual(found.weeks.map { week -> Bool in week.isLighter }, [false, false, false, true])

        func mark(_ sport: Sport, _ state: ReviewMarkState, isCore: Bool = true) -> ReviewMark {
            ReviewMark(sport: sport, isCore: isCore, state: state)
        }
        XCTAssertEqual(found.weeks[0].marks, [
            mark(.gym, .done), mark(.running, .done), mark(.bjj, .done, isCore: false), mark(.bjj, .extra, isCore: false),
            mark(.running, .done),
        ])
        XCTAssertEqual(found.weeks[2].marks, [
            mark(.gym, .missed), mark(.running, .done), mark(.bjj, .leftOut, isCore: false), mark(.running, .done),
        ])
    }

    func testOptionalAndExtraTrainingNeverLowersAFigure() throws {
        var training = Training()
        for day in [0, 7, 14, 21] { addGym(&training, day, []) }
        let onlyGym: [Int: [BlockSession]] = [0: [BlockSample.gym(workoutID)]]
        XCTAssertEqual(sports(try review(block(onlyGym), training, today: 28)), [[4, 4, 0, 0]])
        // The same training with an optional run and an optional gym day in the plan, none of them done.
        var wider = onlyGym
        wider[3] = [BlockSample.gym(workoutID, isCore: false), BlockSample.easy(isCore: false)]
        let withOptional = try review(block(wider), training, today: 28)
        XCTAssertEqual(sports(withOptional), [[4, 4, 0, 0], [0, 0, 0, 0]])
        XCTAssertEqual(plannedMinutes(withOptional), [0, 0, 0, 0])
        // And with more training than planned.
        addGym(&training, 2, [])
        addBJJ(&training, 2)
        let more = try review(block(onlyGym), training, today: 28)
        XCTAssertEqual(sports(more), [[4, 4, 0, 1], [0, 0, 0, 1]])
        XCTAssertEqual(more.candidates.map { item -> ReviewCandidateRule in item.rule }, [.keepAsItIs])
    }

    func testSoFarCountsOnlyWholeWeeksThatAreOver() throws {
        let running = block(week)
        let training = fourWeeks()
        XCTAssertNil(BlockReview.make(running, training.facts, today: monday.adding(6), timeZone: BlockSample.utc))
        XCTAssertNil(BlockReview.make(running, training.facts, today: monday.adding(-3), timeZone: BlockSample.utc))
        let one = try review(running, training, today: 7)
        XCTAssertEqual(sports(one), [[1, 1, 0, 0], [2, 2, 0, 0], [0, 0, 1, 1]])
        for today in 14...20 {
            let two = try review(running, training, today: today)
            XCTAssertTrue(two.isSoFar)
            XCTAssertEqual(two.lastDay, monday.adding(13))
            XCTAssertEqual(two.weeks.count, 2)
            // Gym days 0 and 7, and 11 as extra. Runs 2, 5 and 9; the long run of day 12 was missed.
            XCTAssertEqual(sports(two), [[2, 2, 0, 1], [3, 4, 0, 0], [0, 0, 2, 1]], "day \(today)")
            XCTAssertEqual(runMinutes(two), [65, 20])
            XCTAssertEqual(two.lifts.map { lift -> Int in lift.workouts }, [3])
        }
    }

    func testDaysAfterAnEarlyEndAreNotCounted() throws {
        // Ended on the second Wednesday.
        let training = fourWeeks()
        let found = try review(block(week, endedOn: 9), training, today: 28)
        XCTAssertTrue(found.isEndedEarly)
        XCTAssertFalse(found.isSoFar)
        XCTAssertEqual(found.lastDay, monday.adding(9))
        // Gym days 0 and 7. Runs 2, 5 and 9. BJJ days 3 and 4.
        XCTAssertEqual(sports(found), [[2, 2, 0, 0], [3, 3, 0, 0], [0, 0, 1, 1]])
        XCTAssertEqual(found.weeks.map { week -> Bool in week.isWhole }, [true, false])
        XCTAssertEqual(plannedMinutes(found), [60, 20])
        XCTAssertEqual(runMinutes(found), [65, 20])
        XCTAssertEqual(found.running.runs, 3)
        XCTAssertEqual(found.figure(.weeklyRunMinutes, sport: .running), .minutes(65), "whole weeks only")
        // On its planned last day: not early.
        XCTAssertFalse(try review(block(week, endedOn: 27), training, today: 28).isEndedEarly)
    }

    func testASessionOfTodayIsNeverMissing() throws {
        let ended = block(week, endedOn: 7)
        var training = Training()
        addGym(&training, 0, [])
        let sameDay = try review(ended, training, today: 7)
        XCTAssertEqual(sports(sameDay), [[1, 1, 0, 0], [0, 2, 0, 0], [0, 0, 0, 0]])
        XCTAssertEqual(sameDay.weeks[1].marks, [])
        let nextDay = try review(ended, training, today: 8)
        XCTAssertEqual(sports(nextDay), [[1, 2, 0, 0], [0, 2, 0, 0], [0, 0, 0, 0]], "that day is over")
    }

    func testEachDayHasTheVersionInForceThatDay() throws {
        let first = block(week)
        // From the second Thursday on: no more long runs, and BJJ is core.
        let changedWeek: [Int: [BlockSession]] = [
            0: [BlockSample.gym(workoutID)], 2: [BlockSample.easy()], 3: [BlockSample.bjj()],
        ]
        let plan = BlockSample.plan(changedWeek)
        let second = BlockVersion(
            id: UUID(), number: 2, effectiveDay: monday.adding(10), name: "New name", goal: nil,
            gymLimits: plan.gymLimits, efforts: Array(plan.efforts.dropFirst(1)), days: Array(plan.days.dropFirst(10)),
            approvedAtMs: BlockSample.noon(9) + 60 * minute)
        let changed = TrainingBlock(
            id: first.id, startDay: monday, weekCount: 4, versions: first.versions + [second], end: nil)
        let found = try review(changed, fourWeeks(), today: 28)
        // One long run (day 5) and four easy ones; the runs of days 19 and 26 are extra. BJJ: day 3 was optional,
        // days 10, 17 and 24 are core.
        XCTAssertEqual(sports(found), [[3, 4, 0, 1], [5, 5, 0, 2], [1, 3, 1, 1]])
        XCTAssertEqual(plannedMinutes(found), [60, 20, 20, 20])
        XCTAssertEqual(found.name, "New name")
        XCTAssertNil(found.goal)
        let before = try review(changed, fourWeeks(), today: 7)
        XCTAssertEqual(before.name, "Block")
        XCTAssertEqual(before.goal, "Feel good")
    }

    // MARK: Part 3, gym

    func testLiftsCompareTheFirstAndTheLastWorkoutOfTheBlock() throws {
        var training = fourWeeks()
        // Before and after the block: not its training.
        addGym(&training, -7, [lifted(press, [made(20, 8)]), lifted(liftID("fly"), [made(5, 5)])])
        addGym(&training, 28, [lifted(press, [made(50, 8)])])
        let found = try review(block(week), training, today: 30)
        XCTAssertEqual(found.lifts.map { lift -> LiftID in lift.id }, [press, squat], "the fly was trained once")
        let top = try XCTUnwrap(found.lifts.first)
        XCTAssertEqual(top.workouts, 4)
        XCTAssertEqual(top.first, ReviewSet(weightGrams: 28_000, reps: 8, rir: 3, isInLighterWeek: false))
        XCTAssertEqual(top.last, ReviewSet(weightGrams: 30_000, reps: 8, rir: 2, isInLighterWeek: true))
        XCTAssertEqual(top.change, .up)
        let other = try XCTUnwrap(found.lifts.last)
        XCTAssertEqual(other.workouts, 2)
        XCTAssertEqual(other.change, .down)
        XCTAssertNil(other.first.rir, "not recorded is not zero")
        XCTAssertEqual(other.last.rir, 2)
    }

    func testTheMostOftenTrainedExerciseComesFirst() throws {
        var training = Training()
        // The squat was trained last, the press more often.
        addGym(&training, 0, [lifted(press, [made(28, 8)])])
        addGym(&training, 7, [lifted(press, [made(28, 8)]), lifted(squat, [made(60, 5)])])
        addGym(&training, 14, [lifted(press, [made(28, 8)])])
        addGym(&training, 21, [lifted(squat, [made(60, 5)])])
        let found = try review(block(week), training, today: 28)
        XCTAssertEqual(found.lifts.map { lift -> LiftID in lift.id }, [press, squat])
        XCTAssertEqual(found.lifts.map { lift -> LiftChange in lift.change }, [.same, .same])
    }

    func testTheWordForAChange() {
        func word(
            _ first: (Int64, Int64), _ last: (Int64, Int64), rir: (Int64?, Int64?) = (nil, nil)
        ) -> LiftChange {
            LiftChange.make(
                ReviewSet(weightGrams: first.0, reps: first.1, rir: rir.0, isInLighterWeek: false),
                ReviewSet(weightGrams: last.0, reps: last.1, rir: rir.1, isInLighterWeek: false))
        }
        XCTAssertEqual(word((28, 8), (30, 8)), .up)
        XCTAssertEqual(word((28, 8), (28, 9)), .up)
        XCTAssertEqual(word((28, 8), (30, 9)), .up)
        XCTAssertEqual(word((28, 8), (28, 8)), .same)
        XCTAssertEqual(word((28, 8), (28, 7)), .down)
        XCTAssertEqual(word((28, 8), (26, 8)), .down)
        XCTAssertEqual(word((28, 8), (30, 7)), .mixed)
        XCTAssertEqual(word((28, 8), (26, 12)), .mixed)
        // Fewer in reserve.
        XCTAssertEqual(word((28, 8), (30, 8), rir: (3, 2)), .up)
        XCTAssertEqual(word((28, 8), (30, 8), rir: (3, 1)), .mixed)
        XCTAssertEqual(word((28, 8), (30, 8), rir: (1, 3)), .up)
        XCTAssertEqual(word((28, 8), (30, 8), rir: (3, nil)), .up, "not recorded is not zero")
        XCTAssertEqual(word((28, 8), (26, 8), rir: (3, 1)), .down)
    }

    func testDifferentHistoriesAreNeverCompared() throws {
        let bar = liftID("row")
        let cable = liftID("row", "cable")
        var training = Training()
        addGym(&training, 0, [lifted(cable, [made(80, 10, rir: 5)]), lifted(bar, [made(60, 8, rir: 2)])])
        addGym(&training, 7, [lifted(cable, [made(80, 10)])])
        addGym(&training, 14, [lifted(cable, [made(90, 12, rir: 0)]), lifted(bar, [made(60, 9, rir: 1)])])
        let found = try review(block(week), training, today: 28)
        XCTAssertEqual(found.lifts.map { lift -> LiftID in lift.id }, [cable, bar])
        let ofBar = try XCTUnwrap(found.lifts.last)
        XCTAssertEqual(ofBar.first, ReviewSet(weightGrams: 60_000, reps: 8, rir: 2, isInLighterWeek: false))
        XCTAssertEqual(ofBar.last, ReviewSet(weightGrams: 60_000, reps: 9, rir: 1, isInLighterWeek: false))
        XCTAssertEqual(found.figure(.bestSet(bar), sport: .gym), .bestSet(ofBar.last, .barTotal))
        XCTAssertNil(found.figure(.bestSet(liftID("row", "machine")), sport: .gym))
    }

    // MARK: Parts 4 and 5, running and effort

    func testRunningPerWeekTheLongestRunAndThePace() throws {
        let found = try review(block(week), fourWeeks(), today: 28)
        XCTAssertEqual(runMinutes(found), [65, 20, 45, 80])
        XCTAssertEqual(plannedMinutes(found), [60, 60, 60, 60])
        XCTAssertEqual(found.weeks.map { week -> Int in week.training.totals(.running).withoutMinutes }, [0, 0, 1, 0])
        XCTAssertEqual(found.running.longestMinutes, 50)
        XCTAssertEqual(found.running.withoutTime, 1)
        // Day 2 is 25 minutes at effort 3. Day 9 is 20 at 3 and day 23 is 30 at 4: both fit, the later one counts.
        // 1,500 s over 4 km, and 1,800 s over 5 km.
        XCTAssertEqual(found.running.pace, [
            ReviewPace(day: monday.adding(2), secondsPerKm: 375), ReviewPace(day: monday.adding(23), secondsPerKm: 360),
        ])
    }

    func testPaceNeedsTwoRunsThatCanBeCompared() throws {
        func pairs(_ minutes: Int64?, _ meters: Int64?, effort: Int64?) throws -> Int {
            var training = Training()
            addRun(&training, 2, minutes: 40, meters: 6_000, effort: 4)
            addRun(&training, 9, minutes: minutes, meters: meters, effort: effort)
            return try review(block(week), training, today: 28).running.pace.count
        }
        XCTAssertEqual(try pairs(50, 8_000, effort: 5), 2, "a quarter longer, effort 1 apart")
        XCTAssertEqual(try pairs(32, 5_000, effort: 3), 2)
        XCTAssertEqual(try pairs(51, 8_000, effort: 4), 0)
        XCTAssertEqual(try pairs(31, 5_000, effort: 4), 0)
        XCTAssertEqual(try pairs(40, 6_000, effort: 6), 0)
        XCTAssertEqual(try pairs(40, 6_000, effort: nil), 0, "not rated")
        XCTAssertEqual(try pairs(nil, 6_000, effort: 4), 0, "no time")
        XCTAssertEqual(try pairs(40, nil, effort: 4), 0, "no distance")
    }

    func testPaceUsesOnlyTimesThatProgressAccepts() throws {
        func found(_ minutes: Int64) throws -> RunningReview {
            var training = Training()
            for day in [2, 9] { addRun(&training, day, minutes: minutes, meters: 60_000, effort: 4) }
            return try review(block(week), training, today: 28).running
        }
        XCTAssertEqual(try found(1_440).pace.count, 2, "a day is the longest time")
        XCTAssertEqual(try found(1_500).pace, [])
        XCTAssertEqual(try found(1_500).withoutTime, 2)
    }

    func testLoadPerWeekIsThatOfProgress() throws {
        let found = try review(block(week), fourWeeks(), today: 28)
        let first = found.weeks[0].training
        // Gym 60 × 7, runs 25 × 3 and 40 × 4, BJJ 90 × 6; the second BJJ session is not rated.
        XCTAssertEqual(first.total.load, 1_195)
        XCTAssertEqual([first.total.rated, first.total.sessions], [4, 5])
        XCTAssertEqual(first.totals(.bjj).load, 540)
        // Week 3: a rated run without a time, and one that is not rated.
        XCTAssertNil(found.weeks[2].training.total.load)
        let mondays: [Int64] = [0, 7, 14, 21]
        XCTAssertEqual(
            found.weeks.map { week -> Int64 in week.training.weekStartMs },
            mondays.map { day -> Int64 in BlockSample.mondayMs + day * BlockSample.dayMs })
    }

    func testWeeksFollowTheCalendarAcrossAClockChange() throws {
        // From Monday 12 October 2026. The clocks go back on the second Sunday.
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Amsterdam"))
        let start = monday.adding(-49)
        let ofAutumn = TrainingBlock(
            id: UUID(), startDay: start, weekCount: 4, versions: [version(BlockSample.plan(week, start: start))], end: nil)
        var training = Training()
        // 23:30 on the first and the second Sunday, local time: 21:30 and 22:30 in UTC.
        let halfHours: [Int: Int64] = [6: 43, 13: 45]
        for (day, count) in halfHours {
            let entry = BJJEntry(
                startedAtMs: start.adding(day).utcMs + count * 30 * minute, style: .gi, classMinutes: 60,
                sparringMinutes: 0, effort: 5)
            training.bjj.append(BJJSession(
                sessionID: UUID(), current: BJJRevision(revision: 1, entry: entry, savedAtMs: 1), earlier: []))
        }
        let found = try XCTUnwrap(
            BlockReview.make(ofAutumn, training.facts, today: start.adding(28), timeZone: zone))
        XCTAssertEqual(found.weeks.map { week -> Int in week.training.total.sessions }, [1, 1, 0, 0])
    }

    // MARK: What is not known

    /// A read without runs can also mean that Health gives no access.
    func testRunningIsUnknownWithoutARunFromHealthOrWhileRunsAreAwaited() throws {
        var empty = Training()
        for day in [0, 7, 14, 21] { addGym(&empty, day, []) }
        // Another run came back, before the block.
        var awaiting = empty
        addRun(&awaiting, -10, minutes: 30)
        var known = awaiting
        awaiting.awaitsRuns = true
        for training in [empty, awaiting] {
            let found = try review(block(week), training, today: 28)
            XCTAssertFalse(found.runsAreKnown)
            XCTAssertEqual(found.sports.map { sport -> Bool in sport.isKnown }, [true, false, true])
            XCTAssertEqual(found.weeks[0].marks[1], ReviewMark(sport: .running, isCore: true, state: .unknown))
            XCTAssertEqual(found.candidates.map { item -> Sport in item.sport.sport }, [.gym], "nothing about the runs")
            for measure in [ReviewMeasure.coreSessions, .weeklyRunMinutes, .longestRun] {
                XCTAssertNil(found.figure(measure, sport: .running))
            }
        }
        // Health gives runs, and there was none in the block: that is known.
        let read = try review(block(week), known, today: 28)
        XCTAssertEqual(read.figure(.coreSessions, sport: .running), .sessions(done: 0, planned: 8))
        XCTAssertEqual(read.figure(.weeklyRunMinutes, sport: .running), .minutes(0))
        XCTAssertNil(read.figure(.longestRun, sport: .running))
        XCTAssertEqual(read.candidates.map { item -> ReviewCandidateRule in item.rule }, [.keepAsItIs, .planFewer])
        known.awaitsRuns = true
        XCTAssertFalse(try review(block(week), known, today: 28).runsAreKnown)
    }

    func testARunWithoutATimeInTheLastPartOfAWeekMakesWeeklyMinutesUnknown() throws {
        // Ended on the second Tuesday.
        let ended = block(week, endedOn: 8)
        var training = Training()
        addRun(&training, 2, minutes: 40)
        XCTAssertEqual(try review(ended, training, today: 28).figure(.weeklyRunMinutes, sport: .running), .minutes(40))
        addRun(&training, 8, minutes: nil)
        XCTAssertNil(try review(ended, training, today: 28).figure(.weeklyRunMinutes, sport: .running))
    }

    func testTheMeasuresOfAFollowUp() throws {
        let found = try review(block(week), fourWeeks(), today: 28)
        XCTAssertEqual(found.figure(.coreSessions, sport: .gym), .sessions(done: 3, planned: 4))
        XCTAssertNil(found.figure(.coreSessions, sport: .bjj), "no core session was planned")
        XCTAssertEqual(found.figure(.bestSet(press), sport: .gym), .bestSet(found.lifts[0].last, .barTotal))
        XCTAssertNil(found.figure(.bestSet(liftID("fly")), sport: .gym), "one workout is too little")
        // A run has no time: the minutes are not known, and neither is which run was the longest.
        XCTAssertNil(found.figure(.weeklyRunMinutes, sport: .running))
        XCTAssertNil(found.figure(.longestRun, sport: .running))

        var timed = fourWeeks()
        timed.runs.removeAll { run -> Bool in run.durationMs == nil }
        addRun(&timed, 16, minutes: 32)
        let whole = try review(block(week), timed, today: 28)
        // 65, 20, 77 and 80 minutes: 242 over 4 weeks is 60.5.
        XCTAssertEqual(whole.figure(.weeklyRunMinutes, sport: .running), .minutes(61))
        XCTAssertEqual(whole.figure(.longestRun, sport: .running), .minutes(50))
    }

    // MARK: Part 6, candidates

    func testCandidatesComeFromFixedRules() throws {
        func rules(_ training: Training, _ week: [Int: [BlockSession]]) throws -> [String] {
            try review(block(week), training, today: 28).candidates.map { item -> String in
                "\(item.sport.sport.rawValue) \(item.rule)"
            }
        }
        // Gym 3 of 4; the squat is down, but in the lighter week. Runs 7 of 8; no core BJJ.
        XCTAssertEqual(try rules(fourWeeks(), week), [])

        // BJJ three times a week: 12 planned. 7 is under two thirds, 8 is not, 12 is all.
        let bjj: [Int: [BlockSession]] = [0: [BlockSample.bjj()], 2: [BlockSample.bjj()], 4: [BlockSample.bjj()]]
        var training = Training()
        let days = [0, 2, 4, 7, 9, 11, 14, 16, 18, 21, 23, 25]
        for day in days.prefix(7) { addBJJ(&training, day) }
        XCTAssertEqual(try rules(training, bjj), ["bjj planFewer"])
        addBJJ(&training, days[7])
        XCTAssertEqual(try rules(training, bjj), [])
        for day in days.suffix(4) { addBJJ(&training, day) }
        XCTAssertEqual(try rules(training, bjj), ["bjj keepAsItIs"])

        // One per sport: too few sessions come before an exercise that went down, and that before all done.
        let gym: [Int: [BlockSession]] = [0: [BlockSample.gym(workoutID)]]
        var lifting = Training()
        addGym(&lifting, 0, [lifted(squat, [made(60, 5)])])
        addGym(&lifting, 7, [lifted(squat, [made(55, 5)])])
        XCTAssertEqual(try rules(lifting, gym), ["gym planFewer"])
        addGym(&lifting, 14, [])
        addGym(&lifting, 21, [])
        XCTAssertEqual(try rules(lifting, gym), ["gym holdTheWeight"])
        let found = try review(block(gym), lifting, today: 28).candidates
        XCTAssertEqual(found.first?.lift?.id, squat)
        XCTAssertEqual(found.first?.measure, .bestSet(squat))
        // Without a core gym session the rule is the same; the other two are about core sessions.
        XCTAssertEqual(try rules(lifting, [0: [BlockSample.gym(workoutID, isCore: false)]]), ["gym holdTheWeight"])
        XCTAssertEqual(try rules(lifting, [1: [BlockSample.bjj()]]), ["gym holdTheWeight", "bjj planFewer"])
    }

    /// Less weight in the lighter week was planned.
    func testADropInTheLighterWeekIsNoReasonToHoldTheWeight() throws {
        let gym: [Int: [BlockSession]] = [0: [BlockSample.gym(workoutID)]]
        func found(lastDay: Int) throws -> BlockReview {
            var training = Training()
            addGym(&training, 0, [lifted(squat, [made(60, 5)])])
            for day in [7, 14, 21, 28] {
                addGym(&training, day, day == lastDay ? [lifted(squat, [made(55, 5)])] : [])
            }
            let plan = BlockSample.plan(gym, weeks: 5)
            let five = TrainingBlock(id: UUID(), startDay: monday, weekCount: 5, versions: [version(plan)], end: nil)
            return try review(five, training, today: 35)
        }
        let expected: [Int: ReviewCandidateRule] = [14: .holdTheWeight, 21: .keepAsItIs, 28: .holdTheWeight]
        for (day, rule) in expected {
            let shown = try found(lastDay: day)
            XCTAssertEqual(shown.lifts.map { lift -> LiftChange in lift.change }, [.down], "day \(day)")
            XCTAssertEqual(shown.candidates.map { item -> ReviewCandidateRule in item.rule }, [rule], "day \(day)")
        }
    }
}
