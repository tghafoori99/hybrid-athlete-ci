import Foundation

// F4-02: which runs count, and runs per week. Pure functions of the stored runs and the owner's
// answers, so the same rows always give the same totals, in whatever order they were imported (R1).

/// How two runs stand to each other. `same` and `separate` can also follow from other answers: when
/// A is B and A is not C, B is not C.
public enum RunMatchState: Equatable, Sendable {
    /// They clearly overlap and the owner has not answered: one counts.
    case possible
    /// The owner said `Same run`: one counts.
    case same
    /// The owner said `Two runs`: both count.
    case separate
    /// The owner said `Two runs`, but other `Same run` answers join them: one counts, and the owner
    /// is told that the answers disagree.
    case conflicting
}

public struct RunMatch: Equatable, Sendable {
    public let otherID: UUID
    public let state: RunMatchState
}

/// The stored runs with their possible duplicates worked out. Every run is kept; `counts` says which
/// ones a total may add up.
///
/// The overlap rule is an engineering choice, not a measured one: two runs from different sources
/// (bundle identifiers) are a possible duplicate when they share at least half of the shorter one's
/// time from start to end. Two recordings of one run share nearly all of it, also when one was
/// started late or stopped early; two runs one after the other share nothing, or the moment of the
/// change. Distance is not compared: two recorders can disagree about it on the same run.
///
/// Which runs count:
/// 1. Recordings joined by `Same run`, directly or through others, are one run; the first in
///    `precedes` stands for it. A `Two runs` answer inside such a group is kept and reported as
///    `conflicting`, and the group still counts once: a confirmed duplicate never counts twice.
/// 2. Of the runs that still may be duplicates of each other, as many count as can without two
///    matched ones; between equally large choices, the first in `precedes` wins. So one long
///    recording across two separate runs gives way to those two, whoever recorded it.
public struct RunLedger: Equatable, Sendable {
    /// The least shared part of the shorter run, in percent.
    public static let minimumOverlapPercent: Int64 = 50
    /// The most runs, all linked by open questions, for which the largest choice is searched for.
    /// Real groups hold two or three. In a larger one each run, in the order of `precedes`, counts
    /// unless it is matched with one that does: still never twice, possibly fewer than could.
    static let exactGroupLimit = 20

    /// In the order given.
    public let runs: [HealthRun]
    private let counted: Set<UUID>
    private let matchesByRun: [UUID: [RunMatch]]
    private let disagreeing: Set<UUID>

    /// This run is in the totals. A run that is not is the same run as one that is, or may be (R4).
    public func counts(_ runID: UUID) -> Bool { counted.contains(runID) }

    /// The runs this one was matched with, answered or not.
    public func matches(_ runID: UUID) -> [RunMatch] { matchesByRun[runID] ?? [] }

    /// The owner's answers about this run and the ones joined with it contradict each other.
    public func answersDisagree(_ runID: UUID) -> Bool { disagreeing.contains(runID) }

    public var countedRuns: [HealthRun] {
        runs.filter { run -> Bool in counted.contains(run.healthUUID) }
    }

    /// Pairs of runs the owner has to look at: without an answer, or with one that contradicts others.
    public var openPairCount: Int {
        var open = 0
        for matches in matchesByRun.values {
            for match in matches where match.state == .possible || match.state == .conflicting { open += 1 }
        }
        return open / 2
    }

    public init(runs: [HealthRun], decisions: [RunPair: RunPairDecision]) {
        var states: [RunPair: RunMatchState] = [:]
        // In order of start, a run can overlap only those that start before it ends.
        let byStart = runs.sorted { first, second -> Bool in first.startedAtMs < second.startedAtMs }
        for (index, run) in byStart.enumerated() {
            for later in byStart[(index + 1)...] {
                guard later.startedAtMs < run.endedAtMs else { break }
                if Self.clearlyOverlap(run, later) { states[RunPair(run.healthUUID, later.healthUUID)] = .possible }
            }
        }
        // The owner's answer stands whatever the rule says about the pair now.
        let held = Set(runs.map { run -> UUID in run.healthUUID })
        for (pair, decision) in decisions where held.contains(pair.first) && held.contains(pair.second) {
            states[pair] = decision == .same ? .same : .separate
        }

        // 1. One group per confirmed run, led by its first recording in order of precedence.
        let ranked = runs.sorted(by: Self.precedes)
        var place: [UUID: Int] = [:]
        for (index, run) in ranked.enumerated() { place[run.healthUUID] = index }
        var leader = Array(ranked.indices)
        func lead(_ runID: UUID) -> Int {
            var index = place[runID, default: 0]
            while leader[index] != index { index = leader[index] }
            return index
        }
        for (pair, state) in states where state == .same {
            let one = lead(pair.first)
            let other = lead(pair.second)
            leader[max(one, other)] = min(one, other)
        }
        var conflicted = Set<Int>()
        var apart = Set<[Int]>()
        for (pair, state) in states where state == .separate {
            let groups = [lead(pair.first), lead(pair.second)].sorted()
            if groups[0] == groups[1] {
                conflicted.insert(groups[0])
                states[pair] = .conflicting
            } else {
                apart.insert(groups)
            }
        }
        // An open question that other answers settle is not asked; the others link two groups.
        var links: [Int: Set<Int>] = [:]
        for (pair, state) in states where state == .possible {
            let groups = [lead(pair.first), lead(pair.second)].sorted()
            if groups[0] == groups[1] {
                states[pair] = .same
            } else if apart.contains(groups) {
                states[pair] = .separate
            } else {
                links[groups[0], default: []].insert(groups[1])
                links[groups[1], default: []].insert(groups[0])
            }
        }

        // 2. Among the groups that open questions link, the largest choice without a linked pair.
        var counting = Set<UUID>()
        var visited = Set<Int>()
        for index in ranked.indices where leader[index] == index && !visited.contains(index) {
            var linked: [Int] = []
            var open = [index]
            while let next = open.popLast() {
                guard visited.insert(next).inserted else { continue }
                linked.append(next)
                open += links[next] ?? []
            }
            for chosen in Self.mostDistinct(linked.sorted(), links: links) { counting.insert(ranked[chosen].healthUUID) }
        }

        var found: [UUID: [RunMatch]] = [:]
        for (pair, state) in states {
            found[pair.first, default: []].append(RunMatch(otherID: pair.second, state: state))
            found[pair.second, default: []].append(RunMatch(otherID: pair.first, state: state))
        }
        for (runID, matches) in found {
            found[runID] = matches.sorted { first, second -> Bool in first.otherID.uuidString < second.otherID.uuidString }
        }
        disagreeing = Set(
            ranked.map { run -> UUID in run.healthUUID }.filter { runID -> Bool in conflicted.contains(lead(runID)) })
        self.runs = runs
        counted = counting
        matchesByRun = found
    }

    /// The largest choice from `ordered` without two linked members; of equally large ones, the one
    /// that takes the earliest members. Exact up to `exactGroupLimit` members (under a hundred
    /// thousand small steps at the limit), then one pass in order.
    static func mostDistinct(_ ordered: [Int], links: [Int: Set<Int>]) -> [Int] {
        var chosen: [Int] = []
        guard ordered.count <= exactGroupLimit else {
            for member in ordered where (links[member] ?? []).isDisjoint(with: chosen) { chosen.append(member) }
            return chosen
        }
        // One bit per member; `clashes[i]` holds the members linked with member i.
        let clashes = ordered.map { member -> Int in
            let linked = links[member] ?? []
            var bits = 0
            for (bit, other) in ordered.enumerated() where linked.contains(other) { bits |= 1 << bit }
            return bits
        }
        func most(_ left: Int) -> Int {
            guard left != 0 else { return 0 }
            let first = left.trailingZeroBitCount
            let rest = left & ~(1 << first)
            let withFirst = 1 + most(rest & ~clashes[first])
            return (rest & clashes[first]) == 0 ? withFirst : max(withFirst, most(rest))
        }
        var left = (1 << ordered.count) - 1
        for (bit, member) in ordered.enumerated() where (left & (1 << bit)) != 0 {
            let rest = left & ~(1 << bit)
            let after = rest & ~clashes[bit]
            if 1 + most(after) == most(left) {
                chosen.append(member)
                left = after
            } else {
                left = rest
            }
        }
        return chosen
    }

    static func clearlyOverlap(_ one: HealthRun, _ other: HealthRun) -> Bool {
        guard one.sourceBundle != other.sourceBundle else { return false }
        let shared = min(one.endedAtMs, other.endedAtMs) - max(one.startedAtMs, other.startedAtMs)
        let shorter = min(one.endedAtMs - one.startedAtMs, other.endedAtMs - other.startedAtMs)
        return shared > 0 && shared * 100 >= shorter * minimumOverlapPercent
    }

    /// Which of two matched runs comes first: one with distance and time; then Apple's own recording, where
    /// runs are recorded (D-F2-01); then the one with more measures; then the earlier start; then the
    /// Health UUID, so the choice never depends on the order of import.
    static func precedes(_ one: HealthRun, _ other: HealthRun) -> Bool {
        rank(one) < rank(other)
    }

    private static func rank(_ run: HealthRun) -> (Int, Int, Int, Int64, String) {
        var missing = 0
        if run.distanceMeters == nil { missing += 1 }
        if run.durationMs == nil { missing += 1 }
        if run.averageHeartRateBpm == nil { missing += 1 }
        if run.activeEnergyKcal == nil { missing += 1 }
        return (
            run.paceSecondsPerKm == nil ? 1 : 0, run.sourceBundle.hasPrefix("com.apple.") ? 0 : 1, missing,
            run.startedAtMs, run.healthUUID.uuidString
        )
    }
}

/// One week of runs. F4-04 and F5 build on this.
public struct RunWeek: Equatable, Sendable {
    /// The start of the week in the calendar given.
    public let weekStartMs: Int64
    /// Runs that count: a possible duplicate is in here once.
    public let count: Int
    /// The sum over the runs that have a distance. Nil when none has (R5).
    public let distanceMeters: Int64?
    /// The sum over the runs that have a duration. Nil when none has.
    public let durationMs: Int64?
    /// How many of `count` lack each measure, so a total can say what it covers.
    public let withoutDistance: Int
    public let withoutDuration: Int
    public let withoutHeartRate: Int
    public let withoutEnergy: Int
}

extension RunLedger {
    /// Runs per week, newest week first. A run belongs to the week it started in. A week without a
    /// run is left out: whether that means rest or a gap in the import is for the caller to say.
    public func weeks(calendar: Calendar) -> [RunWeek] {
        var byWeek: [Int64: [HealthRun]] = [:]
        for run in countedRuns {
            let started = Date(timeIntervalSince1970: Double(run.startedAtMs) / 1000)
            guard let week = calendar.dateInterval(of: .weekOfYear, for: started) else { continue }
            byWeek[Int64((week.start.timeIntervalSince1970 * 1000).rounded()), default: []].append(run)
        }
        return byWeek.keys.sorted(by: >).map { weekStartMs -> RunWeek in
            let runs = byWeek[weekStartMs] ?? []
            let distances = runs.compactMap { run -> Int64? in run.distanceMeters }
            let durations = runs.compactMap { run -> Int64? in run.durationMs }
            return RunWeek(
                weekStartMs: weekStartMs, count: runs.count,
                distanceMeters: distances.isEmpty ? nil : distances.reduce(0, +),
                durationMs: durations.isEmpty ? nil : durations.reduce(0, +),
                withoutDistance: runs.count - distances.count, withoutDuration: runs.count - durations.count,
                withoutHeartRate: runs.filter { run -> Bool in run.averageHeartRateBpm == nil }.count,
                withoutEnergy: runs.filter { run -> Bool in run.activeEnergyKcal == nil }.count)
        }
    }
}
