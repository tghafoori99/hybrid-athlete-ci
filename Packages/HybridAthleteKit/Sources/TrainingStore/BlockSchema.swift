import Foundation
import GRDB

extension AppDatabase {
    /// Migration `v11-training-block`, F5-01. Additive: six new tables and their triggers, and no row of an
    /// earlier migration changes. It refers to `library_workout` of `v7` and to nothing `v6` rebuilds, so
    /// `v6` may run before or after it.
    ///
    /// A version is written in one order: its gym limits, weeks and sessions first, the version's own row
    /// last. That row seals it: from then on nothing can be added to, changed in or taken from it, also not
    /// by SQL (B2). The references to the version are checked at COMMIT, so none of them stays without one.
    /// The insert triggers also stop `INSERT OR REPLACE`, for which SQLite runs no delete trigger, by key
    /// and by rowid.
    ///
    /// Days are calendar days without a time zone (`TrainingDay`). A position of 1 or 2 is also the limit of
    /// two sessions a day; the other hard limits are checked in Swift, in the approval's transaction (B4).
    static func createTrainingBlockSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE training_block (
                block_id TEXT PRIMARY KEY,
                start_day INTEGER NOT NULL CHECK (start_day > 0 AND (start_day + 3) % 7 = 0),
                weeks INTEGER NOT NULL CHECK (weeks BETWEEN 4 AND 6)
            ) STRICT;

            CREATE TABLE training_block_end (
                block_id TEXT PRIMARY KEY REFERENCES training_block(block_id),
                last_day INTEGER NOT NULL,
                ended_at_ms INTEGER NOT NULL
            ) STRICT;

            CREATE TABLE training_block_version (
                version_id TEXT PRIMARY KEY,
                block_id TEXT NOT NULL REFERENCES training_block(block_id),
                number INTEGER NOT NULL CHECK (number > 0),
                effective_day INTEGER NOT NULL,
                name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 60),
                goal TEXT CHECK (length(goal) BETWEEN 1 AND 200),
                approved_at_ms INTEGER NOT NULL,
                UNIQUE (block_id, number)
            ) STRICT;

            CREATE TABLE training_block_gym_limit (
                version_id TEXT NOT NULL REFERENCES training_block_version(version_id) DEFERRABLE INITIALLY DEFERRED,
                weekday INTEGER NOT NULL CHECK (weekday BETWEEN 0 AND 6),
                minutes INTEGER NOT NULL CHECK (minutes BETWEEN 30 AND 120),
                PRIMARY KEY (version_id, weekday)
            ) STRICT;

            CREATE TABLE training_block_week (
                version_id TEXT NOT NULL REFERENCES training_block_version(version_id) DEFERRABLE INITIALLY DEFERRED,
                week INTEGER NOT NULL CHECK (week BETWEEN 1 AND 6),
                effort_low INTEGER NOT NULL CHECK (effort_low BETWEEN 0 AND 6),
                effort_high INTEGER NOT NULL CHECK (effort_high BETWEEN effort_low AND 6),
                PRIMARY KEY (version_id, week)
            ) STRICT;

            CREATE TABLE training_block_session (
                version_id TEXT NOT NULL REFERENCES training_block_version(version_id) DEFERRABLE INITIALLY DEFERRED,
                day INTEGER NOT NULL,
                position INTEGER NOT NULL CHECK (position BETWEEN 1 AND 2),
                kind TEXT NOT NULL CHECK (kind IN ('gym', 'easyRun', 'longRun', 'bjj')),
                is_core INTEGER NOT NULL CHECK (is_core IN (0, 1)),
                workout_id TEXT REFERENCES library_workout(id),
                minutes INTEGER CHECK (minutes BETWEEN 0 AND 300),
                sparring_minutes INTEGER CHECK (sparring_minutes BETWEEN 0 AND 300),
                PRIMARY KEY (version_id, day, position),
                CHECK ((kind = 'gym') = (workout_id IS NOT NULL)),
                CHECK ((kind = 'gym') = (minutes IS NULL)),
                CHECK ((kind = 'bjj') = (sparring_minutes IS NOT NULL))
            ) STRICT;

            CREATE TRIGGER training_block_added_once BEFORE INSERT ON training_block
                WHEN EXISTS (SELECT 1 FROM training_block WHERE block_id = NEW.block_id)
            BEGIN SELECT RAISE(ABORT, 'a block is added once'); END;
            CREATE TRIGGER training_block_one_at_a_time BEFORE INSERT ON training_block
                WHEN EXISTS (
                    SELECT 1 FROM training_block b LEFT JOIN training_block_end e ON e.block_id = b.block_id
                    WHERE b.block_id <> NEW.block_id
                      AND NEW.start_day < COALESCE(e.last_day + 1, b.start_day + 7 * b.weeks))
            BEGIN SELECT RAISE(ABORT, 'one block at a time'); END;

            CREATE TRIGGER training_block_end_added_once BEFORE INSERT ON training_block_end
                WHEN EXISTS (SELECT 1 FROM training_block_end WHERE block_id = NEW.block_id)
            BEGIN SELECT RAISE(ABORT, 'a block ends once'); END;

            CREATE TRIGGER training_block_version_added_once BEFORE INSERT ON training_block_version
                WHEN EXISTS (SELECT 1 FROM training_block_version WHERE version_id = NEW.version_id)
            BEGIN SELECT RAISE(ABORT, 'a version is approved once'); END;
            CREATE TRIGGER training_block_version_is_next BEFORE INSERT ON training_block_version
                WHEN NEW.number <> (
                    SELECT COALESCE(MAX(number), 0) + 1 FROM training_block_version WHERE block_id = NEW.block_id)
            BEGIN SELECT RAISE(ABORT, 'a version takes the next number'); END;
            CREATE TRIGGER training_block_version_needs_block BEFORE INSERT ON training_block_version
                WHEN NOT EXISTS (
                    SELECT 1 FROM training_block b
                    WHERE b.block_id = NEW.block_id AND NEW.effective_day >= b.start_day
                      AND NEW.effective_day < b.start_day + 7 * b.weeks
                      AND NOT EXISTS (SELECT 1 FROM training_block_end e WHERE e.block_id = b.block_id))
            BEGIN SELECT RAISE(ABORT, 'a version needs a day of a block that has not ended'); END;
            CREATE TRIGGER training_block_version_is_whole BEFORE INSERT ON training_block_version
                WHEN (SELECT COUNT(*) FROM training_block_gym_limit WHERE version_id = NEW.version_id) <> 7
                  OR EXISTS (
                    SELECT 1 FROM training_block b WHERE b.block_id = NEW.block_id AND (
                        (SELECT COUNT(*) FROM training_block_week w WHERE w.version_id = NEW.version_id
                            AND w.week > (NEW.effective_day - b.start_day) / 7 AND w.week <= b.weeks)
                            <> b.weeks - (NEW.effective_day - b.start_day) / 7
                        OR EXISTS (
                            SELECT 1 FROM training_block_session s WHERE s.version_id = NEW.version_id
                                AND (s.day < NEW.effective_day OR s.day >= b.start_day + 7 * b.weeks))))
            BEGIN SELECT RAISE(ABORT, 'a version is approved whole'); END;
            """)
        for table in ["training_block_gym_limit", "training_block_week", "training_block_session"] {
            try db.execute(sql: """
                CREATE TRIGGER \(table)_sealed BEFORE INSERT ON \(table)
                    WHEN EXISTS (SELECT 1 FROM training_block_version WHERE version_id = NEW.version_id)
                BEGIN SELECT RAISE(ABORT, 'an approved version takes no more rows'); END;
                """)
        }
        for table in [
            "training_block", "training_block_end", "training_block_version", "training_block_gym_limit",
            "training_block_week", "training_block_session",
        ] {
            try db.execute(sql: """
                CREATE TRIGGER \(table)_no_update BEFORE UPDATE ON \(table)
                BEGIN SELECT RAISE(ABORT, 'what was approved never changes'); END;
                CREATE TRIGGER \(table)_no_delete BEFORE DELETE ON \(table)
                BEGIN SELECT RAISE(ABORT, 'what was approved stays on record'); END;
                CREATE TRIGGER \(table)_no_replace BEFORE INSERT ON \(table)
                    WHEN EXISTS (SELECT 1 FROM \(table) WHERE rowid = NEW.rowid)
                BEGIN SELECT RAISE(ABORT, 'what was approved is never replaced'); END;
                """)
        }
    }
}
