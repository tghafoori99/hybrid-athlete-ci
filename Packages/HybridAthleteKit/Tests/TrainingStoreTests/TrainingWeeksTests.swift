import Foundation
import XCTest
@testable import TrainingStore

/// F4-04 host tests for the pure functions behind Progress: sessions, minutes and load per week, best sets
/// and the estimated 1RM. Every expected value is worked out by hand.
final class TrainingWeeksTests: XCTestCase {
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    private let second: Int64 = 1_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000

    private func calendar(_ zone: String = "UTC") throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    private func session(_ sport: Sport, at startedAtMs: Int64, _ minutes: Int64?, _ effort: Int64?) -> SportSession {
        SportSession(sport: sport, startedAtMs: startedAtMs, minutes: minutes, effort: effort)
    }

    private func weeks(_ sessions: [SportSession], nowMs: Int64? = nil, zone: String = "UTC") throws -> [TrainingWeek] {
        TrainingWeek.weeks(sessions, nowMs: nowMs ?? noon, calendar: try calendar(zone))
    }

    // MARK: P2. Load and coverage

    /// The table of `docs/research-handover.md` 4.7: 90 + 300 + 525 = 915.
    func testAWeeksLoadIsTheSumOfItsRatedSessionsAndSaysWhatItCovers() throws {
        let rated = [
            session(.running, at: monday, 30, 3), session(.gym, at: monday + day, 50, 6),
            session(.bjj, at: monday + day, 75, 7),
        ]
        let week = try XCTUnwrap(try weeks(rated).last)
        XCTAssertEqual(week.weekStartMs, monday)
        XCTAssertEqual(week.total.load, 915)
        XCTAssertEqual(Sport.allCases.map { sport -> Int64? in week.totals(sport).load }, [300, 90, 525])

        let more = try XCTUnwrap(try weeks(rated + [
            session(.gym, at: monday + 2 * day, 40, nil), session(.gym, at: monday + 2 * day, nil, 8),
        ]).last)
        XCTAssertEqual(more.total.load, 915, "no effort and no time add nothing, and take nothing away")
        XCTAssertEqual(more.total.sessions, 5)
        XCTAssertEqual(more.total.rated, 3, "the sessions the load covers: one without a time is not rated")
        XCTAssertEqual(more.total.withoutMinutes, 1)
        XCTAssertEqual(more.totals(.gym).sessions, 3)
        XCTAssertEqual(more.totals(.gym).minutes, 90)
        XCTAssertEqual(more.totals(.gym).rated, 1)
    }

    func testAWeekWithoutARatedSessionHasNoLoadNotZero() throws {
        let week = try XCTUnwrap(try weeks([
            session(.gym, at: monday, 50, nil), session(.bjj, at: monday, 75, nil),
        ]).last)
        XCTAssertNil(week.total.load)
        XCTAssertEqual(week.total.rated, 0)
        XCTAssertEqual(week.total.sessions, 2)
        XCTAssertEqual(week.total.minutes, 125)
        XCTAssertNil(week.totals(.running).minutes)
        XCTAssertEqual(week.totals(.running).sessions, 0)
    }

    // MARK: P6. Weeks

    func testASessionBelongsToTheWeekItStartedInAndEmptyWeeksAreThere() throws {
        let sessions = [
            session(.gym, at: monday, 10, 1),
            // Sunday 23:59:59.999, and it ends on Monday.
            session(.gym, at: monday - 1, 60, 2),
            // The first moment of the oldest week shown, and the last one before it.
            session(.bjj, at: monday - 49 * day, 20, 5), session(.bjj, at: monday - 49 * day - 1, 20, 5),
        ]
        let shown = try weeks(sessions)
        XCTAssertEqual(shown.map(\.weekStartMs), (0..<8).reversed().map { back -> Int64 in monday - Int64(back) * 7 * day })
        XCTAssertEqual(shown.map(\.total.sessions), [1, 0, 0, 0, 0, 0, 1, 1])
        XCTAssertEqual(shown.map(\.total.load), [100, nil, nil, nil, nil, nil, 120, 10])
        XCTAssertEqual(try weeks([]).map(\.total.sessions), [0, 0, 0, 0, 0, 0, 0, 0])
        // In Tokyo, nine hours ahead, that Sunday evening is already Monday.
        XCTAssertEqual(try weeks(sessions, zone: "Asia/Tokyo").suffix(2).map(\.total.sessions), [0, 2])
        // One second before midnight on Sunday the week is still the old one; then a new one begins.
        XCTAssertEqual(try weeks(sessions, nowMs: monday - second).last?.weekStartMs, monday - 7 * day)
        XCTAssertEqual(try weeks(sessions, nowMs: monday).last?.weekStartMs, monday)
    }

    /// London leaves summer time on Sunday 25 October 2026: the week from Monday 19 October has 169 hours.
    func testTheWeekInWhichTheClocksGoBackHasAnHourMore() throws {
        // Monday 19 October, 00:00 BST, is Sunday 23:00 UTC; Monday 26 October, 00:00 GMT, is 00:00 UTC.
        let october19: Int64 = 1_792_364_400_000
        let october26: Int64 = 1_792_972_800_000
        XCTAssertEqual(october26 - october19, 169 * hour)
        let shown = try weeks([
            session(.gym, at: october19 - 1, 10, 1), session(.gym, at: october19, 10, 2),
            // Sunday 25 October, 23:30 GMT: 168 and a half hours into the week.
            session(.gym, at: october26 - 30 * minute, 10, 3), session(.gym, at: october26, 10, 4),
        ], zone: "Europe/London")
        XCTAssertEqual(shown.prefix(3).map(\.weekStartMs), [october19 - 7 * day, october19, october26])
        XCTAssertEqual(shown.prefix(3).map(\.total.load), [10, 50, 40])
        XCTAssertEqual(shown.last?.weekStartMs, monday)
        XCTAssertEqual(shown.count, 8)
    }

    /// London enters summer time on Sunday 29 March 2026: the week from Monday 23 March has 167 hours.
    func testTheWeekInWhichTheClocksGoForwardHasAnHourLess() throws {
        let march23: Int64 = 1_774_224_000_000
        // Monday 30 March, 00:00 BST, is Sunday 23:00 UTC.
        let march30: Int64 = 1_774_825_200_000
        XCTAssertEqual(march30 - march23, 167 * hour)
        let shown = try weeks([
            session(.gym, at: march30 - minute, 10, 1), session(.gym, at: march30 + 15 * minute, 10, 2),
        ], nowMs: march30 + day, zone: "Europe/London")
        XCTAssertEqual(shown.suffix(2).map(\.weekStartMs), [march23, march30])
        XCTAssertEqual(shown.suffix(2).map(\.total.load), [10, 20])
    }

    // MARK: Minutes, and P3

    private struct Gym {
        let watch: AppDatabase
        let phone: AppDatabase
        let plan: SeededPlan

        /// A workout of Gym A (bench press with a warm-up, row, shoulder press), finished unless `lasting` is nil.
        func workout(
            at startedAtMs: Int64, lasting durationMs: Int64?, _ log: (StartedWorkout) throws -> Void = { _ in }
        ) throws -> UUID {
            let started = try watch.startWorkout(
                token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: startedAtMs)
            try log(started)
            if let durationMs {
                _ = try watch.finishWorkout(
                    token: UUID(), workoutID: started.workoutID, nowMs: startedAtMs + durationMs)
            }
            try syncOperations(watch, phone)
            return started.workoutID
        }

        @discardableResult
        func log(_ slot: SetSlot, _ weightGrams: Int64, _ reps: Int64, at ms: Int64 = 1_000) throws -> SetRecord {
            try watch.confirmSet(
                token: UUID(), occurrenceID: slot.occurrenceID, values: lift(reps, weight: weightGrams), nowMs: ms)
        }

        func remove(_ set: SetRecord) throws {
            _ = try watch.voidSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, nowMs: 2_000)
        }
    }

    private func openGym(_ folder: PlanFolder) throws -> Gym {
        let watch = try folder.open("watch", .watch)
        return Gym(
            watch: watch, phone: try folder.open("phone", .phone),
            plan: try watch.seedSyntheticPlan(token: UUID(), plan: .gymA))
    }

    func testGymMinutesAreFinishMinusStartAndAWorkoutLeftOpenHasNoTime() throws {
        let folder = try PlanFolder()
        let gym = try openGym(folder)
        let durations: [Int64?] = [
            47 * minute + 29 * second, 47 * minute + 30 * second, 4 * hour, 4 * hour + 1, 29 * second, nil,
        ]
        var efforts = SessionEfforts()
        for (index, duration) in durations.enumerated() {
            let id = try gym.workout(at: monday + Int64(index) * 6 * hour, lasting: duration) { started in
                try gym.log(started.exercises[0].slots[1], 28_000, 10)
            }
            efforts.workouts[id] = EffortAnswer(number: Int64(index + 1), ratedID: id, effort: 2)
        }
        let sessions = SportSession.gym(try gym.phone.phoneStoreRead().workouts, efforts: efforts)
        XCTAssertEqual(sessions.reversed().map(\.minutes), [47, 48, 240, nil, nil], "the open one is no session yet")
        XCTAssertEqual(sessions.reversed().map { session -> Int64? in session.load?.value }, [94, 96, 480, nil, nil])
        let totals = SessionTotals(sessions)
        XCTAssertEqual(totals.sessions, 5)
        XCTAssertEqual(totals.minutes, 335)
        XCTAssertEqual(totals.load, 670)
        XCTAssertEqual(totals.withoutMinutes, 2)
    }

    // F3-07b: the watch's own duration is shown on the workout screen; Progress keeps its rule.
    func testTheWatchsFiguresDoNotChangeGymMinutes() throws {
        let folder = try PlanFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let workout = try WatchWorkout.start(watch, nowMs: monday)
        try workout.confirm(0, reps: 10, nowMs: monday + minute)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: monday + 50 * minute)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: monday)
        let figures = SessionFigures(durationSeconds: 1_800, averageHeartRate: 130, activeKilocalories: 200)
        try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: monday + 51 * minute)
        try syncOperations(watch, phone)
        try phone.rateWorkout(workout.workoutID, effort: 6, nowMs: monday + 52 * minute)
        let read = try phone.phoneStoreRead().workouts
        XCTAssertEqual(read.map(\.figures), [figures])
        let sessions = SportSession.gym(read, efforts: try phone.sessionEfforts())
        XCTAssertEqual(sessions.map(\.minutes), [50], "finish minus start")
        XCTAssertEqual(sessions.map(\.effort), [6])
    }

    func testAFinishedWorkoutCountsOnlyWithALoggedSet() throws {
        let folder = try PlanFolder()
        let gym = try openGym(folder)
        let empty = try gym.workout(at: monday, lasting: hour)
        let removed = try gym.workout(at: monday + 2 * hour, lasting: hour) { started in
            try gym.remove(try gym.log(started.exercises[0].slots[1], 28_000, 10))
        }
        let warmUp = try gym.workout(at: monday + 4 * hour, lasting: 10 * minute) { started in
            try gym.log(started.exercises[0].slots[0], 14_000, 10)
        }
        var efforts = SessionEfforts()
        for (index, id) in [empty, removed, warmUp].enumerated() {
            efforts.workouts[id] = EffortAnswer(number: Int64(index + 1), ratedID: id, effort: 3)
        }
        let workouts = try gym.phone.phoneStoreRead().workouts
        XCTAssertEqual(workouts.count, 3, "History still has them all")
        let totals = try XCTUnwrap(try weeks(SportSession.gym(workouts, efforts: efforts)).last).total
        XCTAssertEqual([totals.sessions, totals.rated, totals.withoutMinutes], [1, 1, 0])
        XCTAssertEqual(totals.minutes, 10)
        XCTAssertEqual(totals.load, 30)
        XCTAssertEqual(LiftHistory.all(workouts), [])
    }

    /// Codex finding 1: a load is worked out for at most a day.
    func testARunTooLongForALoadIsWithoutTimeAndNotRated() throws {
        let minutes: [Int64] = [1_440, 1_441, 1_500]
        let runs = minutes.enumerated().map { index, minutes -> HealthRun in
            run(UUID(), "com.example.runner", at: monday + Int64(index) * hour, durationMs: minutes * minute)
        }
        var answers: [UUID: EffortAnswer] = [:]
        for (index, run) in runs.enumerated() {
            answers[run.healthUUID] = EffortAnswer(number: Int64(index + 1), ratedID: run.healthUUID, effort: 4)
        }
        let ledger = RunLedger(runs: runs, decisions: [:])
        let efforts = RunEfforts(ledger: ledger, decisions: [:], answers: answers)
        XCTAssertEqual(efforts.effort(runs[2].healthUUID), 4)
        let week = try XCTUnwrap(try weeks(SportSession.runs(ledger, efforts: efforts)).last).total
        XCTAssertEqual([week.sessions, week.rated, week.withoutMinutes], [3, 1, 2])
        XCTAssertEqual(week.minutes, 1_440)
        XCTAssertEqual(week.load, 5_760)
    }

    private func run(_ id: UUID, _ bundle: String, at startedAtMs: Int64, durationMs: Int64?) -> HealthRun {
        HealthRun(
            healthUUID: id, sourceName: "Source", sourceBundle: bundle, device: nil, startedAtMs: startedAtMs,
            endedAtMs: startedAtMs + 30 * minute, durationMs: durationMs, distanceMeters: 5_000,
            averageHeartRateBpm: nil, activeEnergyKcal: nil, isIndoor: nil)
    }

    func testARunRecordedTwiceIsOneSessionWithOneLoad() throws {
        let one = UUID()
        let two = UUID()
        let later = UUID()
        let runs = [
            run(later, "com.example.runner", at: monday + day, durationMs: nil),
            run(one, "com.apple.health.SYNTHETIC", at: monday, durationMs: 1_661_000),
            run(two, "com.example.runner", at: monday + minute, durationMs: 1_700_000),
        ]
        let answers = [two: EffortAnswer(number: 1, ratedID: two, effort: 3)]
        func week(_ decisions: [RunPair: RunPairDecision]) throws -> SessionTotals {
            let ledger = RunLedger(runs: runs, decisions: decisions)
            let efforts = RunEfforts(ledger: ledger, decisions: decisions, answers: answers)
            return try XCTUnwrap(try weeks(SportSession.runs(ledger, efforts: efforts)).last).totals(.running)
        }
        // 27:41 is 28 minutes, 28:20 is 28 minutes; the later run has no time.
        let once = try week([:])
        XCTAssertEqual([once.sessions, once.rated, once.withoutMinutes], [2, 1, 1])
        XCTAssertEqual(once.minutes, 28)
        XCTAssertEqual(once.load, 84)
        XCTAssertEqual(try week([RunPair(one, two): .same]), once)
        let apart = try week([RunPair(one, two): .separate])
        XCTAssertEqual([apart.sessions, apart.rated, apart.withoutMinutes], [3, 1, 1])
        XCTAssertEqual(apart.minutes, 56)
        XCTAssertEqual(apart.load, 84, "two runs, one of them rated")
    }

    func testBJJWeeksAgreeWithTheBJJLogAndADeletedSessionIsOut() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        func log(_ startedAtMs: Int64, _ effort: Int64?) throws -> UUID {
            let id = UUID()
            try phone.logBJJSession(id, BJJEntry(
                startedAtMs: startedAtMs, style: .noGi, classMinutes: 45, sparringMinutes: 30, effort: effort), nowMs: noon)
            return id
        }
        _ = try log(monday, 7)
        _ = try log(monday + hour, nil)
        let gone = try log(monday + 2 * hour, 10)
        func totals() throws -> SessionTotals {
            try XCTUnwrap(try weeks(SportSession.bjj(try phone.bjjSessions())).last).totals(.bjj)
        }
        XCTAssertEqual(try totals().load, 1_275)
        try phone.deleteBJJSession(gone, from: 1, nowMs: noon)
        let left = try totals()
        XCTAssertEqual(left.load, 525)
        XCTAssertEqual(left.minutes, 150)
        let bjj = try XCTUnwrap(BJJWeek.weeks(try phone.bjjSessions(), calendar: try calendar()).first)
        XCTAssertEqual(bjj.load, left.load)
        XCTAssertEqual(bjj.minutes, left.minutes)
        XCTAssertEqual(bjj.sessions - bjj.withoutEffort, left.rated)
    }

    // MARK: P5. The estimated 1RM

    func testTheEstimateIsEpleyFromOneToTwelveRepetitions() {
        func grams(_ weight: Int64, _ reps: Int64, _ convention: LoadConvention = .perDumbbell) -> Int64? {
            OneRepMaxEstimate.make(weightGrams: weight, reps: reps, convention: convention)?.grams
        }
        XCTAssertEqual(
            OneRepMaxEstimate.make(weightGrams: 28_000, reps: 8, convention: .perDumbbell),
            OneRepMaxEstimate(grams: 35_470, method: "strength.e1rm_epley.v1", weightGrams: 28_000, reps: 8),
            "CALC-006: 35.466667 kg, to 10 g")
        XCTAssertEqual(grams(20_020, 2, .total), 21_350, "21.354667 kg, rounded once: 21.36 would be rounded twice")
        XCTAssertEqual(grams(20_025, 1, .total), 20_025)
        XCTAssertEqual(grams(100_000, 1, .barTotal), 100_000, "one repetition is the weight lifted")
        XCTAssertEqual(grams(100_000, 2, .barTotal), 106_670)
        XCTAssertEqual(grams(20_000, 12), 28_000)
        XCTAssertNil(grams(20_000, 13))
        XCTAssertNil(grams(20_000, 0))
        XCTAssertNil(grams(10_000, 5, .bodyweightPlus), "the body's weight is not stored")
        XCTAssertNil(grams(0, 5, .bodyweightPlus))
    }

    // MARK: P4. Best sets

    func testTheBestSetLeavesOutWarmUpsAndRemovedSetsAndFollowsCorrections() throws {
        let folder = try PlanFolder()
        let gym = try openGym(folder)
        let first = try gym.workout(at: monday - 7 * day, lasting: hour) { started in
            let bench = started.exercises[0].slots
            // A warm-up heavier than every working set.
            try gym.log(bench[0], 60_000, 5)
            try gym.log(bench[1], 28_000, 10)
            try gym.log(bench[2], 30_000, 3)
            try gym.remove(try gym.log(bench[3], 50_000, 8))
            // 15 repetitions: a best set, and no estimate.
            try gym.log(started.exercises[1].slots[0], 20_000, 15)
        }
        let second = try gym.workout(at: monday, lasting: hour) { started in
            let bench = started.exercises[0].slots
            let typo = try gym.log(bench[1], 82_000, 8)
            _ = try gym.watch.correctSet(
                token: UUID(), attemptID: typo.attemptID, expectedRevision: 1, values: lift(8), nowMs: 2_000)
            try gym.log(bench[2], 28_000, 9)
        }
        // Still open: not in the history yet.
        _ = try gym.workout(at: monday + day, lasting: nil) { started in
            try gym.log(started.exercises[2].slots[0], 18_000, 10)
        }
        let lifts = LiftHistory.all(try gym.phone.phoneStoreRead().workouts)
        XCTAssertEqual(lifts.map(\.id.exerciseKey), ["db-bench-press", "db-row"], "never added together")
        XCTAssertEqual(lifts[0].id.loadConvention, .perDumbbell)
        XCTAssertEqual(lifts[0].workouts, [
            LiftWorkout(
                workoutID: first, startedAtMs: monday - 7 * day, weightGrams: 30_000, reps: 3,
                // 28 × 40 / 30 = 37.333, more than 30 × 33 / 30 = 33.
                estimate: OneRepMaxEstimate(
                    grams: 37_330, method: OneRepMaxEstimate.method, weightGrams: 28_000, reps: 10)),
            LiftWorkout(
                workoutID: second, startedAtMs: monday, weightGrams: 28_000, reps: 9,
                // 28 × 39 / 30 = 36.4, per dumbbell.
                estimate: OneRepMaxEstimate(
                    grams: 36_400, method: OneRepMaxEstimate.method, weightGrams: 28_000, reps: 9)),
        ])
        XCTAssertEqual(lifts[1].workouts, [LiftWorkout(
            workoutID: first, startedAtMs: monday - 7 * day, weightGrams: 20_000, reps: 15, estimate: nil)])
    }

    /// Codex finding 5: not the plan's order. Later warm-ups and removed sets do not count.
    func testInOneWorkoutTheExerciseWithTheLatestWorkingSetComesFirst() throws {
        let folder = try PlanFolder()
        let gym = try openGym(folder)
        _ = try gym.workout(at: monday, lasting: hour) { started in
            let bench = started.exercises[0].slots
            try gym.log(bench[1], 28_000, 10, at: monday + 5 * minute)
            try gym.log(started.exercises[2].slots[0], 18_000, 10, at: monday + 20 * minute)
            try gym.log(started.exercises[1].slots[0], 26_000, 10, at: monday + 30 * minute)
            try gym.log(bench[0], 14_000, 10, at: monday + 40 * minute)
            try gym.remove(try gym.log(started.exercises[2].slots[1], 18_000, 10, at: monday + 50 * minute))
        }
        XCTAssertEqual(
            LiftHistory.all(try gym.phone.phoneStoreRead().workouts).map(\.id.exerciseKey),
            ["db-row", "db-shoulder-press", "db-bench-press"])
    }

    func testTheLastExerciseTrainedComesFirst() throws {
        let folder = try PlanFolder()
        let gym = try openGym(folder)
        for (week, exercise) in [1, 0, 2].enumerated() {
            _ = try gym.workout(at: monday + Int64(week) * day, lasting: hour) { started in
                let working = started.exercises[exercise].slots.filter { slot -> Bool in slot.kind == .working }
                try gym.log(working[0], 20_000, 10, at: monday + Int64(week) * day + minute)
            }
        }
        XCTAssertEqual(
            LiftHistory.all(try gym.phone.phoneStoreRead().workouts).map(\.id.exerciseKey),
            ["db-shoulder-press", "db-bench-press", "db-row"])
    }
}
