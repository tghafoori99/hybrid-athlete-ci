import Foundation
import GRDB

extension AppDatabase {
    /// Migration `v3-sessions-extra-sets-rest`, F3-01a. Additive: no row of `v1` or `v2` changes.
    ///
    /// - New STRICT tables: `set_occurrence_added` (which slots were added beyond the plan, by
    ///   which operation), `planned_warmup_suggestion` (the plan's warm-up suggestion, immutable
    ///   like the rest of the plan) and `rest_extension` (the watch's "+30 s" commands, by token;
    ///   local to the watch, never replicated) and `refused_parent` (on the phone, the slots and
    ///   sets whose creating operation, and the sets whose void, from the workout's own writer was
    ///   refused, so what depends on them is refused too). It is filled once from the refused
    ///   operations a build 5 phone holds (`backfillRefusedParents`); no other row is written.
    /// - `operation_outbox` and `operation_inbox` are rebuilt only because a CHECK cannot be
    ///   altered in SQLite: the new kind `addSet` and the new deferred reason `missingSlot`. Every
    ///   row is copied with its rowid and every column unchanged; the triggers and the index are
    ///   created again exactly as `v2` wrote them. GRDB runs a migration with foreign keys off and
    ///   checks them all before it commits.
    static func createSessionsSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE set_occurrence_added (
                occurrence_id TEXT PRIMARY KEY REFERENCES set_occurrence(id),
                operation_id TEXT NOT NULL UNIQUE
            ) STRICT;
            CREATE TRIGGER set_occurrence_added_no_update BEFORE UPDATE ON set_occurrence_added
            BEGIN SELECT RAISE(ABORT, 'an added slot never changes'); END;
            CREATE TRIGGER set_occurrence_added_no_delete BEFORE DELETE ON set_occurrence_added
            BEGIN SELECT RAISE(ABORT, 'an added slot never changes'); END;

            CREATE TABLE planned_warmup_suggestion (
                planned_exercise_id TEXT PRIMARY KEY REFERENCES planned_exercise(id),
                suggested_weight_grams INTEGER CHECK (suggested_weight_grams BETWEEN 1 AND 500000),
                suggested_reps INTEGER CHECK (suggested_reps BETWEEN 1 AND 100)
            ) STRICT;
            CREATE TRIGGER planned_warmup_suggestion_no_update BEFORE UPDATE ON planned_warmup_suggestion
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;
            CREATE TRIGGER planned_warmup_suggestion_no_delete BEFORE DELETE ON planned_warmup_suggestion
            BEGIN SELECT RAISE(ABORT, 'plan rows are immutable'); END;

            CREATE TABLE rest_extension (
                token TEXT PRIMARY KEY,
                workout_id TEXT NOT NULL REFERENCES workout(id),
                occurrence_id TEXT NOT NULL REFERENCES set_occurrence(id),
                attempt_id TEXT NOT NULL REFERENCES set_attempt(id),
                deadline_before_ms INTEGER NOT NULL,
                deadline_after_ms INTEGER NOT NULL CHECK (deadline_after_ms > deadline_before_ms),
                created_at_ms INTEGER NOT NULL
            ) STRICT;
            CREATE TRIGGER rest_extension_no_update BEFORE UPDATE ON rest_extension
            BEGIN SELECT RAISE(ABORT, 'a rest extension never changes'); END;

            -- The phone: a slot or a set whose creating operation (an addSet, a confirmSet), or a
            -- set whose voidSet, from the workout's own writer was refused. What depends on it from
            -- that writer is then refused (parentRefused), never deferred for ever.
            CREATE TABLE refused_parent (
                entity TEXT NOT NULL CHECK (entity IN ('occurrence', 'attempt', 'void')),
                workout_id TEXT NOT NULL,
                sender_installation_id TEXT NOT NULL,
                sender_epoch TEXT NOT NULL,
                writer_generation INTEGER NOT NULL,
                entity_id TEXT NOT NULL,
                operation_id TEXT NOT NULL,
                PRIMARY KEY (entity, workout_id, sender_installation_id, sender_epoch, writer_generation, entity_id)
            ) STRICT;

            DROP TRIGGER operation_outbox_settled_is_final;
            DROP TRIGGER operation_outbox_no_delete;
            CREATE TABLE operation_outbox_v3 (
                operation_id TEXT PRIMARY KEY,
                sequence INTEGER NOT NULL UNIQUE CHECK (sequence > 0),
                kind TEXT NOT NULL CHECK (kind IN ('startWorkout', 'confirmSet', 'correctSet', 'voidSet', 'finishWorkout',
                    'addSet')),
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
            INSERT INTO operation_outbox_v3 (rowid, operation_id, sequence, kind, workout_id, wire, created_at_ms, status,
                receiver_installation_id, receiver_epoch, receipt_reason, settled_at_ms)
            SELECT rowid, operation_id, sequence, kind, workout_id, wire, created_at_ms, status,
                receiver_installation_id, receiver_epoch, receipt_reason, settled_at_ms
            FROM operation_outbox;
            DROP TABLE operation_outbox;
            ALTER TABLE operation_outbox_v3 RENAME TO operation_outbox;
            CREATE TRIGGER operation_outbox_settled_is_final BEFORE UPDATE ON operation_outbox
                WHEN OLD.status <> 'pending'
            BEGIN SELECT RAISE(ABORT, 'a settled operation never changes'); END;
            CREATE TRIGGER operation_outbox_no_delete BEFORE DELETE ON operation_outbox
            BEGIN SELECT RAISE(ABORT, 'operations are kept in this slice'); END;

            DROP TRIGGER operation_inbox_decided_is_final;
            DROP INDEX operation_inbox_one_per_sender_sequence;
            CREATE TABLE operation_inbox_v3 (
                operation_id TEXT PRIMARY KEY,
                sender_installation_id TEXT NOT NULL,
                sender_epoch TEXT NOT NULL,
                sequence INTEGER NOT NULL CHECK (sequence > 0),
                writer_generation INTEGER NOT NULL CHECK (writer_generation > 0),
                workout_id TEXT NOT NULL,
                kind TEXT NOT NULL CHECK (kind IN ('startWorkout', 'confirmSet', 'correctSet', 'voidSet', 'finishWorkout',
                    'addSet')),
                body BLOB NOT NULL,
                disposition TEXT NOT NULL,
                reason TEXT NOT NULL,
                received_at_ms INTEGER NOT NULL,
                decided_at_ms INTEGER NOT NULL,
                CHECK ((disposition = 'applied' AND reason = 'committed')
                    OR (disposition = 'deferred'
                        AND reason IN ('missingWorkout', 'missingAttempt', 'missingPriorRevision', 'missingSlot'))
                    OR (disposition = 'refused'
                        AND reason IN ('voidedSet', 'staleOrCompeting', 'idReusedWithDifferentContent',
                            'sequenceReused', 'wrongWriter', 'invalid', 'parentRefused')))
            ) STRICT;
            INSERT INTO operation_inbox_v3 (rowid, operation_id, sender_installation_id, sender_epoch, sequence,
                writer_generation, workout_id, kind, body, disposition, reason, received_at_ms, decided_at_ms)
            SELECT rowid, operation_id, sender_installation_id, sender_epoch, sequence,
                writer_generation, workout_id, kind, body, disposition, reason, received_at_ms, decided_at_ms
            FROM operation_inbox;
            DROP TABLE operation_inbox;
            ALTER TABLE operation_inbox_v3 RENAME TO operation_inbox;
            CREATE UNIQUE INDEX operation_inbox_one_per_sender_sequence
                ON operation_inbox (sender_installation_id, sender_epoch, sequence)
                WHERE reason <> 'sequenceReused';
            CREATE TRIGGER operation_inbox_decided_is_final BEFORE UPDATE ON operation_inbox
                WHEN OLD.disposition <> 'deferred'
            BEGIN SELECT RAISE(ABORT, 'a decided operation never changes'); END;
            """)
        // A phone that ran build 5 may hold refused operations whose dependants wait: mark them.
        try backfillRefusedParents(db)
    }
}
