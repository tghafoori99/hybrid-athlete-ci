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
public struct HeldRun: Sendable {
    public let planID: UUID
    /// As Apple gives it back.
    public let date: DateComponents
    /// Takes out exactly the entry that was read, however Apple writes its date the next time.
    public let remove: @Sendable () async -> Void

    public init(planID: UUID, date: DateComponents, remove: @escaping @Sendable () async -> Void) {
        self.planID = planID
        self.date = date
        self.remove = remove
    }

    /// A date with a time zone is a moment, so it falls on the owner's day then. One without is that day anywhere.
    func day(in timeZone: TimeZone) -> TrainingDay? {
        let utc = TimeZone(secondsFromGMT: 0) ?? timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = date.timeZone ?? utc
        let parts = DateComponents(
            year: date.year, month: date.month, day: date.day, hour: date.hour, minute: date.minute, second: date.second)
        guard let moment = calendar.date(from: parts) else { return nil }
        return TrainingDay(
            Int64((moment.timeIntervalSince1970 * 1000).rounded()), timeZone: date.timeZone == nil ? utc : timeZone)
    }
}

/// How what the Workout app holds differs from the wanted runs.
public struct PlannedRunChanges: Sendable {
    /// The wanted runs that are there, on their day and once.
    public let kept: Set<UUID>
    public let remove: [HeldRun]
    /// Without the runs for which an entry has to go first: one of the same plan, or one in the same week, which
    /// may be the same session before a change. If Apple does not take it out, there is no second one.
    public let add: [PlannedRun]

    public init(held: [HeldRun], wanted: [PlannedRun], timeZone: TimeZone) {
        let entries = Dictionary(grouping: held) { entry -> UUID in entry.planID }
        var kept = Set<UUID>()
        for run in wanted {
            // Of one that is there twice, both go: equal entries cannot be told apart.
            if let found = entries[run.id], found.count == 1, found[0].day(in: timeZone) == run.day { kept.insert(run.id) }
        }
        let gone = held.filter { entry -> Bool in !kept.contains(entry.planID) }
        let plans = Set(gone.map { entry -> UUID in entry.planID })
        let weeks = Set(gone.compactMap { entry -> TrainingDay? in entry.day(in: timeZone)?.monday })
        self.kept = kept
        remove = gone
        add = wanted.filter { run -> Bool in
            !kept.contains(run.id) && !plans.contains(run.id) && !weeks.contains(run.day.monday)
        }
    }
}

/// Which plan Apple says a run was started from.
public struct RunPlanLink: Hashable, Sendable {
    public let planID: UUID
    /// How many approvals and ends the plan's block had when the link was stored. The order of the commits, not
    /// the clock, says what was known at an approval (P5).
    public let changesBefore: Int

    public init(planID: UUID, changesBefore: Int) {
        self.planID = planID
        self.changesBefore = changesBefore
    }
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

    /// The runs since the start of the active block that have no plan yet, however late they were imported, and
    /// the earlier ones that had one before a restore.
    public func runsWithoutPlan(today: TrainingDay, timeZone: TimeZone) -> [UUID] {
        guard let block = active(on: today) else { return [] }
        return records.filter { record -> Bool in
            record.sport == .running && record.plan == nil
                && (record.isPlanWithheld || TrainingDay(record.startedAtMs, timeZone: timeZone) >= block.startDay)
        }.map { record -> UUID in record.id }
    }
}

extension TrainingBlock {
    /// Whether this is the plan of a run in one of its versions, also in one that was replaced.
    func hasPlan(_ planID: UUID) -> Bool {
        for version in versions {
            for (offset, sessions) in version.days.enumerated() {
                let day = version.effectiveDay.adding(offset)
                for (place, session) in sessions.enumerated() where session.activity.sport == .running {
                    if PlannedRun.planID(versionID: version.id, day: day, place: place) == planID { return true }
                }
            }
        }
        return false
    }
}

extension AppDatabase {
    /// Migration `v14-planned-runs`, F4-05. Additive: two new tables, both empty, without a reference to any
    /// other table. No row of `planned_run_setting` means the switch was never turned on.
    static func createPlannedRunsSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE planned_run_setting (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                is_on INTEGER NOT NULL CHECK (is_on IN (0, 1))
            ) STRICT;

            CREATE TABLE health_run_plan (
                health_uuid TEXT PRIMARY KEY,
                plan_id TEXT NOT NULL,
                changes_before INTEGER NOT NULL
            ) STRICT;
            """)
    }

    /// Nil when the switch was never turned on.
    public func plannedRunsAreOn() throws -> Bool? {
        try dbQueue.read { db -> Bool? in try Self.plannedRunsAreOn(db) }
    }

    static func plannedRunsAreOn(_ db: Database) throws -> Bool? {
        try Bool.fetchOne(db, sql: "SELECT is_on FROM planned_run_setting WHERE id = 1")
    }

    /// Waits for a restore that is being put in use (F3-05). That one takes the switch along and closes this store,
    /// so a switch is either in both stores or not saved.
    public func turnPlannedRuns(on isOn: Bool) throws {
        try requirePhone()
        StoreFiles.switching.lock(waiting: {})
        defer { StoreFiles.switching.unlock() }
        try transaction("turnPlannedRuns") { db -> Void in
            try db.execute(sql: isOn
                ? "INSERT INTO planned_run_setting (id, is_on) VALUES (1, 1) ON CONFLICT (id) DO UPDATE SET is_on = 1"
                : "UPDATE planned_run_setting SET is_on = 0 WHERE id = 1")
        }
    }

    /// What this phone's switch says, in the store that takes the place of the one in use (F3-05).
    static func takePlannedRunSwitch(_ db: Database, isOn: Bool) throws {
        try db.execute(
            sql: """
                INSERT INTO planned_run_setting (id, is_on) VALUES (1, ?)
                ON CONFLICT (id) DO UPDATE SET is_on = excluded.is_on
                """,
            arguments: [isOn])
    }

    /// Stores which plan each run was started from, if a block has that plan, and returns whether it stored any. The
    /// first answer is kept. Stores nothing when the switch is off or `block` is not what is running any more, and
    /// nothing for a run that does not count.
    public func recordRunPlans(_ plans: [UUID: UUID], while block: TrainingBlock) throws -> Bool {
        try requirePhone()
        return try transaction("recordRunPlans") { db -> Bool in
            let blocks = try BlockRecords.blocks(db)
            guard try Self.plannedRunsAreOn(db) == true, block.end == nil, blocks.contains(block) else { return false }
            var isStored = false
            for record in try BlockRecords.trained(db) where record.plan == nil {
                // The plan can be one of an earlier block: what was known then is counted there.
                guard let planID = plans[record.id],
                      let owner = blocks.first(where: { item -> Bool in item.hasPlan(planID) })
                else { continue }
                let changes = owner.versions.count + (owner.end == nil ? 0 : 1)
                try db.execute(
                    // F3-05: of a link that a backup left out, what was known at each approval is still there.
                    sql: """
                        INSERT INTO health_run_plan (health_uuid, plan_id, changes_before) VALUES (?, ?, ?)
                        ON CONFLICT (health_uuid) DO UPDATE SET plan_id = excluded.plan_id
                        """,
                    arguments: [record.id.uuidString, planID.uuidString, changes])
                isStored = true
            }
            return isStored
        }
    }

    /// Per run, its plan. Inside a transaction the caller holds.
    static func runPlans(_ db: Database) throws -> [UUID: RunPlanLink] {
        var links: [UUID: RunPlanLink] = [:]
        for row in try Row.fetchAll(
            db, sql: "SELECT health_uuid, plan_id, changes_before FROM health_run_plan WHERE plan_id <> ''")
        {
            let changes: Int = row["changes_before"]
            links[try uuid(row, "health_uuid")] = RunPlanLink(planID: try uuid(row, "plan_id"), changesBefore: changes)
        }
        return links
    }

    /// F3-05: the runs whose plan a backup left out, because Apple's Health said it. It is asked for again.
    static func withheldRunPlans(_ db: Database) throws -> Set<UUID> {
        Set(try Row.fetchAll(db, sql: "SELECT health_uuid FROM health_run_plan WHERE plan_id = ''")
            .map { row -> UUID in try uuid(row, "health_uuid") })
    }
}
