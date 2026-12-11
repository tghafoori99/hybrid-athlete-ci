import Foundation
import TrainingStore

// F4-04: rating a finished workout or a run on the iPhone, as values. A tap on one of the ten targets is
// stored at once; what it stores is decided here.

public enum EffortText {
    public static let meaning = "1 easy, 10 all out. Tap again to clear."
    public static let settleFirst = "Same run or two? Choose first."
    public static let couldNotRead = "Could not read effort"
    /// The store did not take it. Never the value (P7).
    public static let notSaved = "Not saved. Try again."
    public static let runChanged = "The run changed. Not saved."
    /// UI2-1: beside the effort picker when no effort is given.
    public static let rateForLoad = "Load: rate effort"

    /// UI2-1: the load sum beside the effort picker, "Load 260 = 5 × 52 min" (V1), by `SessionLoad.method`. Nil when
    /// the minutes are not known: no load can be worked out, so none is shown.
    public static func loadLine(effort: Int64?, minutes: Int64?) -> String? {
        guard let minutes, SessionLoad.minuteRange.contains(minutes) else { return nil }
        guard let effort, let load = SessionLoad.make(minutes: minutes, effort: effort) else { return rateForLoad }
        return "Load \(DisplayText.decimal(load.value, scale: 1)) = \(effort) × \(minutes) min"
    }

    /// UI2-1: the minutes the load of a finished workout or a run is worked out with, as Progress takes them
    /// (`SportSession`). Nil when it has none: not finished, no logged set, no usable time, or a run that does not count.
    public static func minutes(_ subject: EffortSubject, workouts: [PhoneWorkoutRead]) -> Int64? {
        switch subject {
        case .workout(let workoutID):
            let workout = workouts.filter { read -> Bool in read.workoutID == workoutID }
            return SportSession.gym(workout, efforts: SessionEfforts()).first?.minutes
        case .run(let runID, let runs):
            // The recording that counts for the run, which may be another one of the same run.
            let recordings = runs.efforts(SessionEfforts()).recordings(runID) ?? [runID]
            let counted = runs.ledger.countedRuns
            let sessions = SportSession.runs(runs.ledger, efforts: runs.efforts(SessionEfforts()))
            for (run, session) in zip(counted, sessions) where recordings.contains(run.healthUUID) {
                return session.minutes
            }
            return nil
        }
    }
}

public enum EffortOutcome: Equatable, Sendable {
    case saved
    /// The run has other recordings now than on screen. Nothing was stored: read the runs again.
    case runChanged
    case notSaved

    /// Nil when it was stored.
    public var refusal: String? {
        switch self {
        case .saved: return nil
        case .runChanged: return EffortText.runChanged
        case .notSaved: return EffortText.notSaved
        }
    }
}

/// What the effort targets are about.
public enum EffortSubject: Equatable, Sendable {
    case workout(UUID)
    case run(UUID, PhoneRuns)

    public var sessionID: UUID {
        switch self {
        case .workout(let workoutID): return workoutID
        case .run(let runID, _): return runID
        }
    }
}

/// The effort part of a finished workout's or a run's screen.
public enum PhoneEffort: Equatable, Sendable {
    /// The effort stored now, nil when none was given, and the recordings of a run it is for.
    case targets(effort: Int64?, recordings: Set<UUID>)
    /// The recording may be any of several runs: which one to rate follows from the owner's answer.
    case settleFirst
    case couldNotRead

    public static func make(_ subject: EffortSubject, efforts: SessionEfforts?) -> PhoneEffort {
        guard let efforts else { return .couldNotRead }
        switch subject {
        case .workout(let workoutID):
            return .targets(effort: efforts.workouts[workoutID]?.effort, recordings: [])
        case .run(let runID, let runs):
            let resolved = runs.efforts(efforts)
            guard let recordings = resolved.recordings(runID) else { return .settleFirst }
            return .targets(effort: resolved.effort(runID), recordings: recordings)
        }
    }

    /// A tap on a target, as on the BJJ sheet: chooses it, or clears it when it was chosen. `store` is nil
    /// when it did not open.
    public func tap(
        _ value: Int64, _ subject: EffortSubject, on store: AppDatabase?, nowMs: Int64 = WallClock.nowMs()
    ) -> EffortOutcome {
        guard case .targets(let effort, let recordings) = self, let store else { return .notSaved }
        let chosen: Int64? = effort == value ? nil : value
        do {
            switch subject {
            case .workout(let workoutID):
                try store.rateWorkout(workoutID, effort: chosen, nowMs: nowMs)
            case .run(let runID, _):
                try store.rateRun(runID, recordings: recordings, effort: chosen, nowMs: nowMs)
            }
            return .saved
        } catch StoreError.conflict(_) {
            return .runChanged
        } catch {
            return .notSaved
        }
    }
}

extension PhoneRuns {
    /// Each run's one effort.
    func efforts(_ efforts: SessionEfforts) -> RunEfforts {
        RunEfforts(ledger: ledger, decisions: decisions, answers: efforts.recordings)
    }
}
