import Foundation

// F5-02 and F5-05: a missed session that an approved suggestion planned again stays on its day, so the block has it
// twice. It is one commitment: the new session stands for it, and it is done if either one is. This is the only
// place that tells which sessions belong together.

/// An approved suggestion that gave the sessions of one day another day.
public struct BlockMove: Equatable, Sendable {
    /// The version the approval made.
    public let versionID: UUID
    public let from: TrainingDay
    public let to: TrainingDay
    /// They were missed on `from` and still are there (S2). Otherwise they only changed their day (S1).
    public let wasMissed: Bool
}

/// A session's place in a block.
struct BlockPlace: Hashable, Sendable {
    /// Counted from the block's first day.
    let day: Int
    /// In the order of the day.
    let index: Int
}

/// What counts once, however often it was planned.
struct BlockCommitment: Equatable, Sendable {
    let session: BlockSession
    let state: BlockSessionState
}

extension TrainingBlock {
    /// The sessions that were planned again, each with the place of its new one. `days` are the block's days as they
    /// are now, and `moves` is in the order of approval.
    ///
    /// The approved version says which sessions went. A new session that another suggestion moved is looked for on
    /// the day it went to. One that was changed since is the same if it still is of the same kind. If it was taken
    /// out, the missed session has no entry and counts by itself.
    ///
    /// Of two equal sessions on the missed day, one that is not in `done` was the missed one.
    func plannedAgain(
        _ moves: [BlockMove], in days: [[BlockSession]], done: Set<BlockPlace> = []
    ) -> [BlockPlace: BlockPlace] {
        func places(_ day: TrainingDay, _ isWanted: (BlockSession) -> Bool) -> [BlockPlace] {
            let number = day.days(since: startDay)
            guard days.indices.contains(number) else { return [] }
            return days[number].indices.filter { index -> Bool in isWanted(days[number][index]) }
                .map { index -> BlockPlace in BlockPlace(day: number, index: index) }
        }
        var found: [BlockPlace: BlockPlace] = [:]
        // The newest first: a day that became free again belongs to the last move there.
        for (number, move) in moves.enumerated().reversed() where move.wasMissed {
            let moved = sessions(of: move)
            let later = Array(moves.dropFirst(number + 1))
            var new = [BlockPlace?](repeating: nil, count: moved.count)
            // An equal session first, so that it is not taken for one that was changed.
            for isEqual in [true, false] {
                for (index, session) in moved.enumerated() where new[index] == nil {
                    let there = places(day(of: session, from: move.to, later)) { other -> Bool in
                        isEqual ? other == session : Self.isAlike(other, session)
                    }
                    new[index] = there.first { place -> Bool in !new.contains(place) && !found.values.contains(place) }
                }
            }
            for (session, place) in zip(moved, new) {
                let old = places(move.from) { other -> Bool in other == session }
                    .filter { item -> Bool in found[item] == nil }
                guard let place, let missed = old.first(where: { item -> Bool in !done.contains(item) }) ?? old.first,
                      place.day > missed.day
                else { continue }
                found[missed] = place
            }
        }
        return found
    }

    /// The sessions of every day, each commitment once: a session that was planned again is left out, and its new one
    /// is done if either is.
    func commitments(_ results: [BlockDayResult], _ moves: [BlockMove]) -> [[BlockCommitment]] {
        var done = Set<BlockPlace>()
        for (day, result) in results.enumerated() {
            for (index, item) in result.sessions.enumerated() where item.state == .done {
                done.insert(BlockPlace(day: day, index: index))
            }
        }
        let days = results.map { result -> [BlockSession] in
            result.sessions.map { item -> BlockSession in item.session }
        }
        let again = plannedAgain(moves, in: days, done: done)
        for place in done {
            // It can have been planned again more than once. Each step is to a later day.
            var last = place
            while let next = again[last] { last = next }
            done.insert(last)
        }
        return results.enumerated().map { day, result -> [BlockCommitment] in
            result.sessions.enumerated().compactMap { index, item -> BlockCommitment? in
                let place = BlockPlace(day: day, index: index)
                guard again[place] == nil else { return nil }
                return BlockCommitment(session: item.session, state: done.contains(place) ? .done : item.state)
            }
        }
    }

    /// The weeks, counted from 0, whose gym effort one of these versions of `Take it easier` changed. Every version's
    /// efforts end with the last week.
    func easedWeeks(_ eased: Set<UUID>) -> Set<Int> {
        var weeks = Set<Int>()
        for (earlier, version) in zip(versions, versions.dropFirst()) where eased.contains(version.id) {
            let count = version.efforts.count
            for (index, pair) in zip(earlier.efforts.suffix(count), version.efforts).enumerated() where pair.0 != pair.1 {
                weeks.insert(weekCount - count + index)
            }
        }
        return weeks
    }

    /// What a move put on its new day, which was free.
    private func sessions(of move: BlockMove) -> [BlockSession] {
        guard let version = versions.first(where: { item -> Bool in item.id == move.versionID }) else { return [] }
        let index = move.to.days(since: version.effectiveDay)
        return version.days.indices.contains(index) ? version.days[index] : []
    }

    /// Where a session that went to `first` is after the moves that followed.
    private func day(of session: BlockSession, from first: TrainingDay, _ later: [BlockMove]) -> TrainingDay {
        var day = first
        for move in later where !move.wasMissed && move.from == day {
            if sessions(of: move).contains(where: { other -> Bool in Self.isAlike(other, session) }) { day = move.to }
        }
        return day
    }

    private static func isAlike(_ one: BlockSession, _ other: BlockSession) -> Bool {
        one.activity.sport == other.activity.sport && one.isLongRun == other.isLongRun
    }
}
