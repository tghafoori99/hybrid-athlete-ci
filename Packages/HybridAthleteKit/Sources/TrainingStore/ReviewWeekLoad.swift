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
    /// when it could not be read, and then no week has a planned load. Each week is planned with the typical efforts
    /// read with the review (UI2-5, D-V2-01). Empty while the review has no week.
    public func weekLoads(nowMs: Int64, timeZone: TimeZone, gymMinutes: [UUID: Int64]?) -> [ReviewWeekLoad] {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        guard let review = review(today: today, timeZone: timeZone) else { return [] }
        let count = max(0, block.lastDay.days(since: block.startDay)) / 7 + 1
        return (0..<count).map { index -> ReviewWeekLoad in
            let monday = block.startDay.adding(7 * index)
            let planned = gymMinutes.flatMap { minutes -> Int64? in
                PlannedLoad.plannedLoad(
                    week: monday, block: block, moves: facts.moves, efforts: typicalEfforts, gymMinutes: minutes)?.total
            }
            var kind = ReviewWeekLoad.Kind.planned
            var done: Int64?
            if index < review.weeks.count {
                kind = .done
                done = review.weeks[index].training.total.load
            } else if review.isSoFar, index == review.weeks.count {
                // The review as it will be once this week is whole: the same sums, with the sessions of this week
                // that ended by now. One that is still going on, or is dated later, is not done yet.
                kind = .now
                let ahead = BlockReview.make(block, facts, today: monday.adding(7), timeZone: timeZone, doneByMs: nowMs)
                done = ahead.flatMap { whole -> Int64? in
                    whole.weeks.count > index ? whole.weeks[index].training.total.load : nil
                }
            }
            return ReviewWeekLoad(
                number: index + 1, kind: kind, done: done, planned: planned, isLighter: index == BlockRules.lighterWeek)
        }
    }
}

/// A session as Progress resolves it, runs after the ledger's answers and their efforts, with the moment it ended:
/// a workout's finish, a run's end, BJJ's start plus its minutes.
struct EndedSession {
    let session: SportSession
    let endMs: Int64

    /// Nil counts every session.
    func isEnded(by doneByMs: Int64?) -> Bool {
        guard let doneByMs else { return true }
        return endMs <= doneByMs
    }

    /// Gym, runs, BJJ, in the order `BlockReview` sums them. `runs` are `SportSession.runs` of `ledger`: its counted
    /// runs in its order, or none while running is not known.
    static func all(_ facts: BlockReviewFacts, runs: [SportSession], ledger: RunLedger) -> [EndedSession] {
        let gym = facts.workouts.flatMap { workout -> [EndedSession] in
            SportSession.gym([workout], efforts: facts.efforts).map { session -> EndedSession in
                EndedSession(session: session, endMs: workout.finishedAtMs ?? session.startedAtMs)
            }
        }
        let ran = zip(ledger.countedRuns, runs).map { run, session -> EndedSession in
            EndedSession(session: session, endMs: run.endedAtMs)
        }
        let bjj = facts.bjj.flatMap { item -> [EndedSession] in
            SportSession.bjj([item]).map { session -> EndedSession in
                EndedSession(session: session, endMs: item.entry.startedAtMs + item.entry.totalMinutes * 60_000)
            }
        }
        return gym + ran + bjj
    }
}
