import Foundation
import GRDB

// F5-03: everything the coach's tools are worked out from. One read transaction, and no write: the same rows that
// Progress, the training block and its review are made from, read by the same functions. Heart rate and energy of
// gym workouts and the owner's BJJ notes are in no tool.

public struct CoachRead: Equatable, Sendable {
    public let nowMs: Int64
    public let today: TrainingDay
    public let timeZone: TimeZone
    /// Exercises and workouts, as in `BlockFacts`.
    public let library: PlanLibrary
    /// Per exercise, what the watch would offer instead.
    public let alternatives: [String: [SwapOption]]
    /// The active block. Nil without one.
    public let block: BlockFacts?
    /// The running block once a whole week of it is over, otherwise the newest one that is over.
    public let review: BlockReviewRead?
    /// The finished ones, newest first.
    public let workouts: [PhoneWorkoutRead]
    public let runs: HealthRunsRead
    public let efforts: SessionEfforts
    public let bjj: [BJJSession]
}

extension AppDatabase {
    /// Read-only and one read transaction.
    public func coachRead(timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()) throws -> CoachRead {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        return try dbQueue.read { db -> CoachRead in
            let library = try SuggestionRecords.library(db)
            var alternatives: [String: [SwapOption]] = [:]
            let ids = library.exercises.map { exercise -> String in exercise.id }
            for item in try PlanPublishing.alternatives(db, of: ids) { alternatives[item.exerciseID] = item.options }
            let blocks = try ReviewRecords.blocks(db)
            let reviewed = blocks.soFar(on: today) ?? blocks.past(on: today).first
            return CoachRead(
                nowMs: nowMs, today: today, timeZone: timeZone, library: library, alternatives: alternatives,
                block: try SuggestionRecords.facts(db, nowMs: nowMs, timeZone: timeZone),
                review: try reviewed.map { block -> BlockReviewRead in try Self.blockReview(db, block.id) },
                // All of them, whatever their day is.
                workouts: try ReviewRecords.workouts(db, from: TrainingDay(number: 0), to: TrainingDay(number: 100_000)),
                runs: try Self.healthRunsRead(db), efforts: try Self.sessionEfforts(db), bjj: try Self.bjjSessions(db))
        }
    }
}
