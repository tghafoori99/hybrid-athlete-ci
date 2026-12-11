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
}
