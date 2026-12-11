import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F5-02 host tests for what is stored around suggestions: marks, answers, the check at approval, and v15.
final class BlockSuggestionStoreTests: XCTestCase {
    private let monday = BlockSample.monday
    private let own = WorkoutDetails.own()
    private let ownTables = ["block_day_mark", "block_suggestion_answer"]

    private func week(_ workoutID: UUID) -> [Int: [BlockSession]] {
        [
            0: [BlockSample.gym(workoutID)], 3: [BlockSample.easy()],
            5: [BlockSample.long(), BlockSample.bjj(isCore: false)],
        ]
    }

    private func addBlock(_ phone: AppDatabase) throws {
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 2) }
        try phone.saveWorkout(own, nowMs: 3)
        try phone.approve(BlockSample.draft(BlockSample.plan(week(own.id))))
    }

    private func phoneWithBlock(_ folder: PlanFolder) throws -> AppDatabase {
        let phone = try folder.open("phone", .phone)
        try addBlock(phone)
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
        XCTAssertEqual(
            facts.moves,
            [BlockMove(versionID: missed.draft.versionID, from: monday, to: monday.adding(1), wasMissed: true)])
        XCTAssertEqual(facts.declined, [move.key])
    }

    func testAnApprovalAndItsAnswerAreOneTransaction() throws {
        let folder = try PlanFolder()
        let first = try phoneWithBlock(folder)
        first.dbQueue.close()
        let fault = FaultSwitch(on: true)
        let phone = try folder.failing("phone", .phone, command: "approveBlock", fault: fault)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        let before = try dumpAll(phone)
        XCTAssertThrowsError(try phone.approve(found, day: 1))
        XCTAssertEqual(try dumpAll(phone), before)
        fault.set(false)
        XCTAssertTrue(try phone.approve(found, day: 1))
    }

    // MARK: A2. The same suggestion, made again

    func testASuggestionThatWouldNotBeMadeAgainIsRefused() throws {
        let changes: [(name: String, day: Int, make: (AppDatabase) throws -> Void)] = [
            ("another version", 1, { phone in
                try phone.approve(BlockSample.change(try phone.onlyBlock(), from: 19) { plan in plan.days[19] = [] }, day: 1)
            }),
            ("a session is done today", 1, { phone in try phone.trainBJJ(atMs: BlockSample.noon(1) - 7_200_000) }),
            ("the mark is gone", 1, { phone in try phone.mark(3, nil, on: 1) }),
            ("the target day is marked", 1, { phone in try phone.mark(4, .cannotTrain, on: 1) }),
            ("another day", 2, { _ in }),
        ]
        for change in changes {
            let folder = try PlanFolder()
            let phone = try phoneWithBlock(folder)
            // For Friday, so that the date alone would still allow it.
            try phone.mark(3, .cannotTrain, on: 1)
            let found = try XCTUnwrap(try phone.suggestion(day: 1))
            XCTAssertEqual(found.change, .move([BlockSample.easy()], to: monday.adding(4), without: []))
            try change.make(phone)
            let before = try dumpAll(phone)
            XCTAssertEqual(blockProblem { try phone.approve(found, day: change.day) }, .factsChanged, change.name)
            XCTAssertEqual(try dumpAll(phone), before, change.name)
        }
    }

    func testAWorkoutThatIsShownHasToBeTheSame() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(found.workouts, [own])
        try phone.saveWorkout(WorkoutDetails.own(own.id, sets: 4), nowMs: 4)
        XCTAssertEqual(blockProblem { try phone.approve(found, day: 1) }, .factsChanged)
        XCTAssertTrue(try phone.approve(try XCTUnwrap(try phone.suggestion(day: 1)), day: 1))
    }

    func testWhatDoesNotChangeTheSuggestionDoesNotRefuseIt() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        try phone.mark(3, .cannotTrain, on: 1)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        try phone.mark(9, .cannotTrain, on: 1)
        try phone.saveWorkout(WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.press)]), nowMs: 4)
        try deliverPlan(phone, try folder.open("watch", .watch))
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 3_600))
        XCTAssertTrue(try phone.approveSuggestion(found, now: { (ms: BlockSample.noon(1), timeZone: east) }))
        XCTAssertEqual(try phone.onlyBlock().plan, found.draft.plan)
    }

    /// After training the change starts tomorrow, so after midnight the same draft would come out.
    func testASuggestionIsApprovedOnTheDayItWasShown() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        try phone.trainBJJ(atMs: BlockSample.noon(1) - 7_200_000)
        try phone.mark(3, .cannotTrain, on: 1)
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        let next = try XCTUnwrap(try phone.suggestion(day: 2))
        XCTAssertEqual(next.draft.plan, found.draft.plan)
        XCTAssertEqual(next.draft.effectiveDay, found.draft.effectiveDay)
        XCTAssertEqual(blockProblem { try phone.approve(found, day: 2) }, .factsChanged)
        XCTAssertEqual(next.key, found.key, "Not now lasts over midnight")
        XCTAssertTrue(try phone.approve(next, day: 2))
    }

    /// An approval that waits for another write and passes midnight counts as the next day's.
    func testTheClockIsReadInsideTheTransaction() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        let other = try DatabaseQueue(path: folder.path("phone"))
        let found = try XCTUnwrap(try phone.suggestion(day: 1))
        let before = try dumpAll(phone)
        var wasHeld = false
        func clock(_ ms: Int64) -> (ms: Int64, timeZone: TimeZone) {
            let write: Void? = try? other.write { db -> Void in try db.execute(sql: "DELETE FROM block_day_mark") }
            wasHeld = write == nil
            return (ms: ms, timeZone: BlockSample.utc)
        }
        let midnight = BlockSample.mondayMs + 2 * BlockSample.dayMs
        XCTAssertEqual(
            blockProblem { try phone.approveSuggestion(found, now: { clock(midnight) }) }, .factsChanged)
        XCTAssertTrue(wasHeld, "no other connection can write")
        XCTAssertEqual(try dumpAll(phone), before)

        XCTAssertTrue(try phone.approveSuggestion(found, now: { clock(midnight - 1) }))
        XCTAssertTrue(wasHeld)
        XCTAssertEqual(try phone.onlyBlock().versions.last?.approvedAtMs, midnight - 1)
        _ = clock(midnight)
        XCTAssertFalse(wasHeld, "after it, one can")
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
        phone.dbQueue.close()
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
        phone.dbQueue.close()
        phone = try folder.open("phone", .phone)
        XCTAssertNil(try phone.suggestion(day: 1))
        XCTAssertEqual(try phone.facts(day: 1).moves.map(\.from), [monday])
    }

    /// Monday's session goes to Tuesday, and from there to Wednesday before it is done.
    func testEveryMoveIsStoredWithBothDaysInTheOrderOfApproval() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        var versions: [UUID] = []
        for isMarked in [false, true] {
            if isMarked { try phone.mark(1, .cannotTrain, on: 1) }
            let found = try XCTUnwrap(try phone.suggestion(day: 1))
            XCTAssertEqual(found.rule, isMarked ? .dayFallsAway : .missedSession)
            XCTAssertTrue(try phone.approve(found, day: 1))
            versions.append(found.draft.versionID)
        }
        let facts = try phone.facts(day: 1)
        XCTAssertEqual(facts.moves, [
            BlockMove(versionID: versions[0], from: monday, to: monday.adding(1), wasMissed: true),
            BlockMove(versionID: versions[1], from: monday.adding(1), to: monday.adding(2), wasMissed: false),
        ])
        XCTAssertEqual(
            facts.block.plannedAgain(facts.moves, in: facts.block.plan.days),
            [BlockPlace(day: 0, index: 0): BlockPlace(day: 2, index: 0)])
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
            SELECT suggestion, block_id, rule, version_id, from_day, to_day, 9 FROM block_suggestion_answer
            """))
        XCTAssertEqual(try dumpAll(phone), before)
    }

    // MARK: What is read

    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []

        func add(_ text: String) {
            lock.lock()
            list.append(text)
            lock.unlock()
        }

        func all() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return list
        }
    }

    /// The statements of one read at noon, `day` days after the first Monday.
    private func statements(_ phone: AppDatabase, day: Int) throws -> [String] {
        let statements = Statements()
        try phone.dbQueue.writeWithoutTransaction { db -> Void in db.trace { event in statements.add("\(event)") } }
        _ = try phone.blockFacts(timeZone: BlockSample.utc, nowMs: BlockSample.noon(day))
        try phone.dbQueue.writeWithoutTransaction { db -> Void in db.trace(nil) }
        return statements.all()
    }

    func testOnlyTheActiveBlockIsReadAndNothingWithoutOne() throws {
        let folder = try PlanFolder()
        let phone = try phoneWithBlock(folder)
        for name in ["Two", "Three"] {
            let next = BlockSample.change(try phone.onlyBlock(), from: 7) { plan -> Void in plan.name = name }
            XCTAssertTrue(try phone.approve(next, day: 1))
        }
        func plans(_ day: Int) throws -> Int {
            try statements(phone, day: day).filter { text -> Bool in
                text.contains("SELECT * FROM training_block_session")
            }.count
        }
        XCTAssertEqual(try plans(1), 3, "its versions")
        let none = try statements(phone, day: 28)
        XCTAssertTrue(none.contains { text -> Bool in text.contains("FROM training_block b") })
        for table in ["training_block_version", "block_suggestion_answer", "block_day_mark", "health_run", "library_"] {
            XCTAssertFalse(none.contains { text -> Bool in text.contains(table) }, table)
        }
        try phone.approve(BlockSample.draft(BlockSample.plan(week(own.id), start: monday.adding(28))), day: 28)
        XCTAssertEqual(try plans(28), 1, "none of the block before")
    }

    /// L3 across two blocks: what the block before had on its last day.
    func testALongRunOnTheLastDayOfTheBlockBeforeIsFound() throws {
        let cases: [(name: String, start: Int, isFound: Bool, change: (AppDatabase) throws -> Void)] = [
            ("as approved", 28, true, { _ in }),
            ("taken out later", 28, false, { phone in
                try phone.approve(BlockSample.change(try phone.onlyBlock(), from: 21) { plan in
                    plan.days[27] = []
                }, day: 1)
            }),
            ("added later", 28, true, { phone in
                try phone.approve(BlockSample.change(try phone.onlyBlock(), from: 21) { plan in
                    plan.days[27] = []
                }, day: 1)
                try phone.approve(BlockSample.change(try phone.onlyBlock(), from: 27) { plan in
                    plan.days[27] = [BlockSample.long()]
                }, day: 2)
            }),
            ("ended on a Sunday", 21, true, { phone in
                try phone.endBlock(try phone.onlyBlock().id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(20))
            }),
            ("ended on a Saturday", 21, false, { phone in
                try phone.endBlock(try phone.onlyBlock().id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(19))
            }),
            ("a week between", 35, false, { _ in }),
        ]
        for item in cases {
            let folder = try PlanFolder()
            let phone = try folder.open("phone", .phone)
            try phone.approve(BlockSample.draft(BlockSample.plan([2: [BlockSample.bjj()], 6: [BlockSample.long()]])))
            XCTAssertFalse(try phone.facts(day: 1).followsLongRun, "its own long run, \(item.name)")
            try item.change(phone)
            let start = monday.adding(item.start)
            let next = BlockSample.plan([1: [BlockSample.bjj()]], start: start)
            try phone.approve(BlockSample.draft(next), day: item.start)
            XCTAssertEqual(try phone.facts(day: item.start).followsLongRun, item.isFound, item.name)
        }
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
        let workout = try XCTUnwrap(try phone.planLibrary().workouts.first)
        try phone.approve(BlockSample.draft(BlockSample.plan(week(workout.id))))
        // Both tables of v14.
        try phone.turnPlannedRuns(on: true)
        let block = try phone.onlyBlock()
        let run = try phone.addRun(atMs: BlockSample.noon(3), minutes: 20)
        let planID = PlannedRun.planID(versionID: block.versions[0].id, day: monday.adding(3), place: 0)
        XCTAssertTrue(try phone.recordRunPlans([run: planID], while: block))
        let before = try rest(phone)
        for table in ["training_block_session", "planned_run_setting", "health_run_plan"] {
            XCTAssertNotEqual(before[table]?.count ?? 0, 0, table)
        }
        for table in ownTables.reversed() + ["block_review_answer", "block_review_line", "typical_effort"] {
            try phone.rawWrite("DROP TABLE \(table)")
        }
        try phone.rawWrite(
            "DELETE FROM grdb_migrations WHERE identifier IN ('v15-adapting-plan', 'v16-block-review', 'v17-typical-effort')")
        // Back to v14, which the schema confirms.
        let v14 = try DatabaseQueue(path: folder.path("v14"))
        try AppDatabase.migrator.migrate(v14, upTo: "v14-planned-runs")
        XCTAssertEqual(try schema(phone.dbQueue), try schema(v14))
        phone.dbQueue.close()

        let upgraded = try folder.open("phone", .phone)
        XCTAssertEqual(
            try lastMigrations(upgraded.dbQueue, 3), ["v15-adapting-plan", "v16-block-review", "v17-typical-effort"])
        XCTAssertEqual(try rest(upgraded), before)
        for table in ownTables { XCTAssertEqual(try dumpAll(upgraded)[table], [], table) }
        XCTAssertEqual(try upgraded.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0)
        XCTAssertEqual(try upgraded.suggestion(day: 4)?.movedFrom, monday)
    }

    private func schema(_ queue: any StoreAccess) throws -> [String] {
        try queue.read { db -> [String] in
            try String.fetchAll(db, sql: """
                SELECT type || ' ' || name || ' ' || COALESCE(sql, '') FROM sqlite_master ORDER BY type, name
                """)
        }
    }

    func testARestoreKeepsMarksAndAnswers() throws {
        let folder = try PlanFolder()
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        try addBlock(phone.store)
        let run = try phone.store.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try phone.store.readRuns(day: 1)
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
        try phone.store.addRun(run, atMs: BlockSample.noon(-10), minutes: 30)
        try phone.store.readRuns(day: 1)
        XCTAssertEqual(try phone.store.facts(day: 1), before)
        XCTAssertNil(try phone.store.suggestion(day: 1))
    }

    /// A backup has no runs. Until they are read again, one that was done can look open. A read without any run can
    /// also mean that Health gives no access.
    func testAfterARestoreNothingIsSuggestedBeforeRunsAreRead() throws {
        for hasRuns in [true, false] {
            let folder = try PlanFolder()
            let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
            try addBlock(phone.store)
            if !hasRuns {
                try phone.store.approve(BlockSample.change(try phone.store.onlyBlock(), from: 0) { plan in
                    for index in plan.days.indices { plan.days[index].removeAll { session -> Bool in session.runMinutes > 0 } }
                })
            }
            let before = try XCTUnwrap(try phone.store.suggestion(day: 1))
            try phone.restore(try phone.backup())
            func isOffered() throws -> [Bool] {
                let facts = try phone.store.facts(day: 1)
                return [BlockSuggestions.next(facts) != nil, BlockSuggestions.easier(facts) != nil]
            }
            XCTAssertEqual(try isOffered(), [!hasRuns, !hasRuns])
            try phone.store.recordHealthRunsConnected(nowMs: BlockSample.noon(1))
            XCTAssertEqual(try isOffered(), [!hasRuns, !hasRuns], "the first read has not come to its end")
            try phone.store.recordHealthRunImport(nowMs: BlockSample.noon(1))
            XCTAssertEqual(try isOffered(), [!hasRuns, !hasRuns], "not one run is back")
            try phone.store.addRun(atMs: BlockSample.noon(-10), minutes: 30)
            XCTAssertEqual(try isOffered(), [true, true])
            XCTAssertEqual(try phone.store.suggestion(day: 1)?.key, before.key)
        }
    }

    /// Thursday's run was done on Tuesday. A read without it can mean that Health gives no access.
    func testAfterARestoreARunWithAPlanHasToBeBackOrDeleted() throws {
        for end in ["back", "deleted", "deleted before the backup"] {
            let folder = try PlanFolder()
            let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
            try addBlock(phone.store)
            try phone.store.turnPlannedRuns(on: true)
            let block = try phone.store.onlyBlock()
            let atMs = BlockSample.noon(1) - 7_200_000
            let run = try phone.store.addRun(atMs: atMs, minutes: 20)
            let planID = PlannedRun.planID(versionID: block.versions[0].id, day: monday.adding(3), place: 0)
            XCTAssertTrue(try phone.store.recordRunPlans([run: planID], while: block))
            let deletion = HealthRunPage(added: [], deleted: [run], anchor: Data([2]))
            if end == "deleted before the backup" { try phone.store.commitHealthRuns(deletion, nowMs: BlockSample.noon(1)) }

            try phone.restore(try phone.backup())
            try phone.store.readRuns(day: 1)
            XCTAssertNil(try phone.store.suggestion(day: 1), end)
            XCTAssertNil(BlockSuggestions.easier(try phone.store.facts(day: 1)), end)
            try phone.store.addRun(atMs: BlockSample.noon(-10), minutes: 30)
            try phone.store.readRuns(day: 1)
            if end != "deleted before the backup" {
                XCTAssertNil(BlockSuggestions.easier(try phone.store.facts(day: 1)), "another run says nothing, \(end)")
            }
            if end == "back" { try phone.store.addRun(run, atMs: atMs, minutes: 20) }
            if end == "deleted" { try phone.store.commitHealthRuns(deletion, nowMs: BlockSample.noon(1)) }
            XCTAssertNotNil(BlockSuggestions.easier(try phone.store.facts(day: 1)), end)
        }
    }

    /// An earlier build kept the link of a run that was deleted in Health.
    func testABackupLeavesOutTheLinkOfARunThatIsGoneAndKeepsOneThatWaits() throws {
        let folder = try PlanFolder()
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        try addBlock(phone.store)
        try phone.store.turnPlannedRuns(on: true)
        let block = try phone.store.onlyBlock()
        func plan(_ day: Int) -> UUID {
            PlannedRun.planID(versionID: block.versions[0].id, day: monday.adding(day), place: 0)
        }
        let kept = try phone.store.addRun(atMs: BlockSample.noon(3), minutes: 20)
        let gone = try phone.store.addRun(atMs: BlockSample.noon(5), minutes: 40)
        XCTAssertTrue(try phone.store.recordRunPlans([kept: plan(3), gone: plan(5)], while: block))
        try phone.store.rawWrite("DELETE FROM health_run WHERE health_uuid = ?", [gone.uuidString])
        func waiting() throws -> Set<UUID> {
            try phone.store.dbQueue.read { db -> Set<UUID> in try AppDatabase.withheldRunPlans(db) }
        }
        try phone.restore(try phone.backup())
        XCTAssertEqual(try waiting(), [kept])
        try phone.restore(try phone.backup())
        XCTAssertEqual(try waiting(), [kept], "it still has to come back")
    }
}
