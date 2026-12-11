import Foundation
import GRDB

// F5-01: approving, ending and reading training blocks. Only an approval stores a plan, in one transaction:
// the new workouts the block uses, the version, and the plan for the watch that follows from the library as
// after any other edit of it (`editPlan`). Every check is made inside that transaction.

/// Something that was trained, as far as a block needs to know it.
public struct BlockRecord: Hashable, Sendable {
    /// The workout, the Health UUID of the run, or the BJJ session.
    public let id: UUID
    public let sport: Sport
    public let startedAtMs: Int64
    /// The library workout a gym workout was started from, whichever version of it.
    public let libraryWorkoutID: UUID?
    /// F4-05: the plan Apple says a run was started from.
    public let plan: RunPlanLink?
    /// F3-05: it had one, and a backup left it out.
    public let isPlanWithheld: Bool

    public init(
        id: UUID, sport: Sport, startedAtMs: Int64, libraryWorkoutID: UUID? = nil, plan: RunPlanLink? = nil,
        isPlanWithheld: Bool = false
    ) {
        self.id = id
        self.sport = sport
        self.startedAtMs = startedAtMs
        self.libraryWorkoutID = libraryWorkoutID
        self.plan = plan
        self.isPlanWithheld = isPlanWithheld
    }
}

/// Everything the block screens need besides the library, read in one transaction.
public struct BlockStoreRead: Equatable, Sendable {
    /// The one block that was not ended and not over when this was read.
    public let block: TrainingBlock?
    /// The last day of the block that was ended latest.
    public let lastEndedDay: TrainingDay?
    /// What can fulfil a session: finished workouts with a logged set, runs that count, and BJJ sessions
    /// that are not deleted. Empty without an active block.
    public let records: [BlockRecord]
    /// Per library workout, the version `Start on watch` asks for now. Empty without an active block.
    public let startable: [UUID: UUID]
    /// UI2-1: where approved suggestions put the active block's sessions, in the order of approval, as
    /// `BlockFacts.moves`. Read with the block, so that the two always belong together. Empty without an active block.
    public internal(set) var moves: [BlockMove] = []
    /// UI2-5: the typical efforts the block's planned load is worked out with (`load.planned.v1`), as stored, or the
    /// defaults. Read with the block, so that Today, Plan and Progress take a change on their next read. The default
    /// value is only for reads made in tests: `trainingBlocks` always sets the stored ones.
    public internal(set) var efforts: TypicalEffort = .defaults

    /// The active block, also when days went by since the read.
    public func active(on today: TrainingDay) -> TrainingBlock? {
        block.flatMap { block -> TrainingBlock? in block.isActive(on: today) ? block : nil }
    }

    /// The Mondays a new block can start on, from today and after a block that was ended.
    public func startChoices(today: TrainingDay, count: Int = 8) -> [TrainingDay] {
        let first = lastEndedDay.map { day -> TrainingDay in max(today, day.adding(1)) } ?? today
        let monday = first.weekday == 0 ? first : first.monday.adding(7)
        return (0..<count).map { week -> TrainingDay in monday.adding(7 * week) }
    }
}

extension AppDatabase {
    /// Stores the draft as the block's next version, and returns whether it did: the same approval again
    /// stores nothing (B1). Throws with nothing stored:
    /// - a `BlockProblem`, for a hard limit (B4) or a first day that is over;
    /// - `StoreError.invalid` with the short reason, for a name or a workout that cannot be stored;
    /// - `StoreError.conflict` when the draft was made from a version that is no longer the current one (B5),
    ///   or the block has ended.
    @discardableResult
    public func approveBlock(
        _ draft: BlockDraft, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try approveDraft(draft, now: { (ms: nowMs, timeZone: timeZone) })
    }

    /// F5-04a: the same for a draft that was made from `BlockFacts`, such as a change the coach proposed. The facts are
    /// read again in the approval's transaction, and `isSame` says whether the draft is still what comes of them.
    /// Otherwise it throws `BlockProblem.factsChanged`, with nothing stored. A second tap is not checked again: it stores
    /// nothing.
    @discardableResult
    public func approveBlock(
        _ draft: BlockDraft, now: () -> (ms: Int64, timeZone: TimeZone), ifSame isSame: (BlockFacts) -> Bool
    ) throws -> Bool {
        try approveDraft(draft, now: now, check: { db, time -> Void in
            guard let facts = try SuggestionRecords.facts(db, nowMs: time.ms, timeZone: time.timeZone), isSame(facts)
            else { throw BlockProblem.factsChanged }
        })
    }

    /// `now` is read inside the transaction. F5-02: `shown` is the suggestion that `draft` belongs to. F5-04a: `check`
    /// is the caller's own, before anything is written.
    func approveDraft(
        _ draft: BlockDraft, as shown: BlockSuggestion? = nil, now: () -> (ms: Int64, timeZone: TimeZone),
        check: (Database, (ms: Int64, timeZone: TimeZone)) throws -> Void = { _, _ -> Void in }
    ) throws -> Bool {
        let words = try draft.plan.checkedWords()
        var nowMs: Int64 = 0
        var isStored = false
        try editPlan("approveBlock", nowMs: nowMs) { db -> Void in
            let time = now()
            nowMs = time.ms
            let today = TrainingDay(time.ms, timeZone: time.timeZone)
            let blocks = try BlockRecords.blocks(db)
            for block in blocks {
                guard let stored = block.versions.first(where: { item -> Bool in item.id == draft.versionID }) else { continue }
                guard BlockRecords.isSame(stored, of: block, as: draft, words: words) else {
                    throw StoreError.conflict("another version has this ID")
                }
                return
            }
            if let shown { try SuggestionRecords.requireSame(db, shown, nowMs: time.ms, timeZone: time.timeZone) }
            try check(db, time)
            try BlockRecords.checkPlace(draft, among: blocks, today: today)
            try BlockRecords.checkFirstDay(draft, among: blocks)
            try BlockRecords.addWorkouts(db, draft)
            let estimates = try BlockRecords.gymSeconds(db, draft.plan)
            // The whole block as it will be followed: a change from a Thursday shares its week with the days
            // before it.
            let problems = BlockRules.problems(
                draft.plan, from: draft.effectiveDay, seconds: { id -> Int64? in estimates[id] })
            if let problem = problems.first { throw problem }
            try BlockRecords.insert(db, draft, words: words, nowMs: nowMs)
            if let shown { try SuggestionRecords.insert(db, shown, versionID: draft.versionID, nowMs: nowMs) }
            isStored = true
        }
        return isStored
    }

    /// Ends the block early: today is its last day. Every version and every day so far stays. Returns whether
    /// this call ended it; one that has ended or is over stays as it is.
    @discardableResult
    public func endBlock(
        _ blockID: UUID, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requirePhone()
        let today = TrainingDay(nowMs, timeZone: timeZone)
        return try transaction("endBlock") { db -> Bool in
            guard let block = try BlockRecords.blocks(db).first(where: { item -> Bool in item.id == blockID }) else {
                throw StoreError.invalid("no such block")
            }
            guard block.isActive(on: today) else { return false }
            try db.execute(
                sql: "INSERT INTO training_block_end (block_id, last_day, ended_at_ms) VALUES (?, ?, ?)",
                arguments: [blockID.uuidString, today.number, nowMs])
            return true
        }
    }

    /// The block screens' read. Read-only and one read transaction. Dates and ends are read first: without an
    /// active block nothing else is, however much was trained or planned before.
    public func trainingBlocks(timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()) throws -> BlockStoreRead {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        return try dbQueue.read { db -> BlockStoreRead in
            let lastEnded = try Int64.fetchOne(db, sql: "SELECT MAX(last_day) FROM training_block_end")
            let lastEndedDay = lastEnded.map { day -> TrainingDay in TrainingDay(number: day) }
            let efforts = try AppDatabase.typicalEffort(db)
            guard let activeID = try BlockRecords.activeID(db, on: today),
                  let block = try BlockRecords.blocks(db, only: activeID).first
            else {
                return BlockStoreRead(block: nil, lastEndedDay: lastEndedDay, records: [], startable: [:], efforts: efforts)
            }
            var startable: [UUID: UUID] = [:]
            if let plan = try PlanPublishing.current(db) {
                for workout in plan.workouts { startable[workout.workoutID] = workout.plan.session.id }
            }
            var read = BlockStoreRead(
                block: block, lastEndedDay: lastEndedDay, records: try BlockRecords.trained(db), startable: startable,
                moves: try SuggestionRecords.approved(db, of: block.id).moves)
            read.efforts = efforts
            return read
        }
    }
}

extension BlockPlan {
    /// The days before `day`, and the weeks that are over by then, are those of `other`.
    func keepsDays(of other: BlockPlan, before day: TrainingDay) -> Bool {
        let count = day.days(since: startDay)
        guard startDay == other.startDay, weekCount == other.weekCount, days.count == other.days.count,
              efforts.count == other.efforts.count
        else { return false }
        return Array(days.prefix(count)) == Array(other.days.prefix(count))
            && Array(efforts.prefix(count / 7)) == Array(other.efforts.prefix(count / 7))
    }

    /// The library workouts its sessions name.
    var workoutIDs: Set<UUID> {
        var ids = Set<UUID>()
        for sessions in days {
            for session in sessions {
                if let id = session.workoutID { ids.insert(id) }
            }
        }
        return ids
    }
}

/// The rows of training blocks, inside a transaction the caller holds.
enum BlockRecords {
    typealias Words = (name: String, goal: String?)

    // MARK: Reading

    /// The block that was not ended and is not over. Reads only dates and ends.
    static func activeID(_ db: Database, on today: TrainingDay) throws -> String? {
        try String.fetchOne(
            db, sql: """
                SELECT b.block_id FROM training_block b
                WHERE b.start_day + 7 * b.weeks > ?
                  AND NOT EXISTS (SELECT 1 FROM training_block_end e WHERE e.block_id = b.block_id)
                ORDER BY b.start_day LIMIT 1
                """,
            arguments: [today.number])
    }

    /// Earliest start first, ended ones included; or one of them.
    static func blocks(_ db: Database, only blockID: String? = nil) throws -> [TrainingBlock] {
        var blocks: [TrainingBlock] = []
        let wanted: [(any DatabaseValueConvertible)?] = [blockID, blockID]
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT block_id, start_day, weeks FROM training_block WHERE ? IS NULL OR block_id = ?
                ORDER BY start_day, rowid
                """,
            arguments: StatementArguments(wanted))
        for row in rows {
            let id = try uuid(row, "block_id")
            let start: Int64 = row["start_day"]
            let weeks: Int = row["weeks"]
            let startDay = TrainingDay(number: start)
            var end: BlockEnd?
            if let ended = try Row.fetchOne(
                db, sql: "SELECT last_day, ended_at_ms FROM training_block_end WHERE block_id = ?",
                arguments: [id.uuidString])
            {
                let lastDay: Int64 = ended["last_day"]
                let endedAtMs: Int64 = ended["ended_at_ms"]
                end = BlockEnd(lastDay: TrainingDay(number: lastDay), endedAtMs: endedAtMs)
            }
            var versions: [BlockVersion] = []
            for item in try Row.fetchAll(
                db, sql: "SELECT * FROM training_block_version WHERE block_id = ? ORDER BY number",
                arguments: [id.uuidString])
            {
                versions.append(try readVersion(db, item, endDay: startDay.adding(7 * weeks)))
            }
            guard !versions.isEmpty else { throw StoreError.corruptRecord("training_block") }
            blocks.append(TrainingBlock(id: id, startDay: startDay, weekCount: weeks, versions: versions, end: end))
        }
        return blocks
    }

    private static func readVersion(_ db: Database, _ row: Row, endDay: TrainingDay) throws -> BlockVersion {
        let id = try uuid(row, "version_id")
        let number: Int64 = row["number"]
        let effective: Int64 = row["effective_day"]
        let name: String = row["name"]
        let goal: String? = row["goal"]
        let approvedAtMs: Int64 = row["approved_at_ms"]
        let effectiveDay = TrainingDay(number: effective)
        let limits = try Int64.fetchAll(
            db, sql: "SELECT minutes FROM training_block_gym_limit WHERE version_id = ? ORDER BY weekday",
            arguments: [id.uuidString])
        let efforts = try Row.fetchAll(
            db, sql: "SELECT effort_low, effort_high FROM training_block_week WHERE version_id = ? ORDER BY week",
            arguments: [id.uuidString]
        ).map { week -> BlockEffort in
            let low: Int64 = week["effort_low"]
            let high: Int64 = week["effort_high"]
            return BlockEffort(low, high)
        }
        var days = [[BlockSession]](repeating: [], count: max(0, endDay.days(since: effectiveDay)))
        for item in try Row.fetchAll(
            db, sql: "SELECT * FROM training_block_session WHERE version_id = ? ORDER BY day, position",
            arguments: [id.uuidString])
        {
            let day: Int64 = item["day"]
            let index = Int(day - effective)
            guard days.indices.contains(index) else { throw StoreError.corruptRecord("training_block_session.day") }
            days[index].append(try readSession(item))
        }
        return BlockVersion(
            id: id, number: number, effectiveDay: effectiveDay, name: name, goal: goal, gymLimits: limits,
            efforts: efforts, days: days, approvedAtMs: approvedAtMs)
    }

    private static func readSession(_ row: Row) throws -> BlockSession {
        let kind: String = row["kind"]
        let isCore: Bool = row["is_core"]
        if kind == "gym" { return BlockSession(.gym(workoutID: try uuid(row, "workout_id")), isCore: isCore) }
        let minutes: Int64 = row["minutes"]
        switch kind {
        case "easyRun": return BlockSession(.run(isLong: false, minutes: minutes), isCore: isCore)
        case "longRun": return BlockSession(.run(isLong: true, minutes: minutes), isCore: isCore)
        case "bjj":
            let sparring: Int64 = row["sparring_minutes"]
            return BlockSession(.bjj(classMinutes: minutes, sparringMinutes: sparring), isCore: isCore)
        default: throw StoreError.corruptRecord("training_block_session.kind")
        }
    }

    /// What was trained, oldest first.
    static func trained(_ db: Database) throws -> [BlockRecord] {
        var records = try trainedWithoutRuns(db)
        let runs = try AppDatabase.healthRunsRead(db)
        let plans = try AppDatabase.runPlans(db)
        let withheld = try AppDatabase.withheldRunPlans(db)
        for run in RunLedger(runs: runs.runs, decisions: runs.decisions).countedRuns {
            records.append(BlockRecord(
                id: run.healthUUID, sport: .running, startedAtMs: run.startedAtMs, plan: plans[run.healthUUID],
                isPlanWithheld: withheld.contains(run.healthUUID)))
        }
        return records.sorted { one, other -> Bool in
            if one.startedAtMs != other.startedAtMs { return one.startedAtMs < other.startedAtMs }
            return one.id.uuidString < other.id.uuidString
        }
    }

    /// Gym and BJJ, in no order. Reads nothing that came from Health (F5-03). A gym workout needs a set that was not
    /// removed, as in Progress.
    static func trainedWithoutRuns(_ db: Database) throws -> [BlockRecord] {
        var records = try Row.fetchAll(
            db, sql: """
                SELECT w.id, w.started_at_ms, v.workout_id AS library_workout_id
                FROM workout w LEFT JOIN plan_version v ON v.planned_session_id = w.planned_session_id
                WHERE w.status = 'finished' AND EXISTS (
                    SELECT 1 FROM performed_exercise e JOIN set_occurrence o ON o.performed_exercise_id = e.id
                    JOIN set_attempt a ON a.occurrence_id = o.id
                    WHERE e.workout_id = w.id AND a.status = 'live')
                """
        ).map { row -> BlockRecord in
            let startedAtMs: Int64 = row["started_at_ms"]
            let library: String? = row["library_workout_id"]
            return BlockRecord(
                id: try uuid(row, "id"), sport: .gym, startedAtMs: startedAtMs,
                libraryWorkoutID: library.flatMap { text -> UUID? in UUID(uuidString: text) })
        }
        for row in try Row.fetchAll(
            db, sql: """
                SELECT r.session_id, r.started_at_ms
                FROM bjj_session_revision r JOIN bjj_session s ON s.session_id = r.session_id
                WHERE s.deleted_at_ms IS NULL AND r.revision = (
                    SELECT MAX(n.revision) FROM bjj_session_revision n WHERE n.session_id = r.session_id)
                """)
        {
            let startedAtMs: Int64 = row["started_at_ms"]
            records.append(BlockRecord(id: try uuid(row, "session_id"), sport: .bjj, startedAtMs: startedAtMs))
        }
        return records
    }

    // MARK: Checks of an approval

    /// Whether the draft can follow what is stored: one block at a time, from today on, made from the current
    /// version, and without a change to the days before it.
    static func checkPlace(_ draft: BlockDraft, among blocks: [TrainingBlock], today: TrainingDay) throws {
        let plan = draft.plan
        guard draft.effectiveDay >= today, draft.effectiveDay >= plan.startDay, draft.effectiveDay < plan.endDay else {
            throw BlockProblem.notFromToday
        }
        guard draft.basedOn > 0 else {
            for block in blocks {
                if block.isActive(on: today) { throw BlockProblem.anotherBlockIsActive }
                if let end = block.end, plan.startDay <= end.lastDay { throw BlockProblem.overlapsEndedBlock }
            }
            guard draft.effectiveDay == plan.startDay else { throw BlockProblem.notFromToday }
            return
        }
        guard let block = blocks.first(where: { item -> Bool in item.id == draft.blockID }) else {
            throw StoreError.conflict("no such block")
        }
        guard block.end == nil else { throw StoreError.conflict("the block has ended") }
        guard block.versions.last?.number == draft.basedOn else { throw StoreError.conflict("the block has changed") }
        guard plan.keepsDays(of: block.plan, before: draft.effectiveDay) else { throw BlockProblem.changesEarlierDays }
    }

    /// L3 across two blocks: no long run on the first day when the day before was the last one of another
    /// block and had a long run. An ended block counts up to its last day.
    static func checkFirstDay(_ draft: BlockDraft, among blocks: [TrainingBlock]) throws {
        let start = draft.plan.startDay
        let first = draft.plan.days.first ?? []
        guard first.contains(where: { session -> Bool in session.isLongRun }) else { return }
        for block in blocks where block.id != draft.blockID && block.lastDay == start.adding(-1) {
            if block.sessions(on: block.lastDay).contains(where: { session -> Bool in session.isLongRun }) {
                throw BlockProblem.longRunAfterLongRun(start)
            }
        }
    }

    /// The estimates of the plan's workouts, from the library as it is now. A workout that is not there has
    /// none.
    static func gymSeconds(_ db: Database, _ plan: BlockPlan) throws -> [UUID: Int64] {
        var seconds: [UUID: Int64] = [:]
        for workoutID in plan.workoutIDs {
            guard try isInLibrary(db, workoutID) else { continue }
            seconds[workoutID] = GymEstimate.seconds(try LibraryRecords.lines(db, workoutID))
        }
        return seconds
    }

    private static func isInLibrary(_ db: Database, _ workoutID: UUID) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM library_workout WHERE id = ?)", arguments: [workoutID.uuidString]) ?? false
    }

    static func makeVersion(_ draft: BlockDraft, words: Words, approvedAtMs: Int64) -> BlockVersion {
        let first = draft.effectiveDay.days(since: draft.plan.startDay)
        return BlockVersion(
            id: draft.versionID, number: draft.basedOn + 1, effectiveDay: draft.effectiveDay, name: words.name,
            goal: words.goal, gymLimits: draft.plan.gymLimits, efforts: Array(draft.plan.efforts.dropFirst(first / 7)),
            days: Array(draft.plan.days.dropFirst(first)), approvedAtMs: approvedAtMs)
    }

    static func isSame(_ stored: BlockVersion, of block: TrainingBlock, as draft: BlockDraft, words: Words) -> Bool {
        guard block.id == draft.blockID, block.startDay == draft.plan.startDay, block.weekCount == draft.plan.weekCount,
              draft.effectiveDay >= draft.plan.startDay
        else { return false }
        return stored == makeVersion(draft, words: words, approvedAtMs: stored.approvedAtMs)
    }

    // MARK: Writing

    /// The new workouts that a session uses, as normal library workouts.
    static func addWorkouts(_ db: Database, _ draft: BlockDraft) throws {
        let used = draft.plan.workoutIDs
        var added: [ExerciseDetails] = []
        for item in draft.newWorkouts where used.contains(item.details.id) {
            if try isInLibrary(db, item.details.id) { throw StoreError.conflict("another workout has this ID") }
            let checked = try item.details.validated()
            added += try addExercises(db, item)
            try LibraryRecords.write(db, checked)
        }
        // Last, because an alternative can come with a later workout.
        try addAlternatives(db, added)
    }

    /// The alternatives of new exercises that the library has: itself, or the owner's own with the same name
    /// and equipment.
    private static func addAlternatives(_ db: Database, _ added: [ExerciseDetails]) throws {
        for starter in added {
            var known: [String] = []
            for id in starter.alternatives {
                guard let other = BlockTemplate.exercise(id) else { continue }
                let found = try LibraryRecords.activeTwin(db, of: other) ?? id
                guard found != starter.id, !known.contains(found) else { continue }
                if try LibraryRecords.details(db, found) != nil { known.append(found) }
            }
            try LibraryRecords.writeAlternatives(db, starter.id, known)
        }
    }

    /// Makes sure the library has exactly the exercises the owner reviewed, and adds the new ones. Nothing is
    /// put in the place of one that is gone, or that meanwhile means something else. Returns the new ones.
    private static func addExercises(_ db: Database, _ workout: BlockNewWorkout) throws -> [ExerciseDetails] {
        let changed = StoreError.invalid("Your exercises changed. Make the draft again.")
        var added: [ExerciseDetails] = []
        for id in workout.details.lines.map({ line -> String in line.exerciseID }) {
            let stored = try LibraryRecords.details(db, id)
            guard workout.newExercises.contains(id) else {
                if stored == nil { throw changed }
                continue
            }
            guard let starter = BlockTemplate.exercise(id), try LibraryRecords.activeTwin(db, of: starter) == nil else {
                throw changed
            }
            if let stored {
                // Another workout of this draft added it, or the owner did since.
                guard stored.name == starter.name, stored.equipment == starter.equipment else { throw changed }
            } else {
                try LibraryRecords.write(db, starter)
                added.append(starter)
            }
        }
        return added
    }

    /// The version's own row goes last: it seals the others.
    static func insert(_ db: Database, _ draft: BlockDraft, words: Words, nowMs: Int64) throws {
        let version = makeVersion(draft, words: words, approvedAtMs: nowMs)
        let versionID = version.id.uuidString
        if draft.basedOn == 0 {
            try db.execute(
                sql: "INSERT INTO training_block (block_id, start_day, weeks) VALUES (?, ?, ?)",
                arguments: [draft.blockID.uuidString, draft.plan.startDay.number, draft.plan.weekCount])
        }
        for (weekday, minutes) in version.gymLimits.enumerated() {
            try db.execute(
                sql: "INSERT INTO training_block_gym_limit (version_id, weekday, minutes) VALUES (?, ?, ?)",
                arguments: [versionID, weekday, minutes])
        }
        let firstWeek = draft.plan.weekCount - version.efforts.count + 1
        for (index, effort) in version.efforts.enumerated() {
            try db.execute(
                sql: "INSERT INTO training_block_week (version_id, week, effort_low, effort_high) VALUES (?, ?, ?, ?)",
                arguments: [versionID, firstWeek + index, effort.low, effort.high])
        }
        for (index, sessions) in version.days.enumerated() {
            for (place, session) in sessions.enumerated() {
                try insertSession(
                    db, session, versionID: versionID, day: version.effectiveDay.adding(index), position: place + 1)
            }
        }
        let values: [(any DatabaseValueConvertible)?] = [
            versionID, draft.blockID.uuidString, version.number, version.effectiveDay.number, version.name, version.goal,
            version.approvedAtMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO training_block_version (version_id, block_id, number, effective_day, name, goal, approved_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }

    private static func insertSession(
        _ db: Database, _ session: BlockSession, versionID: String, day: TrainingDay, position: Int
    ) throws {
        let kind: String
        var workoutID: String?
        var minutes: Int64?
        var sparring: Int64?
        switch session.activity {
        case .gym(workoutID: let id):
            kind = "gym"
            workoutID = id.uuidString
        case .run(isLong: let isLong, minutes: let planned):
            kind = isLong ? "longRun" : "easyRun"
            minutes = planned
        case .bjj(classMinutes: let inClass, sparringMinutes: let live):
            kind = "bjj"
            minutes = inClass
            sparring = live
        }
        let values: [(any DatabaseValueConvertible)?] = [
            versionID, day.number, position, kind, session.isCore, workoutID, minutes, sparring,
        ]
        try db.execute(
            sql: """
                INSERT INTO training_block_session (version_id, day, position, kind, is_core, workout_id, minutes,
                    sparring_minutes)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }
}
