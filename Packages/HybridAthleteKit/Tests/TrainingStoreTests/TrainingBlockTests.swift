import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F5-01 host tests for the stored block: approval, versions, the end, and the v11 migration.
final class TrainingBlockTests: XCTestCase {
    private let monday = BlockSample.monday
    private let weekOf3: [Int: [BlockSession]] = [1: [BlockSample.bjj()], 3: [BlockSample.easy()], 5: [BlockSample.long()]]

    private func templates(_ phone: AppDatabase, versionID: UUID = UUID()) throws -> BlockDraft {
        var setup = BlockSetup(startDay: monday)
        setup.gymDays = [0, 2, 3]
        setup.bjjDays = [1]
        return try BlockRules.draft(setup, library: try phone.planLibrary(), blockID: UUID(), versionID: versionID)
    }

    // MARK: B1. Approval

    func testADraftStoresNothingAndApprovalAddsTheBlockAndItsWorkouts() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let before = try dumpAll(phone)
        let draft = try templates(phone)
        XCTAssertEqual(try dumpAll(phone), before, "a draft is a value")

        XCTAssertTrue(try phone.approve(draft))
        let block = try phone.onlyBlock()
        XCTAssertEqual(block.plan, draft.plan)
        XCTAssertEqual(block.versions.map(\.number), [1])
        XCTAssertTrue(block.isActive(on: monday))
        let library = try phone.planLibrary()
        XCTAssertEqual(library.workouts.map(\.details.name), ["Gym A", "Gym B", "Gym C"])
        XCTAssertEqual(library.workouts.map(\.details.id), draft.newWorkouts.map(\.details.id))
        XCTAssertEqual(library.workouts.map(\.details.lines), draft.newWorkouts.map(\.details.lines))
        XCTAssertNotNil(library.exercise("chest-supported-row"))
        XCTAssertNil(library.exercise("back-squat"), "only the exercises the workouts use")
        XCTAssertEqual(library.revision, 1, "the watch gets them as after any edit of the library")
        XCTAssertEqual(try phone.pendingOperations(), [])

        // A normal workout: it can be edited.
        var edited = library.workouts[0].details
        edited.lines.removeLast()
        XCTAssertNoThrow(try phone.saveWorkout(edited, nowMs: 5))
    }

    func testARepeatedApprovalMakesOneVersion() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let draft = try templates(phone)
        XCTAssertTrue(try phone.approve(draft))
        let after = try dumpAll(phone)
        XCTAssertFalse(try phone.approve(draft))
        XCTAssertFalse(try phone.approve(draft, day: 2), "also later")
        XCTAssertEqual(try dumpAll(phone), after)
        var other = draft
        other.plan.name = "Another"
        XCTAssertTrue(isConflict { try phone.approve(other) }, "another plan under the same ID is no repeat")
        XCTAssertEqual(try dumpAll(phone), after)
    }

    func testApprovalIsOneTransaction() throws {
        let folder = try PlanFolder()
        let fault = FaultSwitch(on: true)
        let phone = try folder.failing("phone", .phone, command: "approveBlock", fault: fault)
        let draft = try templates(phone)
        let before = try dumpAll(phone)
        XCTAssertThrowsError(try phone.approve(draft))
        XCTAssertEqual(try dumpAll(phone), before, "no block, no workout, no exercise and no plan for the watch")
        fault.set(false)
        XCTAssertTrue(try phone.approve(draft))
    }

    func testOnlyWorkoutsInUseEnterTheLibraryAndOwnExercisesAreReused() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let bench = try XCTUnwrap(BlockTemplate.exercise("db-bench-press"))
        let own = ExerciseDetails(
            id: "mine", name: bench.name, bodyArea: bench.bodyArea, equipment: bench.equipment,
            loadConvention: bench.loadConvention, loadStepGrams: bench.loadStepGrams)
        try phone.saveExercise(own, nowMs: 5)
        var draft = try templates(phone)
        let optional = draft.newWorkouts[2].details.id
        draft.plan.days = draft.plan.days.map { sessions -> [BlockSession] in
            sessions.filter { session -> Bool in session.workoutID != optional }
        }
        try phone.approve(draft)
        let library = try phone.planLibrary()
        XCTAssertEqual(library.workouts.map(\.details.name), ["Gym A", "Gym B"])
        XCTAssertEqual(library.workouts[0].details.lines.first?.exerciseID, "mine")
        XCTAssertNil(library.exercise("db-bench-press"))
    }

    func testOnlyThePhoneKeepsBlocks() throws {
        let folder = try PlanFolder()
        let watch = try folder.open("watch", .watch)
        XCTAssertNotNil(refusal { try watch.approve(BlockSample.draft(BlockSample.plan(self.weekOf3))) })
        XCTAssertNotNil(refusal { try watch.endBlock(UUID()) })
        XCTAssertEqual(try watch.trainingBlocks().blocks, [])
    }

    func testABlockWithoutGymChangesNothingForTheWatch() throws {
        let folder = try PlanFolder()
        let phone = try folder.phoneWithPlan().store
        let state = try phone.planState()
        try phone.approve(BlockSample.draft(BlockSample.plan(weekOf3)))
        try phone.endBlock(try phone.onlyBlock().id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(1))
        XCTAssertEqual(try phone.planState(), state)
        XCTAssertEqual(try phone.pendingOperations(), [])
    }

    // MARK: B2. An approved version never changes

    func testNoSQLChangesAddsToOrRemovesAnApprovedVersion() throws {
        let folder = try PlanFolder()
        let (phone, workout) = try folder.phoneWithPlan()
        var week = weekOf3
        week[0] = [BlockSample.gym(workout.id)]
        try phone.approve(BlockSample.draft(BlockSample.plan(week)))
        let block = try phone.onlyBlock()
        let version = block.versions[0].id.uuidString
        let before = try dumpAll(phone)
        let tables: [String] = [
            "training_block", "training_block_version", "training_block_gym_limit", "training_block_week",
            "training_block_session",
        ]
        for table in tables {
            XCTAssertThrowsError(try phone.rawWrite("DELETE FROM \(table)"), table)
            XCTAssertThrowsError(try phone.rawWrite("INSERT OR REPLACE INTO \(table) SELECT * FROM \(table) LIMIT 1"), table)
        }
        let statements: [String] = [
            "UPDATE training_block SET weeks = 6",
            "UPDATE training_block_version SET name = 'x'",
            "UPDATE training_block_gym_limit SET minutes = 90",
            "UPDATE training_block_week SET effort_low = 0",
            "UPDATE training_block_session SET is_core = 0",
            "INSERT INTO training_block_session (version_id, day, position, kind, is_core, minutes) "
                + "VALUES ('\(version)', \(monday.number + 2), 1, 'easyRun', 1, 20)",
            "INSERT OR REPLACE INTO training_block_session (rowid, version_id, day, position, kind, is_core, minutes) "
                + "VALUES (1, 'new', \(monday.number), 1, 'easyRun', 1, 20)",
            "INSERT INTO training_block_session (version_id, day, position, kind, is_core, minutes) "
                + "VALUES ('no version', \(monday.number), 1, 'easyRun', 1, 20)",
            "INSERT INTO training_block (block_id, start_day, weeks) VALUES ('other', \(monday.number + 21), 4)",
            "INSERT INTO training_block_version (version_id, block_id, number, effective_day, name, approved_at_ms) "
                + "VALUES ('empty', '\(block.id.uuidString)', 2, \(monday.number), 'x', 1)",
            "DELETE FROM library_workout",
        ]
        for statement in statements { XCTAssertThrowsError(try phone.rawWrite(statement), statement) }
        XCTAssertEqual(try dumpAll(phone), before)

        try phone.endBlock(block.id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(3))
        for statement in [
            "DELETE FROM training_block_end", "UPDATE training_block_end SET last_day = 0",
            "INSERT OR REPLACE INTO training_block_end (block_id, last_day, ended_at_ms) VALUES ('\(block.id.uuidString)', 0, 0)",
        ] { XCTAssertThrowsError(try phone.rawWrite(statement), statement) }
    }

    // MARK: B4. The store checks the limits and the dates

    func testTheStoreRefusesEveryBrokenLimitAndStoresNothing() throws {
        let folder = try PlanFolder()
        let (phone, saved) = try folder.phoneWithPlan()
        var workout = saved
        workout.lines[0].workingSets = 8
        try phone.saveWorkout(workout, nowMs: 12)
        let before = try dumpAll(phone)
        var drafts: [(BlockPlan, BlockProblem)] = []
        var week = weekOf3
        for day in 0..<7 where (week[day] ?? []).isEmpty { week[day] = [BlockSample.bjj()] }
        drafts.append((BlockSample.plan(week), .noFreeDay(week: 1)))
        week = weekOf3
        week[1] = [BlockSample.bjj(), BlockSample.bjj(), BlockSample.bjj()]
        drafts.append((BlockSample.plan(week), .tooManySessions(monday.adding(1))))
        week = weekOf3
        week[4] = [BlockSample.long(20)]
        drafts.append((BlockSample.plan(week), .longRunAfterLongRun(monday.adding(5))))
        week = weekOf3
        week[5] = [BlockSample.long(80)]
        drafts.append((BlockSample.plan(week), .tooMuchRunning(week: 1, minutes: 100, ceiling: 90)))
        week = weekOf3
        week[0] = [BlockSample.gym(workout.id)]
        var short = BlockSample.plan(week)
        short.gymLimits[0] = 30
        let minutes = GymEstimate.minutes(workout.lines)
        XCTAssertGreaterThan(minutes, 30)
        drafts.append((short, .gymTooLong(monday, minutes: minutes, limit: 30)))
        week[0] = [BlockSample.gym(UUID())]
        drafts.append((BlockSample.plan(week), .unknownWorkout(monday)))
        for (plan, problem) in drafts {
            XCTAssertEqual(blockProblem { try phone.approve(BlockSample.draft(plan)) }, problem)
        }
        var unnamed = BlockSample.plan(weekOf3)
        unnamed.name = "  "
        XCTAssertEqual(refusal { try phone.approve(BlockSample.draft(unnamed)) }, "Give it a name.")
        var talkative = BlockSample.plan(weekOf3)
        talkative.goal = String(repeating: "x", count: 201)
        XCTAssertEqual(refusal { try phone.approve(BlockSample.draft(talkative)) }, "Use a shorter goal.")
        XCTAssertEqual(try dumpAll(phone), before)
    }

    func testALimitIsCheckedAgainstTheLibraryAtApproval() throws {
        let folder = try PlanFolder()
        let (phone, workout) = try folder.phoneWithPlan()
        let draft = BlockSample.draft(BlockSample.plan([0: [BlockSample.gym(workout.id)]]))
        var longer = workout
        longer.lines[0].workingSets = 20
        try phone.saveWorkout(longer, nowMs: 12)
        guard case .gymTooLong? = blockProblem({ try phone.approve(draft) }) else {
            return XCTFail("the workout grew after the draft")
        }
        XCTAssertEqual(try phone.trainingBlocks().blocks, [])
    }

    func testABlockStartsTodayAtTheEarliestAndOneIsActive() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(
            blockProblem { try phone.approve(BlockSample.draft(BlockSample.plan(self.weekOf3)), day: 1) }, .notFromToday)
        let later = BlockSample.plan(weekOf3, start: monday.adding(7))
        try phone.approve(BlockSample.draft(later))
        let block = try phone.onlyBlock()
        XCTAssertTrue(block.isActive(on: monday), "also before its first day")
        XCTAssertEqual(
            blockProblem { try phone.approve(BlockSample.draft(BlockSample.plan(self.weekOf3))) }, .anotherBlockIsActive)
        // After its last day the next one can follow.
        XCTAssertTrue(block.isActive(on: monday.adding(34)))
        XCTAssertFalse(block.isActive(on: monday.adding(35)))
        let next = BlockSample.draft(BlockSample.plan(weekOf3, start: monday.adding(35)))
        XCTAssertEqual(blockProblem { try phone.approve(next, day: 34) }, .anotherBlockIsActive)
        XCTAssertTrue(try phone.approve(next, day: 35))
        XCTAssertEqual(try phone.trainingBlocks().blocks.count, 2)
        XCTAssertEqual(try phone.trainingBlocks().active(on: monday.adding(35))?.id, next.blockID)
    }

    // MARK: B5 and B6. Versions

    func testAChangeMakesTheNextVersionAndEarlierDaysKeepTheirs() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan(weekOf3)))
        let first = try phone.onlyBlock()
        // From Thursday of week 2.
        let change = BlockSample.change(first, from: 10) { plan -> Void in
            plan.name = "New name"
            plan.days[10] = [BlockSample.easy(30)]
            plan.days[15] = []
            plan.efforts[1] = BlockEffort(4, 4)
        }
        XCTAssertTrue(try phone.approve(change, day: 9))
        let second = try phone.onlyBlock()
        XCTAssertEqual(second.versions.map(\.number), [1, 2])
        XCTAssertEqual(second.versions[0], first.versions[0])
        XCTAssertEqual(second.plan, change.plan)
        XCTAssertEqual(second.versions[1].days.count, 18)
        XCTAssertEqual(second.versions[1].efforts.count, 3)

        for (edit, day) in [(3, 10), (0, 7)] {
            let past = BlockSample.change(second, from: day) { plan -> Void in plan.days[edit] = [BlockSample.bjj()] }
            XCTAssertEqual(blockProblem { try phone.approve(past, day: 7) }, .changesEarlierDays)
        }
        let pastEffort = BlockSample.change(second, from: 10) { plan -> Void in plan.efforts[0] = BlockEffort(0, 0) }
        XCTAssertEqual(blockProblem { try phone.approve(pastEffort, day: 9) }, .changesEarlierDays)
        let yesterday = BlockSample.change(second, from: 9) { plan -> Void in plan.days[20] = [BlockSample.bjj()] }
        XCTAssertEqual(blockProblem { try phone.approve(yesterday, day: 10) }, .notFromToday)
        XCTAssertEqual(try phone.onlyBlock(), second)
    }

    func testADraftFromAnOlderVersionIsRefused() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan(weekOf3)))
        let first = try phone.onlyBlock()
        let one = BlockSample.change(first, from: 7) { plan -> Void in plan.days[7] = [BlockSample.bjj()] }
        let other = BlockSample.change(first, from: 7) { plan -> Void in plan.days[9] = [BlockSample.bjj()] }
        XCTAssertTrue(try phone.approve(one, day: 2))
        let after = try dumpAll(phone)
        XCTAssertTrue(isConflict { try phone.approve(other, day: 2) })
        XCTAssertFalse(try phone.approve(one, day: 3), "the approved one again is no conflict")
        XCTAssertEqual(try dumpAll(phone), after)
    }

    func testAnEarlierDateReplacesAChangeThatHadNotBegun() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        try phone.approve(BlockSample.draft(BlockSample.plan(weekOf3)))
        let first = try phone.onlyBlock()
        try phone.approve(BlockSample.change(first, from: 14) { plan -> Void in plan.days[14] = [BlockSample.bjj()] })
        let second = try phone.onlyBlock()
        let third = BlockSample.change(second, from: 2) { plan -> Void in plan.days[2] = [BlockSample.easy()] }
        XCTAssertEqual(blockProblem { try phone.approve(third, day: 2) }, nil)
        let block = try phone.onlyBlock()
        XCTAssertEqual(block.plan.days[2], [BlockSample.easy()])
        XCTAssertEqual(block.plan.days[14], [BlockSample.bjj()], "what was planned for later stays in the newer version")
    }

    // MARK: The end

    func testEndingEarlyKeepsEverythingAndLetsTheNextBlockFollow() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let draft = BlockSample.draft(BlockSample.plan(weekOf3))
        try phone.approve(draft)
        let before = try phone.onlyBlock()
        XCTAssertTrue(try phone.endBlock(draft.blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(9)))
        XCTAssertFalse(try phone.endBlock(draft.blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(11)))
        let ended = try phone.onlyBlock()
        XCTAssertEqual(ended.versions, before.versions)
        XCTAssertEqual(ended.end?.lastDay, monday.adding(9))
        XCTAssertFalse(ended.isActive(on: monday.adding(9)))
        let change = BlockSample.change(ended, from: 14) { plan -> Void in plan.days[14] = [BlockSample.bjj()] }
        XCTAssertTrue(isConflict { try phone.approve(change, day: 9) })

        let read = try phone.trainingBlocks()
        XCTAssertNil(read.active(on: monday.adding(9)))
        XCTAssertEqual(read.startChoices(today: monday.adding(9), count: 2), [monday.adding(14), monday.adding(21)])
        XCTAssertEqual(read.startChoices(today: monday.adding(14), count: 1), [monday.adding(14)], "a Monday is today")
        let next = BlockSample.draft(BlockSample.plan(weekOf3, start: monday.adding(14)))
        XCTAssertTrue(try phone.approve(next, day: 9))
        // The end of one block is not replaced by that of another, by its rowid.
        XCTAssertThrowsError(try phone.rawWrite(
            "INSERT OR REPLACE INTO training_block_end (rowid, block_id, last_day, ended_at_ms) "
                + "VALUES (1, '\(next.blockID.uuidString)', \(monday.number + 14), 1)"))
        let ends = try phone.trainingBlocks().blocks.map { block -> TrainingDay? in block.end?.lastDay }
        XCTAssertEqual(ends, [monday.adding(9), nil])
    }

    func testABlockEndedOnAMondayIsNotOverlapped() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let draft = BlockSample.draft(BlockSample.plan(weekOf3))
        try phone.approve(draft)
        try phone.endBlock(draft.blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(0))
        XCTAssertEqual(
            blockProblem { try phone.approve(BlockSample.draft(BlockSample.plan(self.weekOf3))) }, .overlapsEndedBlock)
        XCTAssertEqual(try phone.trainingBlocks().startChoices(today: monday, count: 1), [monday.adding(7)])
    }

    // MARK: B9. The library stays free

    func testAWorkoutOfABlockCanBeEditedAndArchived() throws {
        let folder = try PlanFolder()
        let (phone, workout) = try folder.phoneWithPlan()
        try phone.approve(BlockSample.draft(BlockSample.plan([0: [BlockSample.gym(workout.id)]])))
        let block = try phone.onlyBlock()
        XCTAssertNotNil(try phone.trainingBlocks().startable[workout.id])
        var renamed = workout
        renamed.name = "Renamed"
        try phone.saveWorkout(renamed, nowMs: 12)
        try phone.setWorkoutArchived(workout.id, true, nowMs: 13)
        XCTAssertEqual(try phone.onlyBlock(), block)
        XCTAssertNil(try phone.trainingBlocks().startable[workout.id])
        // Another change still works with the archived workout in place.
        let change = BlockSample.change(block, from: 1) { plan -> Void in plan.days[1] = [BlockSample.bjj()] }
        XCTAssertTrue(try phone.approve(change, day: 1))
    }

    // MARK: B10. The v11 migration

    /// A phone at v10 with a library, a finished workout, a run and a BJJ session: every row stays as it was.
    func testTheV11MigrationChangesNoRow() throws {
        let folder = try PlanFolder()
        let (source, _) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        try deliverPlan(source, watch)
        let started = try startNext(watch)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(8), nowMs: 110)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 200)
        try syncOperations(watch, source)
        try source.logBJJSession(UUID(), BJJEntry(
            startedAtMs: BlockSample.mondayMs, style: .gi, classMinutes: 45, sparringMinutes: 30, effort: 6),
            nowMs: BlockSample.noon(0))
        try source.rateWorkout(started.workoutID, effort: 7, nowMs: 300)
        var expected = try dumpAll(source)
        for table in expected.keys where table.hasPrefix("training_block") {
            XCTAssertEqual(expected.removeValue(forKey: table), [], table)
        }

        let queue = try DatabaseQueue(path: folder.path("old"))
        try AppDatabase.migrator.migrate(queue, upTo: "v10-session-effort")
        try copyRows(from: folder.path("phone"), tables: expected.keys.sorted(), into: queue)
        try queue.close()
        let migrated = try folder.open("old", .phone)
        XCTAssertEqual(try lastMigrations(migrated.dbQueue, 2), ["v10-session-effort", "v11-training-block"])
        var after = try dumpAll(migrated)
        for table in after.keys where table.hasPrefix("training_block") { after.removeValue(forKey: table) }
        XCTAssertEqual(after, expected)
        XCTAssertEqual(migrated.identity, source.identity)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0)
        XCTAssertTrue(try migrated.approve(BlockSample.draft(BlockSample.plan(weekOf3))))
    }

    /// v6 rebuilds two tables. On a store that already has v11 and a block, it must not fail or touch the block.
    func testV6CanRunAfterV11() throws {
        let folder = try PlanFolder()
        let queue = try DatabaseQueue(path: folder.path("phone"))
        try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
        try upgradeToBuild11(queue, effort: true)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v11-training-block") { db in try AppDatabase.createTrainingBlockSchema(db) }
        try migrator.migrate(queue)
        let draft = BlockSample.draft(BlockSample.plan(weekOf3))
        try queue.write { db -> Void in
            try BlockRecords.insert(db, draft, words: (name: "Block", goal: "Feel good"), nowMs: 1)
        }
        try queue.close()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(try lastMigrations(phone.dbQueue, 2), ["v11-training-block", "v6-session-figures"])
        XCTAssertEqual(try phone.onlyBlock().plan, draft.plan)
        XCTAssertThrowsError(try phone.rawWrite("DELETE FROM training_block_session"))
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0)
    }

    private func copyRows(from source: String, tables: [String], into queue: DatabaseQueue) throws {
        try queue.writeWithoutTransaction { db -> Void in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [source])
            try db.inTransaction {
                for table in tables {
                    try db.execute(sql: "DELETE FROM main.\"\(table)\"")
                    try db.execute(sql: "INSERT INTO main.\"\(table)\" SELECT * FROM source.\"\(table)\" ORDER BY rowid")
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
    }
}
