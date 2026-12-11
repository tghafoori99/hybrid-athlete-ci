import Foundation
import XCTest
@testable import TrainingStore

/// UI2-4, UIG-T2: the block review's week rings, from a real store. Each ring is the week's done load over its planned
/// load (`load.planned.v1`), clamped at 1, and an approved move of a missed session is planned once. Expected values
/// are worked out by hand, as sums. Synthetic sessions only. The days count from the first Monday.
final class ReviewWeekLoadTests: XCTestCase {
    private let minute: Int64 = 60_000
    private var folder: PlanFolder!

    override func setUpWithError() throws { folder = try PlanFolder() }
    override func tearDownWithError() throws { folder = nil }

    /// BJJ of `minutes` class minutes at `effort`, at noon `day` days after the first Monday.
    private func bjj(_ phone: AppDatabase, day: Int, minutes: Int64, effort: Int64) throws {
        try phone.logBJJSession(
            UUID(),
            BJJEntry(
                startedAtMs: BlockSample.noon(day), style: .gi, classMinutes: minutes, sparringMinutes: 0,
                effort: effort),
            nowMs: BlockSample.noon(day))
    }

    private func loads(_ phone: AppDatabase, _ blockID: UUID, day: Int, gymMinutes: [UUID: Int64]? = [:]) throws
        -> [ReviewWeekLoad]
    {
        try phone.blockReview(blockID).weekLoads(
            nowMs: BlockSample.noon(day), timeZone: BlockSample.utc, gymMinutes: gymMinutes)
    }

    /// Four weeks: an easy run of 20 min on Monday, optional BJJ on Thursday and a long run of 40 min on Saturday.
    /// Monday's run of the first week is missed and an approved suggestion moves it to Tuesday.
    private func movedBlock(_ phone: AppDatabase) throws -> UUID {
        let draft = BlockSample.draft(BlockSample.plan([
            0: [BlockSample.easy()], 3: [BlockSample.bjj(isCore: false)], 5: [BlockSample.long()],
        ]))
        try phone.approve(draft)
        try phone.addRun(atMs: BlockSample.noon(-10), minutes: 30)
        try phone.readRuns(day: 1)
        let missed = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(missed.change, .move([BlockSample.easy()], to: BlockSample.monday.adding(1), without: []))
        XCTAssertTrue(try phone.approve(missed, day: 1))
        try phone.addRun(atMs: BlockSample.noon(1) + 60 * minute, minutes: 20)
        // Week 1: 90 min at 5. Week 2: 20 min at 5. Week 3, by Thursday: 30 min at 4.
        try bjj(phone, day: 3, minutes: 90, effort: 5)
        try bjj(phone, day: 10, minutes: 20, effort: 5)
        try bjj(phone, day: 15, minutes: 30, effort: 4)
        return draft.blockID
    }

    /// The core sessions at the typical efforts of D-V2-01: easy run 3, long run 4; one lower in the lighter week.
    private let plannedWeek: Int64 = 20 * 3 + 40 * 4
    private let plannedLighter: Int64 = 20 * 2 + 40 * 3

    func testEachRingIsTheWeeksDoneLoadOverItsPlannedLoadClampedAtOne() throws {
        let phone = try folder.open("phone", .phone)
        let blockID = try movedBlock(phone)

        // Thursday of week 3: two whole weeks, this week, and one still to come.
        let soFar = try loads(phone, blockID, day: 17)
        XCTAssertEqual(soFar.map(\.number), [1, 2, 3, 4])
        let kinds: [ReviewWeekLoad.Kind] = [.done, .done, .now, .planned]
        XCTAssertEqual(soFar.map(\.kind), kinds)
        let weekOne: Int64 = 90 * 5
        let weekTwo: Int64 = 20 * 5
        let weekThree: Int64 = 30 * 4
        let done: [Int64?] = [weekOne, weekTwo, weekThree, nil]
        XCTAssertEqual(soFar.map(\.done), done)
        let planned: [Int64?] = [plannedWeek, plannedWeek, plannedWeek, plannedLighter]
        XCTAssertEqual(soFar.map(\.planned), planned)
        XCTAssertEqual(soFar.map(\.isLighter), [false, false, false, true])
        XCTAssertEqual(try XCTUnwrap(soFar[0].fraction), 1, accuracy: 1e-9, "450 of 220: the ring stops at full")
        XCTAssertEqual(try XCTUnwrap(soFar[1].fraction), Double(weekTwo) / Double(plannedWeek), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(soFar[2].fraction), Double(weekThree) / Double(plannedWeek), accuracy: 1e-9)
        XCTAssertNil(soFar[3].fraction, "a week still to come has no arc")

        // Over: every week is done; the last has nothing rated, an empty ring, never a missing one.
        let over = try loads(phone, blockID, day: 28)
        let allDone: [ReviewWeekLoad.Kind] = [.done, .done, .done, .done]
        XCTAssertEqual(over.map(\.kind), allDone)
        XCTAssertEqual(over.map(\.done), done)
        XCTAssertEqual(try XCTUnwrap(over[3].fraction), 0, accuracy: 1e-9)

        // Each done week is the review's own week, as Progress sums it.
        let review = try XCTUnwrap(try phone.blockReview(blockID).review(
            today: BlockSample.monday.adding(28), timeZone: BlockSample.utc))
        XCTAssertEqual(over.map(\.done), review.weeks.map { week -> Int64? in week.training.total.load })
    }

    func testTheNowRingCountsOnlyWhatIsDoneByNow() throws {
        let phone = try folder.open("phone", .phone)
        let blockID = try movedBlock(phone)
        // Monday of week 3: the BJJ of day 15 is stored but not done yet. The week keeps its whole plan.
        let monday = try loads(phone, blockID, day: 14)
        let kinds: [ReviewWeekLoad.Kind] = [.done, .done, .now, .planned]
        XCTAssertEqual(monday.map(\.kind), kinds)
        XCTAssertNil(monday[2].done, "the session of day 15 does not count on day 14")
        XCTAssertEqual(monday[2].planned, Optional(plannedWeek))
        XCTAssertEqual(try XCTUnwrap(monday[2].fraction), 0, accuracy: 1e-9)
        // At noon on day 15 it has just started: not done yet. It counts from its end, 30 min later, that moment
        // included.
        let tuesday = try loads(phone, blockID, day: 15)
        XCTAssertNil(tuesday[2].done, "started at noon, not ended")
        let ended = try phone.blockReview(blockID).weekLoads(
            nowMs: BlockSample.noon(15) + 30 * minute, timeZone: BlockSample.utc, gymMinutes: [:])
        let weekThree: Int64 = 30 * 4
        XCTAssertEqual(ended[2].done, Optional(weekThree), "it counts at 12:30, its end")
    }

    func testAnApprovedMoveIsPlannedOnce() throws {
        let phone = try folder.open("phone", .phone)
        let blockID = try movedBlock(phone)
        let first = try XCTUnwrap(try loads(phone, blockID, day: 28).first)
        // Monday's missed run and Tuesday's are one commitment: 20 × 3 once, not twice.
        XCTAssertEqual(first.planned, Optional(plannedWeek))
        let read = try phone.blockReview(blockID)
        let twice = try XCTUnwrap(PlannedLoad.plannedLoad(
            week: BlockSample.monday, block: read.block, moves: [], efforts: .defaults, gymMinutes: [:]))
        let both: Int64 = 20 * 3 * 2 + 40 * 4
        XCTAssertEqual(twice.total, both, "without the move both days count")
        XCTAssertEqual(
            first.planned,
            PlannedLoad.plannedLoad(
                week: BlockSample.monday, block: read.block, moves: read.facts.moves, efforts: .defaults,
                gymMinutes: [:])?.total)
    }

    func testWithoutThePlanNoRingHasAnArcAndBeforeAWholeWeekThereIsNone() throws {
        let phone = try folder.open("phone", .phone)
        let blockID = try movedBlock(phone)
        let unread = try loads(phone, blockID, day: 17, gymMinutes: nil)
        let noPlan: [Int64?] = [nil, nil, nil, nil]
        XCTAssertEqual(unread.map(\.planned), noPlan)
        let noArc: [Double?] = [nil, nil, nil, nil]
        XCTAssertEqual(unread.map(\.fraction), noArc)
        let weekOne: Int64 = 90 * 5
        XCTAssertEqual(unread.first?.done, Optional(weekOne), "what was done stays")
        XCTAssertEqual(try loads(phone, blockID, day: 6), [], "no whole week yet: no review")
    }

    // MARK: Ended by now, each session as Progress resolves it

    /// Made-up records, as in `BlockReviewTests`, for four weeks from the first Monday.
    private func madeBlock() -> TrainingBlock {
        let plan = BlockSample.plan([0: [BlockSample.easy()], 5: [BlockSample.long()]])
        let version = BlockVersion(
            id: UUID(), number: 1, effectiveDay: plan.startDay, name: plan.name, goal: plan.goal,
            gymLimits: plan.gymLimits, efforts: plan.efforts, days: plan.days, approvedAtMs: 1)
        return TrainingBlock(id: UUID(), startDay: BlockSample.monday, weekCount: 4, versions: [version], end: nil)
    }

    /// A finished workout with one set.
    private func workout(_ id: UUID, startedAtMs: Int64, minutes: Int64) -> PhoneWorkoutRead {
        let exerciseID = UUID()
        let set = SummarySet(
            attemptID: UUID(), occurrenceID: UUID(), ordinal: 1, number: 1, isExtra: false, revision: 1,
            weightGrams: 28_000, reps: 8, rir: nil)
        let summary = ExerciseSummary(
            performedExerciseID: exerciseID, exerciseKey: "press", loadConvention: .barTotal, implementCount: 1,
            plannedSetCount: 3, sets: [set], loggedPlannedSetCount: 1, extraSets: [], warmups: [], totalReps: 0,
            volumeGramReps: nil, isComplete: false, methodID: "", dataRevision: 1, progression: "")
        return PhoneWorkoutRead(
            workoutID: id, planName: nil, startedAtMs: startedAtMs, finishedAtMs: startedAtMs + minutes * minute,
            summary: WorkoutSummary(
                workoutID: id, status: .finished, dataRevision: 1, exercises: [summary], totalReps: 0,
                volumeGramReps: nil, isComplete: false),
            exercises: [], lastUpdatedAtMs: nil, missingCount: 0, deferredCount: 0, refusedCount: 0)
    }

    /// A recording of `minutes` without pauses, without distance.
    private func recording(_ id: UUID, _ bundle: String, startedAtMs: Int64, minutes: Int64) -> HealthRun {
        HealthRun(
            healthUUID: id, sourceName: "Source (synthetic)", sourceBundle: bundle, device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + minutes * minute, durationMs: minutes * minute,
            distanceMeters: nil, averageHeartRateBpm: nil, activeEnergyKcal: nil, isIndoor: nil)
    }

    private func bjjSession(startedAtMs: Int64, minutes: Int64, effort: Int64) -> BJJSession {
        let entry = BJJEntry(
            startedAtMs: startedAtMs, style: .gi, classMinutes: minutes, sparringMinutes: 0, effort: effort)
        return BJJSession(
            sessionID: UUID(), current: BJJRevision(revision: 1, entry: entry, savedAtMs: 1), earlier: [])
    }

    private func facts(
        workouts: [PhoneWorkoutRead] = [], runs: [HealthRun] = [], decisions: [RunPair: RunPairDecision] = [:],
        efforts: SessionEfforts = SessionEfforts(), bjj: [BJJSession] = []
    ) -> BlockReviewFacts {
        let status = HealthRunImportStatus(connectedAtMs: 1, anchor: nil, lastImportAtMs: 2)
        return BlockReviewFacts(
            records: [], workouts: workouts, runs: HealthRunsRead(runs: runs, decisions: decisions, status: status),
            awaitsRuns: false, efforts: efforts, bjj: bjj, moves: [], eased: [])
    }

    /// Week 3's load, as the Now ring sums it at `nowMs`.
    private func weekThree(_ facts: BlockReviewFacts, by nowMs: Int64) throws -> Int64? {
        let review = try XCTUnwrap(BlockReview.make(
            madeBlock(), facts, today: BlockSample.monday.adding(21), timeZone: BlockSample.utc, doneByMs: nowMs))
        return review.weeks[2].training.total.load
    }

    /// Tuesday of week 3 at noon. A workout, a run and BJJ each started before it and end after it.
    func testASessionStillGoingOnAtNowIsNotDoneYet() throws {
        let now = BlockSample.noon(15)
        let gymID = UUID()
        let runID = UUID()
        var efforts = SessionEfforts()
        efforts.workouts[gymID] = EffortAnswer(number: 1, ratedID: gymID, effort: 6)
        efforts.recordings[runID] = EffortAnswer(number: 1, ratedID: runID, effort: 6)
        let straddling = facts(
            workouts: [workout(gymID, startedAtMs: now - 30 * minute, minutes: 60)],
            runs: [recording(runID, "com.example.one", startedAtMs: now - 10 * minute, minutes: 30)],
            efforts: efforts, bjj: [bjjSession(startedAtMs: now - 30 * minute, minutes: 60, effort: 5)])

        XCTAssertNil(try weekThree(straddling, by: now), "none of them has ended")
        // An hour later all three have: gym 60 min at 6, the run 30 min at 6, BJJ 60 min at 5.
        let doneParts: [Int64] = [60 * 6, 30 * 6, 60 * 5]
        let done: Int64 = doneParts.reduce(0, +)
        XCTAssertEqual(try weekThree(straddling, by: now + 60 * minute), Optional(done))
        // Without a limit every one counts, as the review always did.
        let review = try XCTUnwrap(BlockReview.make(
            madeBlock(), straddling, today: BlockSample.monday.adding(21), timeZone: BlockSample.utc))
        XCTAssertEqual(review.weeks[2].training.total.load, Optional(done))
    }

    /// A and B, from one source, were each confirmed as the same run as C, from another; the effort was given on C. A
    /// clock correction dated C after now. The run still counts once, at its effort: the ledger keeps every answer,
    /// and the limit applies to the run it counts.
    func testAConfirmedRunCountsOnceWhenOneOfItsRecordingsIsDatedAfterNow() throws {
        let now = BlockSample.noon(15)
        let first = UUID()
        let second = UUID()
        let later = UUID()
        var efforts = SessionEfforts()
        for id in [first, second, later] {
            efforts.recordings[id] = EffortAnswer(number: 1, ratedID: later, effort: 5)
        }
        let joined = facts(
            runs: [
                recording(first, "com.example.one", startedAtMs: now - 120 * minute, minutes: 30),
                recording(second, "com.example.one", startedAtMs: now - 120 * minute, minutes: 30),
                recording(later, "com.example.two", startedAtMs: now + 60 * minute, minutes: 30),
            ],
            decisions: [RunPair(first, later): .same, RunPair(second, later): .same], efforts: efforts)

        let once: Int64 = 30 * 5
        XCTAssertEqual(try weekThree(joined, by: now), Optional(once), "one run, rated, ended before now")
        XCTAssertEqual(try weekThree(joined, by: now + 120 * minute), Optional(once), "never twice")
    }
}
