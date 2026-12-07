import Foundation

/// Portable reference implementation. Serial use only. No production device/network adapter.
public final class ReplicaStore {
    private let db: SQLiteConnection
    public let role: ReplicaRole
    public let fixture: Fixture
    public init(path: String, role: ReplicaRole, fixture: Fixture) throws {
        self.role = role; self.fixture = fixture
        db = try SQLiteConnection(path: path)
        try db.transaction {
            let version = try db.rows("PRAGMA user_version") { number($0, 0) }.first ?? -1
            guard version == 0 || version == 1 else { throw FoundationError.invalid("Unsupported database version") }
            if version == 0 {
                try db.exec("""
                CREATE TABLE meta(id INTEGER PRIMARY KEY CHECK(id=1), role TEXT NOT NULL,
                    writer_id TEXT NOT NULL, next_sequence INTEGER NOT NULL CHECK(next_sequence>0),
                    data_revision INTEGER NOT NULL CHECK(data_revision>=0),
                    rest_occurrence TEXT, rest_deadline_ms INTEGER);
                CREATE TABLE planned_session(id TEXT PRIMARY KEY, programme_version INTEGER NOT NULL CHECK(programme_version>0));
                CREATE TABLE workout(id TEXT PRIMARY KEY, plan_id TEXT NOT NULL REFERENCES planned_session(id));
                CREATE TABLE performed_exercise(id TEXT PRIMARY KEY, workout_id TEXT NOT NULL REFERENCES workout(id),
                    definition_id TEXT NOT NULL, equipment_key TEXT NOT NULL, weight_convention TEXT NOT NULL,
                    implement_count INTEGER NOT NULL CHECK(implement_count=2));
                CREATE TABLE occurrence(id TEXT PRIMARY KEY, exercise_id TEXT NOT NULL REFERENCES performed_exercise(id),
                    ordinal INTEGER NOT NULL CHECK(ordinal>0), UNIQUE(exercise_id,ordinal));
                CREATE TABLE confirmed_set(occurrence_id TEXT PRIMARY KEY REFERENCES occurrence(id),
                    revision INTEGER NOT NULL CHECK(revision>0), voided INTEGER NOT NULL CHECK(voided IN (0,1)),
                    weight_grams INTEGER, reps INTEGER, rir INTEGER,
                    CHECK((voided=1 AND weight_grams IS NULL AND reps IS NULL AND rir IS NULL)
                    OR (voided=0 AND weight_grams IS NOT NULL AND weight_grams BETWEEN 1 AND 500000
                        AND reps IS NOT NULL AND reps BETWEEN 1 AND 100 AND (rir IS NULL OR rir BETWEEN 0 AND 10))));
                CREATE TABLE outbox(operation_id TEXT PRIMARY KEY, sequence INTEGER NOT NULL UNIQUE,
                    payload TEXT NOT NULL, status TEXT NOT NULL CHECK(status IN ('pending','applied','conflict')));
                CREATE TABLE inbox(operation_id TEXT PRIMARY KEY, device_id TEXT NOT NULL, sequence INTEGER NOT NULL,
                    payload TEXT NOT NULL, disposition TEXT NOT NULL CHECK(disposition IN ('applied','deferred','conflict')),
                    reason TEXT NOT NULL, UNIQUE(device_id,sequence));
                PRAGMA user_version=1;
                """)
                try db.run("INSERT INTO meta VALUES(1,?,?,1,0,NULL,NULL)", [.text(role.rawValue),sql(fixture.writerID)])
                // Pre-shared fixture only. A real plan/workout creation protocol is intentionally not implemented.
                try db.run("INSERT INTO planned_session VALUES(?,1)", [sql(fixture.planID)])
                try db.run("INSERT INTO workout VALUES(?,?)", [sql(fixture.workoutID),sql(fixture.planID)])
                try db.run("INSERT INTO performed_exercise VALUES(?,?, 'db-bench-press', 'two-dumbbells', 'perDumbbell', 2)", [sql(fixture.exerciseID),sql(fixture.workoutID)])
                for (i,id) in fixture.occurrenceIDs.enumerated() {
                    try db.run("INSERT INTO occurrence VALUES(?,?,?)", [sql(id),sql(fixture.exerciseID),sql(i+1)])
                }
            }
            let identity = try db.rows("SELECT role,writer_id FROM meta WHERE id=1") { try [text($0,0),text($0,1)] }.first
            let existing = try db.rows("SELECT o.id FROM occurrence o JOIN performed_exercise e ON o.exercise_id=e.id WHERE e.id=? AND e.workout_id=? ORDER BY o.ordinal", [sql(fixture.exerciseID),sql(fixture.workoutID)]) { try text($0,0) }
            let plan = try db.rows("SELECT plan_id FROM workout WHERE id=?", [sql(fixture.workoutID)]) { try text($0,0) }.first
            guard identity == [role.rawValue, fixture.writerID.uuidString], existing == fixture.occurrenceIDs.map(\.uuidString), plan == fixture.planID.uuidString else {
                throw FoundationError.invalid("Database belongs to a different fixture or role")
            }
        }
    }
    private func knownOccurrence(_ op: SyncOperation) throws -> Bool {
        try db.rows("SELECT 1 FROM occurrence o JOIN performed_exercise e ON e.id=o.exercise_id WHERE o.id=? AND e.workout_id=?", [sql(op.occurrenceID),sql(op.workoutID)]) { number($0,0) }.first != nil
    }
    private func current(_ occurrence: UUID) throws -> (revision: Int, voided: Bool) {
        try db.rows("SELECT revision,voided FROM confirmed_set WHERE occurrence_id=?", [sql(occurrence)]) { (Int(number($0,0)),number($0,1)==1) }.first ?? (0,false)
    }
    private func decision(_ op: SyncOperation) throws -> (Disposition,String) {
        guard op.deviceID == fixture.writerID, try knownOccurrence(op) else { return (.conflict,"UNKNOWN_WRITER_OR_OCCURRENCE") }
        let state = try current(op.occurrenceID)
        if state.voided { return (.conflict,"VOIDED_SET") }
        if state.revision < op.expectedRevision { return (.deferred,"MISSING_PRIOR_REVISION") }
        if state.revision > op.expectedRevision { return (.conflict,"STALE_OR_COMPETING_OCCURRENCE") }
        return (.applied,"COMMITTED")
    }
    private func apply(_ op: SyncOperation) throws {
        let result = op.result
        let values: [SQLValue] = [sql(op.occurrenceID),sql(op.expectedRevision+1),sql(op.action == .void ? 1 : 0),sql(result?.weightGramsPerDumbbell),sql(result?.repetitions),sql(result?.rir)]
        try db.run("""
            INSERT INTO confirmed_set VALUES(?,?,?,?,?,?) ON CONFLICT(occurrence_id) DO UPDATE SET
            revision=excluded.revision, voided=excluded.voided, weight_grams=excluded.weight_grams, reps=excluded.reps, rir=excluded.rir
            """, values)
        try db.run("UPDATE meta SET data_revision=data_revision+1 WHERE id=1")
    }
    /// Caller retains operationID for retry until transaction result is known.
    /// Injected failures simulate a throw before COMMIT, not physical power loss or disk failure.
    public func record(occurrenceID: UUID, expectedRevision: Int, action: SetAction, result: SetResult?,
                       operationID: UUID = UUID(), now: Date = Date(), injectFailure: Bool = false) throws -> SyncOperation {
        guard role == .watch else { throw FoundationError.invalid("Phone is read-only during this spike") }
        return try db.transaction {
            if let old = try db.rows("SELECT payload FROM outbox WHERE operation_id=?",[sql(operationID)], { try decodeOperation(text($0,0)) }).first {
                guard old.occurrenceID == occurrenceID, old.expectedRevision == expectedRevision, old.action == action, old.result == result else {
                    throw FoundationError.conflict("SyncOperation ID reused with different command")
                }
                return old
            }
            guard let sequence = try db.rows("SELECT next_sequence FROM meta WHERE id=1", [], { number($0,0) }).first else {
                throw FoundationError.storage("Missing sequence")
            }
            let op = SyncOperation(operationID: operationID, deviceID: fixture.writerID, sequence: sequence,
                               workoutID: fixture.workoutID, occurrenceID: occurrenceID, expectedRevision: expectedRevision, action: action, result: result)
            try op.validate()
            let (d,reason) = try decision(op)
            guard d == .applied else { throw FoundationError.conflict(reason) }
            try apply(op)
            try db.run("INSERT INTO outbox VALUES(?,?,?,'pending')", [sql(op.operationID),.int(sequence),.text(try canonicalJSON(op))])
            try db.run("UPDATE meta SET next_sequence=next_sequence+1 WHERE id=1")
            if action == .confirm {
                let deadline = now.timeIntervalSince1970 * 1000 + 120_000
                guard deadline.isFinite, deadline >= 0, deadline < Double(Int64.max) else { throw FoundationError.invalid("Invalid timer date") }
                try db.run("UPDATE meta SET rest_occurrence=?,rest_deadline_ms=? WHERE id=1", [sql(occurrenceID),.int(Int64(deadline))])
            } else if action == .void {
                try db.run("UPDATE meta SET rest_occurrence=NULL,rest_deadline_ms=NULL WHERE id=1 AND rest_occurrence=?",[sql(occurrenceID)])
            }
            if injectFailure { throw FoundationError.injectedFailure }
            return op
        }
    }
    public func pendingOperations() throws -> [SyncOperation] {
        try db.rows("SELECT payload FROM outbox WHERE status='pending' ORDER BY sequence") { try decodeOperation(text($0,0)) }
    }
    public func blockedOperations() throws -> [SyncOperation] {
        try db.rows("SELECT payload FROM outbox WHERE status='conflict' ORDER BY sequence") { try decodeOperation(text($0,0)) }
    }
    public func restDeadlineMilliseconds() throws -> Int64? {
        try db.rows("SELECT rest_deadline_ms FROM meta WHERE id=1") { nullableNumber($0,0).map(Int64.init) }.first ?? nil
    }
    /// Returns only after SQLite transaction commits. Deferred operations stay in inbox and sender outbox.
    /// A later retry re-evaluates them; the sender pumps in sequence order on reconnect.
    public func ingest(_ op: SyncOperation, injectFailure: Bool = false) throws -> Receipt {
        guard role == .phone else { throw FoundationError.invalid("Watch cannot ingest in this single-writer spike") }
        try op.validate()
        return try db.transaction {
            let payload = try canonicalJSON(op)
            let prior = try db.rows("SELECT payload,disposition,reason FROM inbox WHERE operation_id=?", [sql(op.operationID)]) { try [text($0,0),text($0,1),text($0,2)] }.first
            if let prior {
                guard prior[0] == payload else { throw FoundationError.conflict("SyncOperation ID reused with different payload") }
                guard let d = Disposition(rawValue: prior[1]) else { throw FoundationError.storage("Invalid stored disposition") }
                if d != .deferred { return Receipt(operationID: op.operationID, disposition: d, reason: prior[2], operation: op) }
            } else {
                let used = try db.rows("SELECT 1 FROM inbox WHERE device_id=? AND sequence=?", [sql(op.deviceID),.int(op.sequence)]) { number($0,0) }.first != nil
                guard !used else { throw FoundationError.conflict("Device sequence reused") }
            }
            let (d,reason) = try decision(op)
            if d == .applied { try apply(op) }
            try db.run("""
                INSERT INTO inbox VALUES(?,?,?,?,?,?) ON CONFLICT(operation_id) DO UPDATE SET disposition=excluded.disposition,reason=excluded.reason
                """, [sql(op.operationID),sql(op.deviceID),.int(op.sequence),.text(payload),.text(d.rawValue),.text(reason)])
            if injectFailure { throw FoundationError.injectedFailure }
            return Receipt(operationID: op.operationID, disposition: d, reason: reason, operation: op)
        }
    }
    /// A receipt in this reference harness is trusted only because the caller supplies the paired in-process phone.
    /// Real adapters must authenticate/bind peer, database generation and session; never use arbitrary received receipts.
    public func acknowledge(_ receipt: Receipt) throws {
        guard role == .watch else { throw FoundationError.invalid("Only watch owns the outbox") }
        try db.transaction {
            let saved = try db.rows("SELECT payload,status FROM outbox WHERE operation_id=?",[sql(receipt.operationID)]) { try [text($0,0),text($0,1)] }.first
            guard let saved, saved[0] == (try canonicalJSON(receipt.operation)), receipt.operationID == receipt.operation.operationID else {
                throw FoundationError.conflict("Receipt does not match durable operation")
            }
            if saved[1] != "pending" {
                // Never regress a terminal status because of a late receipt.
                guard receipt.disposition == .deferred || saved[1] == receipt.disposition.rawValue else { throw FoundationError.conflict("Conflicting terminal receipt") }
                return
            }
            if receipt.disposition != .deferred {
                try db.run("UPDATE outbox SET status=? WHERE operation_id=?",[.text(receipt.disposition.rawValue),sql(receipt.operationID)])
            }
        }
    }
    /// Deterministic read tool: always rebuild from current confirmed working sets in a single DB snapshot.
    /// No cached metrics exist in this slice, so correction/void cannot leave a stale summary.
    public func getTrainingSummary() throws -> TrainingSummary {
        try db.transaction {
            let sets = try db.rows("""
                SELECT s.occurrence_id,o.ordinal,s.revision,s.weight_grams,s.reps,s.rir
                FROM confirmed_set s JOIN occurrence o ON o.id=s.occurrence_id WHERE o.exercise_id=? AND s.voided=0 ORDER BY o.ordinal
                """, [sql(fixture.exerciseID)]) { stmt -> ConfirmedSet in
                guard let id = UUID(uuidString: try text(stmt,0)) else { throw FoundationError.storage("Invalid occurrence UUID") }
                return ConfirmedSet(occurrenceID:id,ordinal:Int(number(stmt,1)),revision:Int(number(stmt,2)),result:SetResult(weightGramsPerDumbbell:Int(number(stmt,3)),repetitions:Int(number(stmt,4)),rir:nullableNumber(stmt,5)))
            }
            let rev = try db.rows("SELECT data_revision FROM meta WHERE id=1") { number($0,0) }.first ?? 0
            let progression: String
            if sets.count != fixture.occurrenceIDs.count { progression = "INCOMPLETE_SESSION" }
            else if Set(sets.map(\.result.weightGramsPerDumbbell)).count != 1 { progression = "REVIEW_MIXED_LOAD" }
            else if sets.contains(where: { $0.result.repetitions < 10 }) { progression = "REP_RANGE_TOP_NOT_MET" }
            else if sets.contains(where: { $0.result.rir == nil }) { progression = "CHECK_EFFORT_BEFORE_PROGRESSION" }
            else if sets.contains(where: { ($0.result.rir ?? 0) < 2 }) { progression = "HOLD_REVIEW_EFFORT" }
            else { progression = "REVIEW_CANDIDATE_INCREASE" }
            return TrainingSummary(workoutID: fixture.workoutID,performedExerciseID:fixture.exerciseID,dataRevision:rev,
                methodID:"strength.volume_load.v1",plannedSetCount:fixture.occurrenceIDs.count,confirmedSets:sets,
                repetitions:sets.reduce(0) { $0 + $1.result.repetitions },volumeGramReps:sets.reduce(0) { $0 + $1.result.volumeGramReps },
                progression:progression,source:"synthetic_fixture_user_confirmation")
        }
    }
}
