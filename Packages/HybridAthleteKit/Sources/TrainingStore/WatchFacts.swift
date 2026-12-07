import Foundation
import GRDB

// F3-01b (watch screens): facts about one workout that the watch's screens show beside its sets
// (screens v1, section 9): when it started and finished, which logged sets were corrected, and
// how many of them the phone has acknowledged. Read-only, one read transaction.

public struct WatchWorkoutFacts: Equatable, Sendable {
    public let workoutID: UUID
    /// The plan's name for the workout, if it was started from a plan.
    public let sessionName: String?
    public let startedAtMs: Int64
    public let finishedAtMs: Int64?
    /// Live sets whose weight or reps a correction changed, or which re-log a removed set. A
    /// correction that only adds the effort answer (RIR) does not make a set corrected.
    public let correctedAttemptIDs: Set<UUID>
    /// Live sets whose `confirmSet` the phone has acknowledged as committed.
    public let attemptsOnPhone: Set<UUID>
    /// This workout's operations still waiting for the phone, and those it refused.
    public let pendingOperationCount: Int64
    public let blockedOperationCount: Int64
}

extension AppDatabase {
    /// The facts for `workoutID`, read in one transaction from the workout, its live sets and the
    /// watch's outbox (the operations' own stored bytes).
    public func watchWorkoutFacts(workoutID: UUID) throws -> WatchWorkoutFacts {
        try dbQueue.read { db -> WatchWorkoutFacts in
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT w.started_at_ms, w.finished_at_ms, p.name
                    FROM workout w LEFT JOIN planned_session p ON p.id = w.planned_session_id
                    WHERE w.id = ?
                    """,
                arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            let startedAtMs: Int64 = row["started_at_ms"]
            let finishedAtMs: Int64? = row["finished_at_ms"]
            let sessionName: String? = row["name"]

            // The live sets, and those that re-log a removed set.
            var live = Set<UUID>()
            var relogged = Set<UUID>()
            for attempt in try Row.fetchAll(
                db, sql: """
                    SELECT a.id, a.prior_attempt_id
                    FROM set_attempt a
                    JOIN set_occurrence o ON o.id = a.occurrence_id
                    JOIN performed_exercise e ON e.id = o.performed_exercise_id
                    WHERE e.workout_id = ? AND a.status = 'live'
                    """,
                arguments: [workoutID.uuidString])
            {
                let id = try uuid(attempt, "id")
                live.insert(id)
                let prior: String? = attempt["prior_attempt_id"]
                if prior != nil { relogged.insert(id) }
            }

            // The watch's own operations for this workout, as it wrote them.
            var confirmed: [UUID: SetValues] = [:]
            var corrections: [UUID: [SetValues]] = [:]
            var onPhone = Set<UUID>()
            var pending: Int64 = 0
            var blocked: Int64 = 0
            for entry in try Row.fetchAll(
                db, sql: "SELECT wire, status, kind FROM operation_outbox WHERE workout_id = ? ORDER BY sequence",
                arguments: [workoutID.uuidString])
            {
                let wire: Data = entry["wire"]
                let status: String = entry["status"]
                let kind: String = entry["kind"]
                // F3-07b: these counts stand beside the sets; the figures are not one of them.
                if kind == OperationKind.sessionFigures.rawValue { continue }
                if status == OutboxStatus.pending.rawValue { pending += 1 }
                if status == OutboxStatus.blocked.rawValue { blocked += 1 }
                guard case .operation(let operation) = try LinkWire.decode(wire) else {
                    throw StoreError.corruptRecord("operation_outbox.wire")
                }
                switch operation.kind {
                case .confirmSet:
                    guard let body = BodyCoding.decode(ConfirmSetBody.self, operation) else {
                        throw StoreError.corruptRecord("operation_outbox.wire")
                    }
                    confirmed[body.attemptID] = body.values
                    if status == OutboxStatus.acknowledged.rawValue { onPhone.insert(body.attemptID) }
                case .correctSet:
                    guard let body = BodyCoding.decode(CorrectSetBody.self, operation) else {
                        throw StoreError.corruptRecord("operation_outbox.wire")
                    }
                    corrections[body.attemptID, default: []].append(body.values)
                case .startWorkout, .voidSet, .finishWorkout, .addSet, .sessionFigures, .changeWorkout:
                    break
                }
            }
            var corrected = relogged
            for (attemptID, values) in corrections {
                guard let first = confirmed[attemptID] else { continue }
                if values.contains(where: { value -> Bool in
                    value.weightGrams != first.weightGrams || value.reps != first.reps
                }) {
                    corrected.insert(attemptID)
                }
            }
            return WatchWorkoutFacts(
                workoutID: workoutID, sessionName: sessionName, startedAtMs: startedAtMs, finishedAtMs: finishedAtMs,
                correctedAttemptIDs: corrected.intersection(live), attemptsOnPhone: onPhone.intersection(live),
                pendingOperationCount: pending, blockedOperationCount: blocked)
        }
    }
}

/// F3-01b fix round, item 10: the workout W1's "Last workout" row opens.
public struct LastWorkout: Equatable, Sendable {
    public let workoutID: UUID
    /// The plan's name for the workout, if it was started from a plan.
    public let sessionName: String?
    public let finishedAtMs: Int64
}

extension AppDatabase {
    /// The workout finished last on this store, or nil when none is. "Last" is the order of this
    /// watch's own committed finishWorkout operations (their outbox sequence), never the wall
    /// clock, which can go back (F3-01b fix round 2, item c).
    public func lastFinishedWorkout() throws -> LastWorkout? {
        try dbQueue.read { db -> LastWorkout? in
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT w.id, w.finished_at_ms, p.name
                    FROM operation_outbox o
                    JOIN workout w ON w.id = o.workout_id
                    LEFT JOIN planned_session p ON p.id = w.planned_session_id
                    WHERE o.kind = 'finishWorkout' AND w.status = 'finished' AND w.finished_at_ms IS NOT NULL
                    ORDER BY o.sequence DESC LIMIT 1
                    """)
            else { return nil }
            let finishedAtMs: Int64 = row["finished_at_ms"]
            let sessionName: String? = row["name"]
            return LastWorkout(workoutID: try uuid(row, "id"), sessionName: sessionName, finishedAtMs: finishedAtMs)
        }
    }
}
