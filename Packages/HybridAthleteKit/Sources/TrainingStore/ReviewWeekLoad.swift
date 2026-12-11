import Foundation

// UI2-4: the block review's week rings (`docs/design/screens-v2.md` section 6, S10). Each week of the block: its done
// load, as the review and Progress sum it (`load.session_rpe.v1`), against its planned load (`load.planned.v1`). Worked
// out again on every read and never stored. Nothing here is a new sum: both sides are the existing ones.

/// One week of a block, for its ring.
public struct ReviewWeekLoad: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A week the review counts.
        case done
        /// The week of today, while the block runs.
        case now
        /// A week still to come.
        case planned
    }

    /// From 1.
    public let number: Int
    public let kind: Kind
    /// The load of the week's sessions, as the review's own weeks have it. Nil when none is rated, and for a week
    /// still to come.
    public let done: Int64?
    /// `plannedLoad(week)`, with an approved move counted once. Nil when the plan could not be read.
    public let planned: Int64?
    public let isLighter: Bool

    /// Done ÷ planned, clamped at 1; 0 when no session is rated. Nil for a week still to come, and without a planned
    /// load to hold it against.
    public var fraction: Double? {
        guard kind != .planned, let planned, planned > 0 else { return nil }
        return min(Double(done ?? 0) / Double(planned), 1)
    }
}

extension BlockReviewRead {
    /// Every week of the block, the first first. The weeks the review counts are done; while the block runs, the week
    /// of today is now and those after it are planned. `gymMinutes` is `PlannedLoad.gymMinutes` of the library: nil
    /// when it could not be read, and then no week has a planned load. Empty while the review has no week.
    public func weekLoads(
        nowMs: Int64, timeZone: TimeZone, efforts: TypicalEffort = .defaults, gymMinutes: [UUID: Int64]?
    ) -> [ReviewWeekLoad] {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        guard let review = review(today: today, timeZone: timeZone) else { return [] }
        let count = max(0, block.lastDay.days(since: block.startDay)) / 7 + 1
        return (0..<count).map { index -> ReviewWeekLoad in
            let monday = block.startDay.adding(7 * index)
            let planned = gymMinutes.flatMap { minutes -> Int64? in
                PlannedLoad.plannedLoad(
                    week: monday, block: block, moves: facts.moves, efforts: efforts, gymMinutes: minutes)?.total
            }
            var kind = ReviewWeekLoad.Kind.planned
            var done: Int64?
            if index < review.weeks.count {
                kind = .done
                done = review.weeks[index].training.total.load
            } else if review.isSoFar, index == review.weeks.count {
                // The review as it will be once this week is whole: the same sums, with the sessions of this week
                // up to now. One dated later is not done yet, though it is stored.
                kind = .now
                let ahead = BlockReview.make(block, facts.until(nowMs), today: monday.adding(7), timeZone: timeZone)
                done = ahead.flatMap { whole -> Int64? in
                    whole.weeks.count > index ? whole.weeks[index].training.total.load : nil
                }
            }
            return ReviewWeekLoad(
                number: index + 1, kind: kind, done: done, planned: planned, isLighter: index == BlockRules.lighterWeek)
        }
    }
}

extension BlockReviewFacts {
    /// The same facts without the sessions that start after `nowMs`.
    func until(_ nowMs: Int64) -> BlockReviewFacts {
        BlockReviewFacts(
            records: records,
            workouts: workouts.filter { workout -> Bool in workout.startedAtMs <= nowMs },
            runs: HealthRunsRead(
                runs: runs.runs.filter { run -> Bool in run.startedAtMs <= nowMs }, decisions: runs.decisions,
                status: runs.status),
            awaitsRuns: awaitsRuns, efforts: efforts,
            bjj: bjj.filter { session -> Bool in session.entry.startedAtMs <= nowMs },
            moves: moves, eased: eased)
    }
}
