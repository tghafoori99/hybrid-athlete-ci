import Foundation
import GRDB

// F4-04: the owner's effort, 1 to 10, for a finished gym workout and for a run. Phone only: no operation
// is written for it, so none of it is sent to the watch, and nothing is written to Health. A BJJ
// session's effort is part of the session (`BJJEntry`).
//
// Every answer is a row that never changes; the newest one stands. Clearing is an answer without a
// value, never zero (P2).

/// The newest answer about one workout, or about one recording of a run.
public struct EffortAnswer: Equatable, Sendable {
    /// One more per answer. Recordings with the same number were one run when it was given.
    public let number: Int64
    /// The workout, or the recording on screen when the owner answered.
    public let ratedID: UUID
    /// Nil when the owner cleared it.
    public let effort: Int64?

    public init(number: Int64, ratedID: UUID, effort: Int64?) {
        self.number = number
        self.ratedID = ratedID
        self.effort = effort
    }
}

/// The newest answers, as stored. What a run's effort is follows from them in `RunEfforts`.
public struct SessionEfforts: Equatable, Sendable {
    public internal(set) var workouts: [UUID: EffortAnswer]
    /// By Health UUID, also for recordings that are no longer stored.
    public internal(set) var recordings: [UUID: EffortAnswer]

    public init(workouts: [UUID: EffortAnswer] = [:], recordings: [UUID: EffortAnswer] = [:]) {
        self.workouts = workouts
        self.recordings = recordings
    }
}

extension AppDatabase {
    private enum RatedSport: String {
        case gym, run
    }

    /// Migration `v10-session-effort`, F4-04. Additive and independent: one new table, no reference to any
    /// other table, and no row of an earlier migration changes.
    static func createSessionEffortSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE session_effort (
                answer INTEGER NOT NULL CHECK (answer > 0),
                sport TEXT NOT NULL CHECK (sport IN ('gym', 'run')),
                session_id TEXT NOT NULL,
                rated_id TEXT NOT NULL,
                effort INTEGER CHECK (effort BETWEEN 1 AND 10),
                answered_at_ms INTEGER NOT NULL,
                PRIMARY KEY (answer, session_id),
                CHECK (sport = 'run' OR rated_id = session_id)
            ) STRICT;
            CREATE TRIGGER session_effort_added_once BEFORE INSERT ON session_effort
                WHEN EXISTS (SELECT 1 FROM session_effort WHERE answer = NEW.answer AND session_id = NEW.session_id)
            BEGIN SELECT RAISE(ABORT, 'an answer is added once'); END;
            CREATE TRIGGER session_effort_says_one_thing BEFORE INSERT ON session_effort
                WHEN EXISTS (
                    SELECT 1 FROM session_effort
                    WHERE answer = NEW.answer AND session_id <> NEW.session_id AND (
                        sport <> NEW.sport OR rated_id <> NEW.rated_id OR effort IS NOT NEW.effort
                        OR answered_at_ms <> NEW.answered_at_ms))
            BEGIN SELECT RAISE(ABORT, 'an answer says one thing'); END;
            CREATE TRIGGER session_effort_no_update BEFORE UPDATE ON session_effort
            BEGIN SELECT RAISE(ABORT, 'an answer never changes'); END;
            CREATE TRIGGER session_effort_no_delete BEFORE DELETE ON session_effort
            BEGIN SELECT RAISE(ABORT, 'an answer stays on record'); END;
            """)
    }

    private func requirePhoneForEffort() throws {
        guard identity.role == .phone else { throw StoreError.invalid("only the phone stores effort") }
    }

    /// The owner's effort for a finished workout; nil clears it.
    public func rateWorkout(_ workoutID: UUID, effort: Int64?, nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhoneForEffort()
        try transaction("rateWorkout") { db -> Void in
            let finished = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM workout WHERE id = ? AND status = 'finished')",
                arguments: [workoutID.uuidString]) ?? false
            guard finished else { throw StoreError.invalid("no such finished workout") }
            try Self.insertEffort(db, .gym, sessions: [workoutID], rated: workoutID, effort: effort, nowMs: nowMs)
        }
    }

    /// The owner's effort for a run; nil clears it. `recordings` are all recordings of the run as the screen
    /// had them (`RunEfforts.recordings`). If an import or an answer changed them since, nothing is stored
    /// and this throws `StoreError.conflict`: the owner rated something else than what is here now.
    ///
    /// The answer is stored for each of them, and for recordings that are not here now but share the answer
    /// it replaces, so that one never comes back with them.
    public func rateRun(
        _ runID: UUID, recordings: Set<UUID>, effort: Int64?, nowMs: Int64 = WallClock.nowMs()
    ) throws {
        try requirePhoneForEffort()
        try transaction("rateRun") { db -> Void in
            let read = try Self.healthRunsRead(db)
            let answers = try Self.sessionEfforts(db).recordings
            let now = RunEfforts(
                ledger: RunLedger(runs: read.runs, decisions: read.decisions), decisions: read.decisions,
                answers: answers)
            guard now.recordings(runID) == recordings else { throw StoreError.conflict("the run changed") }
            let sessions = recordings.union(now.absentHolders(runID))
            try Self.insertEffort(db, .run, sessions: sessions, rated: runID, effort: effort, nowMs: nowMs)
        }
    }

    private static func insertEffort(
        _ db: Database, _ sport: RatedSport, sessions: Set<UUID>, rated: UUID, effort: Int64?, nowMs: Int64
    ) throws {
        // Never the value in the message (P7).
        if let effort, !BJJEntry.effortRange.contains(effort) { throw StoreError.invalid("effort is out of range") }
        let answer = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(answer), 0) + 1 FROM session_effort") ?? 1
        for text in sessions.map({ id -> String in id.uuidString }).sorted() {
            try db.execute(
                sql: """
                    INSERT INTO session_effort (answer, sport, session_id, rated_id, effort, answered_at_ms)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [answer, sport.rawValue, text, rated.uuidString, effort, nowMs])
        }
    }

    /// The newest answer for every workout and recording that has one. Read-only.
    public func sessionEfforts() throws -> SessionEfforts {
        try dbQueue.read { db -> SessionEfforts in try Self.sessionEfforts(db) }
    }

    /// Without runs no row is used that names a recording of Health (F5-03).
    static func sessionEfforts(_ db: Database, withRuns: Bool = true) throws -> SessionEfforts {
        var efforts = SessionEfforts()
        let rows = try Row.fetchAll(
            db, sql: "SELECT answer, sport, session_id, rated_id, effort FROM session_effort ORDER BY answer")
        for row in rows {
            let number: Int64 = row["answer"]
            let sportText: String = row["sport"]
            if !withRuns, sportText == RatedSport.run.rawValue { continue }
            let effort: Int64? = row["effort"]
            let sessionID = try uuid(row, "session_id")
            let answer = EffortAnswer(number: number, ratedID: try uuid(row, "rated_id"), effort: effort)
            guard let sport = RatedSport(rawValue: sportText) else {
                throw StoreError.corruptRecord("session_effort.sport")
            }
            switch sport {
            case .gym: efforts.workouts[sessionID] = answer
            case .run: efforts.recordings[sessionID] = answer
            }
        }
        return efforts
    }
}
