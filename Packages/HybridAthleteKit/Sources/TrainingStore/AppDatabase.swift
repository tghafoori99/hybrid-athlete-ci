import Foundation
import GRDB

/// What the open connection reports about durability. Shown on the diagnostic screen and pinned by tests.
public struct DurabilitySettings: Equatable, Sendable {
    public let journalMode: String
    /// SQLite's numeric value: 2 is FULL.
    public let synchronous: Int
    public let fullFsync: Int
    public let checkpointFullFsync: Int
    public let foreignKeys: Int
    public let sqliteVersion: String
}

public struct LaunchSummary: Equatable, Sendable {
    public let launchCount: Int
    /// Each build that has opened this database, in the order first seen.
    public let builds: [String]
    public let appliedMigrations: [String]
}

/// The app's durable store. One serial connection: every write is one SQLite transaction, and a
/// method returns only after its transaction has committed and a full flush was asked for, also
/// when the transaction changed nothing (a replay).
public final class AppDatabase: Sendable {
    /// Test seam. Runs inside a write transaction after its statements and just before COMMIT,
    /// with the name of the operation. The apps never set it.
    typealias BeforeCommit = @Sendable (Database, String) throws -> Void

    let dbQueue: StoreQueue
    private let beforeCommit: BeforeCommit?
    /// F3-07c (R4): the full flush after each commit.
    let flushes: StoreFlushes
    /// F3-08: shared by the watch's screen and what comes back from the phone.
    public let commandGate = CommandGate()
    public let identity: InstallationIdentity

    /// Opens or creates the database at `path` for `role`.
    /// Throws `StoreError.roleMismatch` if the file belongs to the other role.
    public convenience init(path: String, role: DeviceRole, nowMs: Int64 = WallClock.nowMs()) throws {
        try self.init(path: path, role: role, nowMs: nowMs, beforeCommit: nil)
    }

    /// `flusher` and `taken` (`StoreQueue`) are test seams too; the apps flush the write-ahead log.
    init(
        path: String, role: DeviceRole, nowMs: Int64, flusher: (any StoreFlusher)? = nil,
        taken: @escaping @Sendable () -> Void = {}, beforeCommit: BeforeCommit?
    ) throws {
        self.beforeCommit = beforeCommit
        flushes = StoreFlushes(flusher ?? WALFlusher(databasePath: path))
        var configuration = Configuration()
        configuration.label = "hybrid.store"
        let queue = try DatabaseQueue(path: path, configuration: configuration)

        // GRDB's own WAL option (Configuration.journalMode = .wal) also lowers `synchronous` to
        // NORMAL, under which the newest commits can be lost on power failure. A confirmed set
        // must be durable before the watch says "saved", so WAL is switched on here with
        // synchronous FULL, and with F_FULLFSYNC on Apple platforms. The values are read back and
        // the open fails rather than run with weaker settings.
        try queue.writeWithoutTransaction { db in
            let mode = try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")
            guard mode?.lowercased() == "wal" else {
                throw StoreError.storage("WAL journal mode is unavailable")
            }
            try db.execute(sql: """
                PRAGMA synchronous = FULL;
                PRAGMA fullfsync = ON;
                PRAGMA checkpoint_fullfsync = ON;
                """)
            guard try Int.fetchOne(db, sql: "PRAGMA synchronous") == 2 else {
                throw StoreError.storage("synchronous is not FULL")
            }
        }

        try Self.migrator.migrate(queue)
        identity = try queue.write { db -> InstallationIdentity in
            try Self.loadOrCreateIdentity(db, role: role, nowMs: nowMs)
        }
        dbQueue = StoreQueue(queue, taken: taken)
        // Once for the migrations and the identity together, not after each of their commits.
        flushes.run()
    }

    /// One write transaction. It returns only after COMMIT succeeded and the flush was asked for;
    /// if the body, the seam or COMMIT itself throws, nothing is kept or flushed and the error
    /// reaches the caller.
    ///
    /// F3-07c (R4): `PRAGMA fullfsync` reads back as on, but that does not show what the system's
    /// SQLite asks of the drive, so the store asks itself. It does so while it still has the
    /// connection: no read, and so no message to the other device, sees a commit before its flush.
    func transaction<T>(_ operation: String, _ body: (Database) throws -> T) throws -> T {
        try dbQueue.writeWithoutTransaction { db -> T in
            var value: T?
            try db.inTransaction {
                value = try body(db)
                try beforeCommit?(db, operation)
                return .commit
            }
            flushes.run()
            return value!
        }
    }

    /// Forward-only migrations. Never erase the database on a schema change.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-installation-launch-probe") { db in
            try db.execute(sql: """
                CREATE TABLE installation (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    installation_id TEXT NOT NULL,
                    database_epoch TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('watch', 'phone')),
                    created_at_ms INTEGER NOT NULL
                ) STRICT;

                CREATE TABLE launch (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    build TEXT NOT NULL,
                    launched_at_ms INTEGER NOT NULL
                ) STRICT;

                CREATE TABLE probe_outbound (
                    ping_id TEXT PRIMARY KEY,
                    sequence INTEGER NOT NULL UNIQUE CHECK (sequence > 0),
                    sent_at_ms INTEGER NOT NULL,
                    acked_at_ms INTEGER,
                    receiver_installation_id TEXT,
                    receiver_epoch TEXT,
                    receiver_sequence INTEGER,
                    CHECK (
                        (acked_at_ms IS NULL AND receiver_installation_id IS NULL
                            AND receiver_epoch IS NULL AND receiver_sequence IS NULL)
                        OR (acked_at_ms IS NOT NULL AND receiver_installation_id IS NOT NULL
                            AND receiver_epoch IS NOT NULL AND receiver_sequence IS NOT NULL)
                    )
                ) STRICT;

                CREATE TABLE probe_inbound (
                    ping_id TEXT PRIMARY KEY,
                    sender_installation_id TEXT NOT NULL,
                    sender_epoch TEXT NOT NULL,
                    sender_sequence INTEGER NOT NULL CHECK (sender_sequence > 0),
                    sent_at_ms INTEGER NOT NULL,
                    receiver_sequence INTEGER NOT NULL UNIQUE CHECK (receiver_sequence > 0),
                    committed_at_ms INTEGER NOT NULL,
                    UNIQUE (sender_installation_id, sender_epoch, sender_sequence)
                ) STRICT;
                """)
        }
        // F2. Additive: the v1 tables and their rows are not touched.
        migrator.registerMigration("v2-workout-sets-operations") { db in
            try AppDatabase.createWorkoutSchema(db)
        }
        // F3-01a. Additive: no v1 or v2 row changes (see `createSessionsSchema`).
        migrator.registerMigration("v3-sessions-extra-sets-rest") { db in
            try AppDatabase.createSessionsSchema(db)
        }
        // F3-01b. Additive: the watch's settings and the warm-up rest (see
        // `createWatchSettingsSchema`); no row of v1 to v3 changes.
        migrator.registerMigration("v4-watch-settings-warmup-rest") { db in
            try AppDatabase.createWatchSettingsSchema(db)
        }
        // F3-07a. Additive: the watch's Health save record (see `createWatchHealthSchema`); no
        // row of v1 to v4 changes.
        migrator.registerMigration("v5-watch-health-workout") { db in
            try AppDatabase.createWatchHealthSchema(db)
        }
        // F3-07b. Session figures, answered start requests and the watch's Health access (see
        // `createSessionFiguresSchema`); no stored row changes. Build 11 was released without it, so
        // it runs here on a new install and after v7 to v9 on a device that had build 11.
        migrator.registerMigration("v6-session-figures") { db in
            try AppDatabase.createSessionFiguresSchema(db)
        }
        // F3-02. Additive: the plan library (see `createPlanLibrarySchema`); every row already
        // stored keeps its values.
        migrator.registerMigration("v7-plan-library") { db in
            try AppDatabase.createPlanLibrarySchema(db)
        }
        // F4-01. Additive and independent of v6 and v7: the phone's runs from Health (see
        // `createHealthRunsSchema`); no row of v1 to v5 changes.
        migrator.registerMigration("v8-health-runs") { db in
            try AppDatabase.createHealthRunsSchema(db)
        }
        // F4-03. Additive and independent of v6 to v8: the BJJ sessions logged on the phone (see
        // `createBJJSchema`); no row of an earlier migration changes.
        migrator.registerMigration("v9-bjj-sessions") { db in
            try AppDatabase.createBJJSchema(db)
        }
        // F4-04. Additive and independent of v6 to v9: the effort of workouts and runs, on the phone (see
        // `createSessionEffortSchema`); no row of an earlier migration changes.
        migrator.registerMigration("v10-session-effort") { db in
            try AppDatabase.createSessionEffortSchema(db)
        }
        // F5-01. Additive, after v7 and independent of v6: training blocks, on the phone (see
        // `createTrainingBlockSchema`); no row of an earlier migration changes.
        migrator.registerMigration("v11-training-block") { db in
            try AppDatabase.createTrainingBlockSchema(db)
        }
        // F3-03. Additive and independent of v11 and v13: changes to a running workout (see
        // `createWorkoutChangesSchema`); no stored row changes.
        migrator.registerMigration("v12-workout-changes") { db in
            try AppDatabase.createWorkoutChangesSchema(db)
        }
        // F3-05. Additive and independent of v6 to v12: the phone stores a restore replaced (see
        // `createRecoverySchema`); no stored row changes.
        migrator.registerMigration("v13-recovery") { db in
            try AppDatabase.createRecoverySchema(db)
        }
        // F4-05. Additive and independent of every other migration: the switch for planned runs and the plans
        // runs were started from, on the phone (see `createPlannedRunsSchema`); no stored row changes.
        migrator.registerMigration("v14-planned-runs") { db in
            try AppDatabase.createPlannedRunsSchema(db)
        }
        // F5-02. Additive, after v11: the owner's marks on days and the answers to suggestions, on the phone (see
        // `createAdaptingPlanSchema`); no stored row changes.
        migrator.registerMigration("v15-adapting-plan") { db in
            try AppDatabase.createAdaptingPlanSchema(db)
        }
        // F5-05. Additive, after v11: the owner's answers in block reviews, on the phone (see
        // `createBlockReviewSchema`); no stored row changes.
        migrator.registerMigration("v16-block-review") { db in
            try AppDatabase.createBlockReviewSchema(db)
        }
        // UI2-5. Additive and independent of every other migration: the owner's typical efforts (D-V2-01), on the
        // phone (see `createTypicalEffortSchema`); no stored row changes.
        migrator.registerMigration("v17-typical-effort") { db in
            try AppDatabase.createTypicalEffortSchema(db)
        }
        return migrator
    }

    private static func loadOrCreateIdentity(_ db: Database, role: DeviceRole, nowMs: Int64) throws -> InstallationIdentity {
        let existing = try Row.fetchOne(db, sql: """
            SELECT installation_id, database_epoch, role, created_at_ms FROM installation WHERE id = 1
            """)
        if let existing {
            let storedRole: String = existing["role"]
            guard storedRole == role.rawValue else {
                throw StoreError.roleMismatch(expected: role, found: storedRole)
            }
            let createdAtMs: Int64 = existing["created_at_ms"]
            return InstallationIdentity(
                installationID: try uuid(existing, "installation_id"),
                databaseEpoch: try uuid(existing, "database_epoch"),
                role: role,
                createdAtMs: createdAtMs)
        }
        let created = InstallationIdentity(
            installationID: UUID(), databaseEpoch: UUID(), role: role, createdAtMs: nowMs)
        try db.execute(
            sql: """
                INSERT INTO installation (id, installation_id, database_epoch, role, created_at_ms)
                VALUES (1, ?, ?, ?, ?)
                """,
            arguments: [created.installationID.uuidString, created.databaseEpoch.uuidString, role.rawValue, nowMs])
        return created
    }

    // MARK: Launch log (evidence that data survives an app update)

    /// Records one process launch and returns the totals including it.
    @discardableResult
    public func recordLaunch(build: String, nowMs: Int64 = WallClock.nowMs()) throws -> LaunchSummary {
        try transaction("recordLaunch") { db -> LaunchSummary in
            try db.execute(
                sql: "INSERT INTO launch (build, launched_at_ms) VALUES (?, ?)",
                arguments: [build, nowMs])
            return try Self.launchSummary(db)
        }
    }

    public func launchSummary() throws -> LaunchSummary {
        try dbQueue.read { db -> LaunchSummary in try Self.launchSummary(db) }
    }

    private static func launchSummary(_ db: Database) throws -> LaunchSummary {
        LaunchSummary(
            launchCount: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM launch") ?? 0,
            builds: try String.fetchAll(db, sql: "SELECT build FROM launch GROUP BY build ORDER BY MIN(sequence)"),
            appliedMigrations: try migrator.appliedMigrations(db))
    }

    // MARK: Diagnostics

    public func durabilitySettings() throws -> DurabilitySettings {
        try dbQueue.read { db -> DurabilitySettings in
            DurabilitySettings(
                journalMode: try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? "",
                synchronous: try Int.fetchOne(db, sql: "PRAGMA synchronous") ?? -1,
                fullFsync: try Int.fetchOne(db, sql: "PRAGMA fullfsync") ?? -1,
                checkpointFullFsync: try Int.fetchOne(db, sql: "PRAGMA checkpoint_fullfsync") ?? -1,
                foreignKeys: try Int.fetchOne(db, sql: "PRAGMA foreign_keys") ?? -1,
                sqliteVersion: try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? "")
        }
    }
}

/// Reads a UUID stored as text. Identifiers are stored as uppercase UUID strings throughout.
func uuid(_ row: Row, _ column: String) throws -> UUID {
    let text: String = row[column]
    guard let value = UUID(uuidString: text) else { throw StoreError.corruptRecord(column) }
    return value
}
