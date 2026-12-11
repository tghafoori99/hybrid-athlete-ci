import Foundation
import GRDB
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// Health that answers one stored run per page, in order, and stops with an error on page `failsAt` (from 0) of its
/// own reads; with `accessFails`, already the question for access throws. Synthetic runs only.
private actor PagedHealth: HealthRunSource {
    private let runs: [HealthRunSample]
    private let failsAt: Int?
    private let accessFails: Bool
    private var reads = 0

    init(_ runs: [HealthRunSample], failsAt: Int?, accessFails: Bool = false) {
        self.runs = runs
        self.failsAt = failsAt
        self.accessFails = accessFails
    }

    func requestAccess() async throws {
        if accessFails { throw HealthRunSourceError.failed("synthetic") }
    }

    func changes(after anchor: Data?, limit: Int) async throws -> HealthRunPage {
        let read = reads
        reads += 1
        if read == failsAt { throw HealthRunSourceError.failed("synthetic") }
        let position = anchor.flatMap { data -> Int? in Int(String(decoding: data, as: UTF8.self)) } ?? 0
        let page = Array(runs.dropFirst(position).prefix(limit))
        return HealthRunPage(added: page, deleted: [], anchor: Data("\(position + page.count)".utf8))
    }
}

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

    /// Tuesday: Monday's easy run was missed, and a read of Health since then brought a run, so the plan suggests the
    /// missed run for Tuesday. Approved. A read that brings no run at all says nothing about running: the rules then
    /// wait, so one synthetic run from the Monday a week before the block comes with it, outside the block.
    @discardableResult
    private func approveMove() throws -> PhoneSuggestion {
        let before = mondayMs - 7 * dayMs + 7 * hourMs
        let run = HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: "Runner (synthetic)", sourceBundle: "com.example.runner",
            device: nil, startedAtMs: before, endedAtMs: before + 1_800_000, durationSeconds: 1_800, distanceMeters: nil,
            averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.recordHealthRunsConnected(nowMs: noon(1))
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: noon(1))
        try phone.recordHealthRunImport(nowMs: noon(1))
        let facts = try XCTUnwrap(try phone.blockFacts(timeZone: zone, nowMs: noon(1)))
        XCTAssertEqual(facts.runsReadOn, monday.adding(1), "the read knows the runs up to Tuesday")
        let shown = try XCTUnwrap(PhoneSuggestions(facts).next)
        XCTAssertEqual(shown.suggestion.rule, .missedSession)
        XCTAssertEqual(shown.suggestion.movedFrom, monday)
        XCTAssertEqual(shown.suggestion.movedTo, monday.adding(1))
        XCTAssertEqual(shown.question, "Move Easy run to Tue?")
        XCTAssertEqual(shown.approve(to: phone, now: { (ms: noon(1), timeZone: zone) }), .approved)
        return shown
    }

    private func weeks(_ sessions: [SportSession]) -> SessionWeeks { SessionWeeks(sessions, calendar: clock.calendar) }

    private func card(_ day: Int, sessions: [SportSession]?) throws -> PhoneBlockLoad? {
        PhoneBlockLoad.make(
            try read(day), library: try phone.planLibrary(), weeks: sessions.map { list -> SessionWeeks in weeks(list) },
            nowMs: noon(day), clock: clock)
    }

    private func blockCard(_ day: Int, library: PlanLibrary?, sessions: [SportSession]?) throws -> PhoneBlockCard? {
        let read = try read(day)
        let block = try XCTUnwrap(PhoneBlock.make(read, library: library, nowMs: noon(day), clock: clock))
        return PhoneBlockCard.make(
            read, block: block, library: library, weeks: sessions.map { list -> SessionWeeks in weeks(list) },
            nowMs: noon(day), clock: clock)
    }

    private func weekLoad(
        _ number: Int, day: Int, library: PlanLibrary?, sessions: [SportSession]? = nil, runs: RunReadState = .read
    ) throws -> PhoneBlockWeekLoad? {
        PhoneBlockWeekLoad.make(
            number, blocks: try read(day), library: library, weeks: weeks(sessions ?? trained),
            runs: runs, nowMs: noon(day), clock: clock)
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
        // Weeks 1 and 2 are not known, which is not 0: an outline at their plan, as for a later week.
        XCTAssertEqual(found.bars.map(\.isUnknown), [true, true, false, false])
        let heights: [Double] = [1, 1, 1, 510.0 / 655.0]
        for (bar, height) in zip(found.bars, heights) {
            XCTAssertEqual(bar.height, height, accuracy: 1e-9, "week \(bar.number)")
        }
        XCTAssertEqual(found.bars[0].accessibilityText, "Week 1, load not known of 655 planned")
    }

    /// An unknown week with no planned load, such as one with only optional sessions, keeps a mark; a real 0 does not.
    func testAnUnknownWeekWithoutAPlanKeepsAMark() {
        let unknown = PhoneBlockBar(number: 1, kind: .done, planned: 0, done: nil, height: 0, accessibilityText: "")
        XCTAssertTrue(unknown.isUnknown)
        XCTAssertTrue(unknown.showsMissingMark)
        let zero: Int64 = 0
        let none = PhoneBlockBar(number: 2, kind: .done, planned: 0, done: zero, height: 0, accessibilityText: "")
        XCTAssertFalse(none.isUnknown)
        XCTAssertFalse(none.showsMissingMark, "a real 0 has no height and no mark")
        let planned = PhoneBlockBar(number: 3, kind: .current, planned: 655, done: nil, height: 1, accessibilityText: "")
        XCTAssertFalse(planned.showsMissingMark, "an outline at its plan says it already")
        let later = PhoneBlockBar(number: 4, kind: .later, planned: 0, done: nil, height: 0, accessibilityText: "")
        XCTAssertFalse(later.showsMissingMark, "a later week is not unknown, only to come")
    }

    /// The dates come from the block read alone; a failed read of the plan or the training leaves the card with its
    /// dates and the note that says which.
    func testTheCardKeepsItsDatesAndSaysWhichReadFailed() throws {
        let library = try phone.planLibrary()
        let whole = try XCTUnwrap(try blockCard(9, library: library, sessions: trained))
        XCTAssertEqual(whole.dates, "30 Nov – 27 Dec")
        XCTAssertNotNil(whole.load)
        XCTAssertNil(whole.note)

        let noTraining = try XCTUnwrap(try blockCard(9, library: library, sessions: nil))
        XCTAssertEqual(noTraining.dates, "30 Nov – 27 Dec")
        XCTAssertNil(noTraining.load, "a card without a part of the training would look complete")
        XCTAssertEqual(noTraining.note, PlanCardText.loadNotRead)
        XCTAssertTrue(noTraining.accessibilityText.contains(PlanCardText.loadNotRead))

        let noPlan = try XCTUnwrap(try blockCard(9, library: nil, sessions: trained))
        XCTAssertEqual(noPlan.dates, "30 Nov – 27 Dec")
        XCTAssertNil(noPlan.load)
        XCTAssertEqual(noPlan.note, RingText.planNotRead)

        let block = try XCTUnwrap(PhoneBlock.make(try read(9), library: library, nowMs: noon(9), clock: clock))
        XCTAssertNil(
            PhoneBlockCard.make(nil, block: block, library: library, weeks: weeks(trained), nowMs: noon(9), clock: clock),
            "the block could not be read")
        XCTAssertNil(
            PhoneBlockCard.make(
                try read(28), block: block, library: library, weeks: weeks(trained), nowMs: noon(28), clock: clock),
            "the block is over")
    }

    /// VoiceOver hears each day of the dots: its date, each session with its sport, and its state.
    func testTheCardSaysEveryDayWithItsDateSportAndState() throws {
        let found = try XCTUnwrap(try blockCard(9, library: try phone.planLibrary(), sessions: trained))
        XCTAssertEqual(found.days.map(\.date), ["7 Dec", "8 Dec", "9 Dec", "10 Dec", "11 Dec", "12 Dec", "13 Dec"])
        let week = found.days
        XCTAssertEqual(week[1].datedAccessibilityText, "Tue 8 Dec, free")
        XCTAssertEqual(week[2].datedAccessibilityText, "Today, Wed 9 Dec, BJJ, To do")
        XCTAssertEqual(week[4].datedAccessibilityText, "Fri 11 Dec, Easy run, Optional")
        let days = week.map { day -> String in day.datedAccessibilityText }.joined(separator: ". ")
        XCTAssertTrue(found.accessibilityText.hasSuffix(days))
        XCTAssertTrue(found.accessibilityText.contains("30 Nov – 27 Dec"))
    }

    /// A day with two sessions has a node for each, with its own state; a gym workout's name is said with its sport.
    func testADayWithTwoSessionsShowsBothStates() {
        func row(_ sport: Sport, _ title: String, _ state: PhoneBlockState, _ text: String) -> PhoneBlockRow {
            PhoneBlockRow(
                sport: sport, title: title, detail: "20 min", state: state, isOptional: state == .leftOut,
                stateText: text, plannedSessionID: nil)
        }
        let day = PhoneBlockDay(
            day: monday, isToday: false,
            sessions: [
                row(.running, "Easy run", .missed, "Missed"), row(.gym, "Push (synthetic)", .done, "Done"),
                row(.running, "Easy run", .leftOut, "Optional"),
            ],
            extras: [row(.bjj, "BJJ", .extra, "Extra")])
        XCTAssertEqual(day.nodes, [
            PhoneDayNode(sport: .running, state: .missed, isToday: false),
            PhoneDayNode(sport: .gym, state: .done, isToday: false),
            PhoneDayNode(sport: .running, state: .toDo, isToday: false, isLeftOut: true),
            PhoneDayNode(sport: .bjj, state: .done, isToday: false),
        ])
        XCTAssertEqual(
            day.datedAccessibilityText,
            "Mon 30 Nov, Easy run, Missed, Gym, Push (synthetic), Done, Easy run, Optional, BJJ, Extra")
        XCTAssertEqual(
            day.lineAccessibilityText,
            "Monday 30 Nov, Easy run, 20 min, Missed, Gym, Push (synthetic), 20 min, Done, Easy run, 20 min, Optional, "
                + "BJJ, 20 min, Extra")
        let free = PhoneBlockDay(day: monday.adding(1), isToday: true, sessions: [], extras: [])
        XCTAssertEqual(free.nodes, [PhoneDayNode(sport: nil, state: .free, isToday: true)])
    }

    // MARK: UIP-T2, the sheet's planned load

    func testAMissedSessionPlannedAgainLeavesTheWeeksPlannedLoadUnchanged() throws {
        let shown = try approveMove()
        let load = try XCTUnwrap(shown.plannedLoad)
        let runPart: Int64 = 15 * 3
        let before: Int64 = runPart + 450 + 160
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
        XCTAssertEqual(shown.cards[0].accessibilityText, "Wed 9 Dec, was BJJ · 60 + 30 min, will be Free")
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

    func testRunsWithoutATimeAreSaidAndASportWithoutTargetsIsLeftOut() throws {
        func week(_ sessions: [SportSession]) throws -> TrainingWeek {
            try XCTUnwrap(weeks(sessions).week(holding: monday))
        }
        let targets = BlockWeekTargets(gymSessions: 2, runMinutes: 55, bjjSessions: 0)
        let unknown = sportSession(.running, day: 1, hour: 7, minutes: nil, effort: nil)
        let known = sportSession(.running, day: 3, hour: 7, minutes: 20, effort: 4)

        let none = PhoneBlockWeekLoad.counts(try week([unknown]), targets, runs: .read)
        XCTAssertEqual(none.map(\.text), ["Gym 0 of 2", "Run – of 55 min (1 without time)"])
        XCTAssertEqual(
            none.map(\.accessibilityText), ["Gym 0 of 2 sessions", "Running 55 minutes planned, 1 without time"])

        let part = PhoneBlockWeekLoad.counts(try week([unknown, known]), targets, runs: .read)
        XCTAssertEqual(part.map(\.text), ["Gym 0 of 2", "Run 20 of 55 min (1 without time)"])
        XCTAssertEqual(part[1].accessibilityText, "Running 20 of 55 minutes, 1 without time")

        let running = BlockWeekTargets(gymSessions: 0, runMinutes: 55, bjjSessions: 0)
        XCTAssertEqual(
            PhoneBlockWeekLoad.counts(try week([]), running, runs: .read).map(\.text), ["Run 0 of 55 min"],
            "Health connected and no run: 0 minutes")
        let notConnected = PhoneBlockWeekLoad.counts(try week([]), running, runs: .notConnected)
        XCTAssertEqual(notConnected.map(\.text), ["Run – of 55 min, not connected"], "not known, never 0")
        XCTAssertEqual(notConnected.map(\.accessibilityText), ["Running 55 minutes planned, not connected"])
        XCTAssertEqual(
            PhoneBlockWeekLoad.counts(try week([known]), running, runs: .notConnected).map(\.text),
            ["Run – of 55 min, not connected"], "a run that is there is a part, not all of it")
        XCTAssertEqual(
            PhoneBlockWeekLoad.counts(try week([known]), running, runs: .notRead).map(\.text),
            ["Run – of 55 min, not read yet"])
        XCTAssertEqual(
            PhoneBlockWeekLoad.counts(try week([known]), running, runs: .failed).map(\.accessibilityText),
            ["Running 55 minutes planned, could not be read"])
    }

    /// 30-minute synthetic runs from the weeks before the block, oldest first.
    private func earlierRuns(_ count: Int) -> [HealthRunSample] {
        (0..<count).map { index -> HealthRunSample in
            let start = mondayMs - Int64(30 - index) * dayMs + 7 * hourMs
            return HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: "Runner (synthetic)",
                sourceBundle: "com.example.runner", device: nil, startedAtMs: start, endedAtMs: start + 1_800_000,
                durationSeconds: 1_800, distanceMeters: nil, averageHeartRate: nil, activeEnergyKilocalories: nil,
                isIndoor: nil)
        }
    }

    /// The first page of the first read fails: Health is connected, no run is stored and no read reached its end. The
    /// running count is a dash with why, never a known 0, with or without the app's note of the failure.
    func testRunningIsNotKnownWhenTheFirstPageOfAReadFails() async throws {
        let store: AppDatabase = phone
        let at = noon(9)
        XCTAssertEqual(RunReadState.make(PhoneRuns(try store.healthRunsRead()), failure: nil), .notConnected)
        let importer = RunImporter(
            store: store, source: PagedHealth(earlierRuns(2), failsAt: 0), pageLimit: 1, nowMs: { at })
        let outcome = await importer.connect()
        guard case .failed(let reason) = outcome else { return XCTFail("the read should stop: \(outcome)") }
        let runs = PhoneRuns(try store.healthRunsRead())
        XCTAssertTrue(runs.isConnected)
        XCTAssertNil(runs.status.lastImportAtMs)
        XCTAssertEqual(RunReadState.make(runs, failure: reason), .failed)
        XCTAssertEqual(RunReadState.make(runs, failure: nil), .notRead, "after the app starts again")
        XCTAssertEqual(RunReadState.make(nil, failure: nil), .failed, "the run read failed")

        let failed = try XCTUnwrap(try weekLoad(2, day: 9, library: nil, runs: .make(runs, failure: reason)))
        XCTAssertEqual(failed.countsText, "Run – of 55 min, could not be read · BJJ 1 of 1")
        let notRead = try XCTUnwrap(try weekLoad(2, day: 9, library: nil, runs: .make(runs, failure: nil)))
        XCTAssertEqual(notRead.countsText, "Run – of 55 min, not read yet · BJJ 1 of 1")
        XCTAssertEqual(notRead.countsAccessibilityText, "Running 55 minutes planned, not read yet, BJJ 1 of 1 sessions")
    }

    /// Connect fails already at the question for access: Health stays not connected, but the failure the app noted is
    /// said first, so the card says the runs could not be read, never only "not connected". Without a noted failure
    /// (the store untouched, or after the app starts again) it is "not connected".
    func testAConnectWhoseAccessQuestionFailsSaysTheRunsCouldNotBeRead() async throws {
        let store: AppDatabase = phone
        let at = noon(9)
        let untouched = PhoneRuns(try store.healthRunsRead())
        XCTAssertEqual(RunReadState.make(untouched, failure: nil), .notConnected)
        let importer = RunImporter(
            store: store, source: PagedHealth(earlierRuns(2), failsAt: nil, accessFails: true), pageLimit: 1,
            nowMs: { at })
        let outcome = await importer.connect()
        guard case .failed(let reason) = outcome else { return XCTFail("Connect should fail: \(outcome)") }
        let runs = PhoneRuns(try store.healthRunsRead())
        XCTAssertFalse(runs.isConnected, "the question failed: not connected")
        XCTAssertEqual(RunReadState.make(runs, failure: reason), .failed)
        XCTAssertEqual(RunReadState.make(runs, failure: nil), .notConnected, "after the app starts again")

        let failed = try XCTUnwrap(try weekLoad(2, day: 9, library: nil, runs: .make(runs, failure: reason)))
        XCTAssertEqual(failed.countsText, "Run – of 55 min, could not be read · BJJ 1 of 1")
        XCTAssertEqual(
            failed.countsAccessibilityText, "Running 55 minutes planned, could not be read, BJJ 1 of 1 sessions")
        let disconnected = try XCTUnwrap(try weekLoad(2, day: 9, library: nil, runs: .make(untouched, failure: nil)))
        XCTAssertEqual(disconnected.countsText, "Run – of 55 min, not connected · BJJ 1 of 1")
    }

    /// A later page fails. On the first read, the pages before it are stored but no read reached its end: still not
    /// known, never their part shown as the whole. After a read that reached its end, a later read that stops is known
    /// from the app's note of the failure, as the Runs settings show it.
    func testRunningIsNotKnownWhenALaterPageOfAReadFails() async throws {
        let store: AppDatabase = phone
        let at = noon(9)
        let runs = earlierRuns(3)
        let first = RunImporter(
            store: store, source: PagedHealth(Array(runs.prefix(2)), failsAt: 1), pageLimit: 1, nowMs: { at })
        let stopped = await first.connect()
        guard case .failed = stopped else { return XCTFail("the read should stop: \(stopped)") }
        let part = PhoneRuns(try store.healthRunsRead())
        XCTAssertEqual(part.ledger.runs.count, 1, "the first page is kept")
        XCTAssertEqual(RunReadState.make(part, failure: nil), .notRead)
        XCTAssertEqual(
            try XCTUnwrap(try weekLoad(2, day: 9, library: nil, runs: .make(part, failure: nil))).countsText,
            "Run – of 55 min, not read yet · BJJ 1 of 1")

        let whole = RunImporter(
            store: store, source: PagedHealth(Array(runs.prefix(2)), failsAt: nil), pageLimit: 1, nowMs: { at })
        let done = await whole.importRuns()
        XCTAssertEqual(done, .done(added: 1, removed: 0))
        XCTAssertEqual(RunReadState.make(PhoneRuns(try store.healthRunsRead()), failure: nil), .read)

        let later = RunImporter(store: store, source: PagedHealth(runs, failsAt: 1), pageLimit: 1, nowMs: { at })
        let outcome = await later.importRuns()
        guard case .failed(let reason) = outcome else { return XCTFail("the read should stop: \(outcome)") }
        let after = PhoneRuns(try store.healthRunsRead())
        XCTAssertEqual(RunReadState.make(after, failure: reason), .failed)
        XCTAssertEqual(
            try XCTUnwrap(try weekLoad(2, day: 9, library: nil, runs: .make(after, failure: reason))).countsText,
            "Run – of 55 min, could not be read · BJJ 1 of 1")
    }

    func testAFailedReadKeepsTheRingCardAndSaysWhich() throws {
        let unread = try XCTUnwrap(try weekLoad(2, day: 9, library: nil))
        XCTAssertEqual(unread.note, RingText.planNotRead)
        XCTAssertNil(try XCTUnwrap(unread.ring).planned)
        XCTAssertEqual(unread.countsText, "Run 20 of 55 min · BJJ 1 of 1", "the counts need no library")

        let noTraining = try XCTUnwrap(PhoneBlockWeekLoad.make(
            2, blocks: try read(9), library: try phone.planLibrary(), weeks: nil, runs: .read, nowMs: noon(9),
            clock: clock))
        XCTAssertEqual(noTraining.note, RingText.couldNotRead)
        XCTAssertNil(noTraining.ring, "a ring without a sport would look complete")
        XCTAssertEqual(noTraining.counts, [])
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
        let workout = LibraryWorkout(details: WorkoutDetails(name: "Pull (synthetic)"), isArchived: false)
        let tile = PhoneWorkoutTile.make(workout, lastTrained: [workout.id: noon(4)], clock: clock)
        XCTAssertEqual(tile.letter, "P")
        XCTAssertEqual(tile.last, "Fri 4 Dec")
        XCTAssertEqual(tile.detail, "No exercises yet")
        XCTAssertEqual(tile.accessibilityText, "Pull (synthetic), No exercises yet, last Fri 4 Dec")
        let never = PhoneWorkoutTile.make(workout, lastTrained: [:], clock: clock)
        XCTAssertNil(never.last)
        XCTAssertEqual(never.accessibilityText, "Pull (synthetic), No exercises yet, not trained yet")
        // A failed read is not "never": the day is not known.
        let unread = PhoneWorkoutTile.make(workout, lastTrained: nil, clock: clock)
        XCTAssertEqual(unread.last, PhoneText.dash)
        XCTAssertEqual(unread.accessibilityText, "Pull (synthetic), No exercises yet, last day not known")
    }
}

/// UI2-2: the same values for a block with gym: a gym session every Monday, Gym A, from the templates (synthetic).
final class PhonePlanGymCardTests: XCTestCase {
    private let zone = TimeZone(identifier: "UTC")!
    private var clock: PhoneClock { PhoneClock(timeZone: zone) }
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)
    private var folder: StoreFolder!
    private var phone: AppDatabase!

    override func setUpWithError() throws {
        folder = try StoreFolder()
        phone = try folder.open("phone", .phone)
        var setup = BlockSetup(startDay: monday)
        setup.name = "Gym block (synthetic)"
        setup.weekCount = 4
        setup.gymDays = [0]
        let draft = try BlockRules.draft(setup, library: try phone.planLibrary(), blockID: UUID(), versionID: UUID())
        _ = try phone.approveBlock(draft, timeZone: zone, nowMs: noon(0))
    }

    override func tearDownWithError() throws {
        phone = nil
        folder = nil
    }

    private func noon(_ day: Int) -> Int64 { 1_795_996_800_000 + Int64(day) * 86_400_000 + 43_200_000 }

    private func suggestions(_ day: Int) throws -> PhoneSuggestions {
        PhoneSuggestions(try XCTUnwrap(try phone.blockFacts(timeZone: zone, nowMs: noon(day))))
    }

    /// Every row of every table, to show that nothing at all changed.
    private func everything() throws -> [String] {
        try phone.dbQueue.read { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            var rows: [String] = []
            for table in tables {
                for row in try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"") {
                    rows.append("\(table): \(row.description)")
                }
            }
            return rows
        }
    }

    /// UIP-T2 with a new workout: a shorter Monday. Gym A, about 59 min, becomes Gym A 2, about 45 min, which is in the
    /// draft and not yet in the library. Gym has a typical effort of 6.
    func testAShorterWorkoutCountsItsOwnMinutesAndThePreviewStoresNothing() throws {
        XCTAssertNil(PhoneSuggestions.mark(monday, as: .gymTime(45), on: phone, timeZone: zone, nowMs: noon(0)))
        let stored = try everything()
        let shown = try XCTUnwrap(try suggestions(0).next)
        XCTAssertEqual(try everything(), stored, "the sheet's figures store nothing")
        XCTAssertEqual(shown.question, "Shorter gym on Mon?")
        XCTAssertEqual(
            shown.lines,
            [PhoneSuggestionLine(title: "Mon 30 Nov", before: "Gym A · About 59 min", after: "Gym A 2 · About 45 min")])
        XCTAssertEqual(shown.newWorkouts.map(\.name), ["Gym A 2"])
        XCTAssertEqual(
            shown.cards[0].accessibilityText, "Mon 30 Nov, was Gym A · About 59 min, will be Gym A 2 · About 45 min")
        XCTAssertEqual(shown.cards[0].was.map(\.sport), [.gym])

        let load = try XCTUnwrap(shown.plannedLoad)
        let before: Int64 = 59 * 6
        let after: Int64 = 45 * 6
        XCTAssertEqual(load.before, before)
        XCTAssertEqual(load.after, after, "the new workout's own minutes, not 0 and not the old ones")
        XCTAssertEqual(load.title, "Week's planned load")
        XCTAssertEqual(load.text, "354 → 270")

        // Once approved, the store's block, moves and library give the same figure.
        XCTAssertEqual(shown.approve(to: phone, now: { (ms: noon(0), timeZone: zone) }), .approved)
        let read = try phone.trainingBlocks(timeZone: zone, nowMs: noon(0))
        let block = try XCTUnwrap(read.active(on: monday))
        let minutes = try XCTUnwrap(PlannedLoad.gymMinutes(try phone.planLibrary()))
        XCTAssertEqual(
            PlannedLoad.plannedLoad(week: monday, block: block, moves: read.moves, efforts: .defaults, gymMinutes: minutes)?
                .total,
            load.after)
    }

    /// Take it easier on a free Sunday: its 7 days reach next Monday's gym, and only week 2's reps in reserve change.
    /// The load row is week 2's, as the card says, not this week's.
    func testTakeItEasierOnAFreeSundayShowsTheWeekItChanges() throws {
        let easier = try XCTUnwrap(try suggestions(6).easier)
        XCTAssertEqual(easier.lines.map(\.title), ["Week 2, gym"])
        XCTAssertEqual(easier.suggestion.before.days, easier.suggestion.draft.plan.days, "no day changes")
        let load = try XCTUnwrap(easier.plannedLoad)
        XCTAssertEqual(load.title, "Week 2 planned load")
        let week: Int64 = 59 * 6
        XCTAssertEqual(load.before, week)
        XCTAssertEqual(load.after, week, "reps in reserve are no part of planned load")
        XCTAssertEqual(load.text, "354, unchanged")
    }

    /// UI2-W (D-V2-01): the owner's own gym effort, 8 instead of 6, from the store. Gym A, about 59 min, every Monday,
    /// and one lower in the lighter week 4. The Plan card's bars, week 1's ring card and the shorter-gym sheet all plan
    /// with it, and the sheet's figure is the one Plan has once the suggestion is approved.
    func testTheStoredGymEffortPlansTheCardTheWeekAndTheSheet() throws {
        try phone.setTypicalEffort(.gym, 8, nowMs: noon(0))
        let week: Int64 = 59 * 8
        let lighter: Int64 = 59 * 7
        XCTAssertEqual(week, 472)
        XCTAssertEqual(lighter, 413)
        let none = SessionWeeks([], calendar: clock.calendar)

        // S01, the Plan card.
        let read = try phone.trainingBlocks(timeZone: zone, nowMs: noon(0))
        XCTAssertEqual(read.efforts.gym, Int64(8))
        let card = try XCTUnwrap(PhoneBlockLoad.make(
            read, library: try phone.planLibrary(), weeks: none, nowMs: noon(0), clock: clock))
        let bars: [Int64] = [week, week, week, lighter]
        XCTAssertEqual(card.bars.map(\.planned), bars)
        XCTAssertEqual(card.planned, bars.reduce(0, +))

        // S02, week 1's ring card.
        let ring = try XCTUnwrap(try XCTUnwrap(PhoneBlockWeekLoad.make(
            1, blocks: read, library: try phone.planLibrary(), weeks: none, runs: .notConnected, nowMs: noon(0),
            clock: clock)).ring)
        XCTAssertEqual(ring.planned, "of 472")

        // S03, the shorter-gym sheet: Gym A 59 min becomes Gym A 2 45 min, both at 8.
        XCTAssertNil(PhoneSuggestions.mark(monday, as: .gymTime(45), on: phone, timeZone: zone, nowMs: noon(0)))
        let shown = try XCTUnwrap(try suggestions(0).next)
        XCTAssertEqual(shown.question, "Shorter gym on Mon?")
        let load = try XCTUnwrap(shown.plannedLoad)
        let shorter: Int64 = 45 * 8
        XCTAssertEqual(shorter, 360)
        XCTAssertEqual(load.before, week)
        XCTAssertEqual(load.after, shorter)
        XCTAssertEqual(load.text, "472 → 360")

        // Approved: Plan's card and ring card show the sheet's figure.
        XCTAssertEqual(shown.approve(to: phone, now: { (ms: noon(0), timeZone: zone) }), .approved)
        let approved = try phone.trainingBlocks(timeZone: zone, nowMs: noon(0))
        let library = try phone.planLibrary()
        let after = try XCTUnwrap(PhoneBlockLoad.make(
            approved, library: library, weeks: none, nowMs: noon(0), clock: clock))
        XCTAssertEqual(after.bars.first?.planned, load.after)
        let afterRing = try XCTUnwrap(try XCTUnwrap(PhoneBlockWeekLoad.make(
            1, blocks: approved, library: library, weeks: none, runs: .notConnected, nowMs: noon(0),
            clock: clock)).ring)
        XCTAssertEqual(afterRing.planned, "of 360")
    }

    /// UI2-W fix round 1: the sheet shows 472 → 360 at gym 8, and Settings puts gym back to 6 before the tap. The
    /// approved week would plan 45 × 6 = 270, not the 360 shown, so the approval is refused and nothing is written.
    /// Shown again from the new read, the same change is approved, with the figure Plan then has.
    func testAnEffortChangedAfterThePreviewRefusesTheApproval() throws {
        try phone.setTypicalEffort(.gym, 8, nowMs: noon(0))
        XCTAssertNil(PhoneSuggestions.mark(monday, as: .gymTime(45), on: phone, timeZone: zone, nowMs: noon(0)))
        let shown = try XCTUnwrap(try suggestions(0).next)
        XCTAssertEqual(shown.plannedLoad?.text, "472 → 360")
        XCTAssertEqual(shown.typicalEfforts.gym, Int64(8))

        try phone.setTypicalEffort(.gym, 6, nowMs: noon(0))
        let stored = try everything()
        XCTAssertEqual(
            shown.approve(to: phone, now: { (ms: noon(0), timeZone: zone) }), .refused(BlockText.problem(.factsChanged)))
        XCTAssertEqual(try everything(), stored, "nothing is written")
        XCTAssertEqual(try phone.trainingBlocks(timeZone: zone, nowMs: noon(0)).moves, [])

        let again = try XCTUnwrap(try suggestions(0).next)
        let load = try XCTUnwrap(again.plannedLoad)
        let before: Int64 = 59 * 6
        let after: Int64 = 45 * 6
        XCTAssertEqual(load.before, before)
        XCTAssertEqual(load.after, after)
        XCTAssertEqual(again.approve(to: phone, now: { (ms: noon(0), timeZone: zone) }), .approved)
        let read = try phone.trainingBlocks(timeZone: zone, nowMs: noon(0))
        let card = try XCTUnwrap(PhoneBlockLoad.make(
            read, library: try phone.planLibrary(), weeks: SessionWeeks([], calendar: clock.calendar), nowMs: noon(0),
            clock: clock))
        XCTAssertEqual(card.bars.first?.planned, after)
    }

    /// UIP-T3 for gym: the count is Progress's gym sessions of the week against the block's.
    func testTheGymCountIsProgresssGymSessions() throws {
        let read = try phone.trainingBlocks(timeZone: zone, nowMs: noon(2))
        let block = try XCTUnwrap(read.active(on: monday.adding(2)))
        XCTAssertEqual(
            PlannedLoad.targets(week: monday, block: block, moves: read.moves),
            BlockWeekTargets(gymSessions: 1, runMinutes: 0, bjjSessions: 0))
        func counts(_ sessions: [SportSession]) throws -> PhoneBlockWeekLoad {
            try XCTUnwrap(PhoneBlockWeekLoad.make(
                1, blocks: read, library: try phone.planLibrary(),
                weeks: SessionWeeks(sessions, calendar: clock.calendar), runs: .notConnected, nowMs: noon(2),
                clock: clock))
        }
        func gym(_ day: Int) -> SportSession {
            SportSession(sport: .gym, startedAtMs: noon(day), minutes: 50, effort: 7)
        }
        XCTAssertEqual(try counts([]).countsText, "Gym 0 of 1", "no run is planned: no run count")
        XCTAssertEqual(try counts([gym(0)]).countsText, "Gym 1 of 1")
        XCTAssertEqual(try counts([gym(0), gym(1)]).countsAccessibilityText, "Gym 2 of 1 sessions")
        XCTAssertEqual(try counts([gym(0), gym(7)]).countsText, "Gym 1 of 1", "next week's is not this week's")
    }
}
