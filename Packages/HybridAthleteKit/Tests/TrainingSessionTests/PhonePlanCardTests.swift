import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-2: the Plan card, the block week's ring card and the suggestion sheet's planned load, as values (UIP-T1 to
/// UIP-T3). Expected values are worked out by hand and written as sums. Synthetic block and sessions only.
final class PhonePlanCardTests: XCTestCase {
    private let zone = TimeZone(identifier: "UTC")!
    private var clock: PhoneClock { PhoneClock(timeZone: zone) }
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)
    private let mondayMs: Int64 = 1_795_996_800_000
    private let dayMs: Int64 = 86_400_000
    private let hourMs: Int64 = 3_600_000
    private var folder: StoreFolder!
    private var phone: AppDatabase!

    // The weeks of the block at the default typical efforts, each worked out by hand.
    private let easyLoad: Int64 = 15 * 3
    private let bjjLoad: Int64 = 60 * 4 + 30 * 7
    private let longLoad: Int64 = 40 * 4
    // Week 4, the lighter week: each effort one lower.
    private let lighterEasy: Int64 = 15 * 2
    private let lighterBJJ: Int64 = 60 * 3 + 30 * 6
    private let lighterLong: Int64 = 40 * 3

    private var normalWeek: Int64 { easyLoad + bjjLoad + longLoad }
    private var lighterWeek: Int64 { lighterEasy + lighterBJJ + lighterLong }

    /// Four weeks, each the same: Mon easy run 15, Wed BJJ 60 + 30, Fri an optional easy run of 10, Sat long run 40.
    /// Tue, Thu and Sun are free. Week 4 is the lighter week.
    override func setUpWithError() throws {
        folder = try StoreFolder()
        phone = try folder.open("phone", .phone)
        let week: [Int: [BlockSession]] = [
            0: [BlockSession(.run(isLong: false, minutes: 15))],
            2: [BlockSession(.bjj(classMinutes: 60, sparringMinutes: 30))],
            4: [BlockSession(.run(isLong: false, minutes: 10), isCore: false)],
            5: [BlockSession(.run(isLong: true, minutes: 40))],
        ]
        let plan = BlockPlan(
            name: "Base (synthetic)", goal: nil, startDay: monday, weekCount: 4,
            gymLimits: [Int64](repeating: 60, count: 7), efforts: Array(BlockRules.efforts.prefix(4)),
            days: (0..<28).map { day -> [BlockSession] in week[day % 7] ?? [] })
        _ = try phone.approveBlock(
            BlockDraft(blockID: UUID(), versionID: UUID(), basedOn: 0, effectiveDay: monday, plan: plan),
            timeZone: zone, nowMs: noon(0))
    }

    override func tearDownWithError() throws {
        phone = nil
        folder = nil
    }

    // MARK: Fixtures

    /// Noon, `day` days after that Monday.
    private func noon(_ day: Int) -> Int64 { mondayMs + Int64(day) * dayMs + dayMs / 2 }

    private func read(_ day: Int) throws -> BlockStoreRead { try phone.trainingBlocks(timeZone: zone, nowMs: noon(day)) }

    private func suggestions(_ day: Int) throws -> PhoneSuggestions {
        PhoneSuggestions(try XCTUnwrap(try phone.blockFacts(timeZone: zone, nowMs: noon(day))))
    }

    private func gymMinutes() throws -> [UUID: Int64] { try XCTUnwrap(PlannedLoad.gymMinutes(try phone.planLibrary())) }

    private func sportSession(_ sport: Sport, day: Int, hour: Int64, minutes: Int64?, effort: Int64?) -> SportSession {
        SportSession(
            sport: sport, startedAtMs: mondayMs + Int64(day) * dayMs + hour * hourMs, minutes: minutes, effort: effort)
    }

    /// Week 1: a run of 30 min at effort 4 on Tue, BJJ 90 min at effort 6 on Wed, BJJ 60 min without an effort on Fri.
    /// Week 2: a run of 20 min at effort 5 on Mon, BJJ 90 min at effort 5 on Wed morning.
    private var trained: [SportSession] {
        [
            sportSession(.running, day: 1, hour: 7, minutes: 30, effort: 4),
            sportSession(.bjj, day: 2, hour: 19, minutes: 90, effort: 6),
            sportSession(.bjj, day: 4, hour: 19, minutes: 60, effort: nil),
            sportSession(.running, day: 7, hour: 7, minutes: 20, effort: 5),
            sportSession(.bjj, day: 9, hour: 8, minutes: 90, effort: 5),
        ]
    }

    /// Tuesday: Monday's easy run was missed and Health was read since, so the plan suggests it for Tuesday. Approved.
    @discardableResult
    private func approveMove() throws -> PhoneSuggestion {
        try phone.recordHealthRunsConnected(nowMs: noon(1))
        try phone.recordHealthRunImport(nowMs: noon(1))
        let shown = try XCTUnwrap(try suggestions(1).next)
        XCTAssertEqual(shown.suggestion.rule, .missedSession)
        XCTAssertEqual(shown.suggestion.movedTo, monday.adding(1))
        XCTAssertEqual(shown.approve(to: phone, now: { (ms: noon(1), timeZone: zone) }), .approved)
        return shown
    }

    private func card(_ day: Int, sessions: [SportSession]?) throws -> PhoneBlockLoad? {
        PhoneBlockLoad.make(
            try read(day), library: try phone.planLibrary(), sessions: sessions, nowMs: noon(day), clock: clock)
    }

    private func weekLoad(_ number: Int, day: Int, library: PlanLibrary?) throws -> PhoneBlockWeekLoad? {
        PhoneBlockWeekLoad.make(
            number, blocks: try read(day), library: library, sessions: trained, nowMs: noon(day), clock: clock)
    }

    // MARK: UIP-T1, the Plan card's percentage and bars

    func testTheBlockPercentageAndEachBarArePlannedAndDoneLoadSums() throws {
        try approveMove()
        let found = try XCTUnwrap(try card(9, sessions: trained))

        let expectedNormal: Int64 = 655
        let expectedLighter: Int64 = 510
        XCTAssertEqual(normalWeek, expectedNormal)
        XCTAssertEqual(lighterWeek, expectedLighter)
        let planned: [Int64] = [normalWeek, normalWeek, normalWeek, lighterWeek]
        XCTAssertEqual(found.bars.map(\.planned), planned, "the optional run is left out, week 4 is lighter")
        let firstDone: Int64 = 30 * 4 + 90 * 6
        let secondDone: Int64 = 20 * 5 + 90 * 5
        let done: [Int64?] = [firstDone, secondDone, nil, nil]
        XCTAssertEqual(found.bars.map(\.done), done, "the unrated BJJ adds nothing; later weeks have no done load")
        XCTAssertEqual(found.bars.map(\.kind), [.done, .current, .later, .later])
        XCTAssertEqual(found.bars.map(\.number), [1, 2, 3, 4])

        // The tallest is week 1's done load, 660: done weeks by their done load, later weeks by their plan.
        let heights: [Double] = [660.0 / 660.0, 550.0 / 660.0, 655.0 / 660.0, 510.0 / 660.0]
        for (bar, height) in zip(found.bars, heights) {
            XCTAssertEqual(bar.height, height, accuracy: 1e-9, "week \(bar.number)")
        }

        let blockPlanned: Int64 = 3 * 655 + 510
        XCTAssertEqual(found.planned, blockPlanned)
        let blockDone: Int64 = 660 + 550
        XCTAssertEqual(found.done, blockDone)
        // Week 1 whole, and week 2 up to and including Wednesday: Monday's run and the BJJ.
        let byToday: Int64 = 655 + 45 + 450
        XCTAssertEqual(found.byToday, byToday)
        // 1,210 × 100 ÷ 2,475 = 48.9, rounded down.
        let percent: Int64 = 48
        XCTAssertEqual(found.percent, percent)
        XCTAssertEqual(found.ring.done, "48%")
        XCTAssertNil(found.ring.planned)
        XCTAssertEqual(found.dates, "30 Nov – 27 Dec")

        // The ring: arcs are the block's done load per sport over its planned load, the tick is plan by today.
        let running: Int64 = 30 * 4 + 20 * 5
        let bjj: Int64 = 90 * 6 + 90 * 5
        XCTAssertEqual(found.ring.geometry.arcs.map(\.sport), [.running, .bjj], "no gym was done: no arc")
        let arcs = found.ring.geometry.arcs
        XCTAssertEqual(arcs[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(arcs[0].length, Double(running) / 2_475, accuracy: 1e-9)
        XCTAssertEqual(arcs[1].start, Double(running) / 2_475, accuracy: 1e-9)
        XCTAssertEqual(arcs[1].length, Double(bjj) / 2_475, accuracy: 1e-9)
        XCTAssertEqual(found.ring.geometry.tick ?? -1, 1_150.0 / 2_475.0, accuracy: 1e-9)
        XCTAssertEqual(
            found.ring.accessibilityLabel,
            "Block 48% done: load 1,210 of 2,475 planned: gym none, running 220, BJJ 990. Plan by today 1,150.")
        XCTAssertEqual(
            found.barsAccessibilityText,
            "Week 1, load 660 of 655 planned. Week 2, this week, load 550 of 655 planned. Week 3, 655 planned. "
                + "Week 4, 510 planned")
    }

    /// The approved move counts once: without it, week 1 would have Monday's run twice.
    func testAnApprovedMoveCountsOnceInTheCard() throws {
        try approveMove()
        let read = try read(9)
        let block = try XCTUnwrap(read.active(on: monday.adding(9)))
        XCTAssertEqual(read.moves.count, 1)
        let twice: Int64 = 655 + 45
        XCTAssertEqual(
            PlannedLoad.plannedLoad(
                week: monday, block: block, moves: [], efforts: .defaults, gymMinutes: try gymMinutes())?.total,
            twice)
        let once: Int64 = 655
        XCTAssertEqual(try XCTUnwrap(try card(9, sessions: trained)).bars.first?.planned, once)
    }

    func testWithNothingRatedTheCardSaysNoPercentNeverZero() throws {
        let found = try XCTUnwrap(try card(9, sessions: []))
        XCTAssertNil(found.done)
        XCTAssertNil(found.percent)
        XCTAssertEqual(found.ring.done, PhoneText.dash)
        XCTAssertEqual(found.ring.geometry.arcs, [])
        let done: [Int64?] = [nil, nil, nil, nil]
        XCTAssertEqual(found.bars.map(\.done), done)
        XCTAssertEqual(found.bars.map(\.height)[0], 0, accuracy: 1e-9)
        XCTAssertEqual(found.bars.map(\.height)[2], 1, accuracy: 1e-9, "a later week at its planned height")
    }

    func testWithoutABlockOrAReadThereIsNoCard() throws {
        XCTAssertNil(try card(9, sessions: nil), "the training could not be read")
        XCTAssertNil(
            PhoneBlockLoad.make(try read(9), library: nil, sessions: trained, nowMs: noon(9), clock: clock),
            "the library could not be read")
        XCTAssertNil(PhoneBlockLoad.make(nil, library: try phone.planLibrary(), sessions: trained, nowMs: noon(9), clock: clock))
        XCTAssertNil(try card(28, sessions: trained), "the block is over")
    }

    // MARK: UIP-T2, the sheet's planned load

    func testAMissedSessionPlannedAgainLeavesTheWeeksPlannedLoadUnchanged() throws {
        let shown = try approveMove()
        let load = try XCTUnwrap(shown.plannedLoad)
        let before: Int64 = 15 * 3 + 450 + 160
        XCTAssertEqual(load.before, before)
        XCTAssertEqual(load.after, before, "once, on its new day")
        XCTAssertTrue(load.isUnchanged)
        XCTAssertEqual(load.title, "Week's planned load")
        XCTAssertEqual(load.text, "655, unchanged")
        XCTAssertEqual(load.accessibilityText, "Week's planned load, 655, unchanged")

        // As the store has it once approved.
        let read = try read(1)
        let block = try XCTUnwrap(read.active(on: monday.adding(1)))
        XCTAssertEqual(
            PlannedLoad.plannedLoad(
                week: monday, block: block, moves: read.moves, efforts: .defaults, gymMinutes: try gymMinutes())?.total,
            load.after)
    }

    func testASkippedSessionOfAnotherWeekLowersThatWeeksPlannedLoad() throws {
        XCTAssertNil(PhoneSuggestions.mark(monday.adding(9), as: .cannotTrain, on: phone, timeZone: zone, nowMs: noon(1)))
        let shown = try XCTUnwrap(try suggestions(1).next)
        XCTAssertEqual(shown.question, "Skip BJJ on Wed 9 Dec?")
        let load = try XCTUnwrap(shown.plannedLoad)
        let before: Int64 = 45 + 450 + 160
        let after: Int64 = 45 + 160
        XCTAssertEqual(load.before, before)
        XCTAssertEqual(load.after, after)
        XCTAssertFalse(load.isUnchanged)
        XCTAssertEqual(load.title, "Week 2 planned load")
        XCTAssertEqual(load.text, "655 → 205")
        XCTAssertEqual(load.accessibilityText, "Week 2 planned load, was 655, will be 205")

        // One card per changed day, each session with its sport; the lines are the same words.
        let card = PhoneSuggestionCard(
            line: PhoneSuggestionLine(title: "Wed 9 Dec", before: "BJJ · 60 + 30 min", after: "Free"),
            was: [PhoneChangeText(text: "BJJ · 60 + 30 min", sport: .bjj)],
            willBe: [PhoneChangeText(text: "Free", sport: nil)])
        XCTAssertEqual(shown.cards, [card])
        XCTAssertEqual(shown.lines, shown.cards.map(\.line))
        XCTAssertEqual(shown.laterCards, [])

        XCTAssertEqual(shown.approve(to: phone, now: { (ms: noon(1), timeZone: zone) }), .approved)
        let read = try read(1)
        let block = try XCTUnwrap(read.active(on: monday.adding(1)))
        XCTAssertEqual(
            PlannedLoad.plannedLoad(
                week: monday.adding(9), block: block, moves: read.moves, efforts: .defaults,
                gymMinutes: try gymMinutes())?.total,
            load.after)
    }

    func testAShorterWorkoutOfADraftHasItsOwnMinutes() throws {
        let workout = WorkoutDetails(name: "Short (synthetic)", lines: [])
        let new = BlockNewWorkout(details: workout, newExercises: [], droppedSets: 0)
        let minutes = PlannedLoad.gymMinutes(try phone.planLibrary(), adding: [new])
        XCTAssertEqual(minutes[workout.id], GymEstimate.minutes([]))
    }

    // MARK: UIP-T3, the sport counts of the block week

    func testTheSportCountsAreTheBlocksTargetsAndProgresssDoneCounts() throws {
        try approveMove()
        let library = try phone.planLibrary()
        let read = try read(9)
        let block = try XCTUnwrap(read.active(on: monday.adding(9)))

        // Week 1: Monday's run went to Tuesday and counts once; the optional run is no target.
        let once = BlockWeekTargets(gymSessions: 0, runMinutes: 15 + 40, bjjSessions: 1)
        XCTAssertEqual(PlannedLoad.targets(week: monday, block: block, moves: read.moves), once)
        let twice = BlockWeekTargets(gymSessions: 0, runMinutes: 15 + 15 + 40, bjjSessions: 1)
        XCTAssertEqual(PlannedLoad.targets(week: monday, block: block, moves: []), twice)

        // Progress's weeks, as its chart makes them.
        let progress = TrainingWeek.weeks(trained, count: 2, nowMs: noon(9), calendar: clock.calendar)
        XCTAssertEqual(TrainingWeek.week(holding: monday.adding(3), trained, calendar: clock.calendar), progress[0])
        XCTAssertEqual(TrainingWeek.week(holding: monday.adding(7), trained, calendar: clock.calendar), progress[1])
        XCTAssertEqual(progress[0].totals(.running).minutes, Int64(30))
        XCTAssertEqual(progress[0].totals(.bjj).sessions, 2)
        XCTAssertEqual(progress[1].totals(.running).minutes, Int64(20))
        XCTAssertEqual(progress[1].totals(.bjj).sessions, 1)

        let first = try XCTUnwrap(try weekLoad(1, day: 9, library: library))
        XCTAssertEqual(first.countsText, "Run 30 of 55 min · BJJ 2 of 1", "every BJJ session Progress counts")
        let second = try XCTUnwrap(try weekLoad(2, day: 9, library: library))
        XCTAssertEqual(second.countsText, "Run 20 of 55 min · BJJ 1 of 1")
        XCTAssertEqual(second.countsAccessibilityText, "Running 20 of 55 minutes, BJJ 1 of 1 sessions")
        XCTAssertEqual(second.counts.map(\.sport), [.running, .bjj], "no gym is planned: no gym count")
        let third = try XCTUnwrap(try weekLoad(3, day: 9, library: library))
        XCTAssertEqual(third.countsText, "Run 0 of 55 min · BJJ 0 of 1")
        XCTAssertNil(second.note)

        // This week's ring is Today's, from the same sums.
        let today = PhoneTodayWeek.make(
            read, block: PhoneBlock.make(read, library: library, nowMs: noon(9), clock: clock), library: library,
            sessions: trained, nowMs: noon(9), clock: clock)
        XCTAssertEqual(second.ring, today.ring)
        XCTAssertNil(try weekLoad(0, day: 9, library: library))
        XCTAssertNil(try weekLoad(5, day: 9, library: library))
    }

    func testRunsWithoutATimeAreNotKnownAndASportWithoutTargetsIsLeftOut() throws {
        let week = try XCTUnwrap(TrainingWeek.week(
            holding: monday, [sportSession(.running, day: 1, hour: 7, minutes: nil, effort: nil)], calendar: clock.calendar))
        let counts = PhoneBlockWeekLoad.counts(week, BlockWeekTargets(gymSessions: 2, runMinutes: 55, bjjSessions: 0))
        XCTAssertEqual(counts.map(\.text), ["Gym 0 of 2", "Run – of 55 min"])
        XCTAssertEqual(
            counts.map(\.accessibilityText), ["Gym 0 of 2 sessions", "Running 55 minutes planned, time not known"])
        let none = try XCTUnwrap(TrainingWeek.week(holding: monday, [], calendar: clock.calendar))
        XCTAssertEqual(
            PhoneBlockWeekLoad.counts(none, BlockWeekTargets(gymSessions: 0, runMinutes: 55, bjjSessions: 0)).map(\.text),
            ["Run 0 of 55 min"], "no run: 0 minutes")
    }

    func testAnUnreadLibraryLeavesTheWeekRingWithoutAPlanAndSaysSo() throws {
        let found = try XCTUnwrap(try weekLoad(2, day: 9, library: nil))
        XCTAssertEqual(found.note, RingText.planNotRead)
        XCTAssertNil(found.ring.planned)
        XCTAssertEqual(found.countsText, "Run 20 of 55 min · BJJ 1 of 1", "the counts need no library")
    }

    // MARK: Days and tiles

    func testTheWeekLineDaysKnowTodayAndLaterDays() throws {
        let block = try XCTUnwrap(PhoneBlock.make(
            try read(9), library: try phone.planLibrary(), nowMs: noon(9), clock: clock))
        let days = block.weeks[1].lineDays(nowMs: noon(9), clock: clock)
        XCTAssertEqual(days.map(\.isToday), [false, false, true, false, false, false, false])
        XCTAssertEqual(days.map(\.isLater), [false, false, false, true, true, true, true])
        XCTAssertEqual(days[2].sport, .bjj)
        XCTAssertEqual(block.weeks[1].days[2].node, PhoneDayNode(sport: .bjj, state: .toDo, isToday: true))
        XCTAssertEqual(block.weeks[1].days[1].node, PhoneDayNode(sport: nil, state: .free, isToday: false))
    }

    func testAWorkoutTileHasItsLetterAndItsLastDay() {
        XCTAssertEqual(PhoneWorkoutTile.letter("Gym A"), "A")
        XCTAssertEqual(PhoneWorkoutTile.letter("Gym a2"), "A2")
        XCTAssertEqual(PhoneWorkoutTile.letter("Push day (synthetic)"), "P")
        XCTAssertEqual(PhoneWorkoutTile.letter("squat"), "S")
        let workout = LibraryWorkout(details: WorkoutDetails(name: "Gym A"), isArchived: false)
        let tile = PhoneWorkoutTile.make(workout, lastTrainedMs: noon(4), clock: clock)
        XCTAssertEqual(tile.last, "Fri 4 Dec")
        XCTAssertEqual(tile.detail, "No exercises yet")
        XCTAssertEqual(tile.accessibilityText, "Gym A, No exercises yet, last Fri 4 Dec")
        let never = PhoneWorkoutTile.make(workout, lastTrainedMs: nil, clock: clock)
        XCTAssertNil(never.last)
        XCTAssertEqual(never.accessibilityText, "Gym A, No exercises yet, not trained yet")
    }
}
