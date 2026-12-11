import Foundation
import XCTest
@testable import TrainingStore

/// UI2-2: when each library workout was last trained, for the Plan tab's workout tiles. Synthetic workouts only.
final class BlockWeekLoadTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    /// Starts the watch's next workout at `nowMs`, logs one set if asked, finishes it and brings it to the phone.
    private func train(_ watch: AppDatabase, _ phone: AppDatabase, at nowMs: Int64, logsASet: Bool) throws {
        let started = try startNext(watch, nowMs: nowMs)
        if logsASet {
            _ = try watch.confirmSet(
                token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(10, weight: 20_000),
                nowMs: nowMs + 100)
        }
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: nowMs + 500)
        try syncOperations(watch, phone)
    }

    func testTheLastTimeAWorkoutWasTrainedIsFromAnyVersionAndNeedsALoggedSet() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try phone.lastTrainedWorkouts(), [:], "never trained")

        try train(watch, phone, at: 1_000, logsASet: true)
        let first: Int64 = 1_000
        XCTAssertEqual(try phone.lastTrainedWorkouts(), [workout.id: first])

        // A new version of the same workout, trained later: it is still the same workout.
        var edited = workout
        edited.lines[0].workingSets = 4
        try phone.saveWorkout(edited, nowMs: 2_000)
        try deliverPlan(phone, watch)
        try train(watch, phone, at: 5_000, logsASet: true)
        let second: Int64 = 5_000
        XCTAssertEqual(try phone.lastTrainedWorkouts(), [workout.id: second])

        // Finished without a set: no training, as in Progress.
        try train(watch, phone, at: 9_000, logsASet: false)
        XCTAssertEqual(try phone.lastTrainedWorkouts(), [workout.id: second])

        // A workout of the library that was never trained has no day.
        let other = WorkoutDetails(name: "Day 2 (synthetic)", lines: [WorkoutLine(PlanSample.pull)])
        try phone.saveWorkout(other, nowMs: 10_000)
        XCTAssertNil(try phone.lastTrainedWorkouts()[other.id])
    }

    /// The key the Plan tab reads the last days again on changes only when a workout that counts finishes: not when
    /// it starts or gets its first set, and also when the watch's clock went back so that the finish is earlier than
    /// the set. It stays when nothing a last day depends on changed.
    func testTheKeyChangesOnlyWhenAWorkoutThatCountsFinishesWhateverTheClocks() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try deliverPlan(phone, watch)
        let empty = LastTrainedKey(try phone.phoneStoreRead())

        let started = try startNext(watch, nowMs: 5_000)
        try syncOperations(watch, phone)
        XCTAssertEqual(LastTrainedKey(try phone.phoneStoreRead()), empty, "a start changes no last day")
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(10, weight: 20_000),
            nowMs: 6_000)
        try syncOperations(watch, phone)
        XCTAssertEqual(LastTrainedKey(try phone.phoneStoreRead()), empty, "nor does a set before the finish")
        XCTAssertEqual(try phone.lastTrainedWorkouts(), [:], "not finished yet")

        // The clock went back: the finish is earlier than the set.
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 5_500)
        try syncOperations(watch, phone)
        let finished = LastTrainedKey(try phone.phoneStoreRead())
        XCTAssertNotEqual(finished, empty, "it finished with a set")
        let startedAt: Int64 = 5_000
        XCTAssertEqual(try phone.lastTrainedWorkouts(), [workout.id: startedAt])
        XCTAssertEqual(LastTrainedKey(try phone.phoneStoreRead()), finished, "nothing changed")

        // A workout finished without a set counts for nothing.
        let other = try startNext(watch, nowMs: 9_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: other.workoutID, nowMs: 9_500)
        try syncOperations(watch, phone)
        XCTAssertEqual(LastTrainedKey(try phone.phoneStoreRead()), finished)
    }

    /// The cache reads only when the key changed. While the training read fails there is no key: nothing is known and
    /// no day is kept, so a workout that finishes between two failed reads is never hidden behind an old day.
    func testAFinishBetweenTwoFailedReadsIsNeverHiddenBehindAnOldDay() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try deliverPlan(phone, watch)
        var reads = 0
        func read() throws -> [UUID: Int64] {
            reads += 1
            return try phone.lastTrainedWorkouts()
        }
        var cache = LastTrainedCache()
        XCTAssertNil(cache.days, "not read yet")

        try train(watch, phone, at: 1_000, logsASet: true)
        let first = LastTrainedKey(try phone.phoneStoreRead())
        cache.update(for: first, read: read)
        let firstDay: Int64 = 1_000
        XCTAssertEqual(cache.days, [workout.id: firstDay])
        cache.update(for: LastTrainedKey(try phone.phoneStoreRead()), read: read)
        XCTAssertEqual(reads, 1, "the same key: no second read")

        // The training read fails, a workout finishes, the read still fails.
        cache.update(for: nil, read: read)
        XCTAssertNil(cache.days, "no key: not known, and no day kept")
        try train(watch, phone, at: 5_000, logsASet: true)
        cache.update(for: nil, read: read)
        XCTAssertNil(cache.days)
        XCTAssertEqual(reads, 1, "nothing is read without a key")

        // The read works again: the new day, not the old one.
        cache.update(for: LastTrainedKey(try phone.phoneStoreRead()), read: read)
        let secondDay: Int64 = 5_000
        XCTAssertEqual(cache.days, [workout.id: secondDay])
        XCTAssertEqual(reads, 2)

        // A failed read of the days is not kept as known: the next update reads again, even with the same key.
        let same = LastTrainedKey(try phone.phoneStoreRead())
        var failing = LastTrainedCache()
        failing.update(for: same) { throw StoreError.storage("injected failure") }
        XCTAssertNil(failing.days)
        failing.update(for: same, read: read)
        XCTAssertEqual(failing.days, [workout.id: secondDay])
    }
}
