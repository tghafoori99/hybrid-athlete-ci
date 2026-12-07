import Foundation
import GRDB
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F5-02: the card, the marks and the review of a suggestion, as values.
final class PhoneSuggestionTests: XCTestCase {
    private let zone = TimeZone(identifier: "UTC")!
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)
    private var folder: StoreFolder!
    private var phone: AppDatabase!

    /// Gym on Monday and Thursday, optional on Wednesday; BJJ on Tuesday; runs on Wednesday and Saturday.
    override func setUpWithError() throws {
        folder = try StoreFolder()
        phone = try folder.open("phone", .phone)
        var setup = BlockSetup(startDay: monday)
        setup.gymDays = [0, 2, 3]
        setup.bjjDays = [1]
        setup.runDays = [2, 5]
        setup.weeklyRunMinutes = 60
        let draft = try BlockRules.draft(setup, library: try phone.planLibrary(), blockID: UUID(), versionID: UUID())
        try phone.approveBlock(draft, timeZone: zone, nowMs: noon(0))
    }

    override func tearDownWithError() throws {
        phone = nil
        folder = nil
    }

    /// Noon, `day` days after that Monday.
    private func noon(_ day: Int) -> Int64 { 1_795_996_800_000 + Int64(day) * 86_400_000 + 43_200_000 }

    private func suggestions(_ day: Int) throws -> PhoneSuggestions {
        PhoneSuggestions(try XCTUnwrap(try phone.blockFacts(timeZone: zone, nowMs: noon(day))))
    }

    private func approve(_ shown: PhoneSuggestion, on day: Int) -> BlockApproveOutcome {
        shown.approve(to: phone, now: { (ms: noon(day), timeZone: zone) })
    }

    private func mark(_ day: Int, _ mark: BlockDayMark?, on today: Int = 0) -> String? {
        PhoneSuggestions.mark(monday.adding(day), as: mark, on: phone, timeZone: zone, nowMs: noon(today))
    }

    private func versions() throws -> Int {
        try phone.dbQueue.read { db -> Int in try BlockRecords.blocks(db).first?.versions.count ?? 0 }
    }

    func testAMissedSessionIsAskedReviewedAndApproved() throws {
        XCTAssertNil(try suggestions(0).next)
        let shown = try XCTUnwrap(try suggestions(1).next)
        XCTAssertEqual(shown.question, "Move Gym A to Fri?")
        XCTAssertEqual(shown.reason, SuggestionRule.missedSession.reason)
        XCTAssertEqual(
            shown.lines, [PhoneSuggestionLine(title: "Fri 4 Dec", before: "Free", after: "Gym A · About 59 min")])
        XCTAssertEqual(shown.lines.first?.accessibilityText, "Fri 4 Dec, was Free, will be Gym A · About 59 min")
        XCTAssertEqual(shown.newWorkouts, [])
        XCTAssertEqual(try versions(), 1)
        XCTAssertEqual(shown.approve(to: nil), .refused(BlockText.notSaved))
        XCTAssertEqual(approve(shown, on: 1), .approved)
        XCTAssertEqual(try versions(), 2)
        XCTAssertNil(try suggestions(1).next)
    }

    /// A2, from the screen.
    func testASuggestionThatIsOutOfDateIsRefusedWithAShortReason() throws {
        let shown = try XCTUnwrap(try suggestions(1).next)
        try phone.logBJJSession(
            UUID(), BJJEntry(startedAtMs: noon(1) - 7_200_000, style: .gi, classMinutes: 60, sparringMinutes: 0),
            nowMs: noon(1))
        XCTAssertEqual(approve(shown, on: 1), .refused("Something changed. Look again."))
        XCTAssertEqual(try versions(), 1)
    }

    func testNotNowHidesIt() throws {
        let shown = try XCTUnwrap(try suggestions(1).next)
        XCTAssertEqual(shown.decline(on: nil), BlockText.notSaved)
        XCTAssertNil(shown.decline(on: phone, nowMs: noon(1)))
        XCTAssertNil(try suggestions(1).next)
        XCTAssertEqual(try versions(), 1)
    }

    func testEachMarkHasItsQuestion() throws {
        XCTAssertEqual(
            PhoneSuggestions.markChoices.map { choice -> String in SuggestionText.mark(choice) },
            ["As planned", "Can't train", "Gym 30 min", "Gym 45 min", "Gym 60 min"])
        let questions: [(day: Int, mark: BlockDayMark, question: String)] = [
            (1, .cannotTrain, "Skip BJJ on Tue?"), (2, .cannotTrain, "Move Easy run to Fri, skip Gym C?"),
            (3, .cannotTrain, "Move Gym B to Fri?"), (10, .cannotTrain, "Move Gym B to Fri 11 Dec?"),
            (0, .gymTime(45), "Shorter gym on Mon?"), (2, .gymTime(45), "Skip Gym C on Wed?"),
        ]
        for item in questions {
            XCTAssertNil(mark(item.day, item.mark))
            let all = try suggestions(0)
            XCTAssertEqual(all.mark(on: monday.adding(item.day)), item.mark)
            let shown = try XCTUnwrap(all.next, item.question)
            XCTAssertEqual(shown.question, item.question)
            XCTAssertEqual(shown.reason.contains(SuggestionText.fixedTimes), item.day == 1, "only where BJJ goes")
            XCTAssertNil(mark(item.day, nil))
            XCTAssertNil(try suggestions(0).next)
        }
        XCTAssertNil(mark(0, .gymTime(45)))
        let shorter = try XCTUnwrap(try suggestions(0).next)
        XCTAssertEqual(
            shorter.lines,
            [PhoneSuggestionLine(title: "Mon 30 Nov", before: "Gym A · About 59 min", after: "Gym A 2 · About 45 min")])
        XCTAssertEqual(shorter.newWorkouts.map(\.name), ["Gym A 2"])
        XCTAssertEqual(shorter.newWorkouts.first?.exercises.count, BlockTemplate.gymA.short.count)
    }

    func testOnlyDaysFromTodayCanBeMarkedAndNothingIsShownForAnotherDay() throws {
        let shown = try suggestions(2)
        XCTAssertEqual([1, 2, 15, 16].map { day -> Bool in shown.canMark(monday.adding(day)) }, [false, true, true, false])
        XCTAssertEqual(mark(1, .cannotTrain, on: 2), "Choose a day from today.")
        XCTAssertTrue(shown.isCurrent(nowMs: noon(2), timeZone: zone))
        XCTAssertFalse(shown.isCurrent(nowMs: noon(3), timeZone: zone))
    }

    func testTakeItEasierShowsWhatChanges() throws {
        let easier = try XCTUnwrap(try suggestions(0).easier)
        XCTAssertEqual(easier.question, "Take it easier?")
        let optional = "Gym C · About \(GymEstimate.minutes(BlockTemplate.gymC.long)) min"
        XCTAssertEqual(
            easier.lines,
            [
                PhoneSuggestionLine(
                    title: "Wed 2 Dec", before: "Easy run · 30 min, \(optional)", after: "Easy run · 30 min"),
                PhoneSuggestionLine(title: "Week 1, gym", before: "3 reps in reserve", after: "4 reps in reserve"),
            ])
    }

    /// 20 of the 60 minutes of week 1.
    private func runTooLittle() throws {
        let run = HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: "Source", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: noon(2), endedAtMs: noon(2) + 1_200_000, durationSeconds: 1_200, distanceMeters: nil,
            averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.recordHealthRunsConnected(nowMs: noon(7))
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: noon(7))
        try phone.recordHealthRunImport(nowMs: noon(7))
    }

    func testRunningIsShownByWeekAndByDay() throws {
        try runTooLittle()
        let shown = try XCTUnwrap(try suggestions(7).next)
        XCTAssertEqual(shown.question, "Keep running at 60 min?")
        // The weeks, and the days of this one.
        XCTAssertEqual(
            shown.lines.map(\.title),
            ["Week 2, runs", "Week 3, runs", "Week 4, runs", "Week 5, runs", "Week 6, runs", "Sat 12 Dec"])
        XCTAssertEqual(
            shown.lines.map(\.before), ["65 min", "70 min", "60 min", "70 min", "80 min", "Long run · 35 min"])
        XCTAssertEqual(
            shown.lines.map(\.after), ["60 min", "65 min", "50 min", "65 min", "70 min", "Long run · 30 min"])
        XCTAssertEqual(
            shown.laterLines.map(\.title),
            ["Sat 19 Dec", "Wed 23 Dec", "Sat 26 Dec", "Sat 2 Jan", "Wed 6 Jan", "Sat 9 Jan"])
        XCTAssertEqual(
            shown.laterLines.prefix(2),
            [
                PhoneSuggestionLine(title: "Sat 19 Dec", before: "Long run · 35 min", after: "Long run · 30 min"),
                PhoneSuggestionLine(title: "Wed 23 Dec", before: "Easy run · 30 min", after: "Easy run · 25 min"),
            ])
    }

    /// Week 4 has 50 and 10 minutes. Held at 50, the short run would get too short.
    func testARunThatGoesInALaterWeekIsAlwaysShown() throws {
        let block = try XCTUnwrap(try phone.dbQueue.read { db -> TrainingBlock? in try BlockRecords.blocks(db).first })
        var plan = block.plan
        plan.days[23] = [BlockSession(.run(isLong: false, minutes: 50))]
        plan.days[26] = [BlockSession(.run(isLong: true, minutes: 10))]
        let draft = BlockDraft(blockID: block.id, versionID: UUID(), basedOn: 1, effectiveDay: monday, plan: plan)
        try phone.approveBlock(draft, timeZone: zone, nowMs: noon(0))
        try runTooLittle()
        let shown = try XCTUnwrap(try suggestions(7).next)
        XCTAssertEqual(
            shown.lines.last, PhoneSuggestionLine(title: "Sat 26 Dec", before: "Long run · 10 min", after: "Free"))
        XCTAssertTrue(shown.laterLines.contains(
            PhoneSuggestionLine(title: "Wed 23 Dec", before: "Easy run · 50 min", after: "Easy run · 45 min")))
    }
}
