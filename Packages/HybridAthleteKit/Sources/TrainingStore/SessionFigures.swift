import Foundation
import GRDB

// F3-07b: a finished workout's figures (duration, average heart rate, active energy), sent by the
// watch to the paired phone as one more operation in the existing outbox, with the existing
// receipts. Stored once per workout on each device (B4) and apart from the workout tables: no
// figure can change a set, the finish or the workout's revision (B5).
//
// Build 10 cannot read the operation and counts every sequence number it has not received as a
// missing update. So the figures get their operation, and with it their sequence number, only once
// the phone has said that it takes them (`PhoneSupport`); until then they are stored and nothing
// of them is in the outbox (B6).

/// The figures of a finished workout, as W9 shows them. Nil where none exists; never zero instead.
public struct SessionFigures: Codable, Equatable, Sendable {
    public let durationSeconds: Int64?
    public let averageHeartRate: Double?
    public let activeKilocalories: Double?

    /// What the store accepts. The schema repeats it as CHECKs.
    static let durationRange: ClosedRange<Int64> = 0...604_800
    static let heartRateRange: ClosedRange<Double> = 1...400
    static let energyRange: ClosedRange<Double> = 0...100_000

    /// A value out of range (a heart rate of 0, say) is no reading: it is left out.
    public init(durationSeconds: Int64?, averageHeartRate: Double?, activeKilocalories: Double?) {
        self.durationSeconds = durationSeconds.flatMap { value -> Int64? in
            Self.durationRange.contains(value) ? value : nil
        }
        self.averageHeartRate = averageHeartRate.flatMap { value -> Double? in
            Self.heartRateRange.contains(value) ? value : nil
        }
        self.activeKilocalories = activeKilocalories.flatMap { value -> Double? in
            Self.energyRange.contains(value) ? value : nil
        }
    }

    public var isEmpty: Bool {
        durationSeconds == nil && averageHeartRate == nil && activeKilocalories == nil
    }

    /// At least one figure, and each in range: what arrived was decoded without `init`.
    var isValid: Bool {
        !isEmpty && self == SessionFigures(
            durationSeconds: durationSeconds, averageHeartRate: averageHeartRate, activeKilocalories: activeKilocalories)
    }
}

/// The phone tells the watch which operation kinds it takes beyond those of build 10.
public struct PhoneSupport: Codable, Equatable, Sendable {
    public let senderInstallationID: UUID
    /// Raw `OperationKind` values. One this build does not know is stored and means nothing here.
    public let kinds: [String]

    /// F3-05: a restored store names itself: its word counts only once the watch follows it. Nil, and then not
    /// in the message, from any other.
    public let restoredEpoch: UUID?

    static let allKinds = [OperationKind.sessionFigures.rawValue, OperationKind.changeWorkout.rawValue]

    public init(senderInstallationID: UUID, kinds: [String]? = nil, restoredEpoch: UUID? = nil) {
        self.senderInstallationID = senderInstallationID
        self.kinds = kinds ?? Self.allKinds
        self.restoredEpoch = restoredEpoch
    }
}

extension AppDatabase {
    /// The watch: stores the figures of a finished workout, and in the same transaction their
    /// operation if the phone takes them. Once per workout: if it has figures, nothing is written
    /// and this returns false. True when they were stored now.
    @discardableResult
    public func recordSessionFigures(
        workoutID: UUID, _ figures: SessionFigures, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requireWatch()
        guard figures.isValid else { throw StoreError.invalid("no figure to store") }
        let me = identity
        return try transaction("recordSessionFigures") { db -> Bool in
            guard let status = try String.fetchOne(
                db, sql: "SELECT status FROM workout WHERE id = ?", arguments: [workoutID.uuidString])
            else { throw StoreError.invalid("unknown workout") }
            guard status == WorkoutStatus.finished.rawValue else { throw StoreError.conflict("the workout is not finished") }
            guard try Self.sessionFigures(db, workoutID: workoutID) == nil else { return false }
            try Self.insertSessionFigures(db, workoutID, figures)
            try Self.releaseSessionFigures(db, me, nowMs: nowMs)
            return true
        }
    }

    /// The phone: what it tells the watch.
    public func phoneSupport() throws -> PhoneSupport {
        let me = identity
        let isRestored = try dbQueue.read { db -> Bool? in try Self.isRestored(db) }
        return PhoneSupport(
            senderInstallationID: me.installationID, restoredEpoch: isRestored == true ? me.databaseEpoch : nil)
    }

    /// The watch: the phone said what it takes. Figures that waited for it get their operations in
    /// the same transaction. True when there were any, so the caller offers them. Refused from a phone that
    /// does not count (F3-05).
    @discardableResult
    public func recordPhoneSupport(_ support: PhoneSupport, nowMs: Int64 = WallClock.nowMs()) throws -> Bool {
        try requireWatch()
        let me = identity
        guard support.senderInstallationID != me.installationID else {
            throw StoreError.invalid("support came from this installation")
        }
        return try transaction("recordPhoneSupport") { db -> Bool in
            try Self.requirePhoneInUse(db, support.restoredEpoch, isRestored: support.restoredEpoch == nil ? nil : true)
            return try Self.takeSupport(db, me, support, nowMs: nowMs)
        }
    }

    /// The same inside a transaction, from a phone that counts.
    static func takeSupport(
        _ db: Database, _ me: InstallationIdentity, _ support: PhoneSupport, nowMs: Int64
    ) throws -> Bool {
        for kind in support.kinds {
            try db.execute(
                sql: """
                    INSERT INTO phone_support (kind, phone_installation_id, advertised_at_ms) VALUES (?, ?, ?)
                    ON CONFLICT (kind) DO UPDATE SET phone_installation_id = excluded.phone_installation_id,
                        advertised_at_ms = excluded.advertised_at_ms
                    """,
                arguments: [kind, support.senderInstallationID.uuidString, nowMs])
        }
        // F3-03: for changes only what the phone in use said last counts, so an older phone, or
        // this one with an older app, is not sent them on the word of an earlier one.
        if !support.kinds.contains(OperationKind.changeWorkout.rawValue) {
            try db.execute(sql: "DELETE FROM phone_support WHERE kind = 'changeWorkout'")
        }
        // Changes it now takes are in the outbox already; the caller offers them too.
        if try changesWait(db) {
            try releaseSessionFigures(db, me, nowMs: nowMs)
            return true
        }
        return try releaseSessionFigures(db, me, nowMs: nowMs) > 0
    }

    /// Gives every stored figures row without one its operation, oldest finish first, if the phone
    /// takes them. Returns how many.
    @discardableResult
    private static func releaseSessionFigures(_ db: Database, _ me: InstallationIdentity, nowMs: Int64) throws -> Int {
        let supported = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM phone_support WHERE kind = 'sessionFigures')") ?? false
        guard supported else { return 0 }
        let waiting = try Row.fetchAll(db, sql: """
            SELECT f.workout_id, w.writer_generation FROM session_figures f
            JOIN workout w ON w.id = f.workout_id
            WHERE f.workout_id NOT IN (SELECT workout_id FROM operation_outbox WHERE kind = 'sessionFigures')
            ORDER BY w.finished_at_ms, f.rowid
            """)
        for row in waiting {
            let workoutID = try uuid(row, "workout_id")
            let generation: Int64 = row["writer_generation"]
            guard let figures = try sessionFigures(db, workoutID: workoutID) else { continue }
            let operation = try makeOperation(
                db, me, token: UUID(), kind: .sessionFigures, workoutID: workoutID, generation: generation,
                body: try BodyCoding.encode(figures))
            try insertOutbox(db, operation, nowMs: nowMs)
        }
        return waiting.count
    }

    /// The figures this store holds for `workoutID`, or nil.
    public func sessionFigures(workoutID: UUID) throws -> SessionFigures? {
        try dbQueue.read { db -> SessionFigures? in try Self.sessionFigures(db, workoutID: workoutID) }
    }

    static func sessionFigures(_ db: Database, workoutID: UUID) throws -> SessionFigures? {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT duration_seconds, average_heart_rate, active_kilocalories
                FROM session_figures WHERE workout_id = ?
                """,
            arguments: [workoutID.uuidString])
        else { return nil }
        let duration: Int64? = row["duration_seconds"]
        let heartRate: Double? = row["average_heart_rate"]
        let energy: Double? = row["active_kilocalories"]
        return SessionFigures(durationSeconds: duration, averageHeartRate: heartRate, activeKilocalories: energy)
    }

    /// The phone's decision. The workout must be here and the sender its writer, as for a set; a
    /// second operation with figures for the same workout is refused (B4).
    static func decideSessionFigures(_ db: Database, _ operation: WorkoutOperation) throws -> ReceiptReason {
        guard let figures = BodyCoding.decode(SessionFigures.self, operation), figures.isValid else { return .invalid }
        if let reason = try checkWriter(db, operation) { return reason }
        let stored = try sessionFigures(db, workoutID: operation.workoutID)
        let isTaken = try stored != nil || areFiguresWithheld(db, from: operation)
        return isTaken ? .staleOrCompeting : .committed
    }

    static func applySessionFigures(_ db: Database, _ operation: WorkoutOperation) throws {
        guard let figures = BodyCoding.decode(SessionFigures.self, operation) else { throw StoreError.invalid("malformed body") }
        try insertSessionFigures(db, operation.workoutID, figures)
    }

    /// Only this table: the workout, its sets and its revision stay as they are (B5).
    private static func insertSessionFigures(_ db: Database, _ workoutID: UUID, _ figures: SessionFigures) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            workoutID.uuidString, figures.durationSeconds, figures.averageHeartRate, figures.activeKilocalories,
        ]
        try db.execute(
            sql: """
                INSERT INTO session_figures (workout_id, duration_seconds, average_heart_rate, active_kilocalories)
                VALUES (?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }
}
