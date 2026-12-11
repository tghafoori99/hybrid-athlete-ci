import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-4: Progress and the block review in design v2, as values (UIG-T1 to UIG-T3). Expected values are worked out by
/// hand, as sums. Synthetic sessions only.
final class ProgressChartTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000
    private let firstDay = TrainingDay(number: 20_787)

    // MARK: Fixtures

    private func session(_ sport: Sport, minutes: Int64, effort: Int64?, weeksBack: Int64 = 0) -> SportSession {
        let startedAtMs = monday - weeksBack * 7 * day + 10 * hour
        return SportSession(sport: sport, startedAtMs: startedAtMs, minutes: minutes, effort: effort)
    }

    /// This week gym 260, running 200 and BJJ 180, the spec's example. Last week gym 200 and BJJ without an effort.
    private var sessions: [SportSession] {
        [
            session(.gym, minutes: 52, effort: 5), session(.running, minutes: 40, effort: 5),
            session(.bjj, minutes: 60, effort: 3), session(.gym, minutes: 40, effort: 5, weeksBack: 1),
            session(.bjj, minutes: 60, effort: nil, weeksBack: 1),
        ]
    }

    private var weeks: [TrainingWeek] { TrainingWeek.weeks(sessions, nowMs: noon, calendar: utc.calendar) }

    /// Progress's Week part of these sessions.
    private var part: PhoneWeekPart {
        PhoneWeekPart.make(weeks, runsConnected: true, nowMs: noon, clock: utc)
    }

    /// Winter, from Monday: gym Mon, Wed and Thu, BJJ Tue, runs Wed and Sat (as `PhoneWeekRingTests`).
    private func approveWinter(_ phone: AppDatabase) throws {
        let zone = utc.calendar.timeZone
        let nowMs = monday + 12 * hour
        var form = PhoneBlockSetup(
            try phone.trainingBlocks(timeZone: zone, nowMs: nowMs), runs: nil, nowMs: nowMs, timeZone: zone)
        form.setup.name = "Winter"
        form.setup.gymDays = [0, 2, 3]
        form.setup.bjjDays = [1]
        form.setup.runDays = [2, 5]
        form.setup.weeklyRunMinutes = 60
        guard case .review(let editor) = form.draft(try phone.planLibrary()) else { return XCTFail("no draft") }
        XCTAssertEqual(editor.approve(to: phone, timeZone: zone, nowMs: nowMs), .approved)
    }

    // MARK: UIG-T1, the bars are Progress's weekly loads

    func testEachBarsPartsAreProgresssWeeklyLoadsPerSportGymAtTheBottom() throws {
        let chart = PhoneLoadChart.make(part)
        XCTAssertEqual(chart.columns.count, 8)
        let gym: Int64 = 52 * 5
        let running: Int64 = 40 * 5
        let bjj: Int64 = 60 * 3
        let thisWeek = try XCTUnwrap(chart.columns.last)
        XCTAssertEqual(thisWeek.segments, [
            PhoneLoadSegment(sport: .gym, load: gym, base: 0),
            PhoneLoadSegment(sport: .running, load: running, base: gym),
            PhoneLoadSegment(sport: .bjj, load: bjj, base: gym + running),
        ])
        let total: Int64 = gym + running + bjj
        XCTAssertEqual(thisWeek.total, Optional(total))
        XCTAssertEqual(thisWeek.label, "30 Nov")
        XCTAssertTrue(thisWeek.isCurrent)

        let lastWeek = chart.columns[6]
        let lastGym: Int64 = 40 * 5
        XCTAssertEqual(lastWeek.segments, [PhoneLoadSegment(sport: .gym, load: lastGym, base: 0)], "BJJ is not rated")
        XCTAssertEqual(lastWeek.total, Optional(lastGym))
        XCTAssertFalse(lastWeek.isCurrent)
        XCTAssertEqual(chart.columns[0].segments, [])
        XCTAssertNil(chart.columns[0].total, "no load, never 0")
        XCTAssertEqual(chart.columns.filter(\.isCurrent).count, 1)

        // Every part is the load Progress shows for that sport and week.
        for (column, week) in zip(chart.columns, weeks) {
            for sport in Sport.allCases {
                let shown = column.segments.first { segment -> Bool in segment.sport == sport }?.load
                XCTAssertEqual(shown, week.totals(sport).load, "\(column.label), \(sport)")
            }
            XCTAssertEqual(column.total, week.total.load, column.label)
        }
        XCTAssertEqual(chart.top, total)
        XCTAssertFalse(chart.hasPlan)
        XCTAssertEqual(chart.columns.map(\.planned), [Int64?](repeating: nil, count: 8))

        // A review's last week is not this week.
        XCTAssertFalse(PhoneLoadChart.make(part, isLastCurrent: false).columns.contains(where: \.isCurrent))
    }

    func testThePlanLineIsTheBlocksPlannedLoadOverItsWeeksOnly() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        try approveWinter(phone)
        let zone = utc.calendar.timeZone
        let library = try phone.planLibrary()
        let minutes = try XCTUnwrap(PlannedLoad.gymMinutes(library))
        func planned(_ week: TrainingDay, _ read: BlockStoreRead, today: TrainingDay) -> Int64? {
            PlannedLoad.plannedLoad(
                week: week, block: read.active(on: today), moves: read.moves, efforts: .defaults, gymMinutes: minutes)?
                .total
        }

        // The block's first week is this week: the line is over it alone.
        let nowMs = monday + 12 * hour
        let read = try phone.trainingBlocks(timeZone: zone, nowMs: nowMs)
        let plan = PhoneProgressPlan.make(read, library: library, nowMs: nowMs, clock: utc)
        XCTAssertNil(plan.note)
        let first = try XCTUnwrap(planned(firstDay, read, today: firstDay))
        XCTAssertGreaterThan(first, 0)
        let expected: [Int64?] = [nil, nil, nil, nil, nil, nil, nil, first]
        XCTAssertEqual(plan.weeks, expected)

        // A week later: the block's first two weeks.
        let laterMs = nowMs + 7 * day
        let later = try phone.trainingBlocks(timeZone: zone, nowMs: laterMs)
        let second = planned(firstDay.adding(7), later, today: firstDay.adding(7))
        XCTAssertNotNil(second)
        let both: [Int64?] = [nil, nil, nil, nil, nil, nil, first, second]
        XCTAssertEqual(PhoneProgressPlan.make(later, library: library, nowMs: laterMs, clock: utc).weeks, both)

        // On the chart: each bar's plan, and the scale reaches the plan.
        let chart = PhoneLoadChart.make(part, planned: plan.weeks)
        XCTAssertEqual(chart.columns.map(\.planned), expected)
        XCTAssertTrue(chart.hasPlan)
        let total: Int64 = 52 * 5 + 40 * 5 + 60 * 3
        XCTAssertEqual(chart.top, max(total, first))
    }

    func testWithoutABlockThereIsNoLineAndAFailedReadSaysSo() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let zone = utc.calendar.timeZone
        let nowMs = monday + 12 * hour
        let none = PhoneProgressPlan.make(
            try phone.trainingBlocks(timeZone: zone, nowMs: nowMs), library: try phone.planLibrary(), nowMs: nowMs,
            clock: utc)
        XCTAssertEqual(none, PhoneProgressPlan(weeks: [], note: nil), "no block is no failure, and no 0 plan")
        XCTAssertFalse(PhoneLoadChart.make(part, planned: none.weeks).hasPlan)
        XCTAssertEqual(
            PhoneProgressPlan.make(nil, library: try phone.planLibrary(), nowMs: nowMs, clock: utc),
            PhoneProgressPlan(weeks: [], note: BlockText.couldNotRead))

        try approveWinter(phone)
        let read = try phone.trainingBlocks(timeZone: zone, nowMs: nowMs)
        XCTAssertEqual(
            PhoneProgressPlan.make(read, library: nil, nowMs: nowMs, clock: utc),
            PhoneProgressPlan(weeks: [], note: RingText.planNotRead), "no plan rather than one without the gym")
    }

    // MARK: UIG-T3, the bars in words

    func testEachBarIsReadAsItsWeekEachSportsLoadAndTheTotal() throws {
        let plan: Int64 = 1_600
        var planned = [Int64?](repeating: nil, count: 8)
        planned[7] = plan
        let chart = PhoneLoadChart.make(part, planned: planned)
        let thisWeek = try XCTUnwrap(chart.columns.last)
        XCTAssertEqual(thisWeek.accessibilityLabel, "This week")
        XCTAssertEqual(
            thisWeek.accessibilityValue, "Gym 260 AU, Running 200 AU, BJJ 180 AU, total 640 AU, block plan 1,600 AU")
        XCTAssertEqual(chart.columns[6].accessibilityLabel, "Last week")
        XCTAssertEqual(
            chart.columns[6].accessibilityValue, "Gym 200 AU, Running no load, BJJ no load, total 200 AU",
            "outside the block, no plan")
        XCTAssertEqual(chart.columns[0].accessibilityLabel, "Week of 12 Oct")
        XCTAssertEqual(chart.columns[0].accessibilityValue, "Gym no load, Running no load, BJJ no load, no load")
        XCTAssertEqual(chart.top, plan)
    }

    // MARK: The sport tiles

    func testEachTileHasItsLoadSessionsAndMinutes() throws {
        let tiles = try XCTUnwrap(part.week(nil)).sports.map { figures -> PhoneSportTile in
            PhoneSportTile.make(figures)
        }
        XCTAssertEqual(tiles.map(\.name), ["Gym", "Running", "BJJ"])
        XCTAssertEqual(tiles.map(\.load), ["260 AU", "200 AU", "180 AU"])
        XCTAssertEqual(tiles.map(\.line), ["1 session · 52 min", "1 session · 40 min", "1 session · 60 min"])
        XCTAssertEqual(tiles[0].accessibilityText, "Gym, 1 session, 52 min, load 260 AU")

        let lastWeek = try XCTUnwrap(part.week("23 Nov")).sports.map { figures -> PhoneSportTile in
            PhoneSportTile.make(figures)
        }
        XCTAssertEqual(lastWeek.map(\.line), ["1 session · 40 min", "0 sessions", "1 session · 60 min"])
        XCTAssertEqual(lastWeek.map(\.load), ["200 AU", PhoneText.dash, PhoneText.dash])

        // Runs that are not connected: a dash, not 0 sessions.
        let unconnected = PhoneWeekPart.make(weeks, runsConnected: false, nowMs: noon, clock: utc)
        let running = try XCTUnwrap(unconnected.week("23 Nov")?.sports[1])
        XCTAssertEqual(PhoneSportTile.make(running).line, PhoneText.dash)
    }

    // MARK: The lift's figure

    private let press = LiftID(
        exerciseKey: "press", equipmentKey: "dumbbell", loadConvention: .perDumbbell, implementCount: 2)

    private func workout(_ index: Int64, _ kilograms: Int64, _ reps: Int64) -> LiftWorkout {
        let grams = kilograms * 1_000
        return LiftWorkout(
            workoutID: UUID(), startedAtMs: monday + index * day, weightGrams: grams, reps: reps,
            estimate: OneRepMaxEstimate.make(weightGrams: grams, reps: reps, convention: .perDumbbell))
    }

    private func lift(_ workouts: [LiftWorkout]) -> (PhoneLift, LiftHistory) {
        let history = LiftHistory(id: press, name: "Press", workouts: workouts)
        return (PhoneLift.make(history, title: "Press", clock: utc), history)
    }

    func testTheFigureIsTheShownWorkoutsEstimateWithItsChangeSinceTheFirst() throws {
        // Epley to 10 g: 28 × (1 + 10/30) = 37.33; 15 reps has none; 30 × (1 + 10/30) = 40; 30 × (1 + 8/30) = 38.
        let workouts = [workout(0, 28, 10), workout(2, 28, 15), workout(4, 30, 10), workout(7, 30, 8)]
        XCTAssertNil(workouts[1].estimate)
        let (shown, history) = lift(workouts)

        let newest = try XCTUnwrap(PhoneLiftFigure.make(shown, shown: nil, history: history))
        XCTAssertEqual(newest.value, "38")
        XCTAssertEqual(newest.unit, "kg each, est. 1RM")
        // 38.00 − 37.33 over the four workouts from the first estimate.
        XCTAssertEqual(newest.change, "+0.67 in 4")
        XCTAssertEqual(newest.accessibilityText, "est. 1RM 38 kg each, up 0.67 kg each over 4 workouts")

        let third = try XCTUnwrap(PhoneLiftFigure.make(shown, shown: workouts[2].workoutID, history: history))
        XCTAssertEqual(third.value, "40")
        XCTAssertEqual(third.change, "+2.67 in 3")

        XCTAssertNil(
            PhoneLiftFigure.make(shown, shown: workouts[1].workoutID, history: history),
            "no estimate: the best set stays the figure")
        let first = try XCTUnwrap(PhoneLiftFigure.make(shown, shown: workouts[0].workoutID, history: history))
        XCTAssertEqual(first.value, "37.33")
        XCTAssertNil(first.change, "nothing before it")
        XCTAssertEqual(first.accessibilityText, "est. 1RM 37.33 kg each")
        XCTAssertNil(PhoneLiftFigure.make(shown, shown: nil, history: nil))
    }

    func testAFallAndNoChangeAreSaid() throws {
        let fall = [workout(0, 30, 10), workout(3, 30, 8)]
        let (down, downHistory) = lift(fall)
        let fell = try XCTUnwrap(PhoneLiftFigure.make(down, shown: nil, history: downHistory))
        XCTAssertEqual(fell.change, "\u{2212}2 in 2")
        XCTAssertEqual(fell.accessibilityText, "est. 1RM 38 kg each, down 2 kg each over 2 workouts")

        let (same, sameHistory) = lift([workout(0, 30, 8), workout(3, 30, 8)])
        let held = try XCTUnwrap(PhoneLiftFigure.make(same, shown: nil, history: sameHistory))
        XCTAssertEqual(held.change, "\u{00B1}0 in 2")
        XCTAssertEqual(held.accessibilityText, "est. 1RM 38 kg each, the same over 2 workouts")

        // The change counts from the first workout that has an estimate, not from the first workout.
        let (late, lateHistory) = lift([workout(0, 28, 15), workout(2, 28, 10), workout(4, 30, 8)])
        let lateStart = try XCTUnwrap(PhoneLiftFigure.make(late, shown: nil, history: lateHistory))
        XCTAssertEqual(lateStart.change, "+0.67 in 2")
    }

    // MARK: UIG-T2, the review's rings in words

    func testEachReviewRingIsItsFractionAndItsWords() throws {
        let done = PhoneReviewRing.make(
            ReviewWeekLoad(number: 1, kind: .done, done: 1_520, planned: 1_500, isLighter: false))
        XCTAssertEqual(done.label, "W1")
        XCTAssertEqual(try XCTUnwrap(done.fraction), 1, accuracy: 1e-9)
        XCTAssertEqual(done.accessibilityText, "Week 1, load 1,520 AU of 1,500 AU planned")

        let now = PhoneReviewRing.make(
            ReviewWeekLoad(number: 3, kind: .now, done: 640, planned: 1_600, isLighter: false))
        XCTAssertEqual(now.label, "Now")
        XCTAssertEqual(try XCTUnwrap(now.fraction), 640.0 / 1_600, accuracy: 1e-9)
        XCTAssertEqual(now.accessibilityText, "Week 3, now, load 640 AU of 1,600 AU planned")

        let later = PhoneReviewRing.make(
            ReviewWeekLoad(number: 4, kind: .planned, done: nil, planned: 1_100, isLighter: true))
        XCTAssertEqual(later.label, "W4")
        XCTAssertNil(later.fraction)
        XCTAssertEqual(later.accessibilityText, "Week 4, lighter week, 1,100 AU planned")

        let unrated = PhoneReviewRing.make(
            ReviewWeekLoad(number: 2, kind: .done, done: nil, planned: 1_500, isLighter: false))
        XCTAssertEqual(unrated.fraction, Optional(0.0))
        XCTAssertEqual(unrated.accessibilityText, "Week 2, no load of 1,500 AU planned")

        let unplanned = PhoneReviewRing.make(
            ReviewWeekLoad(number: 2, kind: .done, done: 300, planned: nil, isLighter: false))
        XCTAssertNil(unplanned.fraction)
        XCTAssertEqual(unplanned.accessibilityText, "Week 2, load 300 AU")
    }
}
