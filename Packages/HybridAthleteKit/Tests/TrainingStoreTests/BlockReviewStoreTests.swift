import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F5-05: the review's read from a real store, and the owner's answers. The days count from the first Monday.
final class BlockReviewStoreTests: XCTestCase {
    private let monday = BlockSample.monday
    private let minute: Int64 = 60_000
    private var folder: PlanFolder!

    override func setUpWithError() throws { folder = try PlanFolder() }
    override func tearDownWithError() throws { folder = nil }

    // MARK: Helpers

    /// Four weeks with BJJ on Tuesday, approved on its first day.
    private func addBlock(_ phone: AppDatabase, from day: Int = 0) throws -> UUID {
        let plan = BlockSample.plan([1: [BlockSample.bjj()]], start: monday.adding(day))
        let draft = BlockSample.draft(plan)
        try phone.approve(draft, day: day)
        return draft.blockID
    }

    @discardableResult
    private func answer(_ phone: AppDatabase, _ blockID: UUID, _ answer: ReviewAnswer, day: Int) throws -> Bool {
        try phone.answerReview(blockID, answer, timeZone: BlockSample.utc, nowMs: BlockSample.noon(day))
    }

    @discardableResult
    private func addLine(_ phone: AppDatabase, _ blockID: UUID, _ words: String, day: Int) throws -> Bool {
        try phone.addTryNext(
            TryNextDraft(sport: .bjj, words: words, measure: .coreSessions), after: blockID, timeZone: BlockSample.utc,
            nowMs: BlockSample.noon(day))
    }

    private func problem(_ command: () throws -> Void) -> ReviewProblem? {
        do {
            try command()
            return nil
        } catch {
            return error as? ReviewProblem
        }
    }

    private func words(_ lines: [TryNextLine]) -> [String] { lines.map { line -> String in line.draft.words } }

    private func review(_ phone: AppDatabase, _ blockID: UUID, day: Int = 28) throws -> BlockReview {
        let read = try phone.blockReview(blockID)
        return try XCTUnwrap(read.review(today: monday.adding(day), timeZone: BlockSample.utc))
    }

    /// Starts the plan's workout at noon, logs, and finishes an hour later.
    private func train(
        _ watch: AppDatabase, _ phone: AppDatabase, day: Int, _ log: (StartedWorkout) throws -> Void
    ) throws -> UUID {
        let next = try XCTUnwrap(try watch.watchPlan()?.next)
        let atMs = BlockSample.noon(day)
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: next.plannedSessionID, nowMs: atMs)
        try log(started)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: atMs + 60 * minute)
        try syncOperations(watch, phone)
        return started.workoutID
    }

    private func sample(_ id: UUID, day: Int, minutes: Int64, from bundle: String = "com.example.one") -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: bundle, sourceBundle: bundle, device: nil,
            startedAtMs: BlockSample.noon(day), endedAtMs: BlockSample.noon(day) + minutes * minute,
            durationSeconds: Double(minutes * 60), distanceMeters: 5_000, averageHeartRate: nil,
            activeEnergyKilocalories: nil, isIndoor: nil)
    }

    private func importRuns(_ phone: AppDatabase, _ added: [HealthRunSample], deleted: [UUID] = []) throws {
        let nowMs = BlockSample.noon(27)
        try phone.commitHealthRuns(HealthRunPage(added: added, deleted: deleted, anchor: Data([1])), nowMs: nowMs)
        try phone.recordHealthRunImport(nowMs: nowMs)
    }

    // MARK: R1, figures

    /// What the review shows, in one line per part. Also compares it with a copy of the store opened afresh.
    private func figures(_ phone: AppDatabase, _ blockID: UUID) throws -> [String] {
        let found = try review(phone, blockID)
        let copy = folder.url.appendingPathComponent("\(UUID().uuidString).sqlite")
        try AppDatabase.copy(phone.dbQueue, to: copy)
        let fresh = try AppDatabase(path: copy.path, role: .phone, nowMs: 1)
        XCTAssertEqual(try review(fresh, blockID), found, "worked out from nothing")
        let sports = found.sports.map { sport -> String in
            "\(sport.sport.rawValue) \(sport.coreDone)/\(sport.corePlanned)+\(sport.extra)"
        }
        let lifts = found.lifts.map { lift -> String in
            let sets = [lift.first, lift.last].map { set -> String in "\(set.weightGrams / 1_000)x\(set.reps)" }
            return "\(lift.id.exerciseKey) \(sets[0]) \(sets[1]) \(lift.change)"
        }
        let week = try XCTUnwrap(found.weeks.first).training
        return [
            sports.joined(separator: ", "), lifts.joined(separator: ", "),
            "\(week.totals(.running).minutes ?? -1) min, load \(week.total.load ?? -1)",
        ]
    }

    func testEveryFigureFollowsTheStoredRecords() throws {
        let (phone, workout) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        try deliverPlan(phone, watch)
        let draft = BlockSample.draft(BlockSample.plan([
            0: [BlockSample.gym(workout.id)], 2: [BlockSample.bjj()], 4: [BlockSample.easy()],
        ]))
        try phone.approve(draft)
        let blockID = draft.blockID

        var last: SetRecord?
        let firstID = try train(watch, phone, day: 0) { started in
            _ = try watch.confirmSet(
                token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(8, rir: 3),
                nowMs: BlockSample.noon(0) + self.minute)
        }
        _ = try train(watch, phone, day: 7) { started in
            last = try watch.confirmSet(
                token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID,
                values: lift(8, rir: 2, weight: 30_000), nowMs: BlockSample.noon(7) + self.minute)
        }
        try phone.rateWorkout(firstID, effort: 5, nowMs: BlockSample.noon(1))
        let bjj = UUID()
        let entry = BJJEntry(
            startedAtMs: BlockSample.noon(2), style: .gi, classMinutes: 60, sparringMinutes: 30, effort: 6)
        try phone.logBJJSession(bjj, entry, nowMs: BlockSample.noon(3))
        let run = UUID()
        try importRuns(phone, [sample(run, day: 4, minutes: 30)])
        // 60 × 5 and 90 × 6; the run is not rated.
        XCTAssertEqual(try figures(phone, blockID), [
            "gym 2/4+0, running 1/4+0, bjj 1/4+0", "press 28x8 30x8 up", "30 min, load 840",
        ])

        // A correction, and a removed set: without a set the workout is none.
        let set = try XCTUnwrap(last)
        let corrected = try watch.correctSet(
            token: UUID(), attemptID: set.attemptID, expectedRevision: set.revision, values: lift(8, weight: 26_000),
            nowMs: BlockSample.noon(8))
        try syncOperations(watch, phone)
        XCTAssertEqual(try figures(phone, blockID)[1], "press 28x8 26x8 down")
        _ = try watch.voidSet(
            token: UUID(), attemptID: set.attemptID, expectedRevision: corrected.revision, nowMs: BlockSample.noon(8))
        try syncOperations(watch, phone)
        XCTAssertEqual(try figures(phone, blockID), [
            "gym 1/4+0, running 1/4+0, bjj 1/4+0", "", "30 min, load 840",
        ])

        // An edit and a delete.
        let easier = BJJEntry(
            startedAtMs: BlockSample.noon(2), style: .gi, classMinutes: 60, sparringMinutes: 30, effort: 4)
        try phone.editBJJSession(bjj, from: 1, to: easier, nowMs: BlockSample.noon(9))
        XCTAssertEqual(try figures(phone, blockID)[2], "30 min, load 660")
        try phone.deleteBJJSession(bjj, from: 2, nowMs: BlockSample.noon(9))
        XCTAssertEqual(try figures(phone, blockID), [
            "gym 1/4+0, running 1/4+0, bjj 0/4+0", "", "30 min, load 300",
        ])

        // Imports: a run in the place of another, then a second recording of it.
        let later = UUID()
        try importRuns(phone, [sample(later, day: 5, minutes: 40)], deleted: [run])
        XCTAssertEqual(try figures(phone, blockID), [
            "gym 1/4+0, running 1/4+0, bjj 0/4+0", "", "40 min, load 300",
        ])
        let again = UUID()
        try importRuns(phone, [sample(again, day: 5, minutes: 40, from: "com.example.two")])
        XCTAssertEqual(try figures(phone, blockID)[2], "40 min, load 300", "one run")
        try phone.settleRunPair(RunPair(later, again), as: .separate, nowMs: BlockSample.noon(9))
        XCTAssertEqual(try figures(phone, blockID), [
            "gym 1/4+0, running 1/4+1, bjj 0/4+0", "", "80 min, load 300",
        ])
    }

    // MARK: R5, what never enters

    func testAWarmUpARemovedSetAndASwappedExerciseNeverEnterAHistory() throws {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        // The watch sends a swap only to a phone that takes one.
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 12)
        let blockID = try addBlock(phone)

        /// The bench press has one warm-up slot, then three working slots.
        func workout(_ day: Int, _ log: (StartedWorkout, Int64) throws -> Void) throws {
            let atMs = BlockSample.noon(day)
            let started = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: atMs)
            try log(started, atMs + minute)
            _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: atMs + 60 * minute)
            try syncOperations(watch, phone)
        }
        func confirm(_ slotID: UUID, _ kilograms: Int64, _ reps: Int64, _ atMs: Int64) throws -> SetRecord {
            try watch.confirmSet(
                token: UUID(), occurrenceID: slotID, values: lift(reps, weight: kilograms * 1_000), nowMs: atMs)
        }
        func swapped(_ started: StartedWorkout, _ kilograms: Int64, _ atMs: Int64) throws {
            let shown = started.exercises[0].performedExerciseID
            let swap = try watch.changeWorkout(
                token: UUID(), workoutID: started.workoutID,
                .swap(exerciseID: shown, option: RestoreMergeTests.machine), shownExerciseID: shown, nowMs: atMs)
            let newID = try XCTUnwrap(swap.currentExerciseID)
            let state = try watch.workoutState(workoutID: started.workoutID)
            let new = try XCTUnwrap(state.exercises.first { item -> Bool in item.performedExerciseID == newID })
            let slot = try XCTUnwrap(new.slots.first { slot -> Bool in slot.kind == .working })
            _ = try confirm(slot.occurrenceID, kilograms, 10, atMs)
        }
        try workout(0) { started, atMs in
            _ = try confirm(started.exercises[0].slots[1].occurrenceID, 28, 8, atMs)
        }
        try workout(7) { started, atMs in
            let slots = started.exercises[0].slots
            _ = try confirm(slots[0].occurrenceID, 60, 10, atMs)
            let removed = try confirm(slots[1].occurrenceID, 40, 8, atMs)
            _ = try watch.voidSet(
                token: UUID(), attemptID: removed.attemptID, expectedRevision: removed.revision, nowMs: atMs)
            _ = try confirm(slots[1].occurrenceID, 29, 8, atMs)
        }
        try workout(14) { started, atMs in try swapped(started, 80, atMs) }

        let bench = LiftID(
            exerciseKey: "db-bench-press", equipmentKey: "two-dumbbells", loadConvention: .perDumbbell, implementCount: 2)
        let three = try review(phone, blockID).lifts
        XCTAssertEqual(three.map { lift -> LiftID in lift.id }, [bench], "the machine was used once")
        XCTAssertEqual(three.first?.workouts, 2)
        XCTAssertEqual(
            three.first?.first, ReviewSet(weightGrams: 28_000, reps: 8, rir: 2, isInLighterWeek: false))
        XCTAssertEqual(
            three.first?.last, ReviewSet(weightGrams: 29_000, reps: 8, rir: 2, isInLighterWeek: false))

        // A second time: a history of its own, under its own name.
        try workout(21) { started, atMs in try swapped(started, 75, atMs) }
        let four = try review(phone, blockID).lifts
        XCTAssertEqual(
            four.map { lift -> String in "\(lift.id.exerciseKey) \(lift.workouts) \(lift.change)" },
            ["machine-press 2 down", "db-bench-press 2 up"])
        XCTAssertEqual(four.first?.name, "Machine press")
    }

    // MARK: R2 and R7, answers

    func testAReviewStoresOnlyItsAnswers() throws {
        let (phone, _) = try folder.phoneWithPlan()
        let blockID = try addBlock(phone)
        try importRuns(phone, [sample(UUID(), day: 4, minutes: 30)])
        try phone.logBJJSession(UUID(), BJJEntry(
            startedAtMs: BlockSample.noon(1), style: .gi, classMinutes: 60, sparringMinutes: 0, effort: 5),
            nowMs: BlockSample.noon(1))
        let before = try dumpAll(phone)
        _ = try phone.reviewBlocks()
        _ = try phone.blockReviewAnswers()
        _ = try review(phone, blockID)
        XCTAssertEqual(try dumpAll(phone), before, "nothing before a tap")

        XCTAssertTrue(try addLine(phone, blockID, "One", day: 28))
        let line = try XCTUnwrap(try phone.blockReviewAnswers().lines.first)
        for given in [ReviewAnswer.goal(.partly), .isClosed(true), .isClosed(false), .removed(line.id)] {
            XCTAssertTrue(try answer(phone, blockID, given, day: 28))
        }
        var after = try dumpAll(phone)
        XCTAssertEqual(after.removeValue(forKey: "block_review_line")?.count, 1)
        XCTAssertEqual(after.removeValue(forKey: "block_review_answer")?.count, 4)
        var others = before
        others.removeValue(forKey: "block_review_line")
        others.removeValue(forKey: "block_review_answer")
        XCTAssertEqual(after, others)
    }

    func testARepeatedTapStoresOneAnswerAndTheNewestStands() throws {
        let phone = try folder.open("phone", .phone)
        let blockID = try addBlock(phone)
        func count(_ table: String) throws -> Int { try phone.rawCount("SELECT COUNT(*) FROM \(table)") }
        for goal in [GoalAnswer.yes, .no, .yes] {
            XCTAssertTrue(try answer(phone, blockID, .goal(goal), day: 28))
            XCTAssertFalse(try answer(phone, blockID, .goal(goal), day: 28))
            XCTAssertEqual(try phone.blockReviewAnswers().goal(blockID), goal)
        }
        XCTAssertEqual(try count("block_review_answer"), 3, "every answer is kept")
        XCTAssertFalse(try answer(phone, blockID, .isClosed(false), day: 28), "it is open")
        XCTAssertTrue(try answer(phone, blockID, .isClosed(true), day: 28))
        XCTAssertFalse(try answer(phone, blockID, .isClosed(true), day: 29))
        XCTAssertEqual(try count("block_review_answer"), 4)

        XCTAssertTrue(try addLine(phone, blockID, "  One ", day: 28))
        XCTAssertFalse(try addLine(phone, blockID, "One", day: 28))
        let line = try XCTUnwrap(try phone.blockReviewAnswers().added(in: blockID).first)
        XCTAssertEqual(line.draft.words, "One")
        XCTAssertTrue(try answer(phone, blockID, .removed(line.id), day: 28))
        XCTAssertFalse(try answer(phone, blockID, .removed(line.id), day: 28))
        XCTAssertEqual(try phone.blockReviewAnswers().added(in: blockID), [])
        XCTAssertTrue(try addLine(phone, blockID, "One", day: 28), "a new line")
        XCTAssertEqual(try count("block_review_line"), 2)
        XCTAssertEqual(try words(phone.blockReviewAnswers().added(in: blockID)), ["One"])
    }

    func testARefusedOrFailedAnswerStoresNothing() throws {
        let fault = FaultSwitch(on: false)
        let phone = try folder.failing("phone", .phone, command: "answerReview", fault: fault)
        let blockID = try addBlock(phone)
        let before = try dumpAll(phone)
        XCTAssertEqual(problem { try self.answer(phone, blockID, .goal(.yes), day: 27) }, .notOver)
        XCTAssertEqual(problem { try self.addLine(phone, blockID, "One", day: 27) }, .notOver)
        XCTAssertEqual(problem { try self.answer(phone, UUID(), .goal(.yes), day: 28) }, .notOver)
        XCTAssertEqual(problem { try self.answer(phone, blockID, .removed(UUID()), day: 28) }, .unknownLine)
        XCTAssertEqual(problem { try self.answer(phone, blockID, .followUp(UUID(), .keep), day: 28) }, .unknownLine)
        XCTAssertEqual(problem { try self.addLine(phone, blockID, " \n", day: 28) }, .noWords)
        XCTAssertEqual(
            problem { try self.addLine(phone, blockID, String(repeating: "x", count: 61), day: 28) }, .tooManyWords)
        fault.set(true)
        XCTAssertThrowsError(try answer(phone, blockID, .goal(.yes), day: 28))
        XCTAssertEqual(try dumpAll(phone), before)
        fault.set(false)
        XCTAssertTrue(try answer(phone, blockID, .goal(.yes), day: 28))
        XCTAssertTrue(try addLine(phone, blockID, String(repeating: "x", count: 60), day: 28))
        let watch = try folder.open("watch", .watch)
        XCTAssertThrowsError(try answer(watch, blockID, .goal(.yes), day: 28))
    }

    func testStoredAnswersCannotBeChangedOrTakenAway() throws {
        let phone = try folder.open("phone", .phone)
        let blockID = try addBlock(phone)
        try addLine(phone, blockID, "One", day: 28)
        try answer(phone, blockID, .goal(.yes), day: 28)
        for table in ["block_review_line", "block_review_answer"] {
            XCTAssertThrowsError(try phone.rawWrite("UPDATE \(table) SET block_id = block_id"), table)
            XCTAssertThrowsError(try phone.rawWrite("DELETE FROM \(table)"), table)
            XCTAssertThrowsError(try phone.rawWrite("INSERT OR REPLACE INTO \(table) SELECT * FROM \(table)"), table)
        }
        XCTAssertEqual(try phone.blockReviewAnswers().goal(blockID), .yes)
    }

    func testEveryMeasureComesBackAsItWasStored() throws {
        let phone = try folder.open("phone", .phone)
        let lift = LiftID(
            exerciseKey: "squat", equipmentKey: "barbell", loadConvention: .barTotal, implementCount: 1)
        let drafts = [
            TryNextDraft(sport: .gym, words: "Hold", measure: .bestSet(lift), exerciseName: "Squat"),
            TryNextDraft(sport: .gym, words: "Hold", measure: .bestSet(lift)),
            TryNextDraft(sport: .running, words: "Same", measure: .weeklyRunMinutes),
            TryNextDraft(sport: .running, words: "Same", measure: .longestRun),
            TryNextDraft(sport: .bjj, words: "Same", measure: .coreSessions),
        ]
        for (index, draft) in drafts.enumerated() {
            let blockID = try addBlock(phone, from: 28 * index)
            let over = BlockSample.noon(28 * index + 28)
            XCTAssertTrue(try phone.addTryNext(draft, after: blockID, timeZone: BlockSample.utc, nowMs: over))
            XCTAssertEqual(try phone.blockReviewAnswers().added(in: blockID).map { line -> TryNextDraft in line.draft }, [draft])
        }
    }

    // MARK: Which block, and what to try

    func testTheReviewIsOpenUntilItIsClosedOrAnotherBlockIsApproved() throws {
        let phone = try folder.open("phone", .phone)
        func shown(_ day: Int) throws -> [UUID?] {
            let blocks = try phone.reviewBlocks()
            let today = monday.adding(day)
            return [blocks.toReview(on: today)?.id, blocks.soFar(on: today)?.id]
        }
        func past(_ day: Int) throws -> [UUID] {
            try phone.reviewBlocks().past(on: monday.adding(day)).map { block -> UUID in block.id }
        }
        let first = try addBlock(phone)
        XCTAssertEqual(try shown(6), [nil, nil])
        XCTAssertEqual(try shown(7), [nil, first])
        XCTAssertEqual(try shown(27), [nil, first])
        XCTAssertEqual(try shown(28), [first, nil])
        XCTAssertEqual(try past(27), [])
        XCTAssertEqual(try past(28), [first])

        try answer(phone, first, .isClosed(true), day: 28)
        XCTAssertEqual(try shown(28), [nil, nil])
        XCTAssertEqual(try past(28), [first], "its review can still be opened")
        try answer(phone, first, .isClosed(false), day: 28)
        XCTAssertEqual(try shown(28), [first, nil])

        // A block that is approved and ended before its first day is none.
        let never = BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()]], start: monday.adding(35)))
        try phone.approve(never, day: 29)
        XCTAssertEqual(try shown(29), [nil, nil])
        try phone.endBlock(never.blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(30))
        XCTAssertEqual(try shown(30), [first, nil])
        XCTAssertEqual(try past(40), [first])
        XCTAssertEqual(problem { try self.answer(phone, never.blockID, .goal(.yes), day: 40) }, .notOver)

        // Ended early: at once, and from then on the newest.
        let second = try addBlock(phone, from: 35)
        try phone.endBlock(second, timeZone: BlockSample.utc, nowMs: BlockSample.noon(38))
        XCTAssertEqual(try shown(38), [second, nil])
        XCTAssertEqual(try past(38), [second, first])
        XCTAssertEqual(try phone.reviewBlocks().before(second)?.id, first)
    }

    func testWhatWasToBeTriedComesBackInTheNextReview() throws {
        let phone = try folder.open("phone", .phone)
        let first = try addBlock(phone)
        for name in ["One", "Two", "Three"] { XCTAssertTrue(try addLine(phone, first, name, day: 28)) }
        XCTAssertEqual(problem { try self.addLine(phone, first, "Four", day: 28) }, .full)
        let lines = try phone.blockReviewAnswers().added(in: first)
        XCTAssertEqual(words(lines), ["One", "Two", "Three"])
        XCTAssertEqual(words(try phone.blockReviewAnswers().reminder(on: monday.adding(28))), ["One", "Two", "Three"])
        XCTAssertEqual(
            problem { try self.answer(phone, first, .followUp(lines[0].id, .keep), day: 28) }, .unknownLine,
            "not before the next block")
        XCTAssertNil(try phone.blockReview(first).before)

        let second = try addBlock(phone, from: 28)
        XCTAssertEqual(try phone.blockReviewAnswers().due(in: second), lines)
        XCTAssertEqual(try phone.blockReview(second).before?.id, first)
        XCTAssertEqual(problem { try self.answer(phone, second, .followUp(lines[0].id, .keep), day: 55) }, .notOver)
        XCTAssertTrue(try answer(phone, second, .followUp(lines[0].id, .keep), day: 56))
        XCTAssertTrue(try answer(phone, second, .followUp(lines[1].id, .drop), day: 56))
        XCTAssertTrue(try answer(phone, second, .followUp(lines[1].id, .again), day: 56))
        XCTAssertFalse(try answer(phone, second, .followUp(lines[1].id, .again), day: 56))
        XCTAssertTrue(try addLine(phone, second, "New", day: 56))
        XCTAssertTrue(try addLine(phone, second, "Newer", day: 56))
        XCTAssertEqual(problem { try self.addLine(phone, second, "Too many", day: 56) }, .full)
        XCTAssertEqual(problem { try self.answer(phone, second, .followUp(lines[2].id, .again), day: 56) }, .full)
        XCTAssertEqual(words(try phone.blockReviewAnswers().reminder(on: monday.adding(56))), ["Two", "New", "Newer"])

        let third = try addBlock(phone, from: 56)
        XCTAssertEqual(words(try phone.blockReviewAnswers().due(in: third)), ["Two", "New", "Newer"])
        XCTAssertEqual(try phone.blockReviewAnswers().followUp(lines[0].id, in: second), .keep)
        XCTAssertNil(try phone.blockReviewAnswers().followUp(lines[1].id, in: third))
    }

    /// The next block is approved a week before it begins.
    func testWhatABlockIsToTryIsFixedFromItsFirstDay() throws {
        let phone = try folder.open("phone", .phone)
        func approveBlock(from start: Int, on day: Int) throws -> UUID {
            let draft = BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()]], start: monday.adding(start)))
            try phone.approve(draft, day: day)
            return draft.blockID
        }
        let first = try addBlock(phone)
        try addLine(phone, first, "One", day: 28)
        let second = try approveBlock(from: 35, on: 28)
        XCTAssertTrue(try addLine(phone, first, "Two", day: 34))
        XCTAssertTrue(try addLine(phone, first, "Three", day: 34))
        let lines = try phone.blockReviewAnswers().due(in: second)
        XCTAssertTrue(try answer(phone, first, .removed(lines[2].id), day: 34))
        XCTAssertEqual(try words(phone.blockReviewAnswers().due(in: second)), ["One", "Two"])

        let fixed = try phone.blockReviewAnswers().due(in: second)
        let before = try dumpAll(phone)
        for day in [35, 80] {
            XCTAssertEqual(problem { try self.addLine(phone, first, "Late", day: day) }, .nextHasBegun)
            XCTAssertEqual(problem { try self.answer(phone, first, .removed(lines[0].id), day: day) }, .nextHasBegun)
            XCTAssertFalse(try addLine(phone, first, "One", day: day), "it is there")
        }
        XCTAssertEqual(try dumpAll(phone), before)
        XCTAssertTrue(try answer(phone, first, .goal(.yes), day: 35), "the goal can still be answered")

        // `Try again` is about the block after, and fixed from that one's first day.
        XCTAssertTrue(try answer(phone, second, .followUp(fixed[0].id, .again), day: 63))
        let third = try approveBlock(from: 70, on: 63)
        XCTAssertTrue(try answer(phone, second, .followUp(fixed[0].id, .keep), day: 69))
        XCTAssertTrue(try answer(phone, second, .followUp(fixed[0].id, .again), day: 69))
        XCTAssertEqual(problem { try self.answer(phone, second, .followUp(fixed[0].id, .keep), day: 70) }, .nextHasBegun)
        XCTAssertEqual(problem { try self.answer(phone, second, .followUp(fixed[1].id, .again), day: 70) }, .nextHasBegun)
        XCTAssertTrue(try answer(phone, second, .followUp(fixed[1].id, .keep), day: 70))
        XCTAssertTrue(try answer(phone, second, .followUp(fixed[1].id, .drop), day: 71))
        XCTAssertEqual(try phone.blockReviewAnswers().due(in: second), fixed)
        XCTAssertEqual(try phone.blockReviewAnswers().due(in: third), [fixed[0]])
    }

    /// Sport, words and measure. What the exercise was called at that moment does not count.
    func testOneDecisionIsOneLineInBothOrders() throws {
        let squat = LiftID(exerciseKey: "squat", equipmentKey: "barbell", loadConvention: .barTotal, implementCount: 1)
        func draft(_ name: String) -> TryNextDraft {
            TryNextDraft(sport: .gym, words: "Hold", measure: .bestSet(squat), exerciseName: name)
        }
        for isAddedFirst in [false, true] {
            let name = "phone \(isAddedFirst)"
            let phone = try folder.open(name, .phone)
            func add(_ draft: TryNextDraft, _ blockID: UUID, day: Int) throws -> Bool {
                try phone.addTryNext(draft, after: blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(day))
            }
            let first = try addBlock(phone)
            XCTAssertTrue(try add(draft("Squat"), first, day: 28))
            let line = try XCTUnwrap(try phone.blockReviewAnswers().added(in: first).first)
            let second = try addBlock(phone, from: 28)
            XCTAssertTrue(try addLine(phone, second, "One", day: 56))
            XCTAssertTrue(try addLine(phone, second, "Two", day: 56))
            if isAddedFirst {
                // There are three, and it is one of them.
                XCTAssertTrue(try add(draft("Back squat"), second, day: 56))
                XCTAssertTrue(try answer(phone, second, .followUp(line.id, .again), day: 56))
            } else {
                XCTAssertTrue(try answer(phone, second, .followUp(line.id, .again), day: 56))
                XCTAssertFalse(try add(draft("Back squat"), second, day: 56))
            }
            let third = try addBlock(phone, from: 56)
            let due = try phone.blockReviewAnswers().due(in: third)
            XCTAssertEqual(words(due), ["Hold", "One", "Two"], name)
            XCTAssertEqual(due.first, line, name)
        }
        // Another sport or another measure is another decision.
        let one = TryNextDraft(sport: .running, words: "Same", measure: .longestRun)
        XCTAssertFalse(one.isSame(as: TryNextDraft(sport: .running, words: "Same", measure: .weeklyRunMinutes)))
        XCTAssertFalse(one.isSame(as: TryNextDraft(sport: .bjj, words: "Same", measure: .longestRun)))
        XCTAssertFalse(one.isSame(as: TryNextDraft(sport: .running, words: "Other", measure: .longestRun)))
    }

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

    /// The next block was begun and ended, and the phone's day is then the one before it again.
    func testANextBlockThatWasEndedHasBegunWhateverTodayIs() throws {
        let phone = try folder.open("phone", .phone)
        let first = try addBlock(phone)
        try phone.endBlock(first, timeZone: BlockSample.utc, nowMs: BlockSample.noon(20))
        let draft = BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()]], start: monday.adding(28)))
        try phone.approve(draft, day: 21)
        XCTAssertTrue(try addLine(phone, first, "One", day: 27))
        try phone.endBlock(draft.blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(28))
        XCTAssertEqual(problem { try self.addLine(phone, first, "Two", day: 27) }, .nextHasBegun)
        XCTAssertEqual(try words(phone.blockReviewAnswers().due(in: draft.blockID)), ["One"])
    }

    /// F5-02's approvals, in the review of their block and in the follow-up of the next.
    func testAReviewKnowsWhatApprovedSuggestionsDid() throws {
        let phone = try folder.open("phone", .phone)
        let draft = BlockSample.draft(BlockSample.plan([
            0: [BlockSample.easy()], 3: [BlockSample.bjj(isCore: false)], 5: [BlockSample.long()],
        ]))
        try phone.approve(draft)
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try phone.readRuns(day: 1)
        let missed = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(missed.change, .move([BlockSample.easy()], to: monday.adding(1), without: []))
        XCTAssertTrue(try phone.approve(missed, day: 1))
        try phone.addRun(atMs: BlockSample.noon(1) + 60 * minute, minutes: 20)
        let easier = try XCTUnwrap(BlockSuggestions.easier(try phone.facts(day: 7)))
        XCTAssertTrue(try phone.approve(easier, day: 7))

        func check(_ read: BlockReviewRead, _ found: BlockReview?) {
            XCTAssertEqual(read.facts.moves, [
                BlockMove(versionID: missed.draft.versionID, from: monday, to: monday.adding(1), wasMissed: true),
            ])
            XCTAssertEqual(read.facts.eased, [easier.draft.versionID])
            XCTAssertEqual(found?.figure(.coreSessions, sport: .running), .sessions(done: 1, planned: 8))
        }
        check(try phone.blockReview(draft.blockID), try review(phone, draft.blockID))
        XCTAssertTrue(try addLine(phone, draft.blockID, "One", day: 28))
        let next = try phone.blockReview(try addBlock(phone, from: 28))
        check(next, next.reviewBefore(today: monday.adding(56), timeZone: BlockSample.utc))
    }

    func testPlanAndTodayReadOnlyTheBlocksDaysNamesAndWhetherAReviewIsClosed() throws {
        let phone = try folder.open("phone", .phone)
        let first = try addBlock(phone)
        // The new name counts from a day after the end.
        let late = BlockSample.change(try phone.onlyBlock(), from: 21) { plan -> Void in plan.name = "Late" }
        XCTAssertTrue(try phone.approve(late, day: 1))
        try phone.endBlock(first, timeZone: BlockSample.utc, nowMs: BlockSample.noon(17))
        let second = try addBlock(phone, from: 21)
        let newest = try XCTUnwrap(try phone.allBlocks().last)
        let soon = BlockSample.change(newest, from: 7) { plan -> Void in plan.name = "Soon" }
        XCTAssertTrue(try phone.approve(soon, day: 22))
        try answer(phone, first, .isClosed(true), day: 22)

        let statements = Statements()
        try phone.dbQueue.writeWithoutTransaction { db -> Void in db.trace { event in statements.add("\(event)") } }
        let found = try phone.reviewBlocks().all
        try phone.dbQueue.writeWithoutTransaction { db -> Void in db.trace(nil) }
        let reads = statements.all().filter { text -> Bool in text.contains("training_block") }
        XCTAssertEqual(reads.count, 1, "one query for every block")
        for table in ["training_block_session", "training_block_week", "training_block_gym_limit", "block_review_line"] {
            XCTAssertFalse(statements.all().contains { text -> Bool in text.contains(table) }, table)
        }

        XCTAssertEqual(found.map { block -> UUID in block.id }, [first, second])
        XCTAssertEqual(found.map { block -> String in block.name }, ["Block", "Soon"])
        XCTAssertEqual(found.map { block -> Bool in block.isClosed }, [true, false])
        for (block, whole) in zip(found, try phone.allBlocks()) {
            XCTAssertEqual(block.startDay, whole.startDay)
            XCTAssertEqual(block.lastDay, whole.lastDay)
            XCTAssertEqual(block.name, whole.version(on: whole.lastDay).name)
            for day in 0..<60 {
                XCTAssertEqual(block.isActive(on: monday.adding(day)), whole.isActive(on: monday.adding(day)), "day \(day)")
            }
        }
    }

    // MARK: R8

    func testTheNextBlockChangesNothingOfAnEarlierReview() throws {
        let phone = try folder.open("phone", .phone)
        let first = try addBlock(phone)
        try importRuns(phone, [sample(UUID(), day: 4, minutes: 30)])
        try addLine(phone, first, "One", day: 28)
        try answer(phone, first, .goal(.partly), day: 28)
        try answer(phone, first, .isClosed(true), day: 28)
        let line = try XCTUnwrap(try phone.blockReviewAnswers().added(in: first).first)
        let before = try review(phone, first)

        func check(_ step: String) throws {
            let answers = try phone.blockReviewAnswers()
            XCTAssertEqual(answers.goal(first), .partly, step)
            XCTAssertTrue(answers.isClosed(first), step)
            XCTAssertEqual(answers.added(in: first), [line], step)
            XCTAssertEqual(try review(phone, first, day: 60), before, step)
        }
        let second = try addBlock(phone, from: 28)
        try check("approved")
        let stored = try XCTUnwrap(try phone.allBlocks().last)
        let change = BlockSample.change(stored, from: 7) { plan -> Void in
            plan.name = "Other"
            plan.goal = "Something else"
            plan.days[8] = []
        }
        XCTAssertTrue(try phone.approve(change, day: 30))
        try check("changed")
        try phone.endBlock(second, timeZone: BlockSample.utc, nowMs: BlockSample.noon(40))
        try answer(phone, second, .goal(.no), day: 41)
        try answer(phone, second, .followUp(line.id, .drop), day: 41)
        try check("answered")
        XCTAssertEqual(try phone.blockReviewAnswers().goal(second), .no)
        XCTAssertEqual(try review(phone, second, day: 60).goal, "Something else")
    }

    // MARK: R10

    private func schema(_ store: AppDatabase) throws -> [DumpRow] {
        try store.dbQueue.read { db -> [DumpRow] in
            try DumpRow.fetchAll(db, "SELECT type, name, sql FROM sqlite_master ORDER BY type, name")
        }
    }

    func testTheV16MigrationChangesNoRowOfAFilledPhone() throws {
        let (phone, _) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        try deliverPlan(phone, watch)
        _ = try train(watch, phone, day: 0) { started in
            _ = try watch.confirmSet(
                token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(8),
                nowMs: BlockSample.noon(0) + self.minute)
        }
        let blockID = try addBlock(phone)
        try importRuns(phone, [sample(UUID(), day: 4, minutes: 30)])
        let whole = try schema(phone)
        // Back to the version before.
        try phone.rawWrite("DROP TABLE block_review_answer")
        try phone.rawWrite("DROP TABLE block_review_line")
        try phone.rawWrite("DELETE FROM grdb_migrations WHERE identifier = 'v16-block-review'")
        let before = try dumpAll(phone)
        for table in ["training_block", "training_block_session", "workout", "set_attempt", "health_run"] {
            XCTAssertNotEqual(before[table]?.count ?? 0, 0, table)
        }
        phone.closeForGood()

        let upgraded = try folder.open("phone", .phone)
        XCTAssertEqual(try schema(upgraded), whole)
        var after = try dumpAll(upgraded)
        XCTAssertEqual(after.removeValue(forKey: "block_review_line"), [])
        XCTAssertEqual(after.removeValue(forKey: "block_review_answer"), [])
        XCTAssertEqual(after, before)
        XCTAssertTrue(try answer(upgraded, blockID, .goal(.yes), day: 28))
    }

    /// Whatever else is registered after v14 runs after v16 here, and before it on a new install.
    func testV16CanRunBeforeTheOtherMigrationsAfterV14() throws {
        let queue = try DatabaseQueue(path: folder.path("early"))
        try AppDatabase.migrator.migrate(queue, upTo: "v14-planned-runs")
        var alone = DatabaseMigrator()
        alone.registerMigration("v16-block-review") { db in try AppDatabase.createBlockReviewSchema(db) }
        try alone.migrate(queue)
        try queue.close()
        let early = try folder.open("early", .phone)
        XCTAssertEqual(try schema(early), try schema(try folder.open("new", .phone)))
        XCTAssertNoThrow(try early.dbQueue.read { db -> Void in try AppDatabase.requireGuards(db) })
        XCTAssertTrue(try answer(early, try addBlock(early), .goal(.yes), day: 28))
    }

    func testAnswersAreInABackupAndComeBackWithARestore() throws {
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        let first = try addBlock(phone.store)
        try importRuns(phone.store, [sample(UUID(), day: 4, minutes: 30)])
        try addLine(phone.store, first, "One", day: 28)
        try addLine(phone.store, first, "Two", day: 28)
        let line = try XCTUnwrap(try phone.store.blockReviewAnswers().lines.last)
        try answer(phone.store, first, .removed(line.id), day: 28)
        try answer(phone.store, first, .goal(.partly), day: 28)
        try answer(phone.store, first, .isClosed(true), day: 28)
        let answers = try phone.store.blockReviewAnswers()
        let file = try phone.backup()
        try answer(phone.store, first, .goal(.no), day: 29)

        try phone.restore(file)
        XCTAssertEqual(try phone.store.blockReviewAnswers(), answers)
        XCTAssertEqual(answers.goal(first), .partly)
        XCTAssertTrue(try answer(phone.store, first, .goal(.yes), day: 30))
    }

    /// A backup has no runs, and an empty read can mean that Health gives no access.
    func testAfterARestoreRunningIsUnknownUntilTheRunsAreBack() throws {
        for hasPlan in [false, true] {
            let name = "plan \(hasPlan)"
            let phone = try BackupPhone(folder.url.appendingPathComponent(name))
            let draft = BlockSample.draft(BlockSample.plan([4: [BlockSample.easy()]]))
            try phone.store.approve(draft)
            let atMs = BlockSample.noon(4)
            let run = try phone.store.addRun(atMs: atMs, minutes: 20)
            if hasPlan {
                try phone.store.turnPlannedRuns(on: true)
                let block = try phone.store.onlyBlock()
                let planID = PlannedRun.planID(versionID: draft.versionID, day: monday.adding(4), place: 0)
                XCTAssertTrue(try phone.store.recordRunPlans([run: planID], while: block))
            }
            try phone.store.readRuns(day: 27)
            func figure() throws -> ReviewFigure? {
                let found = try review(phone.store, draft.blockID)
                XCTAssertEqual(found.candidates.isEmpty, !found.runsAreKnown, name)
                return found.figure(.coreSessions, sport: .running)
            }
            XCTAssertEqual(try figure(), .sessions(done: 1, planned: 4), name)

            try phone.restore(try phone.backup())
            XCTAssertNil(try figure(), name)
            try phone.store.readRuns(day: 28)
            XCTAssertNil(try figure(), "an empty read, \(name)")
            if hasPlan {
                try phone.store.addRun(atMs: BlockSample.noon(-10), minutes: 30)
                XCTAssertNil(try figure(), "another run says nothing about this one")
            }
            try phone.store.addRun(run, atMs: atMs, minutes: 20)
            XCTAssertEqual(try figure(), .sessions(done: 1, planned: 4), name)
        }
    }
}
