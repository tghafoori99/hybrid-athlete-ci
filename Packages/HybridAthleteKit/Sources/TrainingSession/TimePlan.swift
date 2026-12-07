import Foundation
import TrainingStore

// F3-03: short on time. How long the sets that are left will take, and what to leave out when they
// do not fit the limit. An estimate and a proposal: nothing changes before the person accepts.

public struct TimePlan: Equatable, Sendable {
    /// About 40 s of work in a set, a minute to walk to and set up another exercise, and three
    /// minutes spare: the research's 45-minute session in the same parts.
    static let setSeconds: Int64 = 40
    static let transitionSeconds: Int64 = 60
    static let spareSeconds: Int64 = 180
    /// The limits offered, in minutes.
    public static let choices: [Int64] = [30, 45, 60]

    /// How long what is left takes, and what the limit leaves for it. Nil without a limit.
    public let neededSeconds: Int64
    public let availableSeconds: Int64?
    /// The open slots to leave out so that it fits, last exercise first. Empty when it fits.
    public let leaveOut: [UUID]
    /// "Dumbbell row 2", one per exercise with sets to leave out, in today's order.
    public let leaveOutNames: [String]
    /// Working sets among them.
    public let leaveOutSetCount: Int

    /// Nil without a limit.
    public var fits: Bool? { availableSeconds.map { available -> Bool in neededSeconds <= available } }

    /// "About 35 min to go".
    public var neededText: String { "About \((neededSeconds + 59) / 60) min to go" }
    /// "Leave out 4 sets".
    public var acceptLabel: String { leaveOutSetCount == 1 ? "Leave out 1 set" : "Leave out \(leaveOutSetCount) sets" }

    struct Exercise {
        let name: String
        let restSeconds: Int64
        let warmupRestSeconds: Int64
        let isCurrent: Bool
        let hasLoggedSets: Bool
        var warmups: [UUID]
        var working: [UUID]

        var isEmpty: Bool { warmups.isEmpty && working.isEmpty }
    }

    /// `runningRest`: what is left of the rest before the next set, counted once.
    static func needed(_ exercises: [Exercise], runningRest: Int64) -> Int64 {
        var seconds: Int64 = 0
        var lastRest: Int64 = 0
        for exercise in exercises where !exercise.isEmpty {
            seconds += Int64(exercise.warmups.count) * (setSeconds + exercise.warmupRestSeconds)
            seconds += Int64(exercise.working.count) * (setSeconds + exercise.restSeconds)
            if !exercise.isCurrent { seconds += transitionSeconds }
            lastRest = exercise.working.isEmpty ? exercise.warmupRestSeconds : exercise.restSeconds
        }
        // No rest after the last set.
        return seconds == 0 ? 0 : runningRest + seconds - lastRest + spareSeconds
    }

    /// `exercises` in today's order, with their open slots only: a logged set is never here.
    static func make(_ exercises: [Exercise], runningRest: Int64, availableSeconds: Int64?) -> TimePlan {
        let before = needed(exercises, runningRest: runningRest)
        var left = exercises
        var dropped: [UUID] = []
        var counts = [Int](repeating: 0, count: exercises.count)
        // The last exercises give their further sets first, then are left out whole, last one first.
        // The first exercise with sets to do comes last of all and keeps one of them.
        let first = exercises.firstIndex { item -> Bool in !item.working.isEmpty } ?? 0
        let others = Array(exercises.indices.filter { index -> Bool in index > first }.reversed())
        var steps: [(index: Int, kept: Int)] = []
        for index in others { steps.append((index: index, kept: exercises[index].hasLoggedSets ? 0 : 1)) }
        for index in others { steps.append((index: index, kept: 0)) }
        if first < exercises.count { steps.append((index: first, kept: 1)) }
        if let availableSeconds {
            for step in steps {
                while needed(left, runningRest: runningRest) > availableSeconds, left[step.index].working.count > step.kept {
                    dropped.append(left[step.index].working.removeLast())
                    counts[step.index] += 1
                    // An exercise left out whole is not warmed up for either.
                    if left[step.index].working.isEmpty {
                        dropped += left[step.index].warmups
                        left[step.index].warmups = []
                    }
                }
            }
        }
        var names: [String] = []
        for index in exercises.indices where counts[index] > 0 { names.append("\(exercises[index].name) \(counts[index])") }
        return TimePlan(
            neededSeconds: before, availableSeconds: availableSeconds, leaveOut: dropped, leaveOutNames: names,
            leaveOutSetCount: counts.reduce(0, +))
    }
}

extension WatchScreen {
    /// The time plan now. Nil unless a workout is being logged.
    public func timePlan(nowMs: Int64) -> TimePlan? {
        guard phase == .logging else { return nil }
        let rows = exercises.map { item -> TimePlan.Exercise in
            let open = openSlots.filter { slot -> Bool in slot.performedExerciseID == item.performedExerciseID }
            return TimePlan.Exercise(
                name: item.name, restSeconds: item.restSeconds, warmupRestSeconds: warmupRestSeconds,
                isCurrent: item.performedExerciseID == exerciseID, hasLoggedSets: item.loggedWorkingSetCount > 0,
                warmups: open.filter { slot -> Bool in slot.kind == .warmup }.map { slot -> UUID in slot.occurrenceID },
                working: open.filter { slot -> Bool in slot.kind == .working }.map { slot -> UUID in slot.occurrenceID })
        }
        let available = timeLimitMinutes.map { minutes -> Int64 in
            max(0, minutes * 60 - (elapsedSeconds(nowMs: nowMs) ?? 0))
        }
        var runningRest: Int64 = 0
        if let rest, !restSkipped {
            runningRest = RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: nowMs)
        }
        return TimePlan.make(rows, runningRest: runningRest, availableSeconds: available)
    }
}
