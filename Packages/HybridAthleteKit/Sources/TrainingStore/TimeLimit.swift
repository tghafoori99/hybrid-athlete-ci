import Foundation
import GRDB

// F3-03: the time limit of a running workout. Kept on the watch, with the workout, so that a
// restart keeps it. It changes no set and no exercise and is not sent to the phone; what is left
// out because of it is a change like any other (`changeWorkout`).

extension AppDatabase {
    /// Sets the limit of the active workout in minutes, or removes it.
    public func setTimeLimit(workoutID: UUID, minutes: Int64?) throws {
        try requireWatch()
        if let minutes, !(1...600).contains(minutes) { throw StoreError.invalid("the time limit is out of range") }
        try transaction("setTimeLimit") { db -> Void in
            let status = try String.fetchOne(
                db, sql: "SELECT status FROM workout WHERE id = ?", arguments: [workoutID.uuidString])
            guard status == WorkoutStatus.active.rawValue else { throw StoreError.conflict("the workout is not running") }
            if let minutes {
                try db.execute(
                    sql: """
                        INSERT INTO workout_time_limit (workout_id, minutes) VALUES (?, ?)
                        ON CONFLICT (workout_id) DO UPDATE SET minutes = excluded.minutes
                        """,
                    arguments: [workoutID.uuidString, minutes])
            } else {
                try db.execute(
                    sql: "DELETE FROM workout_time_limit WHERE workout_id = ?", arguments: [workoutID.uuidString])
            }
        }
    }

    public func timeLimit(workoutID: UUID) throws -> Int64? {
        try dbQueue.read { db -> Int64? in
            try Int64.fetchOne(
                db, sql: "SELECT minutes FROM workout_time_limit WHERE workout_id = ?", arguments: [workoutID.uuidString])
        }
    }
}
