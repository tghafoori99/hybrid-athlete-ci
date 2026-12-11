import Foundation
import XCTest
@testable import TrainingStore

/// UI2-3, UIH-T2: `NewBest`, the best-ever banner of a gym workout. Every estimate below is worked out by hand with
/// Epley (`strength.e1rm_epley.v1`): weight × (30 + reps) / 30, rounded once to 10 g. Synthetic workouts only.
final class NewBestTests: XCTestCase {
    private let minute: Int64 = 60_000
    private let day: Int64 = 86_400_000
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000

    // MARK: Fixtures

    private struct Lift {
        let key: String
        let equipment: String
        let convention: LoadConvention
        let implements: Int64
    }

    private let dumbbellBench = Lift(key: "db-bench-press", equipment: "two-dumbbells", convention: .perDumbbell, implements: 2)

    private func set(_ kilograms: Int64, _ reps: Int64, number: Int64 = 1) -> SummarySet {
        SummarySet(
            attemptID: UUID(), occurrenceID: UUID(), ordinal: number, number: number, isExtra: false, revision: 1,
            weightGrams: kilograms * 1_000, reps: reps, rir: nil)
    }

    private func exercise(_ lift: Lift, _ sets: [SummarySet], warmups: [SummarySet] = [])
        -> (ExerciseSummary, PhoneExerciseRead)
    {
        let id = UUID()
        let summary = ExerciseSummary(
            performedExerciseID: id, exerciseKey: lift.key, loadConvention: lift.convention,
            implementCount: lift.implements, plannedSetCount: Int64(sets.count), sets: sets,
            loggedPlannedSetCount: Int64(sets.count), extraSets: [], warmups: warmups, totalReps: 0,
            volumeGramReps: nil, isComplete: true, methodID: "", dataRevision: 1, progression: "")
        let performed = PhoneExerciseRead(
            performedExerciseID: id, exerciseKey: lift.key, equipmentKey: lift.equipment,
            loadConvention: lift.convention, implementCount: lift.implements, slots: [], lastWorkingSetAtMs: nil)
        return (summary, performed)
    }

    /// Started at 12:00 on `dayIndex` days after Monday; finished an hour later unless `finished` is false.
    private func workout(_ dayIndex: Int64, finished: Bool = true, _ exercises: [(ExerciseSummary, PhoneExerciseRead)])
        -> PhoneWorkoutRead
    {
        let id = UUID()
        let startedAtMs = monday + dayIndex * day + 12 * 60 * minute
        return PhoneWorkoutRead(
            workoutID: id, planName: nil, startedAtMs: startedAtMs,
            finishedAtMs: finished ? startedAtMs + 60 * minute : nil,
            summary: WorkoutSummary(
                workoutID: id, status: finished ? .finished : .active, dataRevision: 1,
                exercises: exercises.map { item -> ExerciseSummary in item.0 }, totalReps: 0, volumeGramReps: nil,
                isComplete: true),
            exercises: exercises.map { item -> PhoneExerciseRead in item.1 }, lastUpdatedAtMs: nil, missingCount: 0,
            deferredCount: 0, refusedCount: 0)
    }

    /// Newest start first, as `PhoneStoreRead` holds them.
    private func newestFirst(_ workouts: [PhoneWorkoutRead]) -> [PhoneWorkoutRead] {
        workouts.sorted { one, other -> Bool in one.startedAtMs > other.startedAtMs }
    }

    // MARK: The hand-worked estimates

    func testTheEstimatesUsedHereAreWorkedOutByHand() {
        func grams(_ kilograms: Int64, _ reps: Int64) -> Int64? {
            OneRepMaxEstimate.make(weightGrams: kilograms * 1_000, reps: reps, convention: .perDumbbell)?.grams
        }
        // 30 kg × 10: 30,000 × 40 = 1,200,000; + 150 = 1,200,150; ÷ 300 = 4,000; × 10 = 40,000 g.
        XCTAssertEqual(grams(30, 10), Int64(40_000))
        // 28 kg × 10: 28,000 × 40 = 1,120,000; + 150 = 1,120,150; ÷ 300 = 3,733; × 10 = 37,330 g.
        XCTAssertEqual(grams(28, 10), Int64(37_330))
        // 30 kg × 9: 30,000 × 39 = 1,170,000; + 150 = 1,170,150; ÷ 300 = 3,900; × 10 = 39,000 g.
        XCTAssertEqual(grams(30, 9), Int64(39_000))
        // 31 kg × 10: 31,000 × 40 = 1,240,000; + 150 = 1,240,150; ÷ 300 = 4,133; × 10 = 41,330 g.
        XCTAssertEqual(grams(31, 10), Int64(41_330))
        // 32 kg × 8: 32,000 × 38 = 1,216,000; + 150 = 1,216,150; ÷ 300 = 4,053; × 10 = 40,530 g.
        XCTAssertEqual(grams(32, 8), Int64(40_530))
        // 40 kg × 1 is the weight lifted: 40,000 g.
        XCTAssertEqual(grams(40, 1), Int64(40_000))
        // 50 kg × 5: 50,000 × 35 = 1,750,000; + 150 = 1,750,150; ÷ 300 = 5,833; × 10 = 58,330 g.
        XCTAssertEqual(grams(50, 5), Int64(58_330))
        // 27 kg × 10: 27,000 × 40 = 1,080,000; + 150 = 1,080,150; ÷ 300 = 3,600; × 10 = 36,000 g.
        XCTAssertEqual(grams(27, 10), Int64(36_000))
    }

    // MARK: UIH-T2

    func testASetAboveTheEarlierBestIsANewBest() {
        let before = workout(0, [exercise(dumbbellBench, [set(28, 10)])])
        let first = set(30, 10, number: 1)
        let second = set(30, 9, number: 2)
        let now = workout(2, [exercise(dumbbellBench, [first, second])])
        let all = newestFirst([before, now])
        let bests = NewBest.all(now, among: all)
        XCTAssertEqual(bests.count, 1)
        XCTAssertEqual(bests.first?.occurrenceID, first.occurrenceID)
        XCTAssertEqual(bests.first?.estimate.grams, Int64(40_000))
        XCTAssertEqual(bests.first?.previous.grams, Int64(37_330))
        XCTAssertEqual(bests.first?.estimate.method, "strength.e1rm_epley.v1")
        XCTAssertEqual(bests.first?.performedExerciseID, now.exercises.first?.performedExerciseID)
        XCTAssertTrue(NewBest.isNewBest(first.occurrenceID, in: now, among: all))
        XCTAssertFalse(NewBest.isNewBest(second.occurrenceID, in: now, among: all))
    }

    func testTheFirstEverSetIsNoNewBest() {
        let only = set(30, 10)
        let now = workout(0, [exercise(dumbbellBench, [only])])
        XCTAssertEqual(NewBest.all(now, among: [now]), [])
        XCTAssertFalse(NewBest.isNewBest(only.occurrenceID, in: now, among: [now]))
    }

    func testAnEqualEstimateIsNoNewBest() {
        // 40 kg × 1 and 30 kg × 10 are both 40,000 g.
        let before = workout(0, [exercise(dumbbellBench, [set(40, 1)])])
        let same = set(30, 10)
        let now = workout(2, [exercise(dumbbellBench, [same])])
        XCTAssertFalse(NewBest.isNewBest(same.occurrenceID, in: now, among: newestFirst([before, now])))
        XCTAssertEqual(NewBest.all(now, among: newestFirst([before, now])), [])
    }

    func testOfEqualSetsTheFirstIsTheNewBest() {
        let before = workout(0, [exercise(dumbbellBench, [set(28, 10)])])
        let first = set(30, 10, number: 1)
        let again = set(30, 10, number: 2)
        let now = workout(2, [exercise(dumbbellBench, [first, again])])
        let all = newestFirst([before, now])
        XCTAssertTrue(NewBest.isNewBest(first.occurrenceID, in: now, among: all))
        XCTAssertFalse(NewBest.isNewBest(again.occurrenceID, in: now, among: all))
    }

    func testTheEarlierBestIsTheHighestEarlierEstimate() {
        // One earlier workout with 37,330 g and 41,330 g: the earlier best is 41,330 g, above 40,000 g.
        let before = workout(0, [exercise(dumbbellBench, [set(28, 10), set(31, 10, number: 2)])])
        let now = workout(2, [exercise(dumbbellBench, [set(30, 10)])])
        XCTAssertEqual(NewBest.all(now, among: newestFirst([before, now])), [])
    }

    func testWarmUpsNeverCountNowOrBefore() {
        // An earlier warm-up of 58,330 g does not raise the earlier best of 37,330 g.
        let before = workout(0, [exercise(dumbbellBench, [set(28, 10)], warmups: [set(50, 5)])])
        let working = set(30, 10)
        let now = workout(2, [exercise(dumbbellBench, [working])])
        let all = newestFirst([before, now])
        XCTAssertTrue(NewBest.isNewBest(working.occurrenceID, in: now, among: all))
        // A warm-up of 58,330 g now is no best; the working set of 36,000 g is below 37,330 g.
        let warmup = set(50, 5)
        let lighter = workout(3, [exercise(dumbbellBench, [set(27, 10)], warmups: [warmup])])
        let withLighter = newestFirst([before, lighter])
        XCTAssertEqual(NewBest.all(lighter, among: withLighter), [])
        XCTAssertFalse(NewBest.isNewBest(warmup.occurrenceID, in: lighter, among: withLighter))
    }

    func testOtherEquipmentIsAnotherLift() {
        // The same exercise and load convention on a cable and on a machine.
        let cable = Lift(key: "row", equipment: "cable", convention: .machineStack, implements: 1)
        let machine = Lift(key: "row", equipment: "machine", convention: .machineStack, implements: 1)
        let onMachine = workout(0, [exercise(machine, [set(31, 10)])])
        let onCable = workout(1, [exercise(cable, [set(28, 10)])])
        let best = set(30, 10)
        let now = workout(2, [exercise(cable, [best])])
        let all = newestFirst([onMachine, onCable, now])
        XCTAssertTrue(NewBest.isNewBest(best.occurrenceID, in: now, among: all))
        XCTAssertEqual(NewBest.all(now, among: all).first?.previous.grams, Int64(37_330))
        // Without the cable workout the machine's 41,330 g is not this lift's: a first time, no best.
        XCTAssertEqual(NewBest.all(now, among: newestFirst([onMachine, now])), [])
    }

    func testAnotherLoadConventionIsAnotherLift() {
        let each = Lift(key: "curl", equipment: "dumbbells", convention: .perDumbbell, implements: 2)
        let total = Lift(key: "curl", equipment: "dumbbells", convention: .total, implements: 2)
        let counted = workout(0, [exercise(total, [set(31, 10)])])
        let before = workout(1, [exercise(each, [set(28, 10)])])
        let best = set(30, 10)
        let now = workout(2, [exercise(each, [best])])
        let all = newestFirst([counted, before, now])
        XCTAssertTrue(NewBest.isNewBest(best.occurrenceID, in: now, among: all))
        XCTAssertEqual(NewBest.all(now, among: newestFirst([counted, now])), [])
    }

    func testOnlyEarlierFinishedWorkoutsCount() {
        let before = workout(0, [exercise(dumbbellBench, [set(28, 10)])])
        // Not finished, though earlier and heavier: 40,530 g.
        let open = workout(1, finished: false, [exercise(dumbbellBench, [set(32, 8)])])
        let best = set(30, 10)
        let now = workout(2, [exercise(dumbbellBench, [best])])
        // Later and heavier: it does not take away a best that was one when it was lifted.
        let later = workout(4, [exercise(dumbbellBench, [set(32, 8)])])
        let all = newestFirst([before, open, now, later])
        XCTAssertTrue(NewBest.isNewBest(best.occurrenceID, in: now, among: all))
        XCTAssertEqual(NewBest.all(now, among: all).first?.previous.grams, Int64(37_330))
        // The later one beats 40,000 g.
        XCTAssertEqual(NewBest.all(later, among: all).first?.estimate.grams, Int64(40_530))
        XCTAssertEqual(NewBest.all(later, among: all).first?.previous.grams, Int64(40_000))
    }

    func testABodyweightExerciseHasNoBest() {
        let pullUp = Lift(key: "pull-up", equipment: "bar", convention: .bodyweightPlus, implements: 1)
        let before = workout(0, [exercise(pullUp, [set(5, 8)])])
        let now = workout(2, [exercise(pullUp, [set(10, 8)])])
        XCTAssertEqual(NewBest.all(now, among: newestFirst([before, now])), [])
    }

    func testEachLiftHasItsOwnBestInTheWorkoutsOrder() {
        let row = Lift(key: "db-row", equipment: "two-dumbbells", convention: .perDumbbell, implements: 2)
        let before = workout(0, [exercise(row, [set(28, 10)]), exercise(dumbbellBench, [set(28, 10)])])
        let rowBest = set(31, 10)
        let benchBest = set(30, 10)
        let now = workout(2, [exercise(dumbbellBench, [benchBest]), exercise(row, [rowBest])])
        let bests = NewBest.all(now, among: newestFirst([before, now]))
        XCTAssertEqual(bests.map(\.occurrenceID), [benchBest.occurrenceID, rowBest.occurrenceID])
        XCTAssertEqual(bests.map(\.estimate.grams), [Int64(40_000), Int64(41_330)])
    }
}
