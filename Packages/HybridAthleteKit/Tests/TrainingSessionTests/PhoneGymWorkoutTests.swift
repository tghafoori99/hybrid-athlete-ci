import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-3: the gym workout screen of design v2 (S05): the best-ever banner and "best" on its set (UIH-T2), over P2 as
/// built. Estimates worked out by hand in `NewBestTests`. Synthetic workouts only.
final class PhoneGymWorkoutTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    private let minute: Int64 = 60_000
    private let day: Int64 = 86_400_000
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000

    private func set(_ kilograms: Int64, _ reps: Int64, number: Int64, rir: Int64? = nil) -> SummarySet {
        SummarySet(
            attemptID: UUID(), occurrenceID: UUID(), ordinal: number, number: number, isExtra: false, revision: 1,
            weightGrams: kilograms * 1_000, reps: reps, rir: rir)
    }

    private func slot(_ set: SummarySet, _ kind: SlotKind) -> PhoneSlot {
        PhoneSlot(
            occurrenceID: set.occurrenceID, ordinal: set.ordinal, kind: kind, number: set.number, isExtra: false,
            live: set, followsRemovedSet: false, valuesCorrected: false)
    }

    /// Dumbbell bench press, per dumbbell, started at 12:00 `dayIndex` days after Monday and finished 45 min later.
    private func bench(_ dayIndex: Int64, _ sets: [SummarySet], warmups: [SummarySet] = [], name: String? = nil)
        -> PhoneWorkoutRead
    {
        let id = UUID()
        let exerciseID = UUID()
        let startedAtMs = monday + dayIndex * day + 12 * 60 * minute
        var summary = ExerciseSummary(
            performedExerciseID: exerciseID, exerciseKey: "db-bench-press", loadConvention: .perDumbbell,
            implementCount: 2, plannedSetCount: Int64(sets.count), sets: sets, loggedPlannedSetCount: Int64(sets.count),
            extraSets: [], warmups: warmups, totalReps: sets.reduce(Int64(0)) { sum, item -> Int64 in sum + item.reps },
            volumeGramReps: nil, isComplete: true, methodID: "", dataRevision: 1, progression: "")
        summary.exerciseName = name
        let slots = warmups.map { item -> PhoneSlot in slot(item, .warmup) } + sets.map { item -> PhoneSlot in
            slot(item, .working)
        }
        return PhoneWorkoutRead(
            workoutID: id, planName: "Gym A (synthetic)", startedAtMs: startedAtMs, finishedAtMs: startedAtMs + 45 * minute,
            summary: WorkoutSummary(
                workoutID: id, status: .finished, dataRevision: 1, exercises: [summary], totalReps: summary.totalReps,
                volumeGramReps: nil, isComplete: true),
            exercises: [PhoneExerciseRead(
                performedExerciseID: exerciseID, exerciseKey: "db-bench-press", equipmentKey: "two-dumbbells",
                loadConvention: .perDumbbell, implementCount: 2, slots: slots, lastWorkingSetAtMs: nil)],
            lastUpdatedAtMs: nil, missingCount: 0, deferredCount: 0, refusedCount: 0)
    }

    func testANewBestHasItsBannerAndBestOnItsSet() throws {
        let before = bench(0, [set(28, 10, number: 1)])
        let warmup = set(14, 12, number: 1)
        let now = bench(2, [set(30, 10, number: 1, rir: 1), set(30, 9, number: 2)], warmups: [warmup])
        let screen = PhoneGymWorkout.make(now, among: [now, before], clock: utc)
        XCTAssertEqual(screen.sport, "Gym")
        // 40,000 g now against 37,330 g before.
        XCTAssertEqual(screen.bests.map(\.text), ["New best on Dumbbell bench press: est. 1RM 40 kg each"])
        XCTAssertEqual(
            screen.bests.map(\.accessibilityText),
            ["New best on Dumbbell bench press, estimated one-rep max 40 kg each, best before 37.33 kg each"])
        let rows = try XCTUnwrap(screen.detail.exercises.first?.rows)
        XCTAssertEqual(rows.map(\.label), ["Warm-up", "Set 1", "Set 2"])
        let notes: [String?] = [nil, "best · 1 left", nil]
        XCTAssertEqual(rows.map(\.note), notes)
        XCTAssertEqual(rows[1].accessibilityText, "Set 1, 30 kg × 10, best · 1 left")
    }

    func testEverythingElseIsP2AsBuilt() throws {
        let before = bench(0, [set(28, 10, number: 1)])
        let now = bench(2, [set(30, 10, number: 1), set(30, 9, number: 2)])
        let screen = PhoneGymWorkout.make(now, among: [now, before], clock: utc)
        let built = PhoneWorkoutDetail.make(now, clock: utc)
        XCTAssertEqual(screen.detail.title, built.title)
        XCTAssertEqual(screen.detail.chip, built.chip)
        XCTAssertEqual(screen.detail.banners, built.banners)
        XCTAssertEqual(screen.detail.metrics, built.metrics)
        XCTAssertEqual(screen.detail.isFinished, built.isFinished)
        XCTAssertEqual(screen.detail.exercises.map(\.header), built.exercises.map(\.header))
        XCTAssertEqual(screen.detail.exercises.map(\.footer), built.exercises.map(\.footer))
        XCTAssertEqual(screen.detail.exercises.map(\.facts), built.exercises.map(\.facts))
        let rows = try XCTUnwrap(screen.detail.exercises.first?.rows)
        let builtRows = try XCTUnwrap(built.exercises.first?.rows)
        XCTAssertEqual(rows.map(\.value), builtRows.map(\.value))
        XCTAssertEqual(rows.map(\.label), builtRows.map(\.label))
        // Set 1 is the new best; set 2 keeps its note as built, none.
        let notes: [String?] = ["best", nil]
        XCTAssertEqual(rows.map(\.note), notes)
    }

    func testWithoutANewBestNothingChanges() {
        // The first time: no earlier estimate.
        let first = bench(0, [set(30, 10, number: 1)])
        let screen = PhoneGymWorkout.make(first, among: [first], clock: utc)
        XCTAssertEqual(screen.bests, [])
        XCTAssertEqual(screen.detail, PhoneWorkoutDetail.make(first, clock: utc))
    }

    func testTheBannerUsesThePlansName() {
        let before = bench(0, [set(28, 10, number: 1)])
        let now = bench(2, [set(30, 10, number: 1)], name: "Bench (synthetic)")
        let screen = PhoneGymWorkout.make(now, among: [now, before], clock: utc)
        XCTAssertEqual(screen.bests.map(\.text), ["New best on Bench (synthetic): est. 1RM 40 kg each"])
    }

    // MARK: Fix round 1: the workout as the phone holds it

    private struct Gym {
        let watch: AppDatabase
        let phone: AppDatabase
        let plan: SeededPlan
    }

    /// The synthetic bench press plan: three working slots, no warm-up.
    private func makeGym(_ folder: StoreFolder) throws -> Gym {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        return Gym(watch: watch, phone: phone, plan: try watch.seedSyntheticPlan(token: UUID(), plan: .benchPress))
    }

    /// `minutes` after 12:00 on `dayIndex` days after Monday.
    private func at(_ dayIndex: Int64, _ minutes: Int64) -> Int64 {
        monday + dayIndex * day + 12 * 60 * minute + minutes * minute
    }

    private func start(_ gym: Gym, _ dayIndex: Int64) throws -> StartedWorkout {
        try gym.watch.startWorkout(token: UUID(), plannedSessionID: gym.plan.plannedSessionID, nowMs: at(dayIndex, 0))
    }

    @discardableResult
    private func log(
        _ gym: Gym, _ started: StartedWorkout, slot: Int, _ kilograms: Int64, _ reps: Int64, at nowMs: Int64
    ) throws -> SetRecord {
        try gym.watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[slot].occurrenceID,
            values: SetValues(weightGrams: kilograms * 1_000, reps: reps, rir: nil), nowMs: nowMs)
    }

    private func finish(_ gym: Gym, _ started: StartedWorkout, at nowMs: Int64) throws {
        _ = try gym.watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: nowMs)
    }

    /// The finished earlier workout: 28 kg × 10, 37,330 g.
    private func before(_ gym: Gym) throws {
        let started = try start(gym, 0)
        try log(gym, started, slot: 0, 28, 10, at: at(0, 1))
        try finish(gym, started, at: at(0, 40))
    }

    /// The screen of `started` once the phone has every operation the watch sent.
    private func screen(_ gym: Gym, _ started: StartedWorkout) throws -> PhoneGymWorkout {
        try sync(gym.watch, gym.phone)
        let read = try gym.phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first { item -> Bool in item.workoutID == started.workoutID })
        return PhoneGymWorkout.make(workout, among: read.workouts, clock: utc)
    }

    /// The labels of the rows marked best.
    private func marked(_ screen: PhoneGymWorkout) -> [String] {
        (screen.detail.exercises.first?.rows ?? []).filter { row -> Bool in
            row.note?.hasPrefix(GymWorkoutText.best) == true
        }.map(\.label)
    }

    func testAWorkoutStillOpenShowsNoBestUntilItIsFinished() throws {
        let folder = try StoreFolder()
        let gym = try makeGym(folder)
        try before(gym)
        let now = try start(gym, 2)
        // 40,000 g, above 37,330 g, while the workout is open.
        try log(gym, now, slot: 0, 30, 10, at: at(2, 1))
        var shown = try screen(gym, now)
        XCTAssertFalse(shown.detail.isFinished)
        XCTAssertEqual(shown.bests, [])
        XCTAssertEqual(marked(shown), [])
        try finish(gym, now, at: at(2, 40))
        shown = try screen(gym, now)
        XCTAssertEqual(shown.bests.map(\.text), ["New best on Dumbbell bench press: est. 1RM 40 kg each"])
        XCTAssertEqual(marked(shown), ["Set 1"])
    }

    func testACorrectedSetChangesTheOutcome() throws {
        let folder = try StoreFolder()
        let gym = try makeGym(folder)
        try before(gym)
        let now = try start(gym, 2)
        let logged = try log(gym, now, slot: 0, 30, 10, at: at(2, 1))
        try finish(gym, now, at: at(2, 40))
        XCTAssertEqual(marked(try screen(gym, now)), ["Set 1"])
        // Corrected to 27 kg × 10: 36,000 g, below 37,330 g.
        _ = try gym.watch.correctSet(
            token: UUID(), attemptID: logged.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 27_000, reps: 10, rir: nil), nowMs: at(2, 50))
        var shown = try screen(gym, now)
        XCTAssertEqual(shown.bests, [])
        XCTAssertEqual(marked(shown), [])
        // Corrected again to 31 kg × 10: 41,330 g.
        _ = try gym.watch.correctSet(
            token: UUID(), attemptID: logged.attemptID, expectedRevision: 2,
            values: SetValues(weightGrams: 31_000, reps: 10, rir: nil), nowMs: at(2, 55))
        shown = try screen(gym, now)
        XCTAssertEqual(shown.bests.map(\.text), ["New best on Dumbbell bench press: est. 1RM 41.33 kg each"])
        XCTAssertEqual(marked(shown), ["Set 1"])
    }

    func testOfEqualSetsTheFirstConfirmedWinsAfterASetIsRemovedAndLoggedAgain() throws {
        let folder = try StoreFolder()
        let gym = try makeGym(folder)
        try before(gym)
        let now = try start(gym, 2)
        let first = try log(gym, now, slot: 0, 30, 10, at: at(2, 1))
        try log(gym, now, slot: 1, 30, 10, at: at(2, 4))
        try finish(gym, now, at: at(2, 40))
        XCTAssertEqual(marked(try screen(gym, now)), ["Set 1"], "equal sets: set 1 was confirmed first")
        // Set 1 removed and logged again, the same 30 kg × 10: set 2 is now the one confirmed first.
        _ = try gym.watch.voidSet(token: UUID(), attemptID: first.attemptID, expectedRevision: 1, nowMs: at(2, 50))
        try log(gym, now, slot: 0, 30, 10, at: at(2, 52))
        let shown = try screen(gym, now)
        XCTAssertEqual(marked(shown), ["Set 2"])
        XCTAssertEqual(shown.bests.count, 1, "one best per lift")
    }

    /// Fix round 2: first confirmed is by the writer's operation sequence, not the watch's clock. Set 1 confirmed at
    /// 12:05, the clock set back, then an equal set 2 at 12:04: set 1 keeps "best".
    func testAWatchClockSetBackDoesNotMoveTheBestToALaterEqualSet() throws {
        let folder = try StoreFolder()
        let gym = try makeGym(folder)
        try before(gym)
        let now = try start(gym, 2)
        try log(gym, now, slot: 0, 30, 10, at: at(2, 5))
        try log(gym, now, slot: 1, 30, 10, at: at(2, 4))
        try finish(gym, now, at: at(2, 40))
        let shown = try screen(gym, now)
        XCTAssertEqual(marked(shown), ["Set 1"])
        XCTAssertEqual(shown.bests.count, 1)
        // What the phone read: set 2 has the earlier time and the later sequence; set 3 was not logged.
        let read = try gym.phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first { item -> Bool in item.workoutID == now.workoutID })
        let slots = try XCTUnwrap(workout.exercises.first?.slots)
        let times: [Int64?] = [at(2, 5), at(2, 4), nil]
        XCTAssertEqual(slots.map(\.confirmedAtMs), times)
        let first = try XCTUnwrap(slots[0].confirmedSequence)
        let second = try XCTUnwrap(slots[1].confirmedSequence)
        XCTAssertLessThan(first, second)
        XCTAssertNil(slots[2].confirmedSequence)
    }
}
