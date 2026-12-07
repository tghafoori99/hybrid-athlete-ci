import Foundation
import TrainingStore

// F3-07b, the watch: which figures of a finished workout go to the phone, and when. It only reads
// what the workout session's controller already knows, after the finish and after the Health save
// ended; nothing in it can hold up, change or fail either (B5).

extension ReportedHealthAccess {
    /// Nil while the person has not answered Health's question: nothing is reported then.
    public init?(_ access: HealthAccess) {
        switch access {
        case .allowed: self = .allowed
        case .off: self = .off
        case .notDetermined: return nil
        }
    }
}

public final class SessionFiguresReporter {
    private let store: AppDatabase
    /// Finished workouts whose figures are not stored yet.
    private var waiting: Set<UUID> = []

    /// The workout finished last is looked at again after a relaunch.
    public init(store: AppDatabase) {
        self.store = store
        if let last = try? store.lastFinishedWorkout() { waiting.insert(last.workoutID) }
    }

    /// The finish of `workoutID` committed.
    public func workoutFinished(_ workoutID: UUID) {
        waiting.insert(workoutID)
    }

    /// What the HealthKit adapter reported, after the controller handled it. A save that ended makes
    /// its workout's figures final, also for an older workout saved by a recovery or `Try again`.
    public func sessionEvent(_ event: WorkoutSessionEvent, _ controller: WorkoutSessionController, nowMs: Int64) -> Bool {
        guard case .saveFinished(let workoutID, _, _) = event else { return false }
        waiting.insert(workoutID)
        return report(controller, nowMs: nowMs)
    }

    /// Stores the figures that are final now, for the phone. True when something was stored, so the
    /// app offers it at once. A write that fails is tried again at the next call; the workout is not
    /// touched.
    public func report(_ controller: WorkoutSessionController, nowMs: Int64) -> Bool {
        var stored = false
        for workoutID in waiting {
            do {
                if try store.sessionFigures(workoutID: workoutID) != nil {
                    waiting.remove(workoutID)
                    continue
                }
                guard let times = try store.workoutTimes(workoutID: workoutID), let finishedAtMs = times.finishedAtMs else {
                    continue
                }
                let seconds: Int64? = finishedAtMs >= times.startedAtMs ? (finishedAtMs - times.startedAtMs) / 1000 : nil
                guard let figures = Self.figures(
                    health: controller.healthState(for: workoutID), metrics: controller.metrics(for: workoutID),
                    storedSeconds: seconds, canRetry: controller.canRetryHealthSave(workoutID)), !figures.isEmpty
                else { continue }
                if try store.recordSessionFigures(workoutID: workoutID, figures, nowMs: nowMs) { stored = true }
                waiting.remove(workoutID)
            } catch {
                continue
            }
        }
        return stored
    }

    /// The figures W9 shows once they are final, or nil to wait: they are sent once (B4), so not
    /// while the save runs, nor while `Try again` may still bring a heart rate.
    static func figures(
        health: HealthLineState?, metrics: HealthWorkoutMetrics?, storedSeconds: Int64?, canRetry: Bool
    ) -> SessionFigures? {
        let figures = SessionFigures(
            durationSeconds: metrics?.durationSeconds ?? storedSeconds, averageHeartRate: metrics?.averageHeartRate,
            activeKilocalories: metrics?.activeKilocalories)
        switch health {
        case nil, .saving?:
            return nil
        case .saved?:
            return figures
        case .notSaved(let reason)?:
            if figures.averageHeartRate != nil || figures.activeKilocalories != nil { return figures }
            // No session measured anything, so a later save has nothing to add.
            let noReadings = reason == SessionError.accessOff.message || reason == SessionError.noSession.message
            return noReadings && canRetry ? figures : nil
        }
    }
}
