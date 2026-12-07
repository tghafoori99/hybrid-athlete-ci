import Foundation
import GRDB

extension AppDatabase {
    /// Migration `v7-plan-library`, F3-02. It needs only `v2` to `v5`, so it works whether or not
    /// `v6-session-figures` ran. No stored value changes.
    ///
    /// - `planned_exercise` and `performed_exercise` are rebuilt only because a CHECK cannot be
    ///   altered in SQLite: the four new load conventions. Every row is copied with its rowid and
    ///   every column unchanged, and the triggers are created again as `v2` wrote them. Other
    ///   tables name these two by table name, so their references hold after the rename. GRDB runs
    ///   a migration with foreign keys off and checks them all before it commits.
    /// - `planned_exercise_detail`: the exercise's name and load step in a plan version made in the
    ///   library. Beside the plan row (as `planned_warmup_suggestion` is), and immutable like it.
    /// - The phone's library: `library_exercise`, `library_alternative`, `gym`, `gym_exercise`,
    ///   `library_workout`, `library_workout_exercise`; `plan_version` (which workout each plan
    ///   version belongs to); `plan_outgoing` (the plan as published, one row) and `plan_watch` (the
    ///   pairing ID and what the watch on the wrist says it holds, one row).
    /// - The watch's copy: `received_plan` (one row), `received_plan_workout` (its workouts; a
    ///   version that is no longer current keeps its row with no position) and `heard_phone` (the
    ///   last pairing ID read, one row).
    /// - `set_attempt` is rebuilt the same way, for its CHECK: 0 grams, which two triggers allow only
    ///   for an exercise counted as bodyweight plus load.
    static func createPlanLibrarySchema(_ db: Database) throws {
        try rebuildExerciseTables(db)
        try rebuildSetAttempts(db)
        try db.execute(sql: """
            CREATE TABLE planned_exercise_detail (
                planned_exercise_id TEXT PRIMARY KEY REFERENCES planned_exercise(id),
                name TEXT NOT NULL CHECK (length(name) > 0),
                load_step_grams INTEGER NOT NULL CHECK (load_step_grams BETWEEN 100 AND 50000)
            ) STRICT;
            CREATE TRIGGER planned_exercise_detail_no_update BEFORE UPDATE ON planned_exercise_detail
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER planned_exercise_detail_no_delete BEFORE DELETE ON planned_exercise_detail
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;

            CREATE TABLE library_exercise (
                id TEXT PRIMARY KEY CHECK (length(CAST(id AS BLOB)) BETWEEN 1 AND 64),
                name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 60),
                body_area TEXT NOT NULL CHECK (length(body_area) > 0),
                equipment_key TEXT NOT NULL CHECK (length(equipment_key) > 0),
                load_convention TEXT NOT NULL CHECK (load_convention IN
                    ('perDumbbell', 'barTotal', 'machinePlates', 'machineStack', 'bodyweightPlus')),
                load_step_grams INTEGER NOT NULL CHECK (load_step_grams BETWEEN 100 AND 50000),
                rep_target_low INTEGER NOT NULL CHECK (rep_target_low BETWEEN 1 AND 100),
                rep_target_high INTEGER NOT NULL CHECK (rep_target_high BETWEEN rep_target_low AND 100),
                rest_seconds INTEGER NOT NULL CHECK (rest_seconds BETWEEN 15 AND 600),
                archived_at_ms INTEGER
            ) STRICT;
            -- `exercise_key` of a plan or performed row is the library's ID: such an exercise stays.
            -- The watch's built-in workouts use three IDs before anything reaches the phone.
            CREATE TRIGGER library_exercise_used_no_delete BEFORE DELETE ON library_exercise
                WHEN OLD.id IN ('db-bench-press', 'db-row', 'db-shoulder-press')
                    OR EXISTS (SELECT 1 FROM planned_exercise p WHERE p.exercise_key = OLD.id)
                    OR EXISTS (SELECT 1 FROM performed_exercise e WHERE e.exercise_key = OLD.id)
            BEGIN SELECT RAISE(ABORT, 'an exercise used by a workout is archived, never deleted'); END;

            CREATE TABLE library_alternative (
                exercise_id TEXT NOT NULL REFERENCES library_exercise(id),
                position INTEGER NOT NULL CHECK (position > 0),
                alternative_id TEXT NOT NULL REFERENCES library_exercise(id),
                CHECK (exercise_id <> alternative_id),
                PRIMARY KEY (exercise_id, position),
                UNIQUE (exercise_id, alternative_id)
            ) STRICT;

            CREATE TABLE gym (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 60)
            ) STRICT;

            -- A row means the owner confirmed it, on that date. No row means not checked.
            CREATE TABLE gym_exercise (
                gym_id TEXT NOT NULL REFERENCES gym(id),
                exercise_id TEXT NOT NULL REFERENCES library_exercise(id),
                confirmed_at_ms INTEGER NOT NULL CHECK (confirmed_at_ms >= 0),
                PRIMARY KEY (gym_id, exercise_id)
            ) STRICT;

            CREATE TABLE library_workout (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 60),
                position INTEGER NOT NULL UNIQUE CHECK (position > 0),
                archived_at_ms INTEGER
            ) STRICT;

            CREATE TABLE library_workout_exercise (
                workout_id TEXT NOT NULL REFERENCES library_workout(id),
                position INTEGER NOT NULL CHECK (position > 0),
                exercise_id TEXT NOT NULL REFERENCES library_exercise(id),
                warmup_sets INTEGER NOT NULL CHECK (warmup_sets BETWEEN 0 AND 5),
                working_sets INTEGER NOT NULL CHECK (working_sets BETWEEN 1 AND 20),
                rep_target_low INTEGER NOT NULL CHECK (rep_target_low BETWEEN 1 AND 100),
                rep_target_high INTEGER NOT NULL CHECK (rep_target_high BETWEEN rep_target_low AND 100),
                rest_seconds INTEGER NOT NULL CHECK (rest_seconds BETWEEN 15 AND 600),
                PRIMARY KEY (workout_id, position),
                UNIQUE (workout_id, exercise_id)
            ) STRICT;

            CREATE TABLE plan_version (
                planned_session_id TEXT PRIMARY KEY REFERENCES planned_session(id),
                workout_id TEXT NOT NULL REFERENCES library_workout(id),
                created_at_ms INTEGER NOT NULL
            ) STRICT;
            CREATE TRIGGER plan_version_no_update BEFORE UPDATE ON plan_version
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER plan_version_no_delete BEFORE DELETE ON plan_version
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;

            CREATE TABLE plan_outgoing (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                revision INTEGER NOT NULL CHECK (revision > 0),
                body BLOB NOT NULL
            ) STRICT;
            CREATE TRIGGER plan_outgoing_moves_forward BEFORE UPDATE ON plan_outgoing
                WHEN NEW.revision <= OLD.revision
            BEGIN SELECT RAISE(ABORT, 'a plan revision only moves forward'); END;

            CREATE TABLE plan_watch (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                pairing_id TEXT NOT NULL,
                watch_installation_id TEXT,
                watch_epoch TEXT,
                revision INTEGER NOT NULL CHECK (revision >= 0),
                CHECK ((watch_installation_id IS NULL) = (watch_epoch IS NULL)),
                CHECK (watch_installation_id IS NOT NULL OR revision = 0)
            ) STRICT;

            CREATE TABLE heard_phone (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                pairing_id TEXT NOT NULL
            ) STRICT;

            CREATE TABLE received_plan (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                phone_installation_id TEXT NOT NULL,
                phone_epoch TEXT NOT NULL,
                revision INTEGER NOT NULL CHECK (revision > 0),
                body BLOB NOT NULL,
                received_at_ms INTEGER NOT NULL
            ) STRICT;

            CREATE TABLE received_plan_workout (
                planned_session_id TEXT PRIMARY KEY REFERENCES planned_session(id),
                workout_id TEXT NOT NULL,
                position INTEGER UNIQUE CHECK (position > 0)
            ) STRICT;
            """)
    }

    /// `set_attempt` with 0 grams in its CHECK. Rows, rowids, the index and the triggers of `v2` stay.
    private static func rebuildSetAttempts(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE set_attempt_v7 (
                id TEXT PRIMARY KEY,
                occurrence_id TEXT NOT NULL REFERENCES set_occurrence(id),
                prior_attempt_id TEXT UNIQUE REFERENCES set_attempt(id),
                revision INTEGER NOT NULL CHECK (revision > 0),
                status TEXT NOT NULL CHECK (status IN ('live', 'voided')),
                weight_grams INTEGER NOT NULL CHECK (weight_grams BETWEEN 0 AND 500000),
                reps INTEGER NOT NULL CHECK (reps BETWEEN 1 AND 100),
                rir INTEGER CHECK (rir BETWEEN 0 AND 10),
                confirmed_at_ms INTEGER NOT NULL,
                CHECK (prior_attempt_id IS NULL OR prior_attempt_id <> id)
            ) STRICT;
            INSERT INTO set_attempt_v7 (rowid, id, occurrence_id, prior_attempt_id, revision, status, weight_grams,
                reps, rir, confirmed_at_ms)
            SELECT rowid, id, occurrence_id, prior_attempt_id, revision, status, weight_grams, reps, rir,
                confirmed_at_ms FROM set_attempt ORDER BY rowid;
            DROP TABLE set_attempt;
            ALTER TABLE set_attempt_v7 RENAME TO set_attempt;
            CREATE UNIQUE INDEX set_attempt_one_live_per_occurrence
                ON set_attempt (occurrence_id) WHERE status = 'live';
            CREATE TRIGGER set_attempt_voided_is_final BEFORE UPDATE ON set_attempt WHEN OLD.status = 'voided'
            BEGIN SELECT RAISE(ABORT, 'a voided attempt never changes'); END;
            CREATE TRIGGER set_attempt_revision_steps_by_one BEFORE UPDATE ON set_attempt
                WHEN NEW.revision <> OLD.revision + 1
            BEGIN SELECT RAISE(ABORT, 'an attempt revision advances by exactly one'); END;
            CREATE TRIGGER set_attempt_no_delete BEFORE DELETE ON set_attempt
            BEGIN SELECT RAISE(ABORT, 'attempts are never deleted'); END;
            CREATE TRIGGER set_attempt_no_load_insert BEFORE INSERT ON set_attempt
                WHEN NEW.weight_grams = 0 AND NOT EXISTS (
                    SELECT 1 FROM set_occurrence o JOIN performed_exercise e ON e.id = o.performed_exercise_id
                    WHERE o.id = NEW.occurrence_id AND e.load_convention = 'bodyweightPlus')
            BEGIN SELECT RAISE(ABORT, 'only bodyweight plus load can have no added weight'); END;
            CREATE TRIGGER set_attempt_no_load_update BEFORE UPDATE ON set_attempt
                WHEN NEW.weight_grams = 0 AND NOT EXISTS (
                    SELECT 1 FROM set_occurrence o JOIN performed_exercise e ON e.id = o.performed_exercise_id
                    WHERE o.id = NEW.occurrence_id AND e.load_convention = 'bodyweightPlus')
            BEGIN SELECT RAISE(ABORT, 'only bodyweight plus load can have no added weight'); END;
            """)
    }

    /// The two tables whose `load_convention` CHECK gains the new conventions.
    private static func rebuildExerciseTables(_ db: Database) throws {
        let conventions = "'perDumbbell', 'total', 'barTotal', 'machinePlates', 'machineStack', 'bodyweightPlus'"
        let planned = """
            id, planned_session_id, position, exercise_key, equipment_key, load_convention, implement_count,
            warmup_sets, working_sets, rep_target_low, rep_target_high, rest_seconds, suggested_weight_grams,
            suggested_reps
            """
        let performed = """
            id, workout_id, planned_exercise_id, position, exercise_key, equipment_key, load_convention,
            implement_count, rest_seconds
            """
        try db.execute(sql: """
            CREATE TABLE planned_exercise_v7 (
                id TEXT PRIMARY KEY,
                planned_session_id TEXT NOT NULL REFERENCES planned_session(id),
                position INTEGER NOT NULL CHECK (position > 0),
                exercise_key TEXT NOT NULL CHECK (length(exercise_key) > 0),
                equipment_key TEXT NOT NULL CHECK (length(equipment_key) > 0),
                load_convention TEXT NOT NULL CHECK (load_convention IN (\(conventions))),
                implement_count INTEGER NOT NULL CHECK (implement_count BETWEEN 1 AND 2),
                warmup_sets INTEGER NOT NULL CHECK (warmup_sets BETWEEN 0 AND 10),
                working_sets INTEGER NOT NULL CHECK (working_sets BETWEEN 1 AND 100),
                rep_target_low INTEGER NOT NULL CHECK (rep_target_low BETWEEN 1 AND 100),
                rep_target_high INTEGER NOT NULL CHECK (rep_target_high BETWEEN rep_target_low AND 100),
                rest_seconds INTEGER NOT NULL CHECK (rest_seconds BETWEEN 0 AND 3600),
                suggested_weight_grams INTEGER CHECK (suggested_weight_grams BETWEEN 1 AND 500000),
                suggested_reps INTEGER CHECK (suggested_reps BETWEEN 1 AND 100),
                UNIQUE (planned_session_id, position)
            ) STRICT;
            INSERT INTO planned_exercise_v7 (rowid, \(planned))
            SELECT rowid, \(planned) FROM planned_exercise;
            DROP TABLE planned_exercise;
            ALTER TABLE planned_exercise_v7 RENAME TO planned_exercise;
            CREATE TRIGGER planned_exercise_no_update BEFORE UPDATE ON planned_exercise
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER planned_exercise_no_delete BEFORE DELETE ON planned_exercise
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;

            CREATE TABLE performed_exercise_v7 (
                id TEXT PRIMARY KEY,
                workout_id TEXT NOT NULL REFERENCES workout(id),
                planned_exercise_id TEXT REFERENCES planned_exercise(id),
                position INTEGER NOT NULL CHECK (position > 0),
                exercise_key TEXT NOT NULL CHECK (length(exercise_key) > 0),
                equipment_key TEXT NOT NULL CHECK (length(equipment_key) > 0),
                load_convention TEXT NOT NULL CHECK (load_convention IN (\(conventions))),
                implement_count INTEGER NOT NULL CHECK (implement_count BETWEEN 1 AND 2),
                rest_seconds INTEGER NOT NULL CHECK (rest_seconds BETWEEN 0 AND 3600),
                CHECK (planned_exercise_id IS NULL OR planned_exercise_id <> id),
                UNIQUE (workout_id, position)
            ) STRICT;
            INSERT INTO performed_exercise_v7 (rowid, \(performed))
            SELECT rowid, \(performed) FROM performed_exercise;
            DROP TABLE performed_exercise;
            ALTER TABLE performed_exercise_v7 RENAME TO performed_exercise;
            """)
    }
}
