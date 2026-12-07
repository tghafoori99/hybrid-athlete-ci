import Foundation

// F4-04: one effort per run, however many recordings of it exist. A pure function of the stored runs,
// the owner's answers about duplicates and the owner's answers about effort (P1, P3).

/// Which recordings are one run, and that run's effort.
///
/// Every recording here belongs to the run that counts for it in `RunLedger`:
/// 1. recordings joined by `Same run` belong to the one of them that counts;
/// 2. one that may be the same as a counted run, and only that one, belongs to it: it counts once, so it
///    has one effort, until the owner says `Two runs`;
/// 3. one that may be the same as several counted runs belongs to none until the owner answers.
///
/// **An effort follows the recording it was given on.** It counts while no newer answer covers that
/// recording, and goes to that recording's run. When the recording is not here, other recordings speak for
/// it: those the owner said were the same run; without any of these here, those that were one run with it
/// when the answer was given, except in a run with a recording the owner said was another one. They must
/// all be in one run; otherwise the effort goes to none. Of several efforts for one run, the newest stands,
/// a cleared one included.
public struct RunEfforts: Equatable, Sendable {
    private let runByRecording: [UUID: UUID]
    private let answerByRun: [UUID: EffortAnswer]
    /// Per answer number, the recordings it is the newest answer for that are not here.
    private let absentByAnswer: [Int64: Set<UUID>]

    /// Nil when the owner gave none, or cleared it.
    public func effort(_ recordingID: UUID) -> Int64? {
        answer(recordingID)?.effort
    }

    private func answer(_ recordingID: UUID) -> EffortAnswer? {
        runByRecording[recordingID].flatMap { run -> EffortAnswer? in answerByRun[run] }
    }

    /// Every recording of this one's run, itself included. Nil while it may be any of several runs, and
    /// when it is not here.
    public func recordings(_ recordingID: UUID) -> Set<UUID>? {
        guard let run = runByRecording[recordingID] else { return nil }
        return Set(runByRecording.filter { entry -> Bool in entry.value == run }.keys)
    }

    /// Recordings that are not here and share the answer that stands for this one's run.
    func absentHolders(_ recordingID: UUID) -> Set<UUID> {
        answer(recordingID).flatMap { answer -> Set<UUID>? in absentByAnswer[answer.number] } ?? []
    }

    public init(ledger: RunLedger, decisions: [RunPair: RunPairDecision], answers: [UUID: EffortAnswer]) {
        let runs = Self.runs(ledger)
        let here = Set(ledger.runs.map { run -> UUID in run.healthUUID })
        var membersByRun: [UUID: [UUID]] = [:]
        for (recording, run) in runs { membersByRun[run, default: []].append(recording) }
        var holders: [Int64: [UUID]] = [:]
        var absent: [Int64: Set<UUID>] = [:]
        for (recording, answer) in answers {
            if here.contains(recording) {
                holders[answer.number, default: []].append(recording)
            } else {
                absent[answer.number, default: []].insert(recording)
            }
        }
        let confirmed = ConfirmedRecordings(decisions)

        /// The recordings here that speak for the one the answer was given on.
        func speakers(_ answer: EffortAnswer) -> [UUID] {
            if here.contains(answer.ratedID) { return [answer.ratedID] }
            let same = confirmed.same(answer.ratedID)
            let sameHere = same.filter { recording -> Bool in here.contains(recording) }
            if !sameHere.isEmpty { return Array(sameHere) }
            return (holders[answer.number] ?? []).filter { recording -> Bool in
                let members = runs[recording].flatMap { run -> [UUID]? in membersByRun[run] } ?? [recording]
                return !members.contains { member -> Bool in confirmed.areApart(same, confirmed.same(member)) }
            }
        }

        // Newest first; an answer that a newer one replaced on its own recording is not among them.
        let standing = answers.filter { entry -> Bool in entry.key == entry.value.ratedID }.values
            .sorted { one, other -> Bool in one.number > other.number }
        var byRun: [UUID: EffortAnswer] = [:]
        for answer in standing {
            let found = speakers(answer)
            let candidates = Set(found.compactMap { recording -> UUID? in runs[recording] })
            // Each of them in a run, and all in the same one.
            guard candidates.count == 1, let run = candidates.first,
                  found.allSatisfy({ recording -> Bool in runs[recording] != nil })
            else { continue }
            if byRun[run] == nil { byRun[run] = answer }
        }
        runByRecording = runs
        answerByRun = byRun
        absentByAnswer = absent
    }

    /// The run of each recording, by rules 1 to 3. A recording that may be several runs is left out.
    private static func runs(_ ledger: RunLedger) -> [UUID: UUID] {
        // 1. The recordings the owner joined, and which of them counts.
        var groupByRecording: [UUID: Int] = [:]
        var groups: [[UUID]] = []
        for run in ledger.runs where groupByRecording[run.healthUUID] == nil {
            var joined: [UUID] = []
            var open = [run.healthUUID]
            groupByRecording[run.healthUUID] = groups.count
            while let next = open.popLast() {
                joined.append(next)
                for match in ledger.matches(next)
                where (match.state == .same || match.state == .conflicting) && groupByRecording[match.otherID] == nil {
                    groupByRecording[match.otherID] = groups.count
                    open.append(match.otherID)
                }
            }
            groups.append(joined)
        }
        let countedByGroup = groups.map { joined -> UUID? in
            joined.first { recording -> Bool in ledger.counts(recording) }
        }

        // 2. and 3.
        var runs: [UUID: UUID] = [:]
        for (index, joined) in groups.enumerated() {
            var candidates = Set<UUID>()
            if let counted = countedByGroup[index] {
                candidates.insert(counted)
            } else {
                for recording in joined {
                    for match in ledger.matches(recording) where match.state == .possible {
                        if let group = groupByRecording[match.otherID], let counted = countedByGroup[group] {
                            candidates.insert(counted)
                        }
                    }
                }
            }
            guard candidates.count == 1, let only = candidates.first else { continue }
            for recording in joined { runs[recording] = only }
        }
        return runs
    }
}

/// The owner's answers about duplicates, also about recordings that are not here: `RunLedger` uses only
/// those between two stored runs.
private struct ConfirmedRecordings {
    private let decisions: [RunPair: RunPairDecision]
    private var joined: [UUID: [UUID]] = [:]

    init(_ decisions: [RunPair: RunPairDecision]) {
        self.decisions = decisions
        for (pair, decision) in decisions where decision == .same {
            joined[pair.first, default: []].append(pair.second)
            joined[pair.second, default: []].append(pair.first)
        }
    }

    /// The recordings joined with this one by `Same run`, directly or through others, itself included.
    func same(_ recordingID: UUID) -> Set<UUID> {
        var found: Set<UUID> = [recordingID]
        var open = [recordingID]
        while let next = open.popLast() {
            for other in joined[next] ?? [] where found.insert(other).inserted { open.append(other) }
        }
        return found
    }

    /// The owner said `Two runs` about a recording of each.
    func areApart(_ one: Set<UUID>, _ other: Set<UUID>) -> Bool {
        one.contains { first -> Bool in
            other.contains { second -> Bool in decisions[RunPair(first, second)] == .separate }
        }
    }
}
