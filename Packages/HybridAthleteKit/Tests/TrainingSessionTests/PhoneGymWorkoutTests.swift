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
}
