import Foundation
import GRDB

// UI2-5, decision D-V2-01: the typical efforts the plan's load is worked out with (`load.planned.v1`), as the owner
// set them in Settings. One row on the phone, or none: no row means the defaults of D-V2-01. Kept in a backup and
// back with a restore, as everything else the owner entered.

extension TypicalEffort {
    /// Each one is a whole number from 1 to 10. The schema repeats it as a CHECK.
    public var isValid: Bool {
        [gym, easyRun, longRun, bjjClass, bjjSparring].allSatisfy { effort -> Bool in Self.range.contains(effort) }
    }
}

extension AppDatabase {
    /// Migration `v17-typical-effort`, UI2-5. Additive: one new table, empty, without a reference to any other table.
    /// No row of `typical_effort` means the defaults.
    static func createTypicalEffortSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE typical_effort (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                gym INTEGER NOT NULL CHECK (gym BETWEEN 1 AND 10),
                easy_run INTEGER NOT NULL CHECK (easy_run BETWEEN 1 AND 10),
                long_run INTEGER NOT NULL CHECK (long_run BETWEEN 1 AND 10),
                bjj_class INTEGER NOT NULL CHECK (bjj_class BETWEEN 1 AND 10),
                bjj_sparring INTEGER NOT NULL CHECK (bjj_sparring BETWEEN 1 AND 10),
                updated_at_ms INTEGER NOT NULL
            ) STRICT;
            """)
    }

    /// The typical efforts as stored, or the defaults when none are.
    public func typicalEffort() throws -> TypicalEffort {
        try dbQueue.read { db -> TypicalEffort in try Self.typicalEffort(db) }
    }

    static func typicalEffort(_ db: Database) throws -> TypicalEffort {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT gym, easy_run, long_run, bjj_class, bjj_sparring FROM typical_effort WHERE id = 1")
        else { return .defaults }
        let stored = TypicalEffort(
            gym: row["gym"], easyRun: row["easy_run"], longRun: row["long_run"], bjjClass: row["bjj_class"],
            bjjSparring: row["bjj_sparring"])
        guard stored.isValid else { throw StoreError.corruptRecord("typical_effort") }
        return stored
    }

    /// Stores all five in one transaction. A value outside 1 to 10 is refused, and nothing is written.
    public func setTypicalEffort(_ efforts: TypicalEffort, nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhone()
        guard efforts.isValid else { throw StoreError.invalid("a typical effort is out of range") }
        try transaction("setTypicalEffort") { db -> Void in
            try db.execute(
                sql: """
                    INSERT INTO typical_effort (id, gym, easy_run, long_run, bjj_class, bjj_sparring, updated_at_ms)
                    VALUES (1, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET gym = excluded.gym, easy_run = excluded.easy_run,
                        long_run = excluded.long_run, bjj_class = excluded.bjj_class,
                        bjj_sparring = excluded.bjj_sparring, updated_at_ms = excluded.updated_at_ms
                    """,
                arguments: [
                    efforts.gym, efforts.easyRun, efforts.longRun, efforts.bjjClass, efforts.bjjSparring, nowMs,
                ])
        }
    }

    /// `Reset to defaults`: the row goes, so the defaults apply again.
    public func resetTypicalEffort() throws {
        try requirePhone()
        try transaction("resetTypicalEffort") { db -> Void in
            try db.execute(sql: "DELETE FROM typical_effort WHERE id = 1")
        }
    }
}
