import Foundation
import GRDB

// F4-05: the block's runs as Apple's Workout app should hold them, and the runs that Apple links back to
// one. What to add and remove is worked out from the stored block on every sync and never stored. The store
// keeps two things: the owner's switch, and which plan a run was started from.

/// A planned run of the block, as it should be in the Workout app.
public struct PlannedRun: Hashable, Sendable {
    /// The same for this session of this version on every sync (`planID`). An approved version never changes,
    /// so neither does what the ID stands for.
    public let id: UUID
    public let day: TrainingDay
    public let minutes: Int64

    public init(id: UUID, day: TrainingDay, minutes: Int64) {
        self.id = id
        self.day = day
        self.minutes = minutes
    }

    /// Noon on its day, on whatever clock the phone has then: no time zone, and far from midnight and from a
    /// clock change.
    public var date: DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        let start = Date(timeIntervalSince1970: Double(day.utcMs) / 1000)
        let parts = calendar.dateComponents([.year, .month, .day], from: start)
        return DateComponents(year: parts.year, month: parts.month, day: parts.day, hour: 12, minute: 0)
    }

    /// The plan ID of a session: the version's own random ID with the day and the place in the day worked into
    /// its last four bytes. Nothing has to be stored before a run is scheduled.
    static func planID(versionID: UUID, day: TrainingDay, place: Int) -> UUID {
        let key = UInt32(truncatingIfNeeded: day.number * 2 + Int64(place))
        var bytes = versionID.uuid
        bytes.12 ^= UInt8(truncatingIfNeeded: key >> 24)
        bytes.13 ^= UInt8(truncatingIfNeeded: key >> 16)
        bytes.14 ^= UInt8(truncatingIfNeeded: key >> 8)
        bytes.15 ^= UInt8(truncatingIfNeeded: key)
        return UUID(uuid: bytes)
    }
}

/// An entry of this app in the Workout app.
public struct HeldRun: Hashable, Sendable {
    public let planID: UUID
    /// As Apple gives it back: needed to remove the entry.
    public let date: DateComponents

    public init(planID: UUID, date: DateComponents) {
        self.planID = planID
        self.date = date
    }

    func isOn(_ other: DateComponents) -> Bool {
        date.year == other.year && date.month == other.month && date.day == other.day
    }
}

/// What to do so that the Workout app holds exactly the wanted runs, each once. The entries to remove go
/// first: a sync that stops half-way leaves too few, never two of one.
public struct PlannedRunChanges: Equatable, Sendable {
    public let remove: [HeldRun]
    public let add: [PlannedRun]

    public init(held: [HeldRun], wanted: [PlannedRun]) {
        let entries = Dictionary(grouping: held) { entry -> UUID in entry.planID }
        var kept = Set<UUID>()
        for run in wanted {
            // One that is there twice is taken out and put back: two equal entries cannot be told apart.
            if let found = entries[run.id], found.count == 1, found[0].isOn(run.date) { kept.insert(run.id) }
        }
        remove = held.filter { entry -> Bool in !kept.contains(entry.planID) }
        add = wanted.filter { run -> Bool in !kept.contains(run.id) }
    }
}

/// Which plan Apple says a run was started from.
public struct RunPlanLink: Hashable, Sendable {
    public let planID: UUID
    /// When this phone learned it. An approval before that was settled without it (P5).
    public let readAtMs: Int64

    public init(planID: UUID, readAtMs: Int64) {
        self.planID = planID
        self.readAtMs = readAtMs
    }
}

/// The owner's switch, once it was turned on for the first time.
public struct PlannedRunSetting: Equatable, Sendable {
    public let isOn: Bool
    /// A run from before this has no plan of this app.
    public let firstOnAtMs: Int64
}

extension BlockStoreRead {
    /// How many days are scheduled, today included.
    public static let plannedRunDays = 14

    /// The runs still to do from today on, earliest first and at most `limit`. None without an active block.
    public func plannedRuns(today: TrainingDay, timeZone: TimeZone, limit: Int) -> [PlannedRun] {
        guard let block = active(on: today) else { return [] }
        var runs: [PlannedRun] = []
        for result in BlockResults.days(block, records: records, today: today, timeZone: timeZone)
        where result.day < today.adding(Self.plannedRunDays) {
            // A day that is over has nothing to do.
            for item in result.sessions where item.state == .toDo {
                guard let id = item.planID else { continue }
                runs.append(PlannedRun(id: id, day: result.day, minutes: item.session.runMinutes))
            }
        }
        return Array(runs.prefix(max(0, limit)))
    }
}

extension AppDatabase {
    /// Migration `v14-planned-runs`, F4-05. Additive: two new tables, both empty, without a reference to any
    /// other table. No row of `planned_run_setting` means the switch was never turned on.
    static func createPlannedRunsSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE planned_run_setting (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                is_on INTEGER NOT NULL CHECK (is_on IN (0, 1)),
                first_on_at_ms INTEGER NOT NULL
            ) STRICT;

            CREATE TABLE health_run_plan (
                health_uuid TEXT PRIMARY KEY,
                plan_id TEXT NOT NULL,
                read_at_ms INTEGER NOT NULL
            ) STRICT;
            """)
    }

    /// Nil when the switch was never turned on.
    public func plannedRunSetting() throws -> PlannedRunSetting? {
        try dbQueue.read { db -> PlannedRunSetting? in
            guard let row = try Row.fetchOne(db, sql: "SELECT is_on, first_on_at_ms FROM planned_run_setting WHERE id = 1")
            else { return nil }
            let isOn: Bool = row["is_on"]
            let firstOnAtMs: Int64 = row["first_on_at_ms"]
            return PlannedRunSetting(isOn: isOn, firstOnAtMs: firstOnAtMs)
        }
    }

    public func turnPlannedRuns(on isOn: Bool, nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhone()
        try transaction("turnPlannedRuns") { db -> Void in
            if isOn {
                try db.execute(
                    sql: """
                        INSERT INTO planned_run_setting (id, is_on, first_on_at_ms) VALUES (1, 1, ?)
                        ON CONFLICT (id) DO UPDATE SET is_on = 1
                        """,
                    arguments: [nowMs])
            } else {
                try db.execute(sql: "UPDATE planned_run_setting SET is_on = 0 WHERE id = 1")
            }
        }
    }

    /// The stored runs since `sinceMs` for which no plan is known, newest first.
    public func runsWithoutPlan(sinceMs: Int64) throws -> [UUID] {
        try dbQueue.read { db -> [UUID] in
            try Row.fetchAll(
                db, sql: """
                    SELECT r.health_uuid FROM health_run r
                    WHERE r.started_at_ms >= ?
                      AND NOT EXISTS (SELECT 1 FROM health_run_plan p WHERE p.health_uuid = r.health_uuid)
                    ORDER BY r.started_at_ms DESC, r.health_uuid
                    """,
                arguments: [sinceMs]
            ).map { row -> UUID in try uuid(row, "health_uuid") }
        }
    }

    /// Stores which plan each run was started from. The first answer is kept. A link is always later than the
    /// approvals and ends already stored, whatever the clock says: those were settled without it (P5).
    public func recordRunPlans(_ plans: [UUID: UUID], nowMs: Int64 = WallClock.nowMs()) throws {
        try requirePhone()
        try transaction("recordRunPlans") { db -> Void in
            let settled = try Int64.fetchOne(
                db, sql: """
                    SELECT MAX(at_ms) FROM (
                        SELECT approved_at_ms AS at_ms FROM training_block_version
                        UNION ALL SELECT ended_at_ms FROM training_block_end)
                    """)
            let readAtMs = max(nowMs, (settled ?? 0) + 1)
            for (runID, planID) in plans {
                try db.execute(
                    sql: """
                        INSERT INTO health_run_plan (health_uuid, plan_id, read_at_ms) VALUES (?, ?, ?)
                        ON CONFLICT (health_uuid) DO NOTHING
                        """,
                    arguments: [runID.uuidString, planID.uuidString, readAtMs])
            }
        }
    }

    /// Per run, its plan. Inside a transaction the caller holds.
    static func runPlans(_ db: Database) throws -> [UUID: RunPlanLink] {
        var links: [UUID: RunPlanLink] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT health_uuid, plan_id, read_at_ms FROM health_run_plan") {
            let readAtMs: Int64 = row["read_at_ms"]
            links[try uuid(row, "health_uuid")] = RunPlanLink(planID: try uuid(row, "plan_id"), readAtMs: readAtMs)
        }
        return links
    }
}
