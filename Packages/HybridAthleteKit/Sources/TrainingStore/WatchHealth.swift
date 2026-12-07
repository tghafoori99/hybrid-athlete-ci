import Foundation
import GRDB

// F3-07a (watch workout session): what the watch remembers about saving a workout to Health. One
// row per app workout that had a workout session or was finished since this build: the
// identifiers its Health workout carries (a sync identifier from the workout's ID, sync version 1,
// and an external ID), and whether the save is done. Local to the watch and never replicated; it
// holds no heart-rate or energy value (S5). The workout tables are never written here: a Health
// outcome cannot reopen or change a logged workout (S1).

/// Whether a workout's Health save is done.
public enum HealthSaveState: Equatable, Sendable {
    /// A session ran or the workout finished; no save has reported yet.
    case pending
    /// Health holds the workout. Final: a later report never undoes it.
    case saved
    /// The last save did not complete, with the reason the platform gave.
    case notSaved(String)
}

/// One workout's Health identifiers and save state, with the stored start and finish.
public struct HealthWorkoutRecord: Equatable, Sendable {
    public let workoutID: UUID
    /// `HKMetadataKeySyncIdentifier`: the same for every save of this workout, so Health keeps one.
    public let syncIdentifier: String
    /// `HKMetadataKeySyncVersion`: 1.
    public let syncVersion: Int64
    /// `HKMetadataKeyExternalUUID`.
    public let externalID: String
    public let saveState: HealthSaveState
    /// The workout as the store holds it: the Health workout spans exactly this.
    public let startedAtMs: Int64
    public let finishedAtMs: Int64?
}

extension AppDatabase {
    /// The sync identifier and external ID of `workoutID`'s Health workout: its ID, so every save
    /// of that workout, on any retry, recovery or relaunch, carries the same one (S3).
    public static func healthSyncIdentifier(for workoutID: UUID) -> String {
        workoutID.uuidString
    }

    /// The sync version every save writes.
    public static let healthSyncVersion: Int64 = 1

    /// Migration `v5-watch-health-workout`, F3-07a. Additive: no row of `v1` to `v4` changes.
    static func createWatchHealthSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE health_workout (
                workout_id TEXT PRIMARY KEY REFERENCES workout(id),
                sync_identifier TEXT NOT NULL UNIQUE,
                sync_version INTEGER NOT NULL CHECK (sync_version >= 1),
                external_id TEXT NOT NULL,
                save_state TEXT NOT NULL CHECK (save_state IN ('pending', 'saved', 'notSaved')),
                reason TEXT,
                created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL,
                CHECK ((save_state = 'notSaved') = (reason IS NOT NULL))
            ) STRICT;
            """)
    }

    /// The row for `workoutID`, created as pending if there is none. Idempotent: an existing row
    /// and its save state are kept. Throws for a workout the store does not hold.
    @discardableResult
    public func prepareHealthWorkout(workoutID: UUID, nowMs: Int64 = WallClock.nowMs()) throws -> HealthWorkoutRecord {
        try requireWatch()
        return try transaction("prepareHealthWorkout") { db -> HealthWorkoutRecord in
            try Self.insertHealthWorkoutIfAbsent(db, workoutID, nowMs: nowMs)
            guard let record = try Self.healthWorkout(db, workoutID) else { throw StoreError.corruptRecord("health_workout") }
            return record
        }
    }

    static func insertHealthWorkoutIfAbsent(_ db: Database, _ workoutID: UUID, nowMs: Int64) throws {
        let exists = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM workout WHERE id = ?)", arguments: [workoutID.uuidString]) ?? false
        guard exists else { throw StoreError.invalid("unknown workout") }
        let identifier = healthSyncIdentifier(for: workoutID)
        try db.execute(
            sql: """
                INSERT INTO health_workout (workout_id, sync_identifier, sync_version, external_id, save_state,
                    reason, created_at_ms, updated_at_ms)
                VALUES (?, ?, ?, ?, 'pending', NULL, ?, ?)
                ON CONFLICT (workout_id) DO NOTHING
                """,
            arguments: [workoutID.uuidString, identifier, healthSyncVersion, identifier, nowMs, nowMs])
    }

    /// Records the outcome of a save. `.saved` is final: a later `.notSaved` or `.pending` for the
    /// same workout changes nothing (a late failure report never undoes a save). Creates the row
    /// if there is none.
    @discardableResult
    public func recordHealthSave(
        workoutID: UUID, state: HealthSaveState, nowMs: Int64 = WallClock.nowMs()
    ) throws -> HealthWorkoutRecord {
        try requireWatch()
        return try transaction("recordHealthSave") { db -> HealthWorkoutRecord in
            try Self.insertHealthWorkoutIfAbsent(db, workoutID, nowMs: nowMs)
            let name: String
            let reason: String?
            switch state {
            case .pending:
                name = "pending"
                reason = nil
            case .saved:
                name = "saved"
                reason = nil
            case .notSaved(let why):
                name = "notSaved"
                reason = why
            }
            try db.execute(
                sql: """
                    UPDATE health_workout SET save_state = ?, reason = ?, updated_at_ms = ?
                    WHERE workout_id = ? AND save_state != 'saved'
                    """,
                arguments: [name, reason, nowMs, workoutID.uuidString])
            guard let record = try Self.healthWorkout(db, workoutID) else { throw StoreError.corruptRecord("health_workout") }
            return record
        }
    }

    /// The row for `workoutID`, or nil when it has none.
    public func healthWorkout(workoutID: UUID) throws -> HealthWorkoutRecord? {
        try dbQueue.read { db -> HealthWorkoutRecord? in try Self.healthWorkout(db, workoutID) }
    }

    /// The newest finished workout whose save has not reported (pending), for a recovered session
    /// that names no workout. Nil when there is none.
    public func newestPendingHealthWorkout() throws -> UUID? {
        try dbQueue.read { db -> UUID? in
            guard let text = try String.fetchOne(
                db, sql: """
                    SELECT h.workout_id FROM health_workout h JOIN workout w ON w.id = h.workout_id
                    WHERE h.save_state = 'pending' AND w.status = 'finished'
                    ORDER BY h.rowid DESC LIMIT 1
                    """)
            else { return nil }
            guard let id = UUID(uuidString: text) else { throw StoreError.corruptRecord("health_workout.workout_id") }
            return id
        }
    }

    /// The workout's stored start and finish, read without the Health record: a finish whose
    /// Health record could not be written still saves with the stored times (fix round 1, 7).
    public func workoutTimes(workoutID: UUID) throws -> (startedAtMs: Int64, finishedAtMs: Int64?)? {
        try dbQueue.read { db -> (startedAtMs: Int64, finishedAtMs: Int64?)? in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT started_at_ms, finished_at_ms FROM workout WHERE id = ?",
                arguments: [workoutID.uuidString])
            else { return nil }
            let startedAtMs: Int64 = row["started_at_ms"]
            let finishedAtMs: Int64? = row["finished_at_ms"]
            return (startedAtMs, finishedAtMs)
        }
    }

    static func healthWorkout(_ db: Database, _ workoutID: UUID) throws -> HealthWorkoutRecord? {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT h.sync_identifier, h.sync_version, h.external_id, h.save_state, h.reason,
                    w.started_at_ms, w.finished_at_ms
                FROM health_workout h JOIN workout w ON w.id = h.workout_id
                WHERE h.workout_id = ?
                """,
            arguments: [workoutID.uuidString])
        else { return nil }
        let name: String = row["save_state"]
        let reason: String? = row["reason"]
        let state: HealthSaveState
        switch name {
        case "pending": state = .pending
        case "saved": state = .saved
        case "notSaved": state = .notSaved(reason ?? "")
        default: throw StoreError.corruptRecord("health_workout.save_state")
        }
        let syncIdentifier: String = row["sync_identifier"]
        let syncVersion: Int64 = row["sync_version"]
        let externalID: String = row["external_id"]
        let startedAtMs: Int64 = row["started_at_ms"]
        let finishedAtMs: Int64? = row["finished_at_ms"]
        return HealthWorkoutRecord(
            workoutID: workoutID, syncIdentifier: syncIdentifier, syncVersion: syncVersion, externalID: externalID,
            saveState: state, startedAtMs: startedAtMs, finishedAtMs: finishedAtMs)
    }
}
