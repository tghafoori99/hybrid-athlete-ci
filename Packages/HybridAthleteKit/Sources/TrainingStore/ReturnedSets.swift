import Foundation
import GRDB

// F3-08: a watch that lost its newest commits in a restart gets the sets of its open workout back from the
// phone, as long as it has not used their numbers again. The watch asks, the phone only reads, and the watch
// puts what comes back at the end of its history: the same operations with the same numbers, IDs and bytes,
// already acknowledged. Nothing that either device holds changes.

/// Where the watch's history ends, and the only phone store that may go on from there.
public struct ReturnPoint: Codable, Equatable, Sendable {
    public let watchInstallationID: UUID
    public let watchEpoch: UUID
    public let phoneInstallationID: UUID
    public let phoneEpoch: UUID
    /// The workout open on the watch. Only its operations are returned.
    public let workoutID: UUID
    public let highestSequence: Int64
    public let highestOperationID: UUID

    /// The same history once it goes on to `operation`: where the next part begins.
    public func moved(to operation: WorkoutOperation) -> ReturnPoint {
        ReturnPoint(
            watchInstallationID: watchInstallationID, watchEpoch: watchEpoch, phoneInstallationID: phoneInstallationID,
            phoneEpoch: phoneEpoch, workoutID: workoutID, highestSequence: operation.sequence,
            highestOperationID: operation.operationID)
    }
}

/// Watch to phone, live and with a reply: which operations come after this point?
public struct ReturnQuestion: Codable, Equatable, Sendable {
    /// New for every question, so an answer belongs to one.
    public let questionID: UUID
    public let point: ReturnPoint

    public init(_ point: ReturnPoint) {
        questionID = UUID()
        self.point = point
    }
}

/// The phone's answer.
public struct ReturnAnswer: Codable, Equatable, Sendable {
    public let questionID: UUID
    public let phoneInstallationID: UUID
    public let phoneEpoch: UUID
    /// The next numbers without a gap, as they arrived.
    public let operations: [WorkoutOperation]
    /// There are more than fit in one message. The watch asks again from the last one.
    public let moreFollow: Bool
    /// Under the watch's highest number the phone has another operation, or none. Nothing is returned.
    public let historiesDiffer: Bool
}

extension PhoneSupport {
    /// The phone answers a `ReturnQuestion`. Not an operation kind: a watch that does not know it stores it, and
    /// it means nothing there.
    static let returnedSets = "returnedSets"
}

extension AppDatabase {
    /// A start, a finish and figures are never returned.
    private static let returnedKinds: Set<OperationKind> = [.confirmSet, .correctSet, .voidSet, .addSet, .changeWorkout]

    // MARK: The phone

    /// Reads and writes nothing. Nil when another phone or another store is asked.
    public func returnAnswer(to question: ReturnQuestion) throws -> ReturnAnswer? {
        let me = identity
        let point = question.point
        guard me.role == .phone, point.phoneInstallationID == me.installationID, point.phoneEpoch == me.databaseEpoch
        else { return nil }
        return try dbQueue.read { db -> ReturnAnswer in
            let rows = try Row.fetchCursor(
                db, sql: """
                    SELECT operation_id, sequence, writer_generation, workout_id, kind, body, disposition
                    FROM operation_inbox
                    WHERE sender_installation_id = ? AND sender_epoch = ? AND sequence >= ? AND reason <> 'sequenceReused'
                    ORDER BY sequence
                    """,
                arguments: [point.watchInstallationID.uuidString, point.watchEpoch.uuidString, point.highestSequence])
            var operations: [WorkoutOperation] = []
            var moreFollow = false
            var isSame = false
            if let highest = try rows.next() {
                let sequence: Int64 = highest["sequence"]
                let operationID = try uuid(highest, "operation_id")
                isSame = sequence == point.highestSequence && operationID == point.highestOperationID
            }
            var bytes = 0
            while isSame, let row = try rows.next() {
                let next = point.highestSequence + Int64(operations.count) + 1
                guard let operation = try Self.returnable(row, point, sequence: next) else { break }
                bytes += try LinkWire.encode(.operation(operation)).count
                // One operation always fits: the watch stores none that is larger than this.
                guard operations.isEmpty || bytes <= LinkWire.maximumOperationBytes else {
                    moreFollow = true
                    break
                }
                operations.append(operation)
            }
            return ReturnAnswer(
                questionID: question.questionID, phoneInstallationID: me.installationID, phoneEpoch: me.databaseEpoch,
                operations: operations, moreFollow: moreFollow, historiesDiffer: !isSame)
        }
    }

    /// The operation as it arrived. Nil where the return stops.
    private static func returnable(_ row: Row, _ point: ReturnPoint, sequence: Int64) throws -> WorkoutOperation? {
        let number: Int64 = row["sequence"]
        let generation: Int64 = row["writer_generation"]
        let kindText: String = row["kind"]
        let body: Data = row["body"]
        let disposition: String = row["disposition"]
        guard number == sequence else { return nil }
        guard disposition == OperationDisposition.applied.rawValue else { return nil }
        guard try uuid(row, "workout_id") == point.workoutID else { return nil }
        guard let kind = OperationKind(rawValue: kindText), returnedKinds.contains(kind) else { return nil }
        return WorkoutOperation(
            operationID: try uuid(row, "operation_id"), senderInstallationID: point.watchInstallationID,
            senderEpoch: point.watchEpoch, sequence: number, writerGeneration: generation, workoutID: point.workoutID,
            kind: kind, body: body)
    }

    // MARK: The watch

    /// What to ask from. Nil without an open workout, and while the phone has not said that it answers.
    public func returnPoint() throws -> ReturnPoint? {
        try requireWatch()
        let me = identity
        return try dbQueue.read { db -> ReturnPoint? in try Self.returnPoint(db, me) }
    }

    /// The phone's store is the one in use (F3-05). Before any restore, the one that gave this watch its last
    /// receipt or its plan.
    private static func returnPoint(_ db: Database, _ me: InstallationIdentity) throws -> ReturnPoint? {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT s.phone_installation_id, w.id AS workout_id, o.sequence, o.operation_id,
                       COALESCE(
                           (SELECT u.epoch FROM phone_in_use u WHERE u.id = 1),
                           (SELECT r.receiver_epoch FROM operation_outbox r
                            WHERE r.receiver_installation_id = s.phone_installation_id
                            ORDER BY r.sequence DESC LIMIT 1),
                           (SELECT p.phone_epoch FROM received_plan p
                            WHERE p.phone_installation_id = s.phone_installation_id)) AS phone_epoch
                FROM phone_support s, workout w, operation_outbox o
                WHERE s.kind = ? AND w.status = 'active' AND o.sequence = (SELECT MAX(sequence) FROM operation_outbox)
                ORDER BY w.started_at_ms DESC, w.rowid DESC LIMIT 1
                """,
            arguments: [PhoneSupport.returnedSets])
        else { return nil }
        let epoch: String? = row["phone_epoch"]
        guard epoch != nil else { return nil }
        let sequence: Int64 = row["sequence"]
        return ReturnPoint(
            watchInstallationID: me.installationID, watchEpoch: me.databaseEpoch,
            phoneInstallationID: try uuid(row, "phone_installation_id"), phoneEpoch: try uuid(row, "phone_epoch"),
            workoutID: try uuid(row, "workout_id"), highestSequence: sequence,
            highestOperationID: try uuid(row, "operation_id"))
    }

    /// Takes everything that came back for the question asked at `point`, in one transaction. Returns how many
    /// operations. 0, and nothing written, when the watch is no longer at that point: what was logged meanwhile
    /// goes first. Throws, and writes nothing, when one of them does not fit.
    public func takeReturnedSets(
        _ operations: [WorkoutOperation], at point: ReturnPoint, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Int {
        try requireWatch()
        let me = identity
        return try transaction("takeReturnedSets") { db -> Int in
            guard try Self.returnPoint(db, me) == point else { return 0 }
            for operation in operations { try Self.takeReturned(db, me, operation, at: point, nowMs: nowMs) }
            return operations.count
        }
    }

    /// One operation: it must be exactly what this watch would write next, and is then written as its own
    /// command would. Only the rest is not: a returned set starts none, and one that runs goes on.
    private static func takeReturned(
        _ db: Database, _ me: InstallationIdentity, _ operation: WorkoutOperation, at point: ReturnPoint, nowMs: Int64
    ) throws {
        let own = try makeOperation(
            db, me, token: operation.operationID, kind: operation.kind, workoutID: point.workoutID,
            generation: operation.writerGeneration, body: operation.body)
        guard own == operation, returnedKinds.contains(operation.kind), try decide(db, operation) == .committed
        else { throw StoreError.conflict("a returned set does not fit this watch's history") }
        try apply(db, operation)
        try insertOutbox(db, operation, nowMs: nowMs)
        try db.execute(
            sql: """
                UPDATE operation_outbox
                SET status = 'acknowledged', receiver_installation_id = ?, receiver_epoch = ?,
                    receipt_reason = 'committed', settled_at_ms = ?
                WHERE operation_id = ?
                """,
            arguments: [
                point.phoneInstallationID.uuidString, point.phoneEpoch.uuidString, nowMs, operation.operationID.uuidString,
            ])
        if operation.kind == .confirmSet, let body = BodyCoding.decode(ConfirmSetBody.self, operation) {
            try keepRest(db, of: operation, body)
        }
        if operation.kind == .voidSet, let body = BodyCoding.decode(VoidSetBody.self, operation) {
            // The rest of a removed set ends, as when it was removed the first time.
            try db.execute(
                sql: """
                    UPDATE workout SET rest_occurrence_id = NULL, rest_deadline_ms = NULL
                    WHERE id = ? AND rest_occurrence_id = ?
                    """,
                arguments: [operation.workoutID.uuidString, body.occurrenceID.uuidString])
        }
    }

    /// The rest the set had, kept with its command for a retry and for the undo of a change. The workout's own
    /// rest stays as it is.
    private static func keepRest(_ db: Database, of operation: WorkoutOperation, _ body: ConfirmSetBody) throws {
        guard let slot = try Row.fetchOne(
            db, sql: """
                SELECT e.rest_seconds, o.kind,
                       (SELECT s.warmup_rest_seconds FROM watch_setting s WHERE s.id = 1) AS warmup_rest_seconds
                FROM set_occurrence o JOIN performed_exercise e ON e.id = o.performed_exercise_id
                WHERE o.id = ?
                """,
            arguments: [body.occurrenceID.uuidString])
        else { throw StoreError.corruptRecord("set_occurrence") }
        let restSeconds = try effectiveRestSeconds(slot)
        let deadline = try restDeadline(confirmedAtMs: body.confirmedAtMs, restSeconds: restSeconds)
        try db.execute(
            sql: "INSERT INTO confirm_rest (operation_id, occurrence_id, rest_seconds, deadline_ms) VALUES (?, ?, ?, ?)",
            arguments: [operation.operationID.uuidString, body.occurrenceID.uuidString, restSeconds, deadline])
    }
}
