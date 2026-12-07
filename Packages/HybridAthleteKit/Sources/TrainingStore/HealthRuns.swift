import Foundation
import GRDB

// F4-01 and F4-02: runs read from Apple Health on the iPhone. One row per Health workout, keyed by
// its Health UUID; the owner's answers about possible duplicates; and one row that says how far the
// reading has come. Read-only towards Health: nothing here is ever written back. The workout tables
// are not touched, and none of this is sent to the watch.
//
// A measure Health does not give is NULL, never zero (R5). Two runs that overlap are both kept; which
// one counts is worked out from the rows and the answers (`RunLedger`), never stored.

/// What kind of workout Health says it is. Only running becomes a run (R6).
public enum HealthActivity: Equatable, Sendable {
    case running, other
}

/// One workout as the Health adapter read it: plain values, not yet rounded or checked.
public struct HealthRunSample: Equatable, Sendable {
    public let healthUUID: UUID
    public let activity: HealthActivity
    public let sourceName: String
    public let sourceBundle: String
    public let device: String?
    public let startedAtMs: Int64
    public let endedAtMs: Int64
    /// Health's own duration, without pauses.
    public let durationSeconds: Double?
    public let distanceMeters: Double?
    public let averageHeartRate: Double?
    public let activeEnergyKilocalories: Double?
    public let isIndoor: Bool?

    public init(
        healthUUID: UUID, activity: HealthActivity, sourceName: String, sourceBundle: String, device: String?,
        startedAtMs: Int64, endedAtMs: Int64, durationSeconds: Double?, distanceMeters: Double?,
        averageHeartRate: Double?, activeEnergyKilocalories: Double?, isIndoor: Bool?
    ) {
        self.healthUUID = healthUUID
        self.activity = activity
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.device = device
        self.startedAtMs = startedAtMs
        self.endedAtMs = endedAtMs
        self.durationSeconds = durationSeconds
        self.distanceMeters = distanceMeters
        self.averageHeartRate = averageHeartRate
        self.activeEnergyKilocalories = activeEnergyKilocalories
        self.isIndoor = isIndoor
    }
}

/// One answer from Health: what was saved and deleted after an anchor, and the anchor after it.
public struct HealthRunPage: Equatable, Sendable {
    public let added: [HealthRunSample]
    /// Deleted Health objects, of any kind of workout: the ones that are not stored runs are ignored.
    public let deleted: [UUID]
    /// Opaque: the adapter's archived anchor.
    public let anchor: Data

    public init(added: [HealthRunSample], deleted: [UUID], anchor: Data) {
        self.added = added
        self.deleted = deleted
        self.anchor = anchor
    }

    public var isEmpty: Bool { added.isEmpty && deleted.isEmpty }
}

/// A stored run. Whole units; nil when Health gave no value.
public struct HealthRun: Equatable, Sendable {
    public let healthUUID: UUID
    public let sourceName: String
    public let sourceBundle: String
    public let device: String?
    public let startedAtMs: Int64
    public let endedAtMs: Int64
    public let durationMs: Int64?
    public let distanceMeters: Int64?
    public let averageHeartRateBpm: Int64?
    public let activeEnergyKcal: Int64?
    public let isIndoor: Bool?

    /// Whole seconds per kilometre. Nil without both a distance and a duration (R5).
    public var paceSecondsPerKm: Int64? {
        guard let durationMs, let distanceMeters, distanceMeters > 0 else { return nil }
        // Milliseconds per metre are seconds per kilometre.
        return (durationMs + distanceMeters / 2) / distanceMeters
    }
}

public struct HealthRunCommit: Equatable, Sendable {
    /// Runs this store did not hold before.
    public let added: Int
    /// Stored runs removed because Health said they were deleted.
    public let removed: Int
}

/// How far the reading has come.
public struct HealthRunImportStatus: Equatable, Sendable {
    /// When the owner first connected runs. It does not say that reading is allowed: Health does
    /// not reveal that.
    public let connectedAtMs: Int64?
    public let anchor: Data?
    /// When a read last came to its end, whether or not it found anything.
    public let lastImportAtMs: Int64?
}

/// Two runs, whichever way round they are named.
public struct RunPair: Hashable, Sendable {
    public let first: UUID
    public let second: UUID

    public init(_ one: UUID, _ other: UUID) {
        let ordered = one.uuidString < other.uuidString
        first = ordered ? one : other
        second = ordered ? other : one
    }
}

/// The owner's answer about two runs.
public enum RunPairDecision: String, Equatable, Sendable {
    /// `Same run`: one of them counts.
    case same
    /// `Two runs`: both count.
    case separate
}

/// Everything the run screens show, read in one transaction.
public struct HealthRunsRead: Equatable, Sendable {
    /// Newest start first; the order does not depend on the order of import.
    public let runs: [HealthRun]
    public let decisions: [RunPair: RunPairDecision]
    public let status: HealthRunImportStatus
}

extension AppDatabase {
    /// Migration `v8-health-runs`, F4-01. Additive and independent: three new tables, no reference to
    /// any other table, and no row of an earlier migration changes.
    static func createHealthRunsSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE health_run (
                health_uuid TEXT PRIMARY KEY,
                source_name TEXT NOT NULL,
                source_bundle TEXT NOT NULL,
                device TEXT,
                started_at_ms INTEGER NOT NULL,
                ended_at_ms INTEGER NOT NULL CHECK (ended_at_ms >= started_at_ms),
                duration_ms INTEGER CHECK (duration_ms > 0),
                distance_m INTEGER CHECK (distance_m > 0),
                average_heart_rate_bpm INTEGER CHECK (average_heart_rate_bpm > 0),
                active_energy_kcal INTEGER CHECK (active_energy_kcal > 0),
                is_indoor INTEGER CHECK (is_indoor IN (0, 1)),
                first_imported_at_ms INTEGER NOT NULL
            ) STRICT;

            CREATE TABLE health_run_decision (
                first_uuid TEXT NOT NULL,
                second_uuid TEXT NOT NULL,
                decision TEXT NOT NULL CHECK (decision IN ('same', 'separate')),
                decided_at_ms INTEGER NOT NULL,
                PRIMARY KEY (first_uuid, second_uuid),
                CHECK (first_uuid < second_uuid)
            ) STRICT;

            CREATE TABLE health_run_import (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                connected_at_ms INTEGER,
                anchor BLOB,
                last_import_at_ms INTEGER
            ) STRICT;
            INSERT INTO health_run_import (id) VALUES (1);
            """)
    }

    private func requirePhoneForRuns() throws {
        guard identity.role == .phone else { throw StoreError.invalid("only the phone imports runs") }
    }

    /// A measure in whole units. Absent, not a number, or less than one unit is absent: a run of no
    /// metres or no seconds was not measured (R5).
    static func runMeasure(_ value: Double?, scale: Double = 1) -> Int64? {
        guard let value, value.isFinite else { return nil }
        let scaled = (value * scale).rounded()
        guard scaled >= 1, scaled < 1_000_000_000_000 else { return nil }
        return Int64(scaled)
    }

    /// One answer from Health, in one transaction: its runs, its deletions and its anchor (R2).
    ///
    /// The anchor moves only with rows: when the answer held a run, or a deletion of a stored run or of its plan link.
    /// A phone that may not read gets an empty answer with a newer anchor; storing that anchor would
    /// skip every run saved until access is switched on.
    @discardableResult
    public func commitHealthRuns(_ page: HealthRunPage, nowMs: Int64 = WallClock.nowMs()) throws -> HealthRunCommit {
        try requirePhoneForRuns()
        return try transaction("commitHealthRuns") { db -> HealthRunCommit in
            let runs = page.added.filter { sample -> Bool in sample.activity == .running }
            var added = 0
            for run in runs {
                let known = try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM health_run WHERE health_uuid = ?)",
                    arguments: [run.healthUUID.uuidString]) ?? false
                if !known { added += 1 }
                try Self.upsertHealthRun(db, run, nowMs: nowMs)
            }
            var removed = 0
            var removedLinks = 0
            for healthUUID in page.deleted {
                try db.execute(sql: "DELETE FROM health_run WHERE health_uuid = ?", arguments: [healthUUID.uuidString])
                removed += db.changesCount
                // F5-02: its plan goes too. Otherwise a restore would wait for a run that is gone.
                try db.execute(sql: "DELETE FROM health_run_plan WHERE health_uuid = ?", arguments: [healthUUID.uuidString])
                removedLinks += db.changesCount
            }
            if !runs.isEmpty || removed > 0 || removedLinks > 0 {
                try db.execute(sql: "UPDATE health_run_import SET anchor = ? WHERE id = 1", arguments: [page.anchor])
                guard db.changesCount == 1 else { throw StoreError.corruptRecord("health_run_import") }
            }
            return HealthRunCommit(added: added, removed: removed)
        }
    }

    /// The same Health UUID is the same run (R1). Read again, a measure that was missing is filled in,
    /// and one that is missing now keeps its stored value: access to heart rate alone can be switched
    /// off, and that takes nothing away.
    private static func upsertHealthRun(_ db: Database, _ run: HealthRunSample, nowMs: Int64) throws {
        try db.execute(
            sql: """
                INSERT INTO health_run (health_uuid, source_name, source_bundle, device, started_at_ms, ended_at_ms,
                    duration_ms, distance_m, average_heart_rate_bpm, active_energy_kcal, is_indoor, first_imported_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (health_uuid) DO UPDATE SET
                    source_name = excluded.source_name,
                    source_bundle = excluded.source_bundle,
                    device = COALESCE(excluded.device, device),
                    started_at_ms = excluded.started_at_ms,
                    ended_at_ms = excluded.ended_at_ms,
                    duration_ms = COALESCE(excluded.duration_ms, duration_ms),
                    distance_m = COALESCE(excluded.distance_m, distance_m),
                    average_heart_rate_bpm = COALESCE(excluded.average_heart_rate_bpm, average_heart_rate_bpm),
                    active_energy_kcal = COALESCE(excluded.active_energy_kcal, active_energy_kcal),
                    is_indoor = COALESCE(excluded.is_indoor, is_indoor)
                """,
            arguments: [
                run.healthUUID.uuidString, run.sourceName, run.sourceBundle, run.device, run.startedAtMs,
                max(run.startedAtMs, run.endedAtMs), runMeasure(run.durationSeconds, scale: 1000),
                runMeasure(run.distanceMeters), runMeasure(run.averageHeartRate),
                runMeasure(run.activeEnergyKilocalories), run.isIndoor, nowMs,
            ])
    }

    /// The owner connected runs and Health has asked its question. The first time is kept.
    public func recordHealthRunsConnected(nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhoneForRuns()
        try transaction("recordHealthRunsConnected") { db -> Void in
            try db.execute(
                sql: "UPDATE health_run_import SET connected_at_ms = COALESCE(connected_at_ms, ?) WHERE id = 1",
                arguments: [nowMs])
        }
    }

    /// A read came to its end. Moves no anchor.
    public func recordHealthRunImport(nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhoneForRuns()
        try transaction("recordHealthRunImport") { db -> Void in
            try db.execute(sql: "UPDATE health_run_import SET last_import_at_ms = ? WHERE id = 1", arguments: [nowMs])
        }
    }

    /// The owner's answer about two stored runs. It can be changed. It names the Health UUIDs and
    /// refers to no row, so reading the runs again never loses it.
    public func settleRunPair(_ pair: RunPair, as decision: RunPairDecision, nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhoneForRuns()
        try transaction("settleRunPair") { db -> Void in
            let held = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM health_run WHERE health_uuid IN (?, ?)",
                arguments: [pair.first.uuidString, pair.second.uuidString]) ?? 0
            guard held == 2 else { throw StoreError.invalid("not two stored runs") }
            try db.execute(
                sql: """
                    INSERT INTO health_run_decision (first_uuid, second_uuid, decision, decided_at_ms)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT (first_uuid, second_uuid) DO UPDATE SET
                        decision = excluded.decision, decided_at_ms = excluded.decided_at_ms
                    """,
                arguments: [pair.first.uuidString, pair.second.uuidString, decision.rawValue, nowMs])
        }
    }

    public func healthRunImportStatus() throws -> HealthRunImportStatus {
        try dbQueue.read { db -> HealthRunImportStatus in try Self.healthRunImportStatus(db) }
    }

    private static func healthRunImportStatus(_ db: Database) throws -> HealthRunImportStatus {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT connected_at_ms, anchor, last_import_at_ms FROM health_run_import WHERE id = 1")
        else { throw StoreError.corruptRecord("health_run_import") }
        let connectedAtMs: Int64? = row["connected_at_ms"]
        let anchor: Data? = row["anchor"]
        let lastImportAtMs: Int64? = row["last_import_at_ms"]
        return HealthRunImportStatus(connectedAtMs: connectedAtMs, anchor: anchor, lastImportAtMs: lastImportAtMs)
    }

    /// The run screens' read. Read-only and one read transaction.
    public func healthRunsRead() throws -> HealthRunsRead {
        try dbQueue.read { db -> HealthRunsRead in try Self.healthRunsRead(db) }
    }

    /// The same inside a transaction (F4-04).
    static func healthRunsRead(_ db: Database) throws -> HealthRunsRead {
        let runs = try Row.fetchAll(
            db, sql: """
                SELECT health_uuid, source_name, source_bundle, device, started_at_ms, ended_at_ms, duration_ms,
                       distance_m, average_heart_rate_bpm, active_energy_kcal, is_indoor
                FROM health_run ORDER BY started_at_ms DESC, health_uuid
                """
        ).map { row -> HealthRun in
            let sourceName: String = row["source_name"]
            let sourceBundle: String = row["source_bundle"]
            let device: String? = row["device"]
            let startedAtMs: Int64 = row["started_at_ms"]
            let endedAtMs: Int64 = row["ended_at_ms"]
            let durationMs: Int64? = row["duration_ms"]
            let distanceMeters: Int64? = row["distance_m"]
            let averageHeartRateBpm: Int64? = row["average_heart_rate_bpm"]
            let activeEnergyKcal: Int64? = row["active_energy_kcal"]
            let isIndoor: Bool? = row["is_indoor"]
            return HealthRun(
                healthUUID: try uuid(row, "health_uuid"), sourceName: sourceName, sourceBundle: sourceBundle,
                device: device, startedAtMs: startedAtMs, endedAtMs: endedAtMs, durationMs: durationMs,
                distanceMeters: distanceMeters, averageHeartRateBpm: averageHeartRateBpm,
                activeEnergyKcal: activeEnergyKcal, isIndoor: isIndoor)
        }
        var decisions: [RunPair: RunPairDecision] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT first_uuid, second_uuid, decision FROM health_run_decision") {
            let text: String = row["decision"]
            guard let decision = RunPairDecision(rawValue: text) else {
                throw StoreError.corruptRecord("health_run_decision.decision")
            }
            decisions[RunPair(try uuid(row, "first_uuid"), try uuid(row, "second_uuid"))] = decision
        }
        return HealthRunsRead(runs: runs, decisions: decisions, status: try Self.healthRunImportStatus(db))
    }
}
