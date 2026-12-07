import Foundation
import TrainingStore

// F2 brief A: the phone's read-only workout screen. Every number comes from the phone's own store
// through `latestWorkoutRead`, computed by the same summary function as the watch's. Nothing is
// filled in or guessed: with nothing received the screen says so, and with operations missing
// or deferred the summary is marked as not complete.
//
// F3-01a: the sets are grouped per exercise, with warm-ups listed and labelled (never counted)
// and extra sets marked; the totals and the completion state are the summary's own.

public struct PhoneSetRow: Equatable, Sendable {
    public let exerciseName: String
    /// The slot's number among the exercise's slots of its kind.
    public let setNumber: Int64
    public let weightGrams: Int64
    public let reps: Int64
    /// The weight is per dumbbell, not the total load.
    public let perDumbbell: Bool
    /// A warm-up: listed, never counted.
    public let isWarmup: Bool
    /// Added beyond the plan.
    public let isExtra: Bool

    public var text: String { DisplayText.set(weightGrams, reps) }

    /// "Set 2", "Warm-up 1", "Set 4 (extra)".
    public var label: String {
        let base = isWarmup ? "Warm-up \(setNumber)" : "Set \(setNumber)"
        return isExtra ? base + " (extra)" : base
    }
}

/// One exercise on the phone: its warm-ups (not counted), its working sets (planned and extra,
/// counted) and its own totals.
public struct PhoneExerciseGroup: Equatable, Sendable {
    public let name: String
    public let plannedSetCount: Int64
    public let loggedPlannedSetCount: Int64
    public let warmups: [PhoneSetRow]
    public let sets: [PhoneSetRow]
    public let extraSetCount: Int
    public let totalReps: Int64
    public let volumeGramReps: Int64?
    public let isComplete: Bool

    /// "2 of 3 planned sets · 1 extra".
    public var progressText: String {
        let planned = "\(loggedPlannedSetCount) of \(plannedSetCount) planned sets"
        return extraSetCount > 0 ? planned + " · \(extraSetCount) extra" : planned
    }
}

public enum Completeness: Equatable, Sendable {
    case complete
    /// Operations from the workout's writer that the phone knows it lacks, or holds waiting for
    /// something they depend on.
    case incomplete(missing: Int64, waiting: Int64)

    /// F3-01b: the one rule for "Not complete yet", shared by every phone screen. Incomplete
    /// exactly when the sync status counts an operation missing or waiting.
    public static func of(missing: Int64, waiting: Int64) -> Completeness {
        if missing > 0 || waiting > 0 {
            return .incomplete(missing: missing, waiting: waiting)
        }
        return .complete
    }
}

public struct PhoneWorkoutCard: Equatable, Sendable {
    public let workoutID: UUID
    public let title: String
    public let isFinished: Bool
    /// Working sets of every exercise, in order. Warm-ups are in `exercises` only.
    public let sets: [PhoneSetRow]
    public let exercises: [PhoneExerciseGroup]
    public let totalReps: Int64
    /// Nil when a load convention has no volume.
    public let volumeGramReps: Int64?
    /// Every planned working set is logged (the summary's own rule).
    public let isWorkoutComplete: Bool
    public let progressionNote: String
    public let lastUpdatedAtMs: Int64?
    public let completeness: Completeness

    /// One exercise's volume. Nil for a workout of several: no screen adds up different equipment.
    public var volumeText: String? {
        guard exercises.count == 1 else { return nil }
        return volumeGramReps.map { value -> String in DisplayText.volume(value) } ?? "not computed for this load"
    }

    /// "Not complete yet: 1 update missing, 2 waiting", or nil when complete.
    public var completenessText: String? {
        guard case .incomplete(let missing, let waiting) = completeness else { return nil }
        var parts: [String] = []
        if missing > 0 { parts.append("\(missing) \(missing == 1 ? "update" : "updates") missing") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        return "Not complete yet: " + parts.joined(separator: ", ")
    }
}

public enum PhoneWorkoutDisplay: Equatable, Sendable {
    /// Nothing has arrived from the watch. `updatesWaiting` counts operations that arrived but
    /// wait for their workout, or are known to be missing.
    case waitingForWatch(updatesWaiting: Int64)
    case workout(PhoneWorkoutCard)

    public static func make(_ read: LatestWorkoutRead) -> PhoneWorkoutDisplay {
        guard let received = read.latest else {
            return .waitingForWatch(updatesWaiting: read.sync.missingCount + read.sync.deferredCount)
        }
        let summary = received.summary
        var sets: [PhoneSetRow] = []
        var groups: [PhoneExerciseGroup] = []
        for exercise in summary.exercises {
            let name = DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName)
            let perDumbbell = exercise.loadConvention == .perDumbbell
            func row(_ item: SummarySet, warmup: Bool) -> PhoneSetRow {
                PhoneSetRow(
                    exerciseName: name, setNumber: item.number, weightGrams: item.weightGrams, reps: item.reps,
                    perDumbbell: perDumbbell, isWarmup: warmup, isExtra: item.isExtra)
            }
            let working = exercise.sets.map { item -> PhoneSetRow in row(item, warmup: false) }
            sets += working
            groups.append(PhoneExerciseGroup(
                name: name, plannedSetCount: exercise.plannedSetCount,
                loggedPlannedSetCount: exercise.loggedPlannedSetCount,
                warmups: exercise.warmups.map { item -> PhoneSetRow in row(item, warmup: true) }, sets: working,
                extraSetCount: exercise.extraSets.count, totalReps: exercise.totalReps,
                volumeGramReps: exercise.volumeGramReps, isComplete: exercise.isComplete))
        }
        let completeness = Completeness.of(missing: received.missingCount, waiting: received.deferredCount)
        return .workout(PhoneWorkoutCard(
            workoutID: summary.workoutID,
            title: summary.exercises
                .map { exercise -> String in DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName) }
                .joined(separator: ", "),
            isFinished: summary.status == .finished,
            sets: sets,
            exercises: groups,
            totalReps: summary.totalReps,
            volumeGramReps: summary.volumeGramReps,
            isWorkoutComplete: summary.isComplete,
            progressionNote: summary.exercises.map { exercise -> String in DisplayText.progression(exercise.progression) }
                .joined(separator: " "),
            lastUpdatedAtMs: received.lastUpdatedAtMs,
            completeness: completeness))
    }
}
