import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F5-02 host tests for what is stored around suggestions: marks, answers, the check at approval, and v15.
final class BlockSuggestionStoreTests: XCTestCase {
    private let monday = BlockSample.monday
    private let week: [Int: [BlockSession]] = [
        0: [BlockSample.bjj()], 3: [BlockSample.easy()], 5: [BlockSample.long(), BlockSample.bjj(isCore: false)],
    ]
    private let ownTables = ["block_day_mark", "block_suggestion_answer"]

    private func phoneWithBlock(_ folder: PlanFolder, _ name: String = "phone") throws -> AppDatabase {
        let phone = try folder.open(name, .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan(week)))
        return phone
    }

    /// Everything but marks and answers.
    private func rest(_ phone: AppDatabase) throws -> [String: [DumpRow]] {
        var rows = try dumpAll(phone)
        for table in ownTables { XCTAssertNotNil(rows.removeValue(forKey: table)) }
        return rows
    }

    // MARK: A1. Only an approval changes the plan

    func testMarksSuggestionsAndNotNowChangeNoPlanAndOneApprovalMakesOneVersion() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        let before = try rest(phone)
        try phone.mark(3, .cannotTrain, on: 1)
        let move = try XCTUnwrap(try phone.suggestion(day: 1))
        let easier = try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 1)))
        try phone.declineSuggestion(move, nowMs: BlockSample.noon(1))
        XCTAssertEqual(try rest(phone), before)
        let answers = try dumpAll(phone)
        try phone.declineSuggestion(easier, nowMs: BlockSample.noon(1))
        XCTAssertEqual(try dumpAll(phone), answers, "nothing is kept of a button that was tapped and closed")

        let missed = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertTrue(try phone.approve(missed, day: 1))
        let after = try dumpAll(phone)
        XCTAssertFalse(try phone.approve(missed, day: 1), "a second tap")
        XCTAssertFalse(try phone.approve(missed, day: 2))
        XCTAssertEqual(try dumpAll(phone), after)
        let block = try phone.onlyBlock()
        XCTAssertEqual(block.versions.map(\.number), [1, 2])
        XCTAssertEqual(block.plan, missed.draft.plan)
        let facts = try phone.facts(day: 1)
        XCTAssertEqual(facts.moved, [BlockPlace(day: monday, place: 0)])
        XCTAssertEqual(facts.declined, [move.key])
    }

    func testAnApprovalAndItsAnswerAreOneTransaction() throws {
        let folder = try PlanFolder()
        let first = try phoneWithBlock(folder)
        try first.dbQueue.close()
        let fault = FaultSwitch(on: true)
        let phone = try folder.failing("phone", .phone, command: "approveBlock", fault: fault)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        let before = try dumpAll(phone)
        XCTAssertThrowsError(try phone.approve(found, day: 1))
        XCTAssertEqual(try dumpAll(phone), before)
        fault.set(false)
        XCTAssertTrue(try phone.approve(found, day: 1))
    }

    // MARK: A2. Changed facts

    func testASuggestionWhoseFactsChangedIsRefused() throws {
        let changes: [(name: String, day: Int, make: (AppDatabase) throws -> Void)] = [
            ("the version", 1, { phone in
                try phone.approve(
                    BlockSample.change(try phone.onlyBlock(), from: 20) { plan in plan.days[20] = [BlockSample.bjj()] }, day: 1)
            }),
            ("a result", 1, { phone in try phone.trainBJJ(atMs: BlockSample.noon(1) - 7_200_000) }),
            ("a mark", 1, { phone in try phone.mark(9, .cannotTrain, on: 1) }),
            ("the library", 1, { phone in
                try phone.saveExercise(PlanSample.press, nowMs: 5)
                try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]), nowMs: 6)
            }),
            ("the day", 2, { _ in }),
        ]
        for change in changes {
            let folder = try PlanFolder()
            let phone = try phoneWithBlock(folder)
            // For Friday, so that the date alone would still allow it.
            try phone.mark(3, .cannotTrain, on: 1)
            let found = try XCTUnwrap(try phone.suggestion(day: 1))
            XCTAssertEqual(found.change, .move([BlockSample.easy()], to: monday.adding(4)))
            try change.make(phone)
            let before = try dumpAll(phone)
            XCTAssertEqual(blockProblem { try phone.approve(found, day: change.day) }, .factsChanged, change.name)
            XCTAssertEqual(try dumpAll(phone), before, change.name)
        }
    }

    func testAnotherTimeZoneIsAnotherFactAndTheWatchIsNone() throws {
        let folder = try PlanFolder()
        let (phone, _) = try folder.phoneWithPlan()
        try phone.approve(BlockSample.draft(BlockSample.plan(week)))
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        try deliverPlan(phone, try folder.open("watch", .watch))
        XCTAssertEqual(try phone.facts(day: 1), found.facts, "what the watch has changes nothing")
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 3_600))
        XCTAssertEqual(
            blockProblem {
                try phone.approveBlock(found.draft, from: found, timeZone: east, nowMs: BlockSample.noon(1))
            }, .factsChanged)
        XCTAssertTrue(try phone.approve(found, day: 1))
    }

    // MARK: A6. Answers last

    func testNotNowLastsAndTheNextInOrderShows() throws {
        let folder = try PlanFolder()
        var phone = try phoneWithBlock(folder)
        try phone.mark(3, .cannotTrain, on: 1)
        let first = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(first.rule, .dayFallsAway, "a marked day goes first")
        try phone.declineSuggestion(first, nowMs: 5)
        let second = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(second.rule, .missedSession)
        try phone.declineSuggestion(second, nowMs: 6)
        let stored = try dumpAll(phone)
        try phone.declineSuggestion(second, nowMs: 7)
        XCTAssertEqual(try dumpAll(phone), stored, "a second tap")
        XCTAssertNil(try phone.suggestion(day: 1))
        try phone.dbQueue.close()
        phone = try folder.open("phone", .phone)
        XCTAssertNil(try phone.suggestion(day: 1), "also after a restart")

        // The same mark again is no new fact; a day marked anew is.
        try phone.markBlockDay(
            monday.adding(3), as: .cannotTrain, timeZone: BlockSample.utc, nowMs: BlockSample.noon(1) + 1)
        XCTAssertNil(try phone.suggestion(day: 1))
        try phone.mark(3, nil, on: 1)
        try phone.markBlockDay(
            monday.adding(3), as: .cannotTrain, timeZone: BlockSample.utc, nowMs: BlockSample.noon(1) + 2)
        XCTAssertEqual(try phone.suggestion(day: 1)?.change, first.change)
    }

    func testAnApprovedSuggestionDoesNotComeBackAfterARestart() throws {
        let folder = try PlanFolder()
        var phone = try phoneWithBlock(folder)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertTrue(try phone.approve(found, day: 1))
        try phone.dbQueue.close()
        phone = try folder.open("phone", .phone)
        XCTAssertNil(try phone.suggestion(day: 1))
        XCTAssertEqual(try phone.facts(day: 1).moved, [BlockPlace(day: monday, place: 0)])
    }

    func testAnAnswerNeverChanges() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        try phone.declineSuggestion(try XCTUnwrap(try phone.suggestion(day: 1)), nowMs: 5)
        let before = try dumpAll(phone)
        XCTAssertThrowsError(try phone.rawWrite("UPDATE block_suggestion_answer SET answered_at_ms = 9"))
        XCTAssertThrowsError(try phone.rawWrite("DELETE FROM block_suggestion_answer"))
        XCTAssertThrowsError(try phone.rawWrite("""
            INSERT OR REPLACE INTO block_suggestion_answer
            SELECT suggestion, block_id, rule, version_id, missed_day, missed_place, 9 FROM block_suggestion_answer
            """))
        XCTAssertEqual(try dumpAll(phone), before)
    }

    // MARK: Marks

    func testOnlyTheNext14DaysOfTheBlockCanBeMarkedOnThePhone() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        XCTAssertNotNil(refusal { try phone.mark(1, .cannotTrain, on: 2) })
        XCTAssertNotNil(refusal { try phone.mark(16, .cannotTrain, on: 2) })
        XCTAssertNotNil(refusal { try phone.mark(28, .cannotTrain, on: 20) }, "after the block")
        XCTAssertEqual(try phone.facts(day: 2).marks, [])
        try phone.mark(15, .gymTime(45), on: 2)
        try phone.mark(2, .cannotTrain, on: 2)
        let marks = try phone.facts(day: 2).marks
        XCTAssertEqual(marks.map(\.day), [monday.adding(2), monday.adding(15)])
        XCTAssertEqual(marks.map(\.mark), [.cannotTrain, .gymTime(45)])
        XCTAssertEqual(try phone.facts(day: 3).marks.map(\.day), [monday.adding(15)], "a day that is over says nothing")
        XCTAssertThrowsError(try phone.mark(15, .gymTime(50), on: 2))

        let watch = try folder.open("watch", .watch)
        XCTAssertNotNil(refusal { try watch.mark(2, .cannotTrain, on: 2) })
        XCTAssertNil(try watch.blockFacts(timeZone: BlockSample.utc, nowMs: BlockSample.noon(2)))
    }

    // MARK: A9. Upgrade and backup

    func testTheV15MigrationChangesNoRowOfAFilledPhoneAndStartsEmpty() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        _ = try fillPhone(phone, try folder.open("watch", .watch))
        try phone.approve(BlockSample.draft(BlockSample.plan(week)))
        let before = try rest(phone)
        XCTAssertNotEqual(before["training_block_session"]?.count ?? 0, 0)
        for table in ownTables.reversed() { try phone.rawWrite("DROP TABLE \(table)") }
        try phone.rawWrite("DELETE FROM grdb_migrations WHERE identifier = 'v15-adapting-plan'")
        // Back to v14, which the schema confirms.
        let v14 = try DatabaseQueue(path: folder.path("v14"))
        try AppDatabase.migrator.migrate(v14, upTo: "v14-planned-runs")
        XCTAssertEqual(try schema(phone.dbQueue), try schema(v14))
        try phone.dbQueue.close()

        let upgraded = try folder.open("phone", .phone)
        XCTAssertEqual(try lastMigrations(upgraded.dbQueue, 1), ["v15-adapting-plan"])
        XCTAssertEqual(try rest(upgraded), before)
        for table in ownTables { XCTAssertEqual(try dumpAll(upgraded)[table], [], table) }
        XCTAssertEqual(try upgraded.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0)
        XCTAssertNotNil(try upgraded.suggestion(day: 1))
    }

    private func schema(_ queue: DatabaseQueue) throws -> [String] {
        try queue.read { db -> [String] in
            try String.fetchAll(db, sql: """
                SELECT type || ' ' || name || ' ' || COALESCE(sql, '') FROM sqlite_master ORDER BY type, name
                """)
        }
    }

    func testARestoreKeepsMarksAndAnswers() throws {
        let folder = try PlanFolder()
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        try phone.store.approve(BlockSample.draft(BlockSample.plan(week)))
        let missed = try XCTUnwrap(try phone.store.suggestion(day: 1))
        XCTAssertTrue(try phone.store.approve(missed, day: 1))
        try phone.store.mark(3, .cannotTrain, on: 1)
        try phone.store.mark(9, .gymTime(30), on: 1)
        let move = try XCTUnwrap(try phone.store.suggestion(day: 1))
        try phone.store.declineSuggestion(move, nowMs: BlockSample.noon(1))
        let before = try phone.store.facts(day: 1)
        XCTAssertNil(try phone.store.suggestion(day: 1))
        let file = try phone.backup()
        try phone.store.mark(3, nil, on: 1)
        try phone.restore(file)
        XCTAssertEqual(try phone.store.facts(day: 1), before)
        XCTAssertNil(try phone.store.suggestion(day: 1))
    }
}
