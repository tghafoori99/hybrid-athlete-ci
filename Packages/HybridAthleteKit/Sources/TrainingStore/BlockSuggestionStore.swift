import Foundation
import GRDB

// F5-02: what is stored around suggestions: the owner's marks on days, and the answers. The plan itself
// changes only through F5-01's approval, which makes the suggestion again in its own transaction (A1, A2).

extension AppDatabase {
    /// Migration `v15-adapting-plan`, F5-02. Additive, after v11: two new tables, both empty, and no row of an
    /// earlier migration changes.
    ///
    /// A mark can be changed and taken back. An answer stays as it was given: `version_id` is the version an
    /// approval made, and NULL means `Not now`. `from_day` and `to_day` say where the sessions of a day went, so that
    /// one that was planned again counts once (`BlockMoves`). Neither says why: nothing about health is stored.
    static func createAdaptingPlanSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE block_day_mark (
                day INTEGER PRIMARY KEY,
                gym_minutes INTEGER CHECK (gym_minutes IN (30, 45, 60)),
                marked_at_ms INTEGER NOT NULL
            ) STRICT;

            CREATE TABLE block_suggestion_answer (
                suggestion TEXT PRIMARY KEY CHECK (length(suggestion) > 0),
                block_id TEXT NOT NULL REFERENCES training_block(block_id),
                rule TEXT NOT NULL CHECK (rule IN ('S1', 'S2', 'S3', 'S4')),
                version_id TEXT UNIQUE REFERENCES training_block_version(version_id),
                from_day INTEGER,
                to_day INTEGER,
                answered_at_ms INTEGER NOT NULL,
                CHECK ((from_day IS NULL) = (to_day IS NULL)),
                CHECK (rule <> 'S2' OR from_day IS NOT NULL),
                CHECK (rule IN ('S1', 'S2') OR from_day IS NULL)
            ) STRICT;

            CREATE TRIGGER block_suggestion_answer_no_update BEFORE UPDATE ON block_suggestion_answer
            BEGIN SELECT RAISE(ABORT, 'an answer never changes'); END;
            CREATE TRIGGER block_suggestion_answer_no_delete BEFORE DELETE ON block_suggestion_answer
            BEGIN SELECT RAISE(ABORT, 'an answer stays on record'); END;
            CREATE TRIGGER block_suggestion_answer_no_replace BEFORE INSERT ON block_suggestion_answer
                WHEN EXISTS (
                    SELECT 1 FROM block_suggestion_answer
                    WHERE rowid = NEW.rowid OR suggestion = NEW.suggestion OR version_id = NEW.version_id)
            BEGIN SELECT RAISE(ABORT, 'an answer is given once'); END;
            """)
    }

    /// Marks a day of the active block, or takes its mark back with nil. The same mark again changes nothing.
    /// No plan changes by it (A1).
    public func markBlockDay(
        _ day: TrainingDay, as mark: BlockDayMark?, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) throws {
        try requirePhone()
        let today = TrainingDay(nowMs, timeZone: timeZone)
        try transaction("markBlockDay") { db -> Void in
            let isInBlock = try BlockRecords.blocks(db).contains { block -> Bool in
                block.isActive(on: today) && day >= block.startDay && day < block.endDay
            }
            guard isInBlock, day >= today, day < today.adding(BlockDayMark.dayCount) else {
                throw StoreError.invalid("Choose a day from today.")
            }
            guard let mark else {
                try db.execute(sql: "DELETE FROM block_day_mark WHERE day = ?", arguments: [day.number])
                return
            }
            var minutes: Int64?
            if case .gymTime(let given) = mark { minutes = given }
            let values: [(any DatabaseValueConvertible)?] = [day.number, minutes, nowMs]
            try db.execute(
                sql: """
                    INSERT INTO block_day_mark (day, gym_minutes, marked_at_ms) VALUES (?, ?, ?)
                    ON CONFLICT (day) DO UPDATE SET gym_minutes = excluded.gym_minutes, marked_at_ms = excluded.marked_at_ms
                    WHERE block_day_mark.gym_minutes IS NOT excluded.gym_minutes
                    """,
                arguments: StatementArguments(values))
        }
    }

    /// Approves a suggestion as it was shown, and returns whether this call did: a second tap stores nothing. Throws
    /// `BlockProblem.factsChanged` when the same suggestion would not be made now, by the clock and the store as
    /// they are once this transaction has begun. UI2-W: `typicalEfforts` are the ones the shown planned load was worked
    /// out with, nil when none was shown; it is refused the same way when the stored ones differ, as the approved
    /// block would then have another planned load than the one shown.
    @discardableResult
    public func approveSuggestion(
        _ shown: BlockSuggestion, typicalEfforts: TypicalEffort? = nil,
        now: () -> (ms: Int64, timeZone: TimeZone) = { (ms: WallClock.nowMs(), timeZone: TimeZone.current) }
    ) throws -> Bool {
        try approveDraft(shown.draft, as: shown, now: now, check: { db, _ -> Void in
            if let typicalEfforts, try AppDatabase.typicalEffort(db) != typicalEfforts {
                throw BlockProblem.factsChanged
            }
        })
    }

    /// `Not now`: the same suggestion does not come back (A6). One that the owner asked for with a button is only
    /// closed: the next tap is a new question.
    public func declineSuggestion(_ suggestion: BlockSuggestion, nowMs: Int64 = WallClock.nowMs()) throws {
        guard suggestion.rule != .takeItEasier else { return }
        try requirePhone()
        try transaction("declineSuggestion") { db -> Void in
            let isAnswered = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM block_suggestion_answer WHERE suggestion = ?)",
                arguments: [suggestion.key]) ?? false
            if !isAnswered { try SuggestionRecords.insert(db, suggestion, versionID: nil, nowMs: nowMs) }
        }
    }

    /// What suggestions are made from. Read-only and one read transaction. Nil without an active block.
    public func blockFacts(timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()) throws -> BlockFacts? {
        try dbQueue.read { db -> BlockFacts? in try SuggestionRecords.facts(db, nowMs: nowMs, timeZone: timeZone) }
    }
}

/// Facts and answers, inside a transaction the caller holds.
enum SuggestionRecords {
    /// A2: makes the suggestion again and refuses it if anything comes out differently.
    static func requireSame(_ db: Database, _ shown: BlockSuggestion, nowMs: Int64, timeZone: TimeZone) throws {
        guard let facts = try facts(db, nowMs: nowMs, timeZone: timeZone) else { throw BlockProblem.factsChanged }
        let versionID = shown.draft.versionID
        let again = shown.rule == .takeItEasier
            ? BlockSuggestions.easier(facts, versionID: versionID) : BlockSuggestions.next(facts, versionID: versionID)
        guard again == shown else { throw BlockProblem.factsChanged }
    }

    static func insert(_ db: Database, _ suggestion: BlockSuggestion, versionID: UUID?, nowMs: Int64) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            suggestion.key, suggestion.draft.blockID.uuidString, suggestion.rule.rawValue, versionID?.uuidString,
            suggestion.movedFrom?.number, suggestion.movedTo?.number, nowMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO block_suggestion_answer
                    (suggestion, block_id, rule, version_id, from_day, to_day, answered_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }

    /// Without an active block nothing but the dates of the blocks is read.
    static func facts(_ db: Database, nowMs: Int64, timeZone: TimeZone) throws -> BlockFacts? {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        guard let activeID = try BlockRecords.activeID(db, on: today),
              let block = try BlockRecords.blocks(db, only: activeID).first
        else { return nil }
        let running = try self.running(db, today: today, timeZone: timeZone)
        let declined = try String.fetchAll(
            db, sql: "SELECT suggestion FROM block_suggestion_answer WHERE block_id = ? AND version_id IS NULL",
            arguments: [activeID])
        let approved = try self.approved(db, of: block.id)
        return BlockFacts(
            nowMs: nowMs, today: today, timeZone: timeZone, block: block,
            results: BlockResults.days(block, records: try BlockRecords.trained(db), today: today, timeZone: timeZone),
            marks: try marks(db, from: today), library: try library(db), asApproved: try asApproved(db),
            runsReadOn: running.readOn, lastWeekRunMs: running.lastWeekMs, awaitsRuns: running.isAwaited,
            followsLongRun: try followsLongRun(db, block), declined: Set(declined), moves: approved.moves,
            eased: approved.eased, typicalEfforts: try AppDatabase.typicalEffort(db))
    }

    /// The approved suggestions of a block, in order: where sessions went, and the versions of `Take it easier`.
    static func approved(_ db: Database, of blockID: UUID) throws -> (moves: [BlockMove], eased: Set<UUID>) {
        var moves: [BlockMove] = []
        var eased = Set<UUID>()
        for row in try Row.fetchAll(
            db, sql: """
                SELECT a.rule, a.version_id, a.from_day, a.to_day FROM block_suggestion_answer a
                JOIN training_block_version v ON v.version_id = a.version_id
                WHERE a.block_id = ? ORDER BY v.number
                """,
            arguments: [blockID.uuidString])
        {
            let rule: String = row["rule"]
            let from: Int64? = row["from_day"]
            let to: Int64? = row["to_day"]
            let versionID = try uuid(row, "version_id")
            if rule == SuggestionRule.takeItEasier.rawValue { eased.insert(versionID) }
            if let from, let to {
                moves.append(BlockMove(
                    versionID: versionID, from: TrainingDay(number: from), to: TrainingDay(number: to),
                    wasMissed: rule == SuggestionRule.missedSession.rawValue))
            }
        }
        return (moves: moves, eased: eased)
    }

    /// Another block's last day is the day before this one, and the version it has that day plans a long run.
    private static func followsLongRun(_ db: Database, _ block: TrainingBlock) throws -> Bool {
        let dayBefore = block.startDay.adding(-1).number
        return try Bool.fetchOne(
            db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM training_block b LEFT JOIN training_block_end e ON e.block_id = b.block_id
                    JOIN training_block_session s ON s.day = ? AND s.kind = 'longRun' AND s.version_id = (
                        SELECT v.version_id FROM training_block_version v
                        WHERE v.block_id = b.block_id AND v.effective_day <= ? ORDER BY v.number DESC LIMIT 1)
                    WHERE b.block_id <> ? AND COALESCE(e.last_day, b.start_day + 7 * b.weeks - 1) = ?)
                """,
            arguments: [dayBefore, dayBefore, block.id.uuidString, dayBefore]) ?? false
    }

    /// The workouts with one plan version, made by the approval of a block: nobody changed them since.
    private static func asApproved(_ db: Database) throws -> Set<UUID> {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT workout_id FROM plan_version GROUP BY workout_id
                HAVING COUNT(*) = 1 AND MIN(created_at_ms) IN (SELECT approved_at_ms FROM training_block_version)
                """)
        return Set(try rows.map { row -> UUID in try uuid(row, "workout_id") })
    }

    static func marks(_ db: Database, from today: TrainingDay) throws -> [BlockMarkedDay] {
        try Row.fetchAll(
            db, sql: "SELECT day, gym_minutes, marked_at_ms FROM block_day_mark WHERE day >= ? ORDER BY day",
            arguments: [today.number]
        ).map { row -> BlockMarkedDay in
            let day: Int64 = row["day"]
            let minutes: Int64? = row["gym_minutes"]
            let markedAtMs: Int64 = row["marked_at_ms"]
            let mark = minutes.map { value -> BlockDayMark in .gymTime(value) } ?? .cannotTrain
            return BlockMarkedDay(day: TrainingDay(number: day), mark: mark, markedAtMs: markedAtMs)
        }
    }

    /// The day of the last finished read of Health, if any run came from it, and the counted running of last week.
    static func running(_ db: Database, today: TrainingDay, timeZone: TimeZone) throws
        -> (readOn: TrainingDay?, lastWeekMs: Int64?, isAwaited: Bool)
    {
        let read = try AppDatabase.healthRunsRead(db)
        let runs = RunLedger(runs: read.runs, decisions: read.decisions).countedRuns
        let isConnected = read.status.connectedAtMs != nil
        let isRestored = try AppDatabase.isRestored(db) ?? false
        guard let readAtMs = read.status.lastImportAtMs else {
            return (readOn: nil, lastWeekMs: nil, isAwaited: isConnected || isRestored)
        }
        // A backup has no runs, and an empty read can also mean that Health gives no access. So after a restore at least
        // one run has to be back. The backup has the IDs of the runs that had a plan: each of them has to be back, or
        // reported as deleted.
        let withPlan = try AppDatabase.withheldRunPlans(db)
        let areBack = withPlan.isSubset(of: read.runs.map { run -> UUID in run.healthUUID })
        let isAwaited = !areBack || (isRestored && read.runs.isEmpty)
        guard isConnected, !runs.isEmpty else { return (readOn: nil, lastWeekMs: nil, isAwaited: isAwaited) }
        let readOn = TrainingDay(readAtMs, timeZone: timeZone)
        let lastMonday = today.monday.adding(-7)
        var lastWeekMs: Int64 = 0
        for run in runs where TrainingDay(run.startedAtMs, timeZone: timeZone).monday == lastMonday {
            guard let durationMs = run.durationMs else { return (readOn: readOn, lastWeekMs: nil, isAwaited: isAwaited) }
            lastWeekMs += durationMs
        }
        return (readOn: readOn, lastWeekMs: lastWeekMs, isAwaited: isAwaited)
    }

    /// The exercises and workouts as `planLibrary` reads them, without gyms, use and what the watch has.
    static func library(_ db: Database) throws -> PlanLibrary {
        var exercises: [LibraryExercise] = []
        for row in try Row.fetchAll(db, sql: "SELECT * FROM library_exercise ORDER BY name COLLATE NOCASE, id") {
            let archivedAtMs: Int64? = row["archived_at_ms"]
            exercises.append(LibraryExercise(
                details: try LibraryRecords.details(db, row: row), isArchived: archivedAtMs != nil, isUsed: false,
                hasHistory: false, confirmations: []))
        }
        var workouts: [LibraryWorkout] = []
        for row in try Row.fetchAll(db, sql: "SELECT id, name, archived_at_ms FROM library_workout ORDER BY position") {
            let id = try uuid(row, "id")
            let name: String = row["name"]
            let archivedAtMs: Int64? = row["archived_at_ms"]
            workouts.append(LibraryWorkout(
                details: WorkoutDetails(id: id, name: name, lines: try LibraryRecords.lines(db, id)),
                isArchived: archivedAtMs != nil))
        }
        return PlanLibrary(exercises: exercises, gyms: [], workouts: workouts, revision: 0, acknowledgedRevision: 0)
    }
}
