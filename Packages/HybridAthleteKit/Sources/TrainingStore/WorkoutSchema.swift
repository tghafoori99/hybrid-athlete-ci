import Foundation
import GRDB

extension AppDatabase {
    /// Migration `v2-workout-sets-operations`. Every table is STRICT. The CHECKs repeat the Swift
    /// validation so that a bug in the Swift layer cannot store an out-of-range set, and the
    /// triggers keep plan rows, voided attempts and settled operations from changing.
    static func createWorkoutSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE store_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                data_revision INTEGER NOT NULL CHECK (data_revision >= 0)
            ) STRICT;
            INSERT INTO store_state (id, data_revision) VALUES (1, 0);

            CREATE TABLE planned_session (
                id TEXT PRIMARY KEY,
                programme_version INTEGER NOT NULL CHECK (programme_version > 0),
                name TEXT NOT NULL CHECK (length(name) > 0),
                seed_token TEXT UNIQUE
            ) STRICT;

            CREATE TABLE planned_exercise (
                id TEXT PRIMARY KEY,
                planned_session_id TEXT NOT NULL REFERENCES planned_session(id),
                position INTEGER NOT NULL CHECK (position > 0),
                exercise_key TEXT NOT NULL CHECK (length(exercise_key) > 0),
                equipment_key TEXT NOT NULL CHECK (length(equipment_key) > 0),
                load_convention TEXT NOT NULL CHECK (load_convention IN ('perDumbbell', 'total')),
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

            CREATE TRIGGER planned_session_no_update BEFORE UPDATE ON planned_session
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER planned_session_no_delete BEFORE DELETE ON planned_session
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER planned_exercise_no_update BEFORE UPDATE ON planned_exercise
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER planned_exercise_no_delete BEFORE DELETE ON planned_exercise
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;

            CREATE TABLE workout (
                id TEXT PRIMARY KEY,
                planned_session_id TEXT REFERENCES planned_session(id),
                status TEXT NOT NULL CHECK (status IN ('active', 'finished')),
                started_at_ms INTEGER NOT NULL,
                finished_at_ms INTEGER,
                writer_installation_id TEXT NOT NULL,
                writer_epoch TEXT NOT NULL,
                writer_generation INTEGER NOT NULL CHECK (writer_generation > 0),
                -- Advanced by every operation applied to this workout, on either device. The
                -- summary reports it; two databases that agree on a workout agree on it.
                revision INTEGER NOT NULL CHECK (revision >= 0),
                rest_occurrence_id TEXT REFERENCES set_occurrence(id),
                rest_deadline_ms INTEGER,
                CHECK ((status = 'active' AND finished_at_ms IS NULL)
                    OR (status = 'finished' AND finished_at_ms IS NOT NULL)),
                CHECK ((rest_occurrence_id IS NULL AND rest_deadline_ms IS NULL)
                    OR (rest_occurrence_id IS NOT NULL AND rest_deadline_ms IS NOT NULL))
            ) STRICT;

            CREATE TABLE performed_exercise (
                id TEXT PRIMARY KEY,
                workout_id TEXT NOT NULL REFERENCES workout(id),
                planned_exercise_id TEXT REFERENCES planned_exercise(id),
                position INTEGER NOT NULL CHECK (position > 0),
                exercise_key TEXT NOT NULL CHECK (length(exercise_key) > 0),
                equipment_key TEXT NOT NULL CHECK (length(equipment_key) > 0),
                load_convention TEXT NOT NULL CHECK (load_convention IN ('perDumbbell', 'total')),
                implement_count INTEGER NOT NULL CHECK (implement_count BETWEEN 1 AND 2),
                rest_seconds INTEGER NOT NULL CHECK (rest_seconds BETWEEN 0 AND 3600),
                CHECK (planned_exercise_id IS NULL OR planned_exercise_id <> id),
                UNIQUE (workout_id, position)
            ) STRICT;

            CREATE TABLE set_occurrence (
                id TEXT PRIMARY KEY,
                performed_exercise_id TEXT NOT NULL REFERENCES performed_exercise(id),
                ordinal INTEGER NOT NULL CHECK (ordinal > 0),
                kind TEXT NOT NULL CHECK (kind IN ('working', 'warmup')),
                UNIQUE (performed_exercise_id, ordinal)
            ) STRICT;

            CREATE TABLE set_attempt (
                id TEXT PRIMARY KEY,
                occurrence_id TEXT NOT NULL REFERENCES set_occurrence(id),
                prior_attempt_id TEXT UNIQUE REFERENCES set_attempt(id),
                revision INTEGER NOT NULL CHECK (revision > 0),
                status TEXT NOT NULL CHECK (status IN ('live', 'voided')),
                weight_grams INTEGER NOT NULL CHECK (weight_grams BETWEEN 1 AND 500000),
                reps INTEGER NOT NULL CHECK (reps BETWEEN 1 AND 100),
                rir INTEGER CHECK (rir BETWEEN 0 AND 10),
                confirmed_at_ms INTEGER NOT NULL,
                CHECK (prior_attempt_id IS NULL OR prior_attempt_id <> id)
            ) STRICT;
            CREATE UNIQUE INDEX set_attempt_one_live_per_occurrence
                ON set_attempt (occurrence_id) WHERE status = 'live';
            CREATE TRIGGER set_attempt_voided_is_final BEFORE UPDATE ON set_attempt WHEN OLD.status = 'voided'
            BEGIN SELECT RAISE(ABORT, 'a voided attempt never changes'); END;
            CREATE TRIGGER set_attempt_revision_steps_by_one BEFORE UPDATE ON set_attempt
                WHEN NEW.revision <> OLD.revision + 1
            BEGIN SELECT RAISE(ABORT, 'an attempt revision advances by exactly one'); END;
            CREATE TRIGGER set_attempt_no_delete BEFORE DELETE ON set_attempt
            BEGIN SELECT RAISE(ABORT, 'attempts are never deleted'); END;

            CREATE TABLE operation_outbox (
                operation_id TEXT PRIMARY KEY,
                sequence INTEGER NOT NULL UNIQUE CHECK (sequence > 0),
                kind TEXT NOT NULL CHECK (kind IN ('startWorkout', 'confirmSet', 'correctSet', 'voidSet', 'finishWorkout')),
                workout_id TEXT NOT NULL REFERENCES workout(id),
                wire BLOB NOT NULL,
                created_at_ms INTEGER NOT NULL,
                status TEXT NOT NULL CHECK (status IN ('pending', 'acknowledged', 'blocked')),
                receiver_installation_id TEXT,
                receiver_epoch TEXT,
                receipt_reason TEXT,
                settled_at_ms INTEGER,
                CHECK ((status = 'pending' AND receipt_reason IS NULL AND settled_at_ms IS NULL
                        AND (receiver_installation_id IS NULL) = (receiver_epoch IS NULL))
                    OR (status = 'acknowledged' AND receipt_reason = 'committed'
                        AND receiver_installation_id IS NOT NULL AND receiver_epoch IS NOT NULL
                        AND settled_at_ms IS NOT NULL)
                    OR (status = 'blocked'
                        AND receipt_reason IN ('voidedSet', 'staleOrCompeting', 'idReusedWithDifferentContent',
                            'sequenceReused', 'wrongWriter', 'invalid', 'parentRefused')
                        AND receiver_installation_id IS NOT NULL AND receiver_epoch IS NOT NULL
                        AND settled_at_ms IS NOT NULL))
            ) STRICT;
            CREATE TRIGGER operation_outbox_settled_is_final BEFORE UPDATE ON operation_outbox
                WHEN OLD.status <> 'pending'
            BEGIN SELECT RAISE(ABORT, 'a settled operation never changes'); END;
            CREATE TRIGGER operation_outbox_no_delete BEFORE DELETE ON operation_outbox
            BEGIN SELECT RAISE(ABORT, 'operations are kept in this slice'); END;

            CREATE TABLE operation_inbox (
                operation_id TEXT PRIMARY KEY,
                sender_installation_id TEXT NOT NULL,
                sender_epoch TEXT NOT NULL,
                sequence INTEGER NOT NULL CHECK (sequence > 0),
                writer_generation INTEGER NOT NULL CHECK (writer_generation > 0),
                workout_id TEXT NOT NULL,
                kind TEXT NOT NULL CHECK (kind IN ('startWorkout', 'confirmSet', 'correctSet', 'voidSet', 'finishWorkout')),
                body BLOB NOT NULL,
                disposition TEXT NOT NULL,
                reason TEXT NOT NULL,
                received_at_ms INTEGER NOT NULL,
                decided_at_ms INTEGER NOT NULL,
                CHECK ((disposition = 'applied' AND reason = 'committed')
                    OR (disposition = 'deferred'
                        AND reason IN ('missingWorkout', 'missingAttempt', 'missingPriorRevision'))
                    OR (disposition = 'refused'
                        AND reason IN ('voidedSet', 'staleOrCompeting', 'idReusedWithDifferentContent',
                            'sequenceReused', 'wrongWriter', 'invalid', 'parentRefused')))
            ) STRICT;
            CREATE UNIQUE INDEX operation_inbox_one_per_sender_sequence
                ON operation_inbox (sender_installation_id, sender_epoch, sequence)
                WHERE reason <> 'sequenceReused';
            CREATE TRIGGER operation_inbox_decided_is_final BEFORE UPDATE ON operation_inbox
                WHEN OLD.disposition <> 'deferred'
            BEGIN SELECT RAISE(ABORT, 'a decided operation never changes'); END;

            -- Every refused start, including one refused for reused content, which has no inbox
            -- row of its own. Later operations for that workout from the same sender are refused.
            CREATE TABLE refused_start (
                workout_id TEXT NOT NULL,
                sender_installation_id TEXT NOT NULL,
                sender_epoch TEXT NOT NULL,
                operation_id TEXT NOT NULL,
                PRIMARY KEY (workout_id, sender_installation_id, sender_epoch)
            ) STRICT;

            CREATE TABLE sender_progress (
                sender_installation_id TEXT NOT NULL,
                sender_epoch TEXT NOT NULL,
                contiguous_through INTEGER NOT NULL CHECK (contiguous_through >= 0),
                highest_seen INTEGER NOT NULL CHECK (highest_seen >= contiguous_through),
                PRIMARY KEY (sender_installation_id, sender_epoch)
            ) STRICT;
            """)
    }
}
