import Foundation
import GRDB

// F5-02: what is stored around suggestions: the owner's marks on days, and the answers. The plan itself
// changes only in `approveBlock`, which reads the facts again in its own transaction (A1, A2).

extension AppDatabase {
    /// Migration `v15-adapting-plan`, F5-02. Additive, after v11: two new tables, both empty, and no row of an
    /// earlier migration changes.
    ///
    /// A mark can be changed and taken back. An answer stays as it was given: `version_id` is the version an
    /// approval made, and NULL means `Not now`. Neither says why: nothing about health is stored.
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
                missed_day INTEGER,
                missed_place INTEGER CHECK (missed_place BETWEEN 0 AND 1),
                answered_at_ms INTEGER NOT NULL,
                CHECK ((rule = 'S2') = (missed_day IS NOT NULL)),
                CHECK ((rule = 'S2') = (missed_place IS NOT NULL))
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
        let today = TrainingDay(nowMs, timeZone: timeZone)
        return try dbQueue.read { db -> BlockFacts? in
            try SuggestionRecords.facts(db, today: today, timeZone: timeZone)
        }
    }
}

/// Facts and answers, inside a transaction the caller holds.
enum SuggestionRecords {
    /// A2: refuses a suggestion that was made from anything else than what is stored now.
    static func requireSameFacts(
        _ db: Database, _ suggestion: BlockSuggestion, today: TrainingDay, timeZone: TimeZone
    ) throws {
        let now = try facts(db, today: today, timeZone: timeZone)
        guard now == suggestion.facts else { throw BlockProblem.factsChanged }
    }

    static func insert(_ db: Database, _ suggestion: BlockSuggestion, versionID: UUID?, nowMs: Int64) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            suggestion.key, suggestion.draft.blockID.uuidString, suggestion.rule.rawValue, versionID?.uuidString,
            suggestion.missed?.day.number, suggestion.missed?.place, nowMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO block_suggestion_answer (suggestion, block_id, rule, version_id, missed_day, missed_place,
                    answered_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }

    static func facts(_ db: Database, today: TrainingDay, timeZone: TimeZone) throws -> BlockFacts? {
        let blocks = try BlockRecords.blocks(db)
        guard let block = blocks.first(where: { item -> Bool in item.isActive(on: today) }) else { return nil }
        let dayBefore = block.startDay.adding(-1)
        let followsLongRun = blocks.contains { other -> Bool in
            other.id != block.id && other.lastDay == dayBefore
                && other.sessions(on: dayBefore).contains { session -> Bool in session.isLongRun }
        }
        let running = try self.running(db, today: today, timeZone: timeZone)

        var declined = Set<String>()
        var moved = Set<BlockPlace>()
        var eased = Set<UUID>()
        for row in try Row.fetchAll(
            db, sql: "SELECT * FROM block_suggestion_answer WHERE block_id = ?", arguments: [block.id.uuidString])
        {
            let key: String = row["suggestion"]
            let rule: String = row["rule"]
            let version: String? = row["version_id"]
            let missedDay: Int64? = row["missed_day"]
            let missedPlace: Int? = row["missed_place"]
            guard version != nil else {
                declined.insert(key)
                continue
            }
            if let missedDay, let missedPlace {
                moved.insert(BlockPlace(day: TrainingDay(number: missedDay), place: missedPlace))
            }
            if rule == SuggestionRule.takeItEasier.rawValue { eased.insert(try uuid(row, "version_id")) }
        }
        return BlockFacts(
            today: today, timeZone: timeZone, block: block,
            results: BlockResults.days(block, records: try BlockRecords.trained(db), today: today, timeZone: timeZone),
            marks: try marks(db, from: today), library: try library(db), runsReadOn: running.readOn,
            lastWeekRunMs: running.lastWeekMs, followsLongRun: followsLongRun, declined: declined, moved: moved,
            eased: eased)
    }

    private static func marks(_ db: Database, from today: TrainingDay) throws -> [BlockMarkedDay] {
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
    private static func running(_ db: Database, today: TrainingDay, timeZone: TimeZone) throws
        -> (readOn: TrainingDay?, lastWeekMs: Int64?)
    {
        let read = try AppDatabase.healthRunsRead(db)
        let runs = RunLedger(runs: read.runs, decisions: read.decisions).countedRuns
        guard read.status.connectedAtMs != nil, let readAtMs = read.status.lastImportAtMs, !runs.isEmpty else {
            return (readOn: nil, lastWeekMs: nil)
        }
        let readOn = TrainingDay(readAtMs, timeZone: timeZone)
        let lastMonday = today.monday.adding(-7)
        var lastWeekMs: Int64 = 0
        for run in runs where TrainingDay(run.startedAtMs, timeZone: timeZone).monday == lastMonday {
            guard let durationMs = run.durationMs else { return (readOn: readOn, lastWeekMs: nil) }
            lastWeekMs += durationMs
        }
        return (readOn: readOn, lastWeekMs: lastWeekMs)
    }

    /// The exercises and workouts as `planLibrary` reads them, without gyms, use and what the watch has.
    private static func library(_ db: Database) throws -> PlanLibrary {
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
