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

    private func review(_ suggestion: BlockSuggestion?) throws -> BlockEditor { BlockEditor(try XCTUnwrap(suggestion)) }

    private func mark(_ day: Int, _ mark: BlockDayMark?, on today: Int = 0) -> String? {
        SuggestionAnswer.mark(monday.adding(day), as: mark, on: phone, timeZone: zone, nowMs: noon(today))
    }

    private func versions() throws -> Int {
        try phone.dbQueue.read { db -> Int in try BlockRecords.blocks(db).first?.versions.count ?? 0 }
    }

    func testAMissedSessionIsAskedReviewedAndApproved() throws {
        XCTAssertNil(try suggestions(0).question)
        let shown = try suggestions(1)
        XCTAssertEqual(shown.question, "Move Gym A to Fri?")
        let editor = try review(shown.next)
        XCTAssertFalse(editor.isNew)
        XCTAssertEqual(editor.suggestionQuestion, "Move Gym A to Fri?")
        XCTAssertEqual(
            editor.suggestionLines,
            [PhoneSuggestionLine(title: "Fri 4 Dec", before: "Free", after: "Gym A · About 59 min")])
        XCTAssertEqual(
            editor.suggestionLines.first?.accessibilityText, "Fri 4 Dec, was Free, will be Gym A · About 59 min")
        XCTAssertNil(editor.problem)
        XCTAssertTrue(editor.canApprove)
        XCTAssertEqual(try versions(), 1)
        XCTAssertEqual(editor.approve(to: phone, timeZone: zone, nowMs: noon(1)), .approved)
        XCTAssertEqual(try versions(), 2)
        XCTAssertNil(try suggestions(1).question)
    }

    /// A2, from the screen.
    func testASuggestionThatIsOutOfDateIsRefusedWithAShortReason() throws {
        let editor = try review(try suggestions(1).next)
        try phone.logBJJSession(
            UUID(), BJJEntry(startedAtMs: noon(1) - 7_200_000, style: .gi, classMinutes: 60, sparringMinutes: 0),
            nowMs: noon(1))
        XCTAssertEqual(
            editor.approve(to: phone, timeZone: zone, nowMs: noon(1)), .refused("Something changed. Look again."))
        XCTAssertEqual(try versions(), 1)
    }

    func testNotNowHidesIt() throws {
        let next = try XCTUnwrap(try suggestions(1).next)
        XCTAssertNil(SuggestionAnswer.decline(next, on: phone, nowMs: noon(1)))
        XCTAssertNil(try suggestions(1).question)
        XCTAssertEqual(try versions(), 1)
        XCTAssertEqual(SuggestionAnswer.decline(next, on: nil), BlockText.notSaved)
    }

    func testEachMarkHasItsQuestion() throws {
        XCTAssertEqual(
            PhoneSuggestions.markChoices.map { choice -> String in SuggestionText.mark(choice) },
            ["As planned", "Can't train", "Gym 30 min", "Gym 45 min", "Gym 60 min"])
        let questions: [(day: Int, mark: BlockDayMark, question: String)] = [
            (3, .cannotTrain, "Move Gym B to Fri?"), (2, .cannotTrain, "Move Easy run to Fri?"),
            (10, .cannotTrain, "Move Gym B to Fri 11 Dec?"), (0, .gymTime(45), "Shorter gym on Mon?"),
            (2, .gymTime(45), "Skip Gym C on Wed?"),
        ]
        for item in questions {
            XCTAssertNil(mark(item.day, item.mark))
            let shown = try suggestions(0)
            XCTAssertEqual(shown.mark(on: monday.adding(item.day)), item.mark)
            XCTAssertEqual(shown.question, item.question)
            XCTAssertNil(mark(item.day, nil))
            XCTAssertNil(try suggestions(0).question)
        }
        XCTAssertNil(mark(0, .gymTime(45)))
        XCTAssertEqual(
            try review(try suggestions(0).next).suggestionLines,
            [PhoneSuggestionLine(title: "Mon 30 Nov", before: "Gym A · About 59 min", after: "Gym A 2 · About 45 min")])
    }

    func testOnlyDaysFromTodayCanBeMarkedAndNothingIsShownForAnotherDay() throws {
        let shown = try suggestions(2)
        XCTAssertEqual([1, 2, 15, 16].map { day -> Bool in shown.canMark(monday.adding(day)) }, [false, true, true, false])
        XCTAssertEqual(mark(1, .cannotTrain, on: 2), "Choose a day from today.")
        XCTAssertTrue(shown.isCurrent(nowMs: noon(2), timeZone: zone))
        XCTAssertFalse(shown.isCurrent(nowMs: noon(3), timeZone: zone))
    }

    func testTakeItEasierShowsWhatChanges() throws {
        let easier = try suggestions(0).easier
        let editor = try review(easier)
        XCTAssertEqual(editor.suggestionQuestion, "Take it easier?")
        let optional = "Gym C · About \(GymEstimate.minutes(BlockTemplate.gymC.long)) min"
        XCTAssertEqual(
            editor.suggestionLines,
            [
                PhoneSuggestionLine(
                    title: "Wed 2 Dec", before: "Easy run · 30 min, \(optional)", after: "Easy run · 30 min"),
                PhoneSuggestionLine(title: "Week 1, gym", before: "3 reps in reserve", after: "4 reps in reserve"),
            ])
    }

    func testRunningIsShownByWeek() throws {
        let run = HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: "Source", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: noon(2), endedAtMs: noon(2) + 1_200_000, durationSeconds: 1_200, distanceMeters: nil,
            averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.recordHealthRunsConnected(nowMs: noon(7))
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: noon(7))
        try phone.recordHealthRunImport(nowMs: noon(7))
        let shown = try suggestions(7)
        XCTAssertEqual(shown.question, "Keep running at 60 min?")
        let lines = try review(shown.next).suggestionLines
        XCTAssertEqual(lines.map(\.title), ["Week 2", "Week 3", "Week 4", "Week 5", "Week 6"])
        XCTAssertEqual(lines.map(\.before), ["65 min", "70 min", "60 min", "70 min", "80 min"])
        XCTAssertEqual(lines.map(\.after), ["60 min", "65 min", "50 min", "65 min", "70 min"])
    }

    /// A7.
    func testAnOrdinaryDraftHasNoSuggestion() throws {
        let block = try XCTUnwrap(try phone.dbQueue.read { db -> TrainingBlock? in try BlockRecords.blocks(db).first })
        let editor = try XCTUnwrap(
            BlockEditor(editing: block, library: try phone.planLibrary(), nowMs: noon(1), timeZone: zone))
        XCTAssertNil(editor.suggestion)
        XCTAssertNil(editor.suggestionQuestion)
        XCTAssertEqual(editor.suggestionLines, [])
    }
}
