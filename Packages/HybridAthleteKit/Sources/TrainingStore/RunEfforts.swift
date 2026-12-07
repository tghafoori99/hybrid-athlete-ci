import Foundation

// F4-04: one effort per run, however many recordings of it exist. A pure function of the stored runs,
// the owner's answers about duplicates and the owner's answers about effort (P1, P3).

/// Which recordings are one run, and that run's effort.
///
/// Every recording belongs to the run that counts for it in `RunLedger`:
/// 1. recordings joined by `Same run` belong to the one of them that counts;
/// 2. one that may be the same as a counted run, and only that one, belongs to it: it counts once, so it
///    has one effort, until the owner says `Two runs`;
/// 3. one that may be the same as several counted runs belongs to none until the owner answers.
///
/// An answer about effort belongs to one run. When a run becomes two, the answer stays with the recording
/// it was given on; the other run has none. When two become one, the newest answer stands.
public struct RunEfforts: Equatable, Sendable {
    private let runByRecording: [UUID: UUID]
    private let effortByRun: [UUID: Int64]

    /// Nil when the owner gave none, or cleared it.
    public func effort(_ recordingID: UUID) -> Int64? {
        runByRecording[recordingID].flatMap { run -> Int64? in effortByRun[run] }
    }

    /// Every recording of this one's run, itself included. Nil while it may be any of several runs.
    public func recordings(_ recordingID: UUID) -> Set<UUID>? {
        guard let run = runByRecording[recordingID] else { return nil }
        return Set(runByRecording.filter { entry -> Bool in entry.value == run }.keys)
    }

    public init(ledger: RunLedger, decisions: [RunPair: RunPairDecision], answers: [UUID: EffortAnswer]) {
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

        // 2. and 3. The run of each recording.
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

        // The answers, newest first: each goes to one run, and a run takes one.
        var answerByNumber: [Int64: EffortAnswer] = [:]
        var holders: [Int64: [UUID]] = [:]
        for (recording, run) in runs {
            guard let answer = answers[recording] else { continue }
            answerByNumber[answer.number] = answer
            // The rated recording is gone: not for a run the owner said was another one.
            if runs[answer.ratedID] == nil, decisions[RunPair(recording, answer.ratedID)] == .separate { continue }
            holders[answer.number, default: []].append(run)
        }
        var answered = Set<UUID>()
        var efforts: [UUID: Int64] = [:]
        for number in answerByNumber.keys.sorted(by: >) {
            guard let answer = answerByNumber[number] else { continue }
            let first = (holders[number] ?? []).min { one, other -> Bool in one.uuidString < other.uuidString }
            guard let run = runs[answer.ratedID] ?? first, answered.insert(run).inserted else { continue }
            if let effort = answer.effort { efforts[run] = effort }
        }
        runByRecording = runs
        effortByRun = efforts
    }
}
