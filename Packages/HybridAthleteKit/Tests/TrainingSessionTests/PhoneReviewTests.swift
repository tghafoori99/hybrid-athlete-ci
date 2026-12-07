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
        PhoneReviews.make(try phone.blockReviewAnswers(), nowMs: noon(day), clock: clock)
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
        // Runs were planned, and Health was never read.
        let first = try addBlock(from: 0, name: "First")
        let unread = try screen(first, day: 28)
        XCTAssertTrue(unread.runsAreUnknown)
        XCTAssertNil(unread.running)
        XCTAssertNil(unread.load)
        XCTAssertEqual(unread.sports.map { sport -> String in sport.core }, ["–", "0 of 4"])
        XCTAssertEqual(unread.sports.first?.accessibilityText, "Running, Runs were not read from Health.")
        XCTAssertEqual(unread.weeks.first?.accessibilityText, "Week 1, BJJ missed, Running not known")
        // Read: two runs in one week, one without a time, and one alone without a time.
        try addRuns([4: 30, 5: nil, 11: nil])
        let running = try XCTUnwrap(try screen(first, day: 28).running)
        XCTAssertEqual(running.weeks.map { week -> String in week.text }, [
            "30 of 20 min · 1 without time", "– of 20 min · 1 without time", "0 of 20 min", "0 of 20 min",
        ])
        XCTAssertNil(running.weeks[1].minutes)
        XCTAssertEqual(running.longest, "Longest run 30 min · 2 without time")
    }

    func testALiftSaysBothSetsOneWordAndTheReserve() {
        func lift(_ change: LiftChange, rir: (Int64?, Int64?), isLighter: Bool) -> PhoneReviewLift {
            let id = LiftID(exerciseKey: "row", equipmentKey: "barbell", loadConvention: .barTotal, implementCount: 1)
            let review = LiftReview(
                id: id, name: "Row", workouts: 2,
                first: ReviewSet(weightGrams: 28_000, reps: 8, rir: rir.0, isInLighterWeek: false),
                last: ReviewSet(weightGrams: 30_000, reps: 8, rir: rir.1, isInLighterWeek: isLighter), change: change)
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
                name: name, workouts: 2, first: set, last: set, change: .same)
        }
        XCTAssertEqual(
            PhoneReview.liftTitles([lift("barbell", "Row"), lift("two-dumbbells", "Row"), lift("barbell", "Squat")]),
            ["Row · Barbell", "Row · Dumbbells", "Squat"])
    }

    // MARK: Decisions

    func testATapStoresALineAndTheNextSetUpRemindsOfIt() throws {
        let blockID = try addFirstBlock()
        let before = try phone.trainingBlocks(timeZone: zone, nowMs: noon(28))
        let offered = try XCTUnwrap(try screen(blockID, day: 28).decisions).candidates
        XCTAssertEqual(try reviews(day: 28).reminder, [], "nothing before a tap")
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

        let reminder = try reviews(day: 28).reminder
        XCTAssertEqual(reminder.map { line -> String in line.words }, ["Keep it as it is", "Plan fewer", "One slow run"])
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
        let second = try addBlock(from: 28, name: "Second")
        XCTAssertFalse(try XCTUnwrap(try screen(first, day: 28).decisions).canPlanNext)
        // BJJ 3 of 4; 30 and 45 minutes of running in four weeks.
        try addBJJ([29, 36, 43])
        try addRuns([32: 30, 39: 45])

        let soFar = try screen(second, day: 35)
        XCTAssertEqual(soFar.tried.map { item -> String in item.result }, ["2 of 4 → 1 of 1", "30 min → 30 min", "40 min → 30 min"])
        XCTAssertNil(soFar.decisions)

        // 120 over 4 weeks is 30; 75 over 4 weeks is 18.75.
        var shown = try screen(second, day: 56)
        XCTAssertEqual(shown.tried.map { item -> String in item.words }, ["Plan fewer", "Shorter weeks", "One slow run"])
        XCTAssertEqual(
            shown.tried.map { item -> String in item.measure }, ["Core sessions done", "Running per week", "Longest run"])
        XCTAssertEqual(shown.tried.map { item -> String in item.result }, ["2 of 4 → 3 of 4", "30 min → 19 min", "40 min → 45 min"])
        XCTAssertEqual(shown.tried.first?.accessibilityText, "BJJ, Plan fewer, Core sessions done, from 2 of 4 to 3 of 4")
        XCTAssertEqual(ReviewText.triedNote, "Other things changed too, so this shows what happened, not why.")

        // The answers, and what goes on to the block after.
        XCTAssertNil(answer(.followUp(shown.tried[0].id, .keep), second, day: 56))
        XCTAssertNil(answer(.followUp(shown.tried[1].id, .again), second, day: 56))
        shown = try screen(second, day: 56)
        XCTAssertEqual(shown.tried.map { item -> FollowUpAnswer? in item.answer }, [.keep, .again, nil])
        let lines = try XCTUnwrap(shown.decisions).lines
        XCTAssertEqual(lines.map { line -> String in line.words }, ["Shorter weeks"])
        XCTAssertEqual(lines.map { line -> Bool in line.canRemove }, [false], "it was added in the review before")

        // A run without a time: how long the runs were is not known any more.
        try addRuns([46: nil])
        XCTAssertEqual(
            try screen(second, day: 56).tried.map { item -> String in item.result },
            ["2 of 4 → 3 of 4", "Not enough to tell", "Not enough to tell"])
    }

    // MARK: R9

    func testNoTextClaimsACause() throws {
        let claims = ["because", "caused", "led to", "thanks to", "due to"]
        // Every text is in this one file.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TrainingSession/PhoneReviewText.swift").standardizedFileURL
        let texts = try String(contentsOf: source, encoding: .utf8).lowercased()
        XCTAssertTrue(texts.contains("not enough to tell"))
        // And as they are shown, with a follow-up and both kinds of block.
        let first = try addFirstBlock()
        XCTAssertNil(add(TryNextDraft(sport: .bjj, words: "Plan fewer", measure: .coreSessions), first, day: 28))
        let second = try addBlock(from: 28, name: "Second")
        let screens = [try screen(first, day: 28), try screen(second, day: 40), try screen(second, day: 56)]
        let around = try reviews(day: 56)
        let shown = "\(screens) \(around)".lowercased()
        XCTAssertTrue(shown.contains("plan fewer"))
        for claim in claims {
            XCTAssertFalse(texts.contains(claim), claim)
            XCTAssertFalse(shown.contains(claim), claim)
        }
    }
}
