import Foundation
import GRDB

// F3-01b (watch screens): the watch's own settings (screens v1, W10 and decisions D4 and D5) and
// the warm-up rest. Local to the watch and never replicated: the phone holds no rest and does not
// ask for effort.

/// The watch's settings. Rest lengths in whole seconds.
public struct WatchSettings: Equatable, Sendable {
    /// The rest after a working set when neither the plan nor the exercise sets one ("Rest when
    /// the plan sets none"). Every exercise stored today has its own rest, so this is kept for
    /// the plans of F3-02 and changes no rest yet.
    public var defaultRestSeconds: Int64
    /// The rest after a warm-up set (D5: 1:00).
    public var warmupRestSeconds: Int64
    /// Ask "reps left?" after the last set of an exercise (D4: off until switched on).
    public var askEffort: Bool

    public init(defaultRestSeconds: Int64, warmupRestSeconds: Int64, askEffort: Bool) {
        self.defaultRestSeconds = defaultRestSeconds
        self.warmupRestSeconds = warmupRestSeconds
        self.askEffort = askEffort
    }

    /// D5 and D4 as approved: 2:00, 1:00, effort off.
    public static let defaults = WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 60, askEffort: false)

    /// What a rest picker offers, and what the store accepts. The schema repeats it as a CHECK.
    public static let restRange: ClosedRange<Int64> = 15...600

    var isValid: Bool {
        Self.restRange.contains(defaultRestSeconds) && Self.restRange.contains(warmupRestSeconds)
    }
}

extension AppDatabase {
    /// Migration `v4-watch-settings-warmup-rest`, F3-01b (changed in place in the fix round of 3
    /// Dec; it had not shipped). Additive: no row of `v1` to `v3` changes.
    ///
    /// - `watch_setting`: one row, the watch's settings, with the approved defaults.
    /// - `confirm_rest`: per `confirmSet` operation, the rest it started (its length and deadline;
    ///   no deadline after the finish), written in that command's own transaction. A retry with
    ///   the same token returns this deadline, whatever "+30 s" or a setting changed since. The
    ///   rest itself is worked out inside `confirmSet` (`effectiveRestSeconds`): a warm-up rests
    ///   for the warm-up rest (D5), a working set for its exercise's rest. Local to the watch and
    ///   never replicated; the phone never confirms a set, so its table stays empty.
    static func createWatchSettingsSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE watch_setting (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                default_rest_seconds INTEGER NOT NULL CHECK (default_rest_seconds BETWEEN 15 AND 600),
                warmup_rest_seconds INTEGER NOT NULL CHECK (warmup_rest_seconds BETWEEN 15 AND 600),
                ask_effort INTEGER NOT NULL CHECK (ask_effort IN (0, 1)),
                updated_at_ms INTEGER NOT NULL
            ) STRICT;
            INSERT INTO watch_setting (id, default_rest_seconds, warmup_rest_seconds, ask_effort, updated_at_ms)
                VALUES (1, 120, 60, 0, 0);

            CREATE TABLE confirm_rest (
                operation_id TEXT PRIMARY KEY,
                occurrence_id TEXT NOT NULL,
                rest_seconds INTEGER NOT NULL CHECK (rest_seconds BETWEEN 0 AND 3600),
                deadline_ms INTEGER
            ) STRICT;
            """)
    }

    /// The watch's settings, as stored.
    public func watchSettings() throws -> WatchSettings {
        try dbQueue.read { db -> WatchSettings in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT default_rest_seconds, warmup_rest_seconds, ask_effort FROM watch_setting WHERE id = 1")
            else { throw StoreError.corruptRecord("watch_setting") }
            let defaultRest: Int64 = row["default_rest_seconds"]
            let warmupRest: Int64 = row["warmup_rest_seconds"]
            let askEffort: Int64 = row["ask_effort"]
            return WatchSettings(defaultRestSeconds: defaultRest, warmupRestSeconds: warmupRest, askEffort: askEffort == 1)
        }
    }

    /// Stores the watch's settings in one transaction. A rest already running keeps its end; the
    /// warm-up rest applies from the next warm-up logged.
    public func setWatchSettings(_ settings: WatchSettings, nowMs: Int64 = WallClock.nowMs()) throws {
        try requireWatch()
        guard settings.isValid else { throw StoreError.invalid("a rest length is out of range") }
        try transaction("setWatchSettings") { db -> Void in
            try db.execute(
                sql: """
                    UPDATE watch_setting
                    SET default_rest_seconds = ?, warmup_rest_seconds = ?, ask_effort = ?, updated_at_ms = ?
                    WHERE id = 1
                    """,
                arguments: [settings.defaultRestSeconds, settings.warmupRestSeconds, settings.askEffort ? 1 : 0, nowMs])
            guard db.changesCount == 1 else { throw StoreError.corruptRecord("watch_setting") }
        }
    }
}
