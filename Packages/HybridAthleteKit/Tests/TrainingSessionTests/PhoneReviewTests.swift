import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F5-05: the review's screen as values, its texts, and the follow-up in the next block, worked out by hand.
final class PhoneReviewTests: XCTestCase {
    private let zone = TimeZone(identifier: "UTC")!
    private var clock: PhoneClock { PhoneClock(timeZone: zone) }
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)
    private var folder: StoreFolder!
    private var phone: AppDatabase!

    override func setUpWithError() throws {
        folder = try StoreFolder()
        phone = try folder.open("phone", .phone)
    }

    override func tearDownWithError() throws {
        phone = nil
        folder = nil
    }

    /// Noon, `day` days after that Monday.
    private func noon(_ day: Int) -> Int64 { 1_795_996_800_000 + Int64(day) * 86_400_000 + 43_200_000 }

    // MARK: Two blocks

    /// Four weeks: BJJ on Tuesday and 20 minutes of running on Friday, both core.
    private func addBlock(from day: Int, name: String) throws -> UUID {
        let week: [Int: [BlockSession]] = [
            1: [BlockSession(.bjj(classMinutes: 60, sparringMinutes: 30))],
            4: [BlockSession(.run(isLong: false, minutes: 20))],
        ]
        let plan = BlockPlan(
            name: name, goal: "Feel good", startDay: monday.adding(day), weekCount: 4,
            gymLimits: [Int64](repeating: 60, count: 7), efforts: Array(BlockRules.efforts.prefix(4)),
            days: (0..<28).map { index -> [BlockSession] in week[index % 7] ?? [] })
        let blockID = UUID()
        try phone.approveBlock(
            BlockDraft(blockID: blockID, versionID: UUID(), basedOn: 0, effectiveDay: plan.startDay, plan: plan),
            timeZone: zone, nowMs: noon(day))
        return blockID
    }

    private func addBJJ(_ days: [Int], effort: Int64? = nil) throws {
        for day in days {
            let entry = BJJEntry(
                startedAtMs: noon(day), style: .gi, classMinutes: 60, sparringMinutes: 30, effort: effort)
            try phone.logBJJSession(UUID(), entry, nowMs: noon(day))
        }
    }

    /// Minutes by day; nil for a run without a time.
    private func addRuns(_ runs: [Int: Int64?]) throws {
        let samples = runs.map { day, minutes -> HealthRunSample in
            HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: "Source", sourceBundle: "com.example.runner",
                device: nil, startedAtMs: noon(day), endedAtMs: noon(day) + 3_600_000,
                durationSeconds: minutes.map { value -> Double in Double(value * 60) }, distanceMeters: 5_000,
                averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        }
        try phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([1])), nowMs: noon(60))
        try phone.recordHealthRunImport(nowMs: noon(60))
    }

    /// BJJ 2 of 4; running 4 of 4 with 30, 40, 20 and 30 minutes.
    private func addFirstBlock() throws -> UUID {
        let blockID = try addBlock(from: 0, name: "First")
        try addBJJ([1], effort: 6)
        try addBJJ([8])
        try addRuns([4: 30, 11: 40, 18: 20, 25: 30])
        return blockID
    }

    private func screen(_ blockID: UUID, day: Int) throws -> PhoneReview {
        try XCTUnwrap(PhoneReview.make(try phone.blockReview(blockID), nowMs: noon(day), clock: clock))
    }

    private func reviews(day: Int) throws -> PhoneReviews {
        PhoneReviews.make(try phone.reviewBlocks(), nowMs: noon(day), clock: clock)
    }

    private func reminder(day: Int) throws -> [String] {
        PhoneTryNext.reminder(try phone.blockReviewAnswers(), nowMs: noon(day), clock: clock)
            .map { line -> String in line.words }
    }

    private func add(_ draft: TryNextDraft, _ blockID: UUID, day: Int) -> String? {
        ReviewTap.add(draft, after: blockID, on: phone, timeZone: zone, nowMs: noon(day))
    }

    private func answer(_ answer: ReviewAnswer, _ blockID: UUID, day: Int) -> String? {
        ReviewTap.answer(answer, in: blockID, on: phone, timeZone: zone, nowMs: noon(day))
    }

    // MARK: The screen

    func testTheReviewOfABlockThatIsOver() throws {
        let blockID = try addFirstBlock()
        let shown = try screen(blockID, day: 28)
        XCTAssertEqual(shown.name, "First")
        XCTAssertEqual(shown.dates, "30 Nov – 27 Dec")
        XCTAssertNil(shown.note)
        XCTAssertEqual(shown.tried, [])
        XCTAssertEqual(shown.sports.map { sport -> String in sport.core }, ["4 of 4", "2 of 4"])
        XCTAssertEqual(shown.sports.map { sport -> String in sport.accessibilityText }, [
            "Running, 4 of 4 core sessions done", "BJJ, 2 of 4 core sessions done",
        ])
        XCTAssertEqual(shown.weeks.map { week -> String in week.accessibilityText }, [
            "Week 1, BJJ done, Running done", "Week 2, BJJ done, Running done", "Week 3, BJJ missed, Running done",
            "Week 4, lighter week, BJJ missed, Running done",
        ])
        let running = try XCTUnwrap(shown.running)
        XCTAssertEqual(running.weeks.map { week -> String in week.text }, [
            "30 of 20 min", "40 of 20 min", "20 of 20 min", "30 of 20 min",
        ])
        XCTAssertEqual(running.mostMinutes, 40)
        XCTAssertEqual(running.longest, "Longest run 40 min")
        XCTAssertEqual(running.pace, "Pace: no two runs alike with effort rated")
        // 90 minutes at effort 6; the run of that week is not rated.
        let load = try XCTUnwrap(shown.load)
        XCTAssertEqual(load.weeks.map { week -> String in week.load }, ["540 AU", "–", "–", "–"])
        XCTAssertEqual(load.weeks.first?.coverage, "1 of 2 sessions rated")
        XCTAssertFalse(shown.runsAreUnknown)

        let decisions = try XCTUnwrap(shown.decisions)
        XCTAssertEqual(decisions.goal, "Feel good")
        XCTAssertNil(decisions.goalAnswer)
        XCTAssertEqual(decisions.lines, [])
        XCTAssertEqual(
            decisions.candidates.map { item -> [String] in [item.draft.words, item.fact] },
            [["Keep it as it is", "4 of 4 core sessions done"], ["Plan fewer", "2 of 4 core sessions done"]])
        XCTAssertFalse(decisions.isClosed)
        XCTAssertTrue(decisions.canPlanNext)
    }

    func testSoFarHasNoDecisionsAndAnEarlyEndIsSaid() throws {
        let blockID = try addFirstBlock()
        XCTAssertNil(PhoneReview.make(try phone.blockReview(blockID), nowMs: noon(6), clock: clock))
        XCTAssertNil(try reviews(day: 6).soFar)
        let soFar = try screen(blockID, day: 17)
        XCTAssertEqual(try reviews(day: 17).soFar, blockID)
        XCTAssertNil(soFar.decisions)
        XCTAssertEqual(soFar.note, "2 whole weeks")
        XCTAssertEqual(soFar.dates, "30 Nov – 13 Dec")
        XCTAssertEqual(soFar.sports.map { sport -> String in sport.core }, ["2 of 2", "2 of 2"])

        try phone.endBlock(blockID, timeZone: zone, nowMs: noon(17))
        let ended = try screen(blockID, day: 18)
        XCTAssertEqual(ended.note, "Ended early. Counted to Thu 17 Dec.")
        XCTAssertEqual(ended.dates, "30 Nov – 17 Dec")
        XCTAssertEqual(ended.sports.map { sport -> String in sport.core }, ["2 of 2", "2 of 3"])
        XCTAssertNotNil(ended.decisions)
    }

    func testWhatIsNotKnownIsSaidAndNeverZero() throws {
        // Runs were planned, and Health gave none.
        let first = try addBlock(from: 0, name: "First")
        try phone.recordHealthRunImport(nowMs: noon(28))
        let unread = try screen(first, day: 28)
        XCTAssertTrue(unread.runsAreUnknown)
        XCTAssertNil(unread.running)
        XCTAssertNil(unread.load)
        XCTAssertEqual(unread.noLoad, "No gym or BJJ in these weeks. Runs not known.")
        XCTAssertEqual(unread.sports.map { sport -> String in sport.core }, ["–", "0 of 4"])
        XCTAssertEqual(
            unread.sports.first?.accessibilityText, "Running, Runs not known: none from Health, or not all yet.")
        XCTAssertEqual(unread.weeks.first?.accessibilityText, "Week 1, BJJ missed, Running not known")
        // A rated session: the runs that are missing are not in the count, and its text says so.
        try addBJJ([1], effort: 6)
        let rated = try XCTUnwrap(try screen(first, day: 28).load).weeks
        XCTAssertEqual(rated.map { week -> String in week.load }, ["540 AU", "–", "–", "–"])
        XCTAssertEqual(
            rated.prefix(2).map { week -> String in week.coverage },
            ["1 of 1 session rated · runs not known", "No gym or BJJ · runs not known"])
        XCTAssertTrue(rated[0].accessibilityText.hasSuffix("load 540 AU, 1 of 1 session rated · runs not known"))

        // Read: two runs in one week, one without a time, and one alone without a time.
        try addRuns([4: 30, 5: nil, 11: nil])
        let known = try screen(first, day: 28)
        XCTAssertEqual(known.noLoad, "No sessions in these weeks.")
        XCTAssertEqual(known.load?.weeks.last?.coverage, "No sessions")
        let running = try XCTUnwrap(known.running)
        XCTAssertEqual(running.weeks.map { week -> String in week.text }, [
            "30 of 20 min · 1 without time", "– of 20 min · 1 without time", "0 of 20 min", "0 of 20 min",
        ])
        XCTAssertNil(running.weeks[1].minutes)
        XCTAssertEqual(running.longest, "Longest run 30 min · 2 without time")
    }

    /// A part of the runs came back after a restore.
    func testWhileRunsAreAwaitedEffortHasNoRuns() throws {
        let read = try phone.blockReview(try addFirstBlock())
        func load(awaitsRuns: Bool) throws -> PhoneWeekPart {
            let facts = BlockReviewFacts(
                records: read.facts.records, workouts: read.facts.workouts, runs: read.facts.runs,
                awaitsRuns: awaitsRuns, efforts: read.facts.efforts, bjj: read.facts.bjj, moves: [], eased: [])
            let changed = BlockReviewRead(
                block: read.block, before: nil, answers: read.answers, facts: facts,
                typicalEfforts: read.typicalEfforts)
            return try XCTUnwrap(try XCTUnwrap(PhoneReview.make(changed, nowMs: noon(28), clock: clock)).load)
        }
        func running(_ part: PhoneWeekPart) throws -> PhoneSportFigures {
            try XCTUnwrap(part.weeks.first?.sports.first { item -> Bool in item.sport == .running })
        }
        let known = try load(awaitsRuns: false)
        XCTAssertEqual(try running(known).sessions, "1")
        XCTAssertEqual(known.weeks.first?.coverage, "1 of 2 sessions rated")
        let awaiting = try load(awaitsRuns: true)
        XCTAssertEqual(try running(awaiting).sessions, "–")
        XCTAssertEqual(try running(awaiting).accessibilityText, "Running, not known")
        XCTAssertEqual(awaiting.weeks.first?.coverage, "1 of 1 session rated · runs not known")
        XCTAssertEqual(awaiting.bars.map { bar -> Sport in bar.sport }, [.bjj])
    }

    func testALiftSaysBothSetsOneWordAndTheReserve() {
        func lift(_ change: LiftChange, rir: (Int64?, Int64?), isLighter: Bool) -> PhoneReviewLift {
            let id = LiftID(exerciseKey: "row", equipmentKey: "barbell", loadConvention: .barTotal, implementCount: 1)
            let review = LiftReview(
                id: id, name: "Row", workouts: 2,
                first: ReviewSet(weightGrams: 28_000, reps: 8, rir: rir.0, isInLighterWeek: false),
                last: ReviewSet(weightGrams: 30_000, reps: 8, rir: rir.1, isInLighterWeek: isLighter), change: change,
                isMeantEasier: isLighter)
            return PhoneReviewLift.make(review, title: "Row")
        }
        let up = lift(.up, rir: (3, 2), isLighter: false)
        XCTAssertEqual(up.sets, "28 kg × 8 → 30 kg × 8")
        XCTAssertEqual(up.changeText, "up")
        XCTAssertEqual(up.reserve, "Reps in reserve 3 → 2")
        XCTAssertEqual(up.accessibilityText, "Row, from 28 kg × 8 to 30 kg × 8, up, Reps in reserve 3 → 2")
        XCTAssertEqual(lift(.mixed, rir: (3, 1), isLighter: true).changeText, "mixed · lighter week")
        let notRecorded: [(Int64?, Int64?)] = [(3, nil), (nil, 2), (nil, nil)]
        for rir in notRecorded {
            XCTAssertEqual(lift(.up, rir: rir, isLighter: false).reserve, "Reps in reserve not recorded")
        }
    }

    func testExercisesWithOneNameSayTheirEquipment() {
        func lift(_ equipment: String, _ name: String) -> LiftReview {
            let set = ReviewSet(weightGrams: 28_000, reps: 8, rir: nil, isInLighterWeek: false)
            return LiftReview(
                id: LiftID(exerciseKey: name, equipmentKey: equipment, loadConvention: .barTotal, implementCount: 1),
                name: name, workouts: 2, first: set, last: set, change: .same, isMeantEasier: false)
        }
        XCTAssertEqual(
            PhoneReview.liftTitles([lift("barbell", "Row"), lift("two-dumbbells", "Row"), lift("barbell", "Squat")]),
            ["Row · Barbell", "Row · Dumbbells", "Squat"])
    }

    func testABestSetSaysWhichHistoryItIs() {
        func title(_ equipment: String, _ convention: LoadConvention, count: Int64 = 1) -> String {
            let id = LiftID(
                exerciseKey: "row", equipmentKey: equipment, loadConvention: convention, implementCount: count)
            return PhoneMeasure(.bestSet(id), exerciseName: "Row").title
        }
        XCTAssertEqual(title("barbell", .barTotal), "Best set: Row · Barbell · bar, total")
        XCTAssertEqual(title("barbell", .total), "Best set: Row · Barbell · total load")
        XCTAssertEqual(title("two-dumbbells", .perDumbbell, count: 2), "Best set: Row · Dumbbells · per dumbbell")
        XCTAssertEqual(title("two-dumbbells", .perDumbbell), "Best set: Row · Dumbbells · per dumbbell · × 1")
        // The stored line says the same, in the review, the reminder and the follow-up.
        let id = LiftID(exerciseKey: "row", equipmentKey: "barbell", loadConvention: .barTotal, implementCount: 1)
        let line = TryNextLine(
            id: UUID(), blockID: UUID(),
            draft: TryNextDraft(sport: .gym, words: "Hold", measure: .bestSet(id), exerciseName: "Row"))
        XCTAssertEqual(PhoneTryNext.make(line, canRemove: false).measure, "Best set: Row · Barbell · bar, total")
    }

    // MARK: Decisions

    func testATapStoresALineAndTheNextSetUpRemindsOfIt() throws {
        let blockID = try addFirstBlock()
        let before = try phone.trainingBlocks(timeZone: zone, nowMs: noon(28))
        let offered = try XCTUnwrap(try screen(blockID, day: 28).decisions).candidates
        XCTAssertEqual(try reminder(day: 28), [], "nothing before a tap")
        for item in offered {
            XCTAssertNil(add(item.draft, blockID, day: 28))
            XCTAssertNil(add(item.draft, blockID, day: 28))
        }
        var decisions = try XCTUnwrap(try screen(blockID, day: 28).decisions)
        XCTAssertEqual(decisions.candidates, [], "added")
        XCTAssertEqual(
            decisions.lines.map { line -> [String] in [line.words, line.measure] },
            [["Keep it as it is", "Core sessions done"], ["Plan fewer", "Core sessions done"]])

        // One in the owner's words.
        var form = try XCTUnwrap(decisions.form)
        XCTAssertEqual(form.measures.map { item -> String in item.title }, ["Core sessions done"], "no lifts")
        XCTAssertEqual(add(form.draft, blockID, day: 28), "Say what to change.")
        form.choose(.running)
        XCTAssertEqual(
            form.measures.map { item -> String in item.title }, ["Core sessions done", "Running per week", "Longest run"])
        form.measure = form.measures[2]
        form.choose(.bjj)
        XCTAssertEqual(form.measure.title, "Core sessions done", "a measure that fits the sport")
        form.choose(.running)
        form.measure = form.measures[2]
        form.words = "One slow run"
        XCTAssertNil(add(form.draft, blockID, day: 28))
        decisions = try XCTUnwrap(try screen(blockID, day: 28).decisions)
        XCTAssertNil(decisions.form, "three at most")
        form.words = "Another"
        XCTAssertEqual(add(form.draft, blockID, day: 28), "Three at most. Take one out first.")

        XCTAssertEqual(try reminder(day: 28), ["Keep it as it is", "Plan fewer", "One slow run"])
        XCTAssertEqual(
            try phone.trainingBlocks(timeZone: zone, nowMs: noon(28)), before, "the set-up starts from the same")
        // A line that was taken out is offered again.
        let removed = try XCTUnwrap(decisions.lines.first)
        XCTAssertNil(answer(.removed(removed.id), blockID, day: 28))
        decisions = try XCTUnwrap(try screen(blockID, day: 28).decisions)
        XCTAssertEqual(decisions.candidates.map { item -> String in item.draft.words }, ["Keep it as it is"])
        XCTAssertEqual(decisions.lines.count, 2)
    }

    func testAClosedReviewCanBeOpenedAgain() throws {
        let blockID = try addFirstBlock()
        XCTAssertEqual(try reviews(day: 28).toReview?.name, "First")
        XCTAssertNil(answer(.goal(.partly), blockID, day: 28))
        XCTAssertNil(answer(.isClosed(true), blockID, day: 28))
        var shown = try reviews(day: 28)
        XCTAssertNil(shown.toReview)
        XCTAssertEqual(shown.past.map { block -> String in block.accessibilityText }, ["First, 30 Nov – 27 Dec, Closed"])
        XCTAssertEqual(try screen(blockID, day: 28).decisions?.isClosed, true)
        XCTAssertNil(answer(.isClosed(false), blockID, day: 29))
        XCTAssertNil(answer(.goal(.yes), blockID, day: 29))
        shown = try reviews(day: 29)
        XCTAssertEqual(shown.toReview?.id, blockID)
        XCTAssertEqual(try screen(blockID, day: 29).decisions?.goalAnswer, .yes)
    }

    func testAFailureIsSaidAndStoresNothing() throws {
        let blockID = try addFirstBlock()
        XCTAssertEqual(ReviewTap.answer(.goal(.yes), in: blockID, on: nil), "Not saved. Try again.")
        XCTAssertEqual(
            ReviewTap.add(TryNextDraft(sport: .bjj, words: "One", measure: .coreSessions), after: blockID, on: nil),
            "Not saved. Try again.")
        XCTAssertEqual(answer(.goal(.yes), blockID, day: 27), "This block still runs.")
        let fault = Fault(on: true)
        let failing = try folder.failingBeforeCommit("phone", .phone, command: "answerReview", fault: fault)
        XCTAssertEqual(
            ReviewTap.answer(.goal(.yes), in: blockID, on: failing, timeZone: zone, nowMs: noon(28)),
            "Not saved. Try again.")
        XCTAssertNil(try screen(blockID, day: 28).decisions?.goalAnswer)
    }

    // MARK: Part 8, follow-up

    func testTheNextReviewStartsWithWhatWasToBeTried() throws {
        let first = try addFirstBlock()
        let drafts = [
            TryNextDraft(sport: .bjj, words: "Plan fewer", measure: .coreSessions),
            TryNextDraft(sport: .running, words: "Shorter weeks", measure: .weeklyRunMinutes),
            TryNextDraft(sport: .running, words: "One slow run", measure: .longestRun),
        ]
        for draft in drafts { XCTAssertNil(add(draft, first, day: 28)) }
        let line = try XCTUnwrap(try XCTUnwrap(try screen(first, day: 28).decisions).lines.first)
        XCTAssertNil(answer(.removed(line.id), first, day: 28))
        XCTAssertNil(add(drafts[0], first, day: 28))
        let second = try addBlock(from: 28, name: "Second")
        // It has begun: the review before it offers nothing to add or take out any more.
        let begun = try XCTUnwrap(try screen(first, day: 28).decisions)
        XCTAssertFalse(begun.canPlanNext)
        XCTAssertEqual(begun.lines.map { line -> Bool in line.canRemove }, [false, false, false])
        XCTAssertNil(begun.form)
        XCTAssertEqual(answer(.removed(begun.lines[0].id), first, day: 28), "The next block has begun.")
        // BJJ 3 of 4; 30 and 45 minutes of running in four weeks.
        try addBJJ([29, 36, 43])
        try addRuns([32: 30, 39: 45])

        let soFar = try screen(second, day: 35)
        XCTAssertEqual(
            soFar.tried.map { item -> String in item.result }, ["30 min → 30 min", "40 min → 30 min", "2 of 4 → 1 of 1"])
        XCTAssertNil(soFar.decisions)

        // 120 over 4 weeks is 30; 75 over 4 weeks is 18.75.
        var shown = try screen(second, day: 56)
        XCTAssertEqual(shown.tried.map { item -> String in item.words }, ["Shorter weeks", "One slow run", "Plan fewer"])
        XCTAssertEqual(
            shown.tried.map { item -> String in item.measure }, ["Running per week", "Longest run", "Core sessions done"])
        XCTAssertEqual(
            shown.tried.map { item -> String in item.result }, ["30 min → 19 min", "40 min → 45 min", "2 of 4 → 3 of 4"])
        XCTAssertEqual(shown.tried.last?.accessibilityText, "BJJ, Plan fewer, Core sessions done, from 2 of 4 to 3 of 4")
        XCTAssertEqual(shown.tried.first?.choices, [.keep, .drop, .again])
        XCTAssertEqual(ReviewText.triedNote, "Other things changed too, so this shows what happened, not why.")

        // The answers, and what goes on to the block after. A line too few must fail here and not end the process:
        // a run that breaks off names no failed test.
        guard shown.tried.count == 3 else { return XCTFail("three lines were to be tried") }
        XCTAssertNil(answer(.followUp(shown.tried[2].id, .keep), second, day: 56))
        XCTAssertNil(answer(.followUp(shown.tried[0].id, .again), second, day: 56))
        shown = try screen(second, day: 56)
        XCTAssertEqual(shown.tried.map { item -> FollowUpAnswer? in item.answer }, [.again, nil, .keep])
        let lines = try XCTUnwrap(shown.decisions).lines
        XCTAssertEqual(lines.map { line -> String in line.words }, ["Shorter weeks"])
        XCTAssertEqual(lines.map { line -> Bool in line.canRemove }, [false], "it was added in the review before")

        // A run without a time: how long the runs were is not known any more.
        try addRuns([46: nil])
        XCTAssertEqual(
            try screen(second, day: 56).tried.map { item -> String in item.result },
            ["Not enough to tell", "Not enough to tell", "2 of 4 → 3 of 4"])

        // The block after has begun: `Try again` is neither given nor taken back.
        _ = try addBlock(from: 56, name: "Third")
        shown = try screen(second, day: 56)
        XCTAssertEqual(shown.tried.map { item -> [FollowUpAnswer] in item.choices }, [[], [.keep, .drop], [.keep, .drop]])
    }

    /// 2 of 4 again: what is tried again is not offered a second time.
    func testACandidateThatIsTriedAgainIsNotOffered() throws {
        let first = try addFirstBlock()
        XCTAssertNil(add(TryNextDraft(sport: .bjj, words: "Plan fewer", measure: .coreSessions), first, day: 28))
        // There is room in the first review, until the second block begins.
        let open = try XCTUnwrap(try screen(first, day: 28).decisions)
        XCTAssertNotNil(open.form)
        XCTAssertEqual(open.candidates.map { item -> String in item.draft.words }, ["Keep it as it is"])
        let second = try addBlock(from: 28, name: "Second")
        let fixed = try XCTUnwrap(try screen(first, day: 28).decisions)
        XCTAssertNil(fixed.form)
        XCTAssertEqual(fixed.candidates, [])
        try addBJJ([29, 36])
        func offered() throws -> [String] {
            let candidates = try XCTUnwrap(try screen(second, day: 56).decisions).candidates
            return candidates.filter { item -> Bool in item.draft.sport == .bjj }
                .map { item -> String in item.draft.words }
        }
        XCTAssertEqual(try offered(), ["Plan fewer"])
        let tried = try XCTUnwrap(try screen(second, day: 56).tried.first)
        XCTAssertNil(answer(.followUp(tried.id, .again), second, day: 56))
        XCTAssertEqual(try offered(), [])
    }

    // MARK: UI2-4, done week by week

    /// UIG-T2 through the screen's read: BJJ 60 min class at 4 and 30 min sparring at 7, and a run of 20 min at 3;
    /// one lower each in the lighter week 4. Week 1 has 90 min of BJJ at 6.
    func testEachWeeksRingIsItsLoadOverItsPlan() throws {
        let blockID = try addFirstBlock()
        let plannedParts: [Int64] = [60 * 4, 30 * 7, 20 * 3]
        let planned: Int64 = plannedParts.reduce(0, +)
        let lighterParts: [Int64] = [60 * 3, 30 * 6, 20 * 2]
        let lighter: Int64 = lighterParts.reduce(0, +)
        let weekOne: Int64 = 90 * 6
        let library = try phone.planLibrary()

        let over = PhoneReviewRing.all(try phone.blockReview(blockID), library: library, nowMs: noon(28), clock: clock)
        XCTAssertEqual(over.map(\.label), ["W1", "W2", "W3", "W4"])
        XCTAssertEqual(over.map(\.accessibilityText), [
            "Week 1, load \(weekOne) AU of \(planned) AU planned", "Week 2, no load of \(planned) AU planned",
            "Week 3, no load of \(planned) AU planned", "Week 4, lighter week, no load of \(lighter) AU planned",
        ])
        let fractions: [Double?] = [1, 0, 0, 0]
        XCTAssertEqual(over.map(\.fraction), fractions, "540 of 510 stops at full")

        let soFar = PhoneReviewRing.all(try phone.blockReview(blockID), library: library, nowMs: noon(17), clock: clock)
        let kinds: [ReviewWeekLoad.Kind] = [.done, .done, .now, .planned]
        XCTAssertEqual(soFar.map(\.kind), kinds)
        XCTAssertEqual(soFar.map(\.label), ["W1", "W2", "Now", "W4"])
        XCTAssertEqual(soFar[3].accessibilityText, "Week 4, lighter week, \(lighter) AU planned")
        XCTAssertNil(soFar[3].fraction)

        let unread = PhoneReviewRing.all(try phone.blockReview(blockID), library: nil, nowMs: noon(28), clock: clock)
        XCTAssertEqual(unread.first?.accessibilityText, "Week 1, load \(weekOne) AU")
        let noArc: [Double?] = [nil, nil, nil, nil]
        XCTAssertEqual(unread.map(\.fraction), noArc)
    }

    /// UI2-W (D-V2-01): the rings plan each week with the owner's own efforts, as stored: BJJ 60 min class at 5 and
    /// 30 min sparring at 9, and the run of 20 min at 2; one lower each in the lighter week 4. Week 1 has 90 min of
    /// BJJ at 6.
    func testEachWeeksRingIsPlannedWithTheStoredTypicalEfforts() throws {
        let blockID = try addFirstBlock()
        let own = TypicalEffort(gym: 8, easyRun: 2, longRun: 5, bjjClass: 5, bjjSparring: 9)
        try phone.setTypicalEffort(own, nowMs: noon(28))
        let plannedParts: [Int64] = [60 * 5, 30 * 9, 20 * 2]
        let planned: Int64 = plannedParts.reduce(0, +)
        let lighterParts: [Int64] = [60 * 4, 30 * 8, 20 * 1]
        let lighter: Int64 = lighterParts.reduce(0, +)
        XCTAssertEqual(planned, 610)
        XCTAssertEqual(lighter, 500)
        let weekOne: Int64 = 90 * 6

        let read = try phone.blockReview(blockID)
        XCTAssertEqual(read.typicalEfforts, own)
        let rings = PhoneReviewRing.all(read, library: try phone.planLibrary(), nowMs: noon(28), clock: clock)
        XCTAssertEqual(rings.map(\.accessibilityText), [
            "Week 1, load \(weekOne) AU of \(planned) AU planned", "Week 2, no load of \(planned) AU planned",
            "Week 3, no load of \(planned) AU planned", "Week 4, lighter week, no load of \(lighter) AU planned",
        ])
        let fractions: [Double?] = [Double(weekOne) / Double(planned), 0, 0, 0]
        XCTAssertEqual(rings.map(\.fraction), fractions, "540 of 610")
    }

    // MARK: R9

    func testNoTextClaimsACause() throws {
        let claims = ["because", "caused", "led to", "thanks to", "due to"]
        // Every text is in this one file.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TrainingSession/PhoneReviewText.swift").standardizedFileURL
        let texts = try String(contentsOf: source, encoding: .utf8).lowercased()
        XCTAssertTrue(texts.contains("not enough to tell"))
        // UI2-4: the Effort card's bars and tiles and the rings take their words from these two as well.
        let drawnSources = try ["PhoneProgressCharts.swift", "PhoneReviewRings.swift"].map { name -> String in
            try String(
                contentsOf: source.deletingLastPathComponent().appendingPathComponent(name), encoding: .utf8
            ).lowercased()
        }.joined(separator: "\n")
        XCTAssertTrue(drawnSources.contains("block plan"))
        // And as they are shown, with a follow-up and both kinds of block.
        let first = try addFirstBlock()
        XCTAssertNil(add(TryNextDraft(sport: .bjj, words: "Plan fewer", measure: .coreSessions), first, day: 28))
        let second = try addBlock(from: 28, name: "Second")
        let screens = [try screen(first, day: 28), try screen(second, day: 40), try screen(second, day: 56)]
        let around = try reviews(day: 56)
        // The Effort card's bars and tiles, made from the values it is given as Review makes them, and the rings.
        let effort = screens.compactMap { item -> PhoneWeekPart? in item.load }
        XCTAssertFalse(effort.isEmpty)
        let charts = effort.map { load -> PhoneLoadChart in PhoneLoadChart.make(load, isLastCurrent: false) }
        let tiles = effort.flatMap { load -> [PhoneSportTile] in
            load.weeks.flatMap { week -> [PhoneSportTile] in
                week.sports.map { figures -> PhoneSportTile in PhoneSportTile.make(figures) }
            }
        }
        let library = try phone.planLibrary()
        let rings = [
            PhoneReviewRing.all(try phone.blockReview(first), library: library, nowMs: noon(28), clock: clock),
            PhoneReviewRing.all(try phone.blockReview(second), library: library, nowMs: noon(40), clock: clock),
        ]
        let drawn = "\(charts) \(tiles) \(rings)".lowercased()
        XCTAssertTrue(drawn.contains(" rated"), "the bars' words are read")
        XCTAssertTrue(drawn.contains("week 1"), "the rings' words are read")
        let shown = "\(screens) \(around) \(drawn)".lowercased()
        XCTAssertTrue(shown.contains("plan fewer"))
        for claim in claims {
            XCTAssertFalse(texts.contains(claim), claim)
            XCTAssertFalse(drawnSources.contains(claim), claim)
            XCTAssertFalse(shown.contains(claim), claim)
        }
    }
}
