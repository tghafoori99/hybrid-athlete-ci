import Foundation
import GRDB

// F4-03: BJJ sessions the owner logs on the iPhone. Phone only: no operation is written for them, so
// none of this is sent to the watch, and nothing is read from or written to Health.
//
// One session has two parts, class and sparring minutes, and one effort for the whole of it. What the
// owner did not answer is NULL, never zero and never a default (J2). Every saved version is a row that
// never changes: an edit adds one, a delete marks the session and keeps them all (J3).

public enum BJJStyle: String, CaseIterable, Equatable, Sendable {
    case noGi = "no-gi"
    case gi
}

/// How sore the owner feels. `notSore` is an answer; no answer is nil.
public enum BJJSoreness: String, CaseIterable, Equatable, Sendable {
    case notSore = "none"
    case light, medium, strong
}

/// Why a session was refused. Carries no value the owner typed (J6).
public enum BJJProblem: Error, Equatable, Sendable, CaseIterable {
    case notWholeMinutes, noMinutes, negativeMinutes, tooManyMinutes, effortOutOfRange, startInFuture
}

/// What the owner says about one session.
public struct BJJEntry: Equatable, Sendable {
    /// Class and sparring together.
    public static let maximumMinutes: Int64 = 300
    public static let effortRange: ClosedRange<Int64> = 1...10

    public let startedAtMs: Int64
    public let style: BJJStyle
    /// Warm-up, technique and drills, without the sparring.
    public let classMinutes: Int64
    /// Live rounds. Not part of `classMinutes`.
    public let sparringMinutes: Int64
    /// 1 to 10 for the whole session. Nil when not given.
    public let effort: Int64?
    public let soreness: BJJSoreness?
    /// Without space around it; nil when nothing is left.
    public let notes: String?

    public init(
        startedAtMs: Int64, style: BJJStyle, classMinutes: Int64, sparringMinutes: Int64, effort: Int64? = nil,
        soreness: BJJSoreness? = nil, notes: String? = nil
    ) {
        self.startedAtMs = startedAtMs
        self.style = style
        self.classMinutes = classMinutes
        self.sparringMinutes = sparringMinutes
        self.effort = effort
        self.soreness = soreness
        let text = (notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.notes = text.isEmpty ? nil : text
    }

    public var totalMinutes: Int64 { classMinutes + sparringMinutes }

    /// Nil without effort.
    public var load: SessionLoad? { SessionLoad.make(minutes: totalMinutes, effort: effort) }

    /// Throws the first `BJJProblem` (J4). The end may lie ahead: only the start is checked.
    public func check(nowMs: Int64) throws {
        guard classMinutes >= 0, sparringMinutes >= 0 else { throw BJJProblem.negativeMinutes }
        // Each part first: the sum of two very large numbers would overflow.
        guard classMinutes <= Self.maximumMinutes, sparringMinutes <= Self.maximumMinutes,
              totalMinutes <= Self.maximumMinutes
        else { throw BJJProblem.tooManyMinutes }
        guard totalMinutes > 0 else { throw BJJProblem.noMinutes }
        if let effort, !Self.effortRange.contains(effort) { throw BJJProblem.effortOutOfRange }
        guard startedAtMs <= nowMs else { throw BJJProblem.startInFuture }
    }
}

/// One saved version of a session.
public struct BJJRevision: Equatable, Sendable {
    /// 1 for the first save, then one more per edit.
    public let revision: Int64
    public let entry: BJJEntry
    public let savedAtMs: Int64
}

/// A session that is not deleted.
public struct BJJSession: Equatable, Sendable {
    public let sessionID: UUID
    public let current: BJJRevision
    /// The versions before the current one, oldest first.
    public let earlier: [BJJRevision]

    public var entry: BJJEntry { current.entry }
}

extension AppDatabase {
    /// Migration `v9-bjj-sessions`, F4-03. Additive and independent: two new tables, no reference to
    /// any other table, and no row of an earlier migration changes.
    ///
    /// The insert triggers also stop `INSERT OR REPLACE`: SQLite runs no delete trigger for the row it
    /// replaces. Without a rowid there is no second key to replace by. That a start is not in the future
    /// is checked in Swift (`BJJEntry.check`), not here.
    static func createBJJSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE bjj_session (
                session_id TEXT PRIMARY KEY,
                deleted_at_ms INTEGER
            ) STRICT, WITHOUT ROWID;
            CREATE TRIGGER bjj_session_added_once BEFORE INSERT ON bjj_session
                WHEN EXISTS (SELECT 1 FROM bjj_session WHERE session_id = NEW.session_id)
            BEGIN SELECT RAISE(ABORT, 'a session is added once'); END;
            CREATE TRIGGER bjj_session_keeps_its_id BEFORE UPDATE ON bjj_session
                WHEN NEW.session_id <> OLD.session_id
            BEGIN SELECT RAISE(ABORT, 'a session keeps its ID'); END;
            CREATE TRIGGER bjj_session_deleted_is_final BEFORE UPDATE ON bjj_session
                WHEN OLD.deleted_at_ms IS NOT NULL
            BEGIN SELECT RAISE(ABORT, 'a deleted session never changes'); END;
            CREATE TRIGGER bjj_session_no_delete BEFORE DELETE ON bjj_session
            BEGIN SELECT RAISE(ABORT, 'a session stays on record'); END;

            CREATE TABLE bjj_session_revision (
                session_id TEXT NOT NULL REFERENCES bjj_session(session_id),
                revision INTEGER NOT NULL CHECK (revision > 0),
                started_at_ms INTEGER NOT NULL,
                style TEXT NOT NULL CHECK (style IN ('no-gi', 'gi')),
                class_minutes INTEGER NOT NULL CHECK (class_minutes >= 0),
                sparring_minutes INTEGER NOT NULL CHECK (sparring_minutes >= 0),
                effort INTEGER CHECK (effort BETWEEN 1 AND 10),
                soreness TEXT CHECK (soreness IN ('none', 'light', 'medium', 'strong')),
                notes TEXT CHECK (notes <> ''),
                saved_at_ms INTEGER NOT NULL,
                PRIMARY KEY (session_id, revision),
                CHECK (class_minutes + sparring_minutes BETWEEN 1 AND 300)
            ) STRICT, WITHOUT ROWID;
            CREATE TRIGGER bjj_session_revision_needs_session BEFORE INSERT ON bjj_session_revision
                WHEN NOT EXISTS (
                    SELECT 1 FROM bjj_session WHERE session_id = NEW.session_id AND deleted_at_ms IS NULL)
            BEGIN SELECT RAISE(ABORT, 'a version needs a session that is not deleted'); END;
            CREATE TRIGGER bjj_session_revision_is_next BEFORE INSERT ON bjj_session_revision
                WHEN NEW.revision <> (
                    SELECT COALESCE(MAX(revision), 0) + 1 FROM bjj_session_revision WHERE session_id = NEW.session_id)
            BEGIN SELECT RAISE(ABORT, 'a version takes the next number'); END;
            CREATE TRIGGER bjj_session_revision_no_update BEFORE UPDATE ON bjj_session_revision
            BEGIN SELECT RAISE(ABORT, 'a saved version never changes'); END;
            CREATE TRIGGER bjj_session_revision_no_delete BEFORE DELETE ON bjj_session_revision
            BEGIN SELECT RAISE(ABORT, 'a saved version stays on record'); END;
            """)
    }

    private func requirePhoneForBJJ() throws {
        guard identity.role == .phone else { throw StoreError.invalid("only the phone logs BJJ") }
    }

    /// Stores a new session. `sessionID` is made once, when the sheet opens: the same save again stores
    /// nothing and is no error (J1), also after the session was edited or deleted meanwhile.
    /// Returns whether a session was stored.
    @discardableResult
    public func logBJJSession(_ sessionID: UUID, _ entry: BJJEntry, nowMs: Int64 = WallClock.nowMs()) throws -> Bool {
        try requirePhoneForBJJ()
        return try transaction("logBJJSession") { db -> Bool in
            if let first = try Self.bjjRevisions(db, sessionID).first {
                guard first.entry == entry else { throw StoreError.conflict("another BJJ session has this ID") }
                return false
            }
            try entry.check(nowMs: nowMs)
            try db.execute(sql: "INSERT INTO bjj_session (session_id) VALUES (?)", arguments: [sessionID.uuidString])
            try Self.insertBJJRevision(db, sessionID, BJJRevision(revision: 1, entry: entry, savedAtMs: nowMs))
            return true
        }
    }

    /// Saves changed values as a new version. `revision` is the version the owner was looking at: a
    /// change made from an older one, or to a session deleted meanwhile, is a `StoreError.conflict`.
    /// Values equal to the current ones store nothing, so a second tap adds no version. Returns whether a
    /// version was stored.
    @discardableResult
    public func editBJJSession(
        _ sessionID: UUID, from revision: Int64, to entry: BJJEntry, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requirePhoneForBJJ()
        return try transaction("editBJJSession") { db -> Bool in
            guard let current = try Self.bjjRevisions(db, sessionID).last else {
                throw StoreError.invalid("no such BJJ session")
            }
            guard try !Self.isBJJDeleted(db, sessionID) else { throw StoreError.conflict("the BJJ session was deleted") }
            if current.entry == entry { return false }
            guard current.revision == revision else { throw StoreError.conflict("the BJJ session has changed") }
            try entry.check(nowMs: nowMs)
            try Self.insertBJJRevision(
                db, sessionID, BJJRevision(revision: current.revision + 1, entry: entry, savedAtMs: nowMs))
            return true
        }
    }

    /// Takes the session out of every read. Its row and all its versions stay. `revision` is the version
    /// the owner was asked about: when the session has changed since, nothing is deleted and it is a
    /// `StoreError.conflict`. Deleted already: nothing happens. Returns whether this call deleted it.
    @discardableResult
    public func deleteBJJSession(
        _ sessionID: UUID, from revision: Int64, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requirePhoneForBJJ()
        return try transaction("deleteBJJSession") { db -> Bool in
            guard let current = try Self.bjjRevisions(db, sessionID).last else {
                throw StoreError.invalid("no such BJJ session")
            }
            if try Self.isBJJDeleted(db, sessionID) { return false }
            guard current.revision == revision else { throw StoreError.conflict("not the BJJ version asked about") }
            try db.execute(
                sql: "UPDATE bjj_session SET deleted_at_ms = ? WHERE session_id = ?",
                arguments: [nowMs, sessionID.uuidString])
            return true
        }
    }

    private static func isBJJDeleted(_ db: Database, _ sessionID: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM bjj_session WHERE session_id = ? AND deleted_at_ms IS NOT NULL)",
            arguments: [sessionID.uuidString]) ?? false
    }

    private static func insertBJJRevision(_ db: Database, _ sessionID: UUID, _ saved: BJJRevision) throws {
        let entry = saved.entry
        try db.execute(
            sql: """
                INSERT INTO bjj_session_revision (session_id, revision, started_at_ms, style, class_minutes,
                    sparring_minutes, effort, soreness, notes, saved_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                sessionID.uuidString, saved.revision, entry.startedAtMs, entry.style.rawValue, entry.classMinutes,
                entry.sparringMinutes, entry.effort, entry.soreness?.rawValue, entry.notes, saved.savedAtMs,
            ])
    }

    /// Every version of one session, oldest first, deleted or not. Empty when there is no such session.
    static func bjjRevisions(_ db: Database, _ sessionID: UUID) throws -> [BJJRevision] {
        try Row.fetchAll(
            db, sql: "SELECT * FROM bjj_session_revision WHERE session_id = ? ORDER BY revision",
            arguments: [sessionID.uuidString]
        ).map { row -> BJJRevision in try bjjRevision(row) }
    }

    private static func bjjRevision(_ row: Row) throws -> BJJRevision {
        let revision: Int64 = row["revision"]
        let startedAtMs: Int64 = row["started_at_ms"]
        let styleText: String = row["style"]
        let classMinutes: Int64 = row["class_minutes"]
        let sparringMinutes: Int64 = row["sparring_minutes"]
        let effort: Int64? = row["effort"]
        let sorenessText: String? = row["soreness"]
        let notes: String? = row["notes"]
        let savedAtMs: Int64 = row["saved_at_ms"]
        guard let style = BJJStyle(rawValue: styleText) else {
            throw StoreError.corruptRecord("bjj_session_revision.style")
        }
        var soreness: BJJSoreness?
        if let sorenessText {
            guard let known = BJJSoreness(rawValue: sorenessText) else {
                throw StoreError.corruptRecord("bjj_session_revision.soreness")
            }
            soreness = known
        }
        return BJJRevision(
            revision: revision,
            entry: BJJEntry(
                startedAtMs: startedAtMs, style: style, classMinutes: classMinutes, sparringMinutes: sparringMinutes,
                effort: effort, soreness: soreness, notes: notes),
            savedAtMs: savedAtMs)
    }

    /// Every session that is not deleted, newest start first. Read-only and one read transaction.
    public func bjjSessions() throws -> [BJJSession] {
        try dbQueue.read { db -> [BJJSession] in
            let rows = try Row.fetchAll(db, sql: """
                SELECT r.* FROM bjj_session_revision r JOIN bjj_session s ON s.session_id = r.session_id
                WHERE s.deleted_at_ms IS NULL ORDER BY r.session_id, r.revision
                """)
            var sessions: [BJJSession] = []
            for row in rows {
                let sessionID = try uuid(row, "session_id")
                let saved = try Self.bjjRevision(row)
                if let last = sessions.last, last.sessionID == sessionID {
                    sessions[sessions.count - 1] = BJJSession(
                        sessionID: sessionID, current: saved, earlier: last.earlier + [last.current])
                } else {
                    sessions.append(BJJSession(sessionID: sessionID, current: saved, earlier: []))
                }
            }
            return sessions.sorted { first, second -> Bool in
                if first.entry.startedAtMs != second.entry.startedAtMs {
                    return first.entry.startedAtMs > second.entry.startedAtMs
                }
                return first.sessionID.uuidString < second.sessionID.uuidString
            }
        }
    }
}
