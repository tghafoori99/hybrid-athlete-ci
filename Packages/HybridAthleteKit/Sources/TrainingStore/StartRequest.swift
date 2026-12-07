import Foundation
import GRDB

// F3-07b: "Start on watch". The phone asks; only the watch starts a workout. A request is not an
// operation: it is never queued, and the phone learns of a start only from the watch's own start
// record (B1). The watch answers each request once, in one transaction with the start it makes
// (B2), and never touches an open workout (B3). The phone keeps its requests, so it knows after a
// relaunch or a timeout that a wish may already have started a workout it has not heard of.

/// The phone asks the watch to start a workout.
public struct StartRequest: Codable, Equatable, Sendable {
    /// One per tap of `Start on watch` or `Try again`. The workout it starts carries it as the ID
    /// of its start operation, so the phone can tell that start from any other.
    public let requestID: UUID
    /// The first request of the same wish: `Try again` makes a new request and keeps this. One
    /// wish starts at most one workout, whichever of its requests arrive, and in any order.
    public let askID: UUID
    /// The planned workout to start.
    public let plannedSessionID: UUID
    /// When the phone made it, on the phone's wall clock.
    public let madeAtMs: Int64

    /// Without `askID` this is the first request of its wish.
    public init(requestID: UUID = UUID(), askID: UUID? = nil, plannedSessionID: UUID, madeAtMs: Int64) {
        self.requestID = requestID
        self.askID = askID ?? requestID
        self.plannedSessionID = plannedSessionID
        self.madeAtMs = madeAtMs
    }

    /// A request older than this starts nothing.
    public static let freshMs: Int64 = 60_000

    /// Made within the last 60 s. One dated more than 60 s ahead (two clocks that disagree) is not
    /// fresh either: its age is not known.
    public func isFresh(nowMs: Int64) -> Bool {
        // The time arrived over the link, so it may be any number.
        let (age, overflow) = nowMs.subtractingReportingOverflow(madeAtMs)
        return !overflow && age <= Self.freshMs && age >= -Self.freshMs
    }
}

/// Why a request started nothing.
public enum StartRefusal: String, Equatable, Sendable, CaseIterable {
    /// Older than 60 s.
    case stale
    /// This request was answered before.
    case repeated
    /// A workout is open on the watch.
    case workoutOpen
    /// A workout was open on the watch at some moment since the request was made, or one started
    /// for an earlier request of the same wish.
    case superseded
    /// That version is not in the plan the watch holds now: an edit that has not arrived yet, or a
    /// version that was replaced. Not recorded: once the plan is here, the same request, still
    /// fresh, may start it.
    case unknownWorkout
    /// The watch was saving something, or holds an entry that did not save.
    case busy
}

public enum StartAnswer: Equatable, Sendable {
    case started(StartedWorkout)
    case refused(StartRefusal)
}

/// The watch's Health access, as it reports it to the phone. No health value.
public enum ReportedHealthAccess: String, Codable, Equatable, Sendable {
    case allowed, off
}

public struct HealthAccessReport: Codable, Equatable, Sendable {
    public let senderInstallationID: UUID
    public let access: ReportedHealthAccess
    public let reportedAtMs: Int64

    public init(senderInstallationID: UUID, access: ReportedHealthAccess, reportedAtMs: Int64) {
        self.senderInstallationID = senderInstallationID
        self.access = access
        self.reportedAtMs = reportedAtMs
    }
}

// MARK: The watch's answer

extension AppDatabase {
    /// Answers the phone's request. If nothing stands in the way the workout starts, exactly as
    /// `startWorkout` starts it, and the answer is recorded with it in one transaction. Otherwise
    /// nothing starts and the refusal is recorded, so the same request never starts one later (only
    /// `unknownWorkout` is left open).
    public func answerStartRequest(_ request: StartRequest, nowMs: Int64 = WallClock.nowMs()) throws -> StartAnswer {
        try requireWatch()
        let me = identity
        return try transaction("answerStartRequest") { db -> StartAnswer in
            if let refusal = try Self.startRefusal(db, request, nowMs: nowMs) {
                try Self.recordAnswer(db, request, refusal.rawValue, workoutID: nil, nowMs: nowMs)
                return .refused(refusal)
            }
            let started = try Self.startWorkoutIn(
                db, me, token: request.requestID, plannedSessionID: request.plannedSessionID, nowMs: nowMs)
            try Self.recordAnswer(db, request, "started", workoutID: started.workoutID, nowMs: nowMs)
            return .started(started)
        }
    }

    /// Why `request` would start nothing now, recorded as its answer; nil when it may start. With
    /// `busy`, the screen cannot start one now, whatever the store says: also for a version that is
    /// not here yet, so closing an editor never starts a workout later.
    public func declineStartRequest(
        _ request: StartRequest, busy: Bool, nowMs: Int64 = WallClock.nowMs()
    ) throws -> StartRefusal? {
        try requireWatch()
        return try transaction("declineStartRequest") { db -> StartRefusal? in
            var refusal = try Self.startRefusal(db, request, nowMs: nowMs)
            if busy, refusal == nil || refusal == .unknownWorkout { refusal = .busy }
            guard let refusal else { return nil }
            try Self.recordAnswer(db, request, refusal.rawValue, workoutID: nil, nowMs: nowMs)
            return refusal
        }
    }

    static func startRefusal(_ db: Database, _ request: StartRequest, nowMs: Int64) throws -> StartRefusal? {
        let answered = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM start_request WHERE request_id = ?)",
            arguments: [request.requestID.uuidString]) ?? false
        if answered { return .repeated }
        guard request.isFresh(nowMs: nowMs) else { return .stale }
        let open = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM workout WHERE status = 'active')") ?? false
        if open { return .workoutOpen }
        // Two requests from one wish (a tap, then Try again): the first start answers them all,
        // also once that workout is finished.
        let wishStarted = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM start_request WHERE ask_id = ? AND outcome = 'started')",
            arguments: [request.askID.uuidString]) ?? false
        if wishStarted { return .superseded }
        // So does any workout open at some moment since the request was made: one started on the
        // watch since, or one that was open when the phone asked and is finished by now.
        let openSince = try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM workout
                    WHERE started_at_ms <= ? AND MAX(started_at_ms, finished_at_ms) >= ?)
                """,
            arguments: [nowMs, request.madeAtMs]) ?? false
        if openSince { return .superseded }
        guard try Self.offersVersion(db, request.plannedSessionID) else { return .unknownWorkout }
        return nil
    }

    /// Only a version the watch itself would start now, never an older one it still keeps: one of
    /// the plan it received (F3-02), or, before any plan arrived, its newest built-in one.
    private static func offersVersion(_ db: Database, _ plannedSessionID: UUID) throws -> Bool {
        let hasPlan = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM received_plan)") ?? false
        guard hasPlan else { return try Self.newestPlannedSessionID(db) == plannedSessionID }
        return try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM received_plan_workout
                    WHERE planned_session_id = ? AND position IS NOT NULL)
                """,
            arguments: [plannedSessionID.uuidString]) ?? false
    }

    /// The first answer stays.
    private static func recordAnswer(
        _ db: Database, _ request: StartRequest, _ outcome: String, workoutID: UUID?, nowMs: Int64
    ) throws {
        guard outcome != StartRefusal.repeated.rawValue else { return }
        guard outcome != StartRefusal.unknownWorkout.rawValue else { return }
        let values: [(any DatabaseValueConvertible)?] = [
            request.requestID.uuidString, request.askID.uuidString, request.plannedSessionID.uuidString,
            request.madeAtMs, nowMs, outcome, workoutID?.uuidString,
        ]
        try db.execute(
            sql: """
                INSERT INTO start_request (request_id, ask_id, planned_session_id, made_at_ms, answered_at_ms, outcome,
                    workout_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }
}

// MARK: The phone

extension AppDatabase {
    /// `Start on watch` or `Try again`: the request to send, stored before it is returned (B2). It
    /// continues the last wish if that was for the same workout, edited since or not, and no start
    /// for it has arrived, however long ago that was; otherwise it is a new wish, and the earlier
    /// one has ended. A start this phone refused has arrived too: the watch would answer that wish
    /// with nothing for good.
    public func makeStartRequest(plannedSessionID: UUID, nowMs: Int64 = WallClock.nowMs()) throws -> StartRequest {
        guard identity.role == .phone else { throw StoreError.invalid("only the phone asks for a start") }
        return try transaction("makeStartRequest") { db -> StartRequest in
            var askID: UUID?
            if let last = try Row.fetchOne(
                db, sql: "SELECT ask_id, planned_session_id FROM start_wish_request ORDER BY rowid DESC LIMIT 1")
            {
                let wish = try uuid(last, "ask_id")
                let sameWorkout = try Self.isSameWorkout(db, try uuid(last, "planned_session_id"), plannedSessionID)
                let refused = try Self.hasRefusedStart(db, askID: wish)
                if sameWorkout, !refused, try !Self.hasCommittedStart(db, askID: wish) { askID = wish }
            }
            let request = StartRequest(askID: askID, plannedSessionID: plannedSessionID, madeAtMs: nowMs)
            try db.execute(
                sql: """
                    INSERT INTO start_wish_request (request_id, ask_id, planned_session_id, made_at_ms)
                    VALUES (?, ?, ?, ?)
                    """,
                arguments: [
                    request.requestID.uuidString, request.askID.uuidString, plannedSessionID.uuidString, nowMs,
                ])
            return request
        }
    }

    /// The phone's plan still holds this version, so a request for it may be sent. Before the phone
    /// has a plan of its own, every workout it shows came from the watch.
    public func mayAskToStart(_ plannedSessionID: UUID) throws -> Bool {
        try dbQueue.read { db -> Bool in
            guard let plan = try PlanPublishing.current(db) else { return true }
            return plan.workouts.contains { item -> Bool in item.plan.session.id == plannedSessionID }
        }
    }

    /// F5-01: the library workout this is a version of, or the version itself when it came from the watch:
    /// `PhonePlannedSession.workoutID`.
    public func workoutToStart(_ plannedSessionID: UUID) throws -> UUID {
        try dbQueue.read { db -> UUID in
            let library = try String.fetchOne(
                db, sql: "SELECT workout_id FROM plan_version WHERE planned_session_id = ?",
                arguments: [plannedSessionID.uuidString])
            return library.flatMap { text -> UUID? in UUID(uuidString: text) } ?? plannedSessionID
        }
    }

    /// F5-01: the phone's plan still has this workout, edited since or not. False once it is archived.
    public func canStillStart(_ workoutID: UUID) throws -> Bool {
        try dbQueue.read { db -> Bool in
            guard let plan = try PlanPublishing.current(db) else { return true }
            return plan.workouts.contains { item -> Bool in
                item.workoutID == workoutID || item.plan.session.id == workoutID
            }
        }
    }

    /// One plan version, or two versions of one workout in the library (F3-02).
    private static func isSameWorkout(_ db: Database, _ first: UUID, _ second: UUID) throws -> Bool {
        if first == second { return true }
        return try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM plan_version a JOIN plan_version b ON b.workout_id = a.workout_id
                    WHERE a.planned_session_id = ? AND b.planned_session_id = ?)
                """,
            arguments: [first.uuidString, second.uuidString]) ?? false
    }

    /// The watch's start for one of this wish's requests is committed in this phone's store (B1).
    public func hasCommittedStart(askID: UUID) throws -> Bool {
        try dbQueue.read { db -> Bool in try Self.hasCommittedStart(db, askID: askID) }
    }

    private static func hasCommittedStart(_ db: Database, askID: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM start_wish_request r JOIN operation_inbox i ON i.operation_id = r.request_id
                    WHERE r.ask_id = ? AND i.kind = 'startWorkout' AND i.disposition = 'applied')
                """,
            arguments: [askID.uuidString]) ?? false
    }

    /// This phone refused the watch's start for one of this wish's requests, for good: not one that
    /// is missing or deferred.
    private static func hasRefusedStart(_ db: Database, askID: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (SELECT 1 FROM start_wish_request r JOIN operation_inbox i ON i.operation_id = r.request_id
                    WHERE r.ask_id = ? AND i.kind = 'startWorkout' AND i.disposition = 'refused')
                """,
            arguments: [askID.uuidString]) ?? false
    }

    /// The watch reported its Health access: the last report received is the one kept. The watch
    /// queues its reports, and a queue delivers in order.
    public func recordWatchHealthAccess(_ report: HealthAccessReport, nowMs: Int64 = WallClock.nowMs()) throws {
        let me = identity
        guard me.role == .phone else { throw StoreError.invalid("only the phone keeps the watch's Health access") }
        guard report.senderInstallationID != me.installationID else {
            throw StoreError.invalid("report came from this installation")
        }
        try transaction("recordWatchHealthAccess") { db -> Void in
            try db.execute(
                sql: """
                    INSERT INTO watch_health_access (id, sender_installation_id, access, reported_at_ms, received_at_ms)
                    VALUES (1, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET sender_installation_id = excluded.sender_installation_id,
                        access = excluded.access, reported_at_ms = excluded.reported_at_ms,
                        received_at_ms = excluded.received_at_ms
                    """,
                arguments: [
                    report.senderInstallationID.uuidString, report.access.rawValue, report.reportedAtMs, nowMs,
                ])
        }
    }

    /// The watch's Health access as it last reported it; nil before any report.
    static func watchHealthAccess(_ db: Database) throws -> ReportedHealthAccess? {
        guard let text = try String.fetchOne(db, sql: "SELECT access FROM watch_health_access WHERE id = 1") else { return nil }
        guard let access = ReportedHealthAccess(rawValue: text) else {
            throw StoreError.corruptRecord("watch_health_access.access")
        }
        return access
    }
}
