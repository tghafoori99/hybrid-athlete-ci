import Foundation
import XCTest
@testable import TrainingStore

/// F5-01 host tests for the pure rules: the calendar day, the draft and the hard limits.
final class BlockRulesTests: XCTestCase {
    private let monday = BlockSample.monday
    private let blockID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let versionID = UUID(uuidString: "00000000-0000-4000-8000-000000000100")!
    private let empty = PlanLibrary(exercises: [], gyms: [], workouts: [], revision: 0, acknowledgedRevision: 0)

    private func exercise(_ id: String, _ area: BodyArea) -> LibraryExercise {
        LibraryExercise(
            details: ExerciseDetails(id: id, name: id, bodyArea: area), isArchived: false, isUsed: false,
            hasHistory: false, confirmations: [])
    }

    /// A library with one full-body workout of about 66 minutes and one for the arms.
    private func ownLibrary(name: String = "Mine") -> (library: PlanLibrary, full: WorkoutDetails) {
        let ids = ["legs", "back", "chest", "arms"]
        let lines = ids.map { id -> WorkoutLine in
            WorkoutLine(exerciseID: id, workingSets: 5, repTargetLow: 8, repTargetHigh: 12, restSeconds: 120)
        }
        let full = WorkoutDetails(name: name, lines: lines)
        let arms = WorkoutDetails(name: "Arms", lines: [lines[3]])
        let library = PlanLibrary(
            exercises: [exercise("legs", .legs), exercise("back", .back), exercise("chest", .chest), exercise("arms", .arms)],
            gyms: [],
            workouts: [LibraryWorkout(details: arms, isArchived: false), LibraryWorkout(details: full, isArchived: false)],
            revision: 1, acknowledgedRevision: 0)
        return (library: library, full: full)
    }

    /// Mon run and gym, Tue BJJ, Wed run and gym, Thu gym and BJJ, Fri free, Sat long run.
    private func exampleSetup(minutes: Int64? = 90) -> BlockSetup {
        var setup = BlockSetup(startDay: monday)
        setup.gymDays = [0, 2, 3]
        setup.runDays = [0, 2, 5]
        setup.bjjDays = [1, 3]
        setup.weeklyRunMinutes = minutes
        return setup
    }

    private func draft(_ setup: BlockSetup, _ library: PlanLibrary? = nil) throws -> BlockDraft {
        try BlockRules.draft(setup, library: library ?? empty, blockID: blockID, versionID: versionID)
    }

    private func gymName(_ draft: BlockDraft, _ day: Int) -> String? {
        let id = draft.plan.days[day].compactMap { session -> UUID? in session.workoutID }.first
        return draft.newWorkouts.first { item -> Bool in item.details.id == id }?.details.name
    }

    // MARK: B8. The calendar day

    func testADayFollowsTheWallCalendarAtMidnightAndAcrossClockChanges() throws {
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let hour: Int64 = 3_600_000
        // Monday 26 October 2026, 00:00 GMT: the clocks went back the day before, which had 25 hours.
        let october: Int64 = 1_792_972_800_000
        let after = TrainingDay(october, timeZone: london)
        XCTAssertEqual(after.weekday, 0)
        XCTAssertEqual(TrainingDay(october - 1, timeZone: london), after.adding(-1))
        XCTAssertEqual(TrainingDay(october - 25 * hour, timeZone: london), after.adding(-1))
        XCTAssertEqual(TrainingDay(october - 25 * hour - 1, timeZone: london), after.adding(-2))
        // Monday 30 March 2026, 00:00 BST: the day before had 23 hours.
        let march: Int64 = 1_774_825_200_000
        let spring = TrainingDay(march, timeZone: london)
        XCTAssertEqual(spring.weekday, 0)
        XCTAssertEqual(TrainingDay(march - 1, timeZone: london), spring.adding(-1))
        XCTAssertEqual(TrainingDay(march - 23 * hour, timeZone: london), spring.adding(-1))
        XCTAssertEqual(TrainingDay(march - 23 * hour - 1, timeZone: london), spring.adding(-2))
        XCTAssertEqual(TrainingDay(1_774_224_000_000, timeZone: london), spring.adding(-7))
    }

    func testADayFollowsTheTimeZoneAndTheYearsEnd() throws {
        let utc = BlockSample.utc
        XCTAssertEqual(TrainingDay(BlockSample.mondayMs, timeZone: utc), monday)
        XCTAssertEqual(monday.utcMs, BlockSample.mondayMs)
        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3_600))
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 13 * 3_600))
        XCTAssertEqual(TrainingDay(BlockSample.mondayMs, timeZone: west), monday.adding(-1), "still Sunday there")
        XCTAssertEqual(TrainingDay(BlockSample.mondayMs + BlockSample.dayMs - 1, timeZone: east), monday.adding(1))
        // Friday 1 January 2027 is in the week of Monday 28 December 2026.
        let newYear = TrainingDay(1_798_761_600_000, timeZone: utc)
        XCTAssertEqual(newYear.weekday, 4)
        XCTAssertEqual(newYear.monday, monday.adding(28))
        XCTAssertEqual(TrainingDay(1_798_761_600_000 - 1, timeZone: utc).monday, newYear.monday)
        // Before 1970 too.
        XCTAssertEqual(TrainingDay(-1, timeZone: utc).number, -1)
        XCTAssertEqual(TrainingDay(-1, timeZone: utc).weekday, 2)
        XCTAssertEqual(TrainingDay(-BlockSample.dayMs, timeZone: utc).number, -1)
    }

    // MARK: Gym time

    func testTheEstimateFollowsTheWorkedExampleAndTheTemplatesFit() {
        // 10 min warm-up, 14 sets, the rests of the workout but the last, 5 changes, 3 min slack.
        XCTAssertEqual(GymEstimate.minutes(BlockTemplate.gymA.short), 45)
        XCTAssertEqual(GymEstimate.minutes(BlockTemplate.gymB.short), 45)
        XCTAssertEqual(GymEstimate.minutes(BlockTemplate.gymC.short), 43)
        XCTAssertEqual(BlockTemplate.allCases.map { item -> Int64 in GymEstimate.minutes(item.long) }, [59, 59, 56])
        XCTAssertEqual(GymEstimate.minutes([]), 0)
        var line = WorkoutLine(exerciseID: "a", workingSets: 1, repTargetLow: 5, repTargetHigh: 5, restSeconds: 600)
        XCTAssertEqual(GymEstimate.minutes([line]), 14, "no rest after the last set")
        line.warmupSets = 5
        XCTAssertEqual(GymEstimate.minutes([line]), 15, "five warm-up sets take longer than five minutes")
        XCTAssertEqual([2_699, 2_700, 2_701].map { seconds -> Int64 in GymEstimate.minutes(seconds: seconds) }, [45, 45, 46])
    }

    func testEveryTemplateExerciseIsKnownAndTheTemplatesCanBeSaved() throws {
        for template in BlockTemplate.allCases {
            for lines in [template.short, template.long] {
                XCTAssertNoThrow(try WorkoutDetails(name: template.rawValue, lines: lines).validated())
                for line in lines { XCTAssertNotNil(BlockTemplate.exercise(line.exerciseID), line.exerciseID) }
            }
        }
        for exercise in BlockTemplate.moreExercises {
            XCTAssertNoThrow(try exercise.validated())
            XCTAssertFalse(StarterLibrary.exercises.contains { item -> Bool in item.id == exercise.id })
            for other in exercise.alternatives { XCTAssertNotNil(BlockTemplate.exercise(other), other) }
        }
    }

    func testOverTheLimitTheLastSetsGoAndNeverTheRest() {
        let lines = BlockTemplate.gymA.short
        let fit = BlockRules.fitted(lines, limit: 40)
        XCTAssertEqual(fit.dropped, 3)
        XCTAssertEqual(GymEstimate.minutes(fit.lines), 40)
        XCTAssertEqual(fit.lines.map(\.exerciseID), Array(lines.map(\.exerciseID).prefix(5)), "the last exercise went")
        XCTAssertEqual(fit.lines.map(\.restSeconds), Array(lines.map(\.restSeconds).prefix(5)))
        XCTAssertEqual(fit.lines.map(\.workingSets), [3, 3, 2, 2, 1])
        XCTAssertEqual(BlockRules.fitted(lines, limit: 45).dropped, 0)
        // 45 minutes and 25 seconds do not fit in 45.
        var slower = lines
        slower[2].restSeconds = 120
        XCTAssertEqual(GymEstimate.seconds(slower), 2_725)
        XCTAssertEqual(GymEstimate.minutes(slower), 46)
        XCTAssertEqual(BlockRules.fitted(slower, limit: 45).dropped, 1)
        let least = BlockRules.fitted(lines, limit: 1)
        XCTAssertEqual(least.lines.count, 1, "never an empty workout")
        XCTAssertEqual(least.lines.first?.workingSets, 1)
    }

    // MARK: The draft

    func testTheExampleWeekIsDrafted() throws {
        let draft = try self.draft(exampleSetup())
        XCTAssertEqual(draft.newWorkouts.map(\.details.name), ["Gym A", "Gym B", "Gym C"])
        XCTAssertEqual(draft.plan.name, "Training block")
        XCTAssertNil(draft.plan.goal)
        XCTAssertEqual(draft.effectiveDay, monday)
        XCTAssertEqual(draft.basedOn, 0)
        // Monday: the run first, then Gym A.
        XCTAssertEqual(draft.plan.days[0].map(\.activity.sport), [.running, .gym])
        XCTAssertEqual(gymName(draft, 0), "Gym A")
        XCTAssertEqual(draft.plan.days[1], [BlockSession(.bjj(classMinutes: 60, sparringMinutes: 0))])
        // Wednesday: the optional gym day.
        XCTAssertEqual(draft.plan.days[2].map(\.isCore), [true, false])
        XCTAssertEqual(gymName(draft, 2), "Gym C")
        // Thursday: Gym B, then BJJ.
        XCTAssertEqual(draft.plan.days[3].map(\.activity.sport), [.gym, .bjj])
        XCTAssertEqual(gymName(draft, 3), "Gym B")
        XCTAssertEqual(draft.plan.days[4], [])
        XCTAssertEqual(draft.plan.days[5], [BlockSample.long(45)])
        XCTAssertEqual(draft.plan.days[6], [])
        // Week 4 has no optional gym day; week 5 has.
        XCTAssertEqual(draft.plan.days[23].map(\.activity.sport), [.running])
        XCTAssertEqual(draft.plan.days[30].map(\.activity.sport), [.running, .gym])
        XCTAssertEqual(draft.plan.efforts, [
            BlockEffort(3, 3), BlockEffort(2, 3), BlockEffort(2, 2), BlockEffort(3, 4), BlockEffort(2, 3), BlockEffort(1, 3),
        ])
    }

    func testRunningFollowsTheTable() throws {
        let draft = try self.draft(exampleSetup())
        let weeks = (0..<6).map { week -> [Int64] in
            [0, 2, 5].map { day -> Int64 in
                draft.plan.days[7 * week + day].map { session -> Int64 in session.runMinutes }.reduce(0, +)
            }
        }
        XCTAssertEqual(weeks, [[20, 25, 45], [25, 25, 50], [25, 30, 55], [20, 25, 45], [25, 30, 55], [30, 30, 60]])
        // Half of the start: the same shape.
        XCTAssertEqual(BlockRules.runs(start: 45, week: 0, days: 3).long, 25)
        XCTAssertEqual(BlockRules.runs(start: 45, week: 5, days: 3).short, [15, 15])
        // Little running makes fewer runs, and one run stays within the table's long run.
        XCTAssertEqual(BlockRules.runs(start: 20, week: 0, days: 3).short, [10])
        XCTAssertEqual(BlockRules.runs(start: 10, week: 0, days: 3).short, [])
        XCTAssertEqual(BlockRules.runs(start: 90, week: 5, days: 1).long, 60)
        for start in stride(from: Int64(10), through: 90, by: 5) {
            for week in 0..<6 {
                for days in 1...6 {
                    let runs = BlockRules.runs(start: start, week: week, days: days)
                    let total = runs.long + runs.short.reduce(0, +)
                    XCTAssertLessThanOrEqual(total, BlockRules.runCeilings[week], "\(start) \(week) \(days)")
                    XCTAssertTrue(runs.short.allSatisfy { minutes -> Bool in minutes >= 10 && minutes <= runs.long })
                }
            }
        }
    }

    func testRunningNeedsAStartAndNeverBeginsAbove90() throws {
        XCTAssertEqual(blockProblem { _ = try self.draft(self.exampleSetup(minutes: nil)) }, .runMinutesNeeded)
        XCTAssertEqual(blockProblem { _ = try self.draft(self.exampleSetup(minutes: 9)) }, .runMinutesNeeded)
        XCTAssertEqual(try draft(exampleSetup(minutes: 300)), try draft(exampleSetup(minutes: 90)))
        XCTAssertEqual(try draft(exampleSetup(minutes: 64)).plan, try draft(exampleSetup(minutes: 60)).plan)
        var none = exampleSetup(minutes: nil)
        none.runDays = []
        XCTAssertNoThrow(try draft(none), "no running, no question")
    }

    func testTheSameInputGivesTheSameDraft() throws {
        let own = ownLibrary().library
        for library in [empty, own] {
            let first = try draft(exampleSetup(), library)
            for _ in 0..<20 { XCTAssertEqual(try draft(exampleSetup(), library), first) }
            XCTAssertEqual(
                String(reflecting: first.plan), String(reflecting: try draft(exampleSetup(), library).plan), "byte for byte")
            XCTAssertEqual(Set(first.newWorkouts.map(\.details.id)).count, first.newWorkouts.count)
        }
        let other = try BlockRules.draft(exampleSetup(), library: empty, blockID: blockID, versionID: UUID())
        XCTAssertNotEqual(other.newWorkouts.first?.details.id, try draft(exampleSetup()).newWorkouts.first?.details.id)
    }

    func testOwnFullBodyWorkoutsComeFirstAndAreNeverCut() throws {
        let (library, full) = ownLibrary()
        XCTAssertEqual(BlockRules.fullBodyWorkouts(library).map(\.id), [full.id])
        var setup = exampleSetup()
        setup.gymLimits = [Int64](repeating: 75, count: 7)
        let whole = try draft(setup, library)
        XCTAssertEqual(whole.newWorkouts, [])
        XCTAssertEqual(whole.tooLong, [])
        XCTAssertTrue(whole.plan.days[0].contains { session -> Bool in session.workoutID == full.id })

        // Thursday has no time for it: the template of that day, and the draft says so.
        setup.gymLimits[3] = 45
        let short = try draft(setup, library)
        XCTAssertEqual(short.newWorkouts.map(\.details.name), ["Gym B"])
        XCTAssertEqual(short.newWorkouts.first?.details.lines, BlockTemplate.gymB.short)
        XCTAssertEqual(short.tooLong, [BlockTooLong(workoutID: full.id, weekday: 3)])
        XCTAssertEqual(gymName(short, 3), "Gym B")
        XCTAssertTrue(short.plan.days[0].contains { session -> Bool in session.workoutID == full.id }, "Monday has the time")

        setup.usesOwnWorkouts = false
        let templates = try draft(setup, library)
        XCTAssertEqual(templates.newWorkouts.map(\.details.name), ["Gym A", "Gym B", "Gym C"])
        XCTAssertEqual(templates.tooLong, [])
    }

    func testANewWorkoutNeverTakesATakenName() throws {
        let (library, _) = ownLibrary(name: "Gym A")
        var setup = exampleSetup()
        setup.usesOwnWorkouts = false
        XCTAssertEqual(try draft(setup, library).newWorkouts.map(\.details.name), ["Gym A 2", "Gym B", "Gym C"])
    }

    func testGymDaysLieApartAndAlwaysLeaveAFreeDay() throws {
        XCTAssertEqual(BlockRules.spread([0, 2, 3], 2), [0, 3])
        XCTAssertEqual(BlockRules.spread([0, 1, 2, 3, 4], 2), [0, 3])
        XCTAssertEqual(BlockRules.spread([4, 5, 6], 1, awayFrom: [0]), [4])
        XCTAssertEqual(BlockRules.spread([1], 2), [])
        // BJJ from Monday to Saturday: Tuesday and Sunday lie further apart, but leave no free day.
        XCTAssertEqual(BlockRules.spread([0, 1, 6], 2), [1, 6])
        XCTAssertEqual(BlockRules.spread([0, 1, 6], 2, taken: Set(0..<6)), [0, 1])
        var busy = BlockSetup(startDay: monday)
        busy.bjjDays = Set(0..<6)
        busy.gymDays = [0, 1, 6]
        XCTAssertEqual(try self.draft(busy).plan.days[0..<7].map(\.count), [2, 2, 1, 1, 1, 1, 0])
        // Six days are taken: the optional gym day would be the seventh, so there is none.
        var setup = BlockSetup(startDay: monday)
        setup.bjjDays = [1, 2, 4, 5]
        setup.gymDays = [0, 3, 6]
        let draft = try self.draft(setup)
        XCTAssertEqual(draft.plan.days[0].count + draft.plan.days[3].count + draft.plan.days[6].count, 2)
        // A day with a run and BJJ is full.
        var full = exampleSetup()
        full.gymDays = [0]
        full.bjjDays = [0]
        XCTAssertEqual(blockProblem { _ = try self.draft(full) }, .tooManySessions(monday))
        var all = BlockSetup(startDay: monday)
        all.bjjDays = Set(0..<7)
        XCTAssertEqual(blockProblem { _ = try self.draft(all) }, .noFreeDay(week: 1))
        XCTAssertEqual(blockProblem { _ = try self.draft(BlockSetup(startDay: self.monday)) }, .noSessions)
    }

    // MARK: Where running starts

    private func ledger(_ runs: [(day: Int, minutes: Int64?)]) -> RunLedger {
        RunLedger(runs: runs.map { run -> HealthRun in
            let start = BlockSample.noon(run.day)
            return HealthRun(
                healthUUID: UUID(), sourceName: "Source", sourceBundle: "com.example.runner", device: nil, startedAtMs: start,
                endedAtMs: start + 1_800_000, durationMs: run.minutes.map { minutes -> Int64 in minutes * 60_000 },
                distanceMeters: nil, averageHeartRateBpm: nil, activeEnergyKcal: nil, isIndoor: nil)
        }, decisions: [:])
    }

    private func recent(_ runs: [(day: Int, minutes: Int64?)], isConnected: Bool = true) -> Int64? {
        BlockRules.recentRunMinutes(
            ledger(runs), isConnected: isConnected, today: monday.adding(2), timeZone: BlockSample.utc)
    }

    func testRunningStartsFromTheLastFourWholeWeeks() {
        let runs: [(day: Int, minutes: Int64?)] = [(-28, 60), (-20, 60), (-9, 60), (-1, 79)]
        XCTAssertEqual(recent(runs), 60, "259 minutes in 4 weeks, rounded down to 5")
        XCTAssertEqual(recent(runs + [(0, 500), (-29, 500)]), 60, "only whole weeks")
        XCTAssertEqual(recent(runs + [(-3, 900)]), 90, "at most 90")
        XCTAssertEqual(recent([(-22, 60), (-20, 60), (-1, 60)]), 45, "a run in three of the four weeks")
        XCTAssertNil(recent([(-22, 60), (-1, 60)]), "two weeks are no average of four")
        XCTAssertNil(recent([(-22, 60), (-23, 60), (-24, 60), (-1, 60)]), "weeks count, not runs")
        XCTAssertNil(recent(runs, isConnected: false))
        XCTAssertNil(recent([(-20, 60), (-9, 60), (-1, 60)]), "the runs do not reach back four weeks")
        XCTAssertNil(recent(runs + [(-5, nil)]), "a run without a time")
        XCTAssertNil(recent([(-28, 10), (-20, 10), (-9, 10)]), "hardly any running")
        XCTAssertNil(recent([]))
    }

    // MARK: B4. The hard limits

    /// Every gym workout takes `gym` seconds.
    private func problems(_ plan: BlockPlan, from day: Int = 0, gym: Int64? = 2_700) -> [BlockProblem] {
        BlockRules.problems(plan, from: plan.startDay.adding(day), seconds: { _ -> Int64? in gym })
    }

    func testEachHardLimitHasItsProblem() {
        let gym = UUID()
        let good = BlockSample.plan([0: [BlockSample.easy(), BlockSample.gym(gym)], 1: [BlockSample.bjj()], 5: [BlockSample.long()]])
        XCTAssertEqual(problems(good), [])

        var plan = good
        for day in 7..<14 where plan.days[day].isEmpty { plan.days[day] = [BlockSample.bjj()] }
        XCTAssertEqual(problems(plan), [.noFreeDay(week: 2)])

        plan = good
        plan.days[1] = [BlockSample.bjj(), BlockSample.bjj(), BlockSample.bjj()]
        XCTAssertEqual(problems(plan), [.tooManySessions(monday.adding(1))])

        // Sunday's long run and Monday's, across two weeks.
        plan = good
        plan.days[5] = []
        plan.days[6] = [BlockSample.long()]
        plan.days[7] = [BlockSample.long()]
        plan.days[12] = []
        XCTAssertEqual(problems(plan), [.longRunAfterLongRun(monday.adding(7))])
        plan = good
        plan.days[5] = [BlockSample.long(30), BlockSample.long(30)]
        XCTAssertEqual(problems(plan), [.longRunAfterLongRun(monday.adding(5))])

        plan = good
        plan.gymLimits[0] = 45
        XCTAssertEqual(problems(plan), [])
        XCTAssertEqual(problems(plan, gym: 2_701).first, .gymTooLong(monday, minutes: 46, limit: 45), "one second over")
        plan.gymLimits[0] = 44
        XCTAssertEqual(problems(plan).first, .gymTooLong(monday, minutes: 45, limit: 44))
        XCTAssertEqual(problems(plan).count, 4)
        XCTAssertEqual(problems(plan, from: 8).count, 2, "days before the change keep what was approved")
        plan = good
        plan.days[0] = [BlockSample.gym(gym), BlockSample.gym(gym)]
        XCTAssertEqual(problems(plan), [.gymTooLong(monday, minutes: 90, limit: 60)], "two gym sessions share the day's time")
        XCTAssertEqual(problems(plan, gym: 1_800), [])
        XCTAssertEqual(
            problems(plan, gym: 1_825), [.gymTooLong(monday, minutes: 61, limit: 60)], "the seconds are added up first")

        plan = good
        plan.days[5] = [BlockSample.long(70)]
        XCTAssertEqual(problems(plan), [], "90 in week 1")
        plan.days[5] = [BlockSample.long(71)]
        XCTAssertEqual(problems(plan), [.tooMuchRunning(week: 1, minutes: 91, ceiling: 90)])
    }

    func testAPlanThatIsNoPlanIsRefused() {
        let good = BlockSample.plan([1: [BlockSample.bjj()]])
        XCTAssertEqual(problems(BlockSample.plan([:])), [.noSessions])
        XCTAssertEqual(problems(BlockSample.plan([0: [BlockSample.gym(UUID())]]), gym: nil).first, .unknownWorkout(monday))
        XCTAssertEqual(problems(BlockSample.plan([1: [BlockSample.bjj()]], start: monday.adding(1))), [.outOfRange])
        XCTAssertEqual(problems(BlockSample.plan([1: [BlockSample.easy(0)]])), [.outOfRange])
        XCTAssertEqual(problems(BlockSample.plan([1: [BlockSession(.bjj(classMinutes: 0, sparringMinutes: 0))]])), [.outOfRange])
        XCTAssertEqual(
            problems(BlockSample.plan([1: [BlockSession(.bjj(classMinutes: .max, sparringMinutes: 1))]])), [.outOfRange])
        var plan = good
        plan.efforts[0] = BlockEffort(3, 2)
        XCTAssertEqual(problems(plan), [.outOfRange])
        plan = good
        plan.days.removeLast()
        XCTAssertEqual(problems(plan), [.outOfRange])
        plan = good
        plan.gymLimits[6] = 75
        XCTAssertEqual(problems(plan), [])
        plan.gymLimits[6] = 76
        XCTAssertEqual(problems(plan), [.outOfRange])
    }

    func testEveryRuleHasItsOwnIDAndOneSentence() {
        XCTAssertEqual(BlockRule.allCases.filter(\.isHardLimit).count, 5)
        XCTAssertEqual(Set(BlockRule.allCases.map(\.reason)).count, BlockRule.allCases.count)
        for rule in BlockRule.allCases { XCTAssertTrue(rule.reason.hasSuffix("."), rule.rawValue) }
    }
}
