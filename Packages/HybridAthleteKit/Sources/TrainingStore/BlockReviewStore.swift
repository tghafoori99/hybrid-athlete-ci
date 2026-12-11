import Foundation
import GRDB

// F5-05: the owner's answers in a block review, and the review's read. No figure is stored: what a block came to
// is worked out from the records each time (`BlockReview`). An answer names a block and changes nothing of it
// (R2). Phone only: no operation is written, so nothing of this is sent to the watch.

/// Did the block do what the owner wanted of it?
public enum GoalAnswer: String, CaseIterable, Hashable, Sendable {
    case yes, partly, no
}

/// What the owner does with something that was tried.
public enum FollowUpAnswer: String, CaseIterable, Hashable, Sendable {
    case keep, drop
    /// It is to be tried in the block after this one too.
    case again
}

public enum ReviewAnswer: Hashable, Sendable {
    case goal(GoalAnswer)
    /// Closed, or opened again.
    case isClosed(Bool)
    /// A `Try next` line of this block is taken back.
    case removed(UUID)
    /// About a line that this block was to try.
    case followUp(UUID, FollowUpAnswer)
}

/// What to try next, before it is stored.
public struct TryNextDraft: Hashable, Sendable {
    public static let maximumLength = 60

    public let sport: Sport
    /// What to change, in a few words.
    public let words: String
    public let measure: ReviewMeasure
    /// The name of the measured exercise at that moment, if its plan had one.
    public let exerciseName: String?

    public init(sport: Sport, words: String, measure: ReviewMeasure, exerciseName: String? = nil) {
        self.sport = sport
        self.words = words
        self.measure = measure
        self.exerciseName = exerciseName
    }

    /// Sport, words and measure make one decision, whatever the exercise was called at that moment.
    public func isSame(as other: TryNextDraft) -> Bool {
        sport == other.sport && words == other.words && measure == other.measure
    }

    /// As it would be stored.
    func checked() throws -> TryNextDraft {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ReviewProblem.noWords }
        // Counted as SQLite counts characters.
        guard trimmed.unicodeScalars.count <= Self.maximumLength else { throw ReviewProblem.tooManyWords }
        return TryNextDraft(sport: sport, words: trimmed, measure: measure, exerciseName: exerciseName)
    }
}

/// A stored line. It never changes; it can be taken back.
public struct TryNextLine: Equatable, Identifiable, Sendable {
    public let id: UUID
    /// The block whose review it was added in.
    public let blockID: UUID
    public let draft: TryNextDraft
}

/// Why an answer was not stored.
public enum ReviewProblem: Error, Hashable, Sendable {
    case noWords, tooManyWords
    /// There are as many lines as one block can try.
    case full
    /// The block runs, or never began.
    case notOver
    /// The line is not one of this review.
    case unknownLine
    /// The next block has begun, so what it is to try stays as it is.
    case nextHasBegun
}

/// A block's days, its name and whether its review is closed: all that the ways into a review need.
public struct ReviewBlock: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let startDay: TrainingDay
    /// As `TrainingBlock.lastDay`.
    public let lastDay: TrainingDay
    let isEnded: Bool
    /// The name it had on its last day.
    public let name: String
    public let isClosed: Bool

    /// As `TrainingBlock.isActive`.
    func isActive(on today: TrainingDay) -> Bool { !isEnded && today <= lastDay }
}

/// Every block except those that were ended before their first day: in these there is nothing to review.
public struct ReviewBlocks: Equatable, Sendable {
    /// Earliest first, also one that has not begun.
    let all: [ReviewBlock]

    /// The blocks that are over or were ended, newest first.
    public func past(on today: TrainingDay) -> [ReviewBlock] {
        all.filter { block -> Bool in !block.isActive(on: today) }.reversed()
    }

    /// The block to review now: the newest one, until its review is closed or another block is approved.
    public func toReview(on today: TrainingDay) -> ReviewBlock? {
        past(on: today).first { block -> Bool in isNewest(block.id, on: today) && !block.isClosed }
    }

    /// No other block was approved since, so the next one can be planned from here.
    public func isNewest(_ blockID: UUID, on today: TrainingDay) -> Bool {
        guard !all.contains(where: { block -> Bool in block.isActive(on: today) }) else { return false }
        return past(on: today).first?.id == blockID
    }

    /// The running block, once a whole week of it is over.
    public func soFar(on today: TrainingDay) -> ReviewBlock? {
        all.first { block -> Bool in block.isActive(on: today) && today.days(since: block.startDay) >= 7 }
    }

    func before(_ blockID: UUID) -> ReviewBlock? {
        all.prefix { block -> Bool in block.id != blockID }.last
    }

    /// From its first day on, what the next block is to try stays as it is. A block that was ended has begun, also when
    /// it still is the day before in another time zone.
    public func nextHasBegun(after blockID: UUID, on today: TrainingDay) -> Bool {
        let later = all.drop { block -> Bool in block.id != blockID }.dropFirst()
        return later.contains { block -> Bool in block.isEnded || block.startDay <= today }
    }
}

/// Every answer, as stored. The newest answer to a question stands.
public struct BlockReviewAnswers: Equatable, Sendable {
    public static let maximumLines = 3

    struct Given: Equatable, Sendable {
        let blockID: UUID
        let answer: ReviewAnswer
    }

    public let blocks: ReviewBlocks
    /// In the order they were added.
    let lines: [TryNextLine]
    /// Oldest first.
    let given: [Given]

    // MARK: Answers

    private func newest<Value>(_ blockID: UUID, _ value: (ReviewAnswer) -> Value?) -> Value? {
        for item in given.reversed() where item.blockID == blockID {
            if let found = value(item.answer) { return found }
        }
        return nil
    }

    public func goal(_ blockID: UUID) -> GoalAnswer? {
        newest(blockID) { answer -> GoalAnswer? in
            if case .goal(let value) = answer { return value }
            return nil
        }
    }

    public func isClosed(_ blockID: UUID) -> Bool {
        blocks.all.contains { block -> Bool in block.id == blockID && block.isClosed }
    }

    public func followUp(_ lineID: UUID, in blockID: UUID) -> FollowUpAnswer? {
        newest(blockID) { answer -> FollowUpAnswer? in
            if case .followUp(lineID, let value) = answer { return value }
            return nil
        }
    }

    // MARK: Lines

    /// The lines added in this block's review and not taken back.
    public func added(in blockID: UUID) -> [TryNextLine] {
        lines.filter { line -> Bool in
            line.blockID == blockID && !given.contains(Given(blockID: blockID, answer: .removed(line.id)))
        }
    }

    /// What this block was to try: the open lines of the block before it.
    public func due(in blockID: UUID) -> [TryNextLine] {
        blocks.before(blockID).map { block -> [TryNextLine] in openLines(after: block.id) } ?? []
    }

    /// What the block after this one is to try: what is tried again, then what was added. The same decision is one
    /// line, also when it was added before `Try again` was tapped.
    public func openLines(after blockID: UUID) -> [TryNextLine] {
        let again = due(in: blockID).filter { line -> Bool in followUp(line.id, in: blockID) == .again }
        return again + added(in: blockID).filter { line -> Bool in !Self.has(line.draft, in: again) }
    }

    static func has(_ draft: TryNextDraft, in lines: [TryNextLine]) -> Bool {
        lines.contains { line -> Bool in line.draft.isSame(as: draft) }
    }

    /// The reminder for the next block.
    public func reminder(on today: TrainingDay) -> [TryNextLine] {
        blocks.past(on: today).first.map { block -> [TryNextLine] in openLines(after: block.id) } ?? []
    }

    // MARK: Checks

    func requireOver(_ blockID: UUID, today: TrainingDay) throws {
        guard blocks.past(on: today).contains(where: { block -> Bool in block.id == blockID }) else {
            throw ReviewProblem.notOver
        }
    }

    func requireOpen(_ blockID: UUID, today: TrainingDay) throws {
        guard !blocks.nextHasBegun(after: blockID, on: today) else { throw ReviewProblem.nextHasBegun }
    }

    func requireRoom(_ blockID: UUID) throws {
        guard openLines(after: blockID).count < Self.maximumLines else { throw ReviewProblem.full }
    }

    /// The answer is the one that stands, so storing it again would say nothing (R7).
    func stands(_ answer: ReviewAnswer, in blockID: UUID) -> Bool {
        switch answer {
        case .goal(let value): return goal(blockID) == value
        case .isClosed(let value): return isClosed(blockID) == value
        case .removed: return given.contains(Given(blockID: blockID, answer: answer))
        case .followUp(let lineID, let value): return followUp(lineID, in: blockID) == value
        }
    }

    /// `Keep` and `Drop` can still be given later. `Try again` is about the next block's lines, so it can neither be
    /// given nor taken back once that block has begun.
    func check(_ answer: ReviewAnswer, in blockID: UUID, today: TrainingDay) throws {
        switch answer {
        case .goal, .isClosed: return
        case .removed(let lineID):
            guard added(in: blockID).contains(where: { line -> Bool in line.id == lineID }) else {
                throw ReviewProblem.unknownLine
            }
            try requireOpen(blockID, today: today)
        case .followUp(let lineID, let value):
            guard let line = due(in: blockID).first(where: { item -> Bool in item.id == lineID }) else {
                throw ReviewProblem.unknownLine
            }
            if value == .again || followUp(lineID, in: blockID) == .again { try requireOpen(blockID, today: today) }
            if value == .again, !Self.has(line.draft, in: added(in: blockID)) { try requireRoom(blockID) }
        }
    }
}

/// One block's review, read in one transaction.
public struct BlockReviewRead: Equatable, Sendable {
    public let block: TrainingBlock
    /// The block before it, only when that one left something to try.
    public let before: TrainingBlock?
    public let answers: BlockReviewAnswers
    let facts: BlockReviewFacts
    /// UI2-5, D-V2-01: the stored typical efforts, read with the review, so that its rings plan each week as Today,
    /// Plan and Progress do.
    public let typicalEfforts: TypicalEffort

    public func review(today: TrainingDay, timeZone: TimeZone) -> BlockReview? {
        BlockReview.make(block, facts, today: today, timeZone: timeZone)
    }

    public func reviewBefore(today: TrainingDay, timeZone: TimeZone) -> BlockReview? {
        before.flatMap { block -> BlockReview? in BlockReview.make(block, facts, today: today, timeZone: timeZone) }
    }
}

extension AppDatabase {
    /// Migration `v16-block-review`, F5-05. Additive: two new tables, which refer to `training_block` of `v11` and
    /// to each other. It needs nothing of a later migration, so `v15` may run before or after it.
    ///
    /// Rows are only added. The guards also stop `INSERT OR REPLACE`, for which SQLite runs no delete trigger.
    static func createBlockReviewSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE block_review_line (
                line_id TEXT PRIMARY KEY,
                block_id TEXT NOT NULL REFERENCES training_block(block_id),
                sport TEXT NOT NULL CHECK (sport IN ('gym', 'running', 'bjj')),
                words TEXT NOT NULL CHECK (length(words) BETWEEN 1 AND 60),
                measure TEXT NOT NULL CHECK (measure IN ('coreSessions', 'bestSet', 'weeklyRunMinutes', 'longestRun')),
                exercise_key TEXT,
                equipment_key TEXT,
                load_convention TEXT,
                implement_count INTEGER,
                exercise_name TEXT CHECK (exercise_name <> ''),
                added_at_ms INTEGER NOT NULL,
                CHECK (measure <> 'bestSet' OR sport = 'gym'),
                CHECK (measure NOT IN ('weeklyRunMinutes', 'longestRun') OR sport = 'running'),
                CHECK ((measure = 'bestSet') = (exercise_key IS NOT NULL)),
                CHECK ((measure = 'bestSet') = (equipment_key IS NOT NULL)),
                CHECK ((measure = 'bestSet') = (load_convention IS NOT NULL)),
                CHECK ((measure = 'bestSet') = (implement_count IS NOT NULL)),
                CHECK (measure = 'bestSet' OR exercise_name IS NULL)
            ) STRICT;
            CREATE TRIGGER block_review_line_added_once BEFORE INSERT ON block_review_line
                WHEN EXISTS (SELECT 1 FROM block_review_line WHERE line_id = NEW.line_id)
            BEGIN SELECT RAISE(ABORT, 'a line is added once'); END;

            CREATE TABLE block_review_answer (
                answer INTEGER NOT NULL PRIMARY KEY CHECK (answer > 0),
                block_id TEXT NOT NULL REFERENCES training_block(block_id),
                question TEXT NOT NULL,
                line_id TEXT REFERENCES block_review_line(line_id),
                value TEXT NOT NULL,
                answered_at_ms INTEGER NOT NULL,
                CHECK ((question = 'goal' AND value IN ('yes', 'partly', 'no'))
                    OR (question = 'review' AND value IN ('closed', 'open'))
                    OR (question = 'line' AND value = 'removed')
                    OR (question = 'followUp' AND value IN ('keep', 'drop', 'again'))),
                CHECK ((question IN ('line', 'followUp')) = (line_id IS NOT NULL))
            ) STRICT;
            """)
        for table in ["block_review_line", "block_review_answer"] {
            try db.execute(sql: """
                CREATE TRIGGER \(table)_no_update BEFORE UPDATE ON \(table)
                BEGIN SELECT RAISE(ABORT, 'an answer never changes'); END;
                CREATE TRIGGER \(table)_no_delete BEFORE DELETE ON \(table)
                BEGIN SELECT RAISE(ABORT, 'an answer stays on record'); END;
                CREATE TRIGGER \(table)_no_replace BEFORE INSERT ON \(table)
                    WHEN EXISTS (SELECT 1 FROM \(table) WHERE rowid = NEW.rowid)
                BEGIN SELECT RAISE(ABORT, 'an answer is never replaced'); END;
                """)
        }
    }

    /// Stores one answer, and returns whether it did: the answer that stands is not stored again (R7). Earlier
    /// answers stay on record. Throws a `ReviewProblem` with nothing stored.
    @discardableResult
    public func answerReview(
        _ blockID: UUID, _ answer: ReviewAnswer, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requirePhone()
        let today = TrainingDay(nowMs, timeZone: timeZone)
        return try transaction("answerReview") { db -> Bool in
            let answers = try ReviewRecords.answers(db)
            try answers.requireOver(blockID, today: today)
            if answers.stands(answer, in: blockID) { return false }
            try answers.check(answer, in: blockID, today: today)
            try ReviewRecords.insert(db, answer, blockID: blockID, nowMs: nowMs)
            return true
        }
    }

    /// Stores one thing to try next, and returns whether it did: a decision that is already there, also one that is
    /// tried again, is not added again (R7). Throws a `ReviewProblem` with nothing stored.
    @discardableResult
    public func addTryNext(
        _ draft: TryNextDraft, after blockID: UUID, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) throws -> Bool {
        try requirePhone()
        let checked = try draft.checked()
        let today = TrainingDay(nowMs, timeZone: timeZone)
        return try transaction("addTryNext") { db -> Bool in
            let answers = try ReviewRecords.answers(db)
            try answers.requireOver(blockID, today: today)
            if BlockReviewAnswers.has(checked, in: answers.openLines(after: blockID)) { return false }
            try answers.requireOpen(blockID, today: today)
            try answers.requireRoom(blockID)
            try ReviewRecords.insert(db, checked, blockID: blockID, nowMs: nowMs)
            return true
        }
    }

    /// What Plan and Today need: one query, without plans, training or answers. Read-only.
    public func reviewBlocks() throws -> ReviewBlocks {
        try dbQueue.read { db -> ReviewBlocks in try ReviewRecords.blocks(db) }
    }

    /// Every answer. Reads no training and no plan. Read-only and one read transaction.
    public func blockReviewAnswers() throws -> BlockReviewAnswers {
        try dbQueue.read { db -> BlockReviewAnswers in try ReviewRecords.answers(db) }
    }

    /// What one block's review is worked out from. Read-only and one read transaction.
    public func blockReview(_ blockID: UUID) throws -> BlockReviewRead {
        try dbQueue.read { db -> BlockReviewRead in
            let answers = try ReviewRecords.answers(db)
            guard let block = try BlockRecords.blocks(db, only: blockID.uuidString).first else {
                throw StoreError.invalid("no such block")
            }
            var before: TrainingBlock?
            if !answers.due(in: blockID).isEmpty, let earlier = answers.blocks.before(blockID) {
                before = try BlockRecords.blocks(db, only: earlier.id.uuidString).first
            }
            // Whether runs are awaited does not depend on the day or the time zone.
            let running = try SuggestionRecords.running(db, today: block.lastDay, timeZone: .current)
            var approved = try SuggestionRecords.approved(db, of: blockID)
            if let before {
                let earlier = try SuggestionRecords.approved(db, of: before.id)
                approved = (moves: earlier.moves + approved.moves, eased: earlier.eased.union(approved.eased))
            }
            let facts = BlockReviewFacts(
                records: try BlockRecords.trained(db),
                workouts: try ReviewRecords.workouts(db, from: (before ?? block).startDay, to: block.lastDay),
                runs: try Self.healthRunsRead(db), awaitsRuns: running.isAwaited, efforts: try Self.sessionEfforts(db),
                bjj: try Self.bjjSessions(db), moves: approved.moves, eased: approved.eased)
            return BlockReviewRead(
                block: block, before: before, answers: answers, facts: facts,
                typicalEfforts: try AppDatabase.typicalEffort(db))
        }
    }
}

/// The rows of block reviews, inside a transaction the caller holds.
enum ReviewRecords {
    /// The name is that of the version in force on the last day, as `TrainingBlock.version` finds it.
    static func blocks(_ db: Database) throws -> ReviewBlocks {
        let rows = try Row.fetchAll(db, sql: """
            SELECT d.block_id, d.start_day, d.last_day, d.is_ended,
                (SELECT v.name FROM training_block_version v
                    WHERE v.block_id = d.block_id AND v.effective_day <= d.last_day
                    ORDER BY v.number DESC LIMIT 1) AS name,
                COALESCE((SELECT a.value = 'closed' FROM block_review_answer a
                    WHERE a.block_id = d.block_id AND a.question = 'review'
                    ORDER BY a.answer DESC LIMIT 1), 0) AS is_closed
            FROM (SELECT b.rowid AS place, b.block_id, b.start_day, e.block_id IS NOT NULL AS is_ended,
                    COALESCE(e.last_day, b.start_day + 7 * b.weeks - 1) AS last_day
                FROM training_block b LEFT JOIN training_block_end e ON e.block_id = b.block_id) d
            WHERE d.last_day >= d.start_day
            ORDER BY d.start_day, d.place
            """)
        return ReviewBlocks(all: try rows.map { row -> ReviewBlock in
            let start: Int64 = row["start_day"]
            let last: Int64 = row["last_day"]
            let isEnded: Bool = row["is_ended"]
            let name: String? = row["name"]
            let isClosed: Bool = row["is_closed"]
            guard let name else { throw StoreError.corruptRecord("training_block_version.name") }
            return ReviewBlock(
                id: try uuid(row, "block_id"), startDay: TrainingDay(number: start), lastDay: TrainingDay(number: last),
                isEnded: isEnded, name: name, isClosed: isClosed)
        })
    }

    static func answers(_ db: Database) throws -> BlockReviewAnswers {
        BlockReviewAnswers(
            blocks: try blocks(db),
            lines: try Row.fetchAll(db, sql: "SELECT * FROM block_review_line ORDER BY rowid")
                .map { row -> TryNextLine in try line(row) },
            given: try Row.fetchAll(db, sql: "SELECT * FROM block_review_answer ORDER BY answer")
                .map { row -> BlockReviewAnswers.Given in
                    BlockReviewAnswers.Given(blockID: try uuid(row, "block_id"), answer: try answer(row))
                })
    }

    private static func line(_ row: Row) throws -> TryNextLine {
        let sportText: String = row["sport"]
        let words: String = row["words"]
        let exerciseName: String? = row["exercise_name"]
        guard let sport = Sport(rawValue: sportText) else { throw StoreError.corruptRecord("block_review_line.sport") }
        return TryNextLine(
            id: try uuid(row, "line_id"), blockID: try uuid(row, "block_id"),
            draft: TryNextDraft(sport: sport, words: words, measure: try measure(row), exerciseName: exerciseName))
    }

    private static func measure(_ row: Row) throws -> ReviewMeasure {
        let text: String = row["measure"]
        switch text {
        case "coreSessions": return .coreSessions
        case "weeklyRunMinutes": return .weeklyRunMinutes
        case "longestRun": return .longestRun
        case "bestSet":
            let exerciseKey: String = row["exercise_key"]
            let equipmentKey: String = row["equipment_key"]
            let conventionText: String = row["load_convention"]
            let implementCount: Int64 = row["implement_count"]
            guard let convention = LoadConvention(rawValue: conventionText) else {
                throw StoreError.corruptRecord("block_review_line.load_convention")
            }
            return .bestSet(LiftID(
                exerciseKey: exerciseKey, equipmentKey: equipmentKey, loadConvention: convention,
                implementCount: implementCount))
        default: throw StoreError.corruptRecord("block_review_line.measure")
        }
    }

    private static func answer(_ row: Row) throws -> ReviewAnswer {
        let question: String = row["question"]
        let value: String = row["value"]
        switch question {
        case "goal":
            if let goal = GoalAnswer(rawValue: value) { return .goal(goal) }
        case "review": return .isClosed(value == "closed")
        case "line": return .removed(try uuid(row, "line_id"))
        case "followUp":
            if let followUp = FollowUpAnswer(rawValue: value) { return .followUp(try uuid(row, "line_id"), followUp) }
        default: break
        }
        throw StoreError.corruptRecord("block_review_answer")
    }

    /// The finished workouts of these days, newest first. A day more on both sides: which day a workout has
    /// depends on the time zone, and `BlockReview` decides that.
    static func workouts(_ db: Database, from first: TrainingDay, to last: TrainingDay) throws -> [PhoneWorkoutRead] {
        try Row.fetchAll(
            db, sql: """
                SELECT id, started_at_ms, finished_at_ms FROM workout
                WHERE status = 'finished' AND started_at_ms >= ? AND started_at_ms < ?
                ORDER BY started_at_ms DESC, rowid DESC
                """,
            arguments: [first.adding(-1).utcMs, last.adding(2).utcMs]
        ).map { row -> PhoneWorkoutRead in
            let workoutID = try uuid(row, "id")
            let startedAtMs: Int64 = row["started_at_ms"]
            let finishedAtMs: Int64? = row["finished_at_ms"]
            return PhoneWorkoutRead(
                workoutID: workoutID, planName: nil, startedAtMs: startedAtMs, finishedAtMs: finishedAtMs,
                summary: try AppDatabase.summary(db, workoutID: workoutID),
                exercises: try AppDatabase.phoneExercises(db, workoutID: workoutID), lastUpdatedAtMs: nil,
                missingCount: 0, deferredCount: 0, refusedCount: 0)
        }
    }

    static func insert(_ db: Database, _ answer: ReviewAnswer, blockID: UUID, nowMs: Int64) throws {
        let question: String
        let value: String
        var lineID: String?
        switch answer {
        case .goal(let goal):
            question = "goal"
            value = goal.rawValue
        case .isClosed(let isClosed):
            question = "review"
            value = isClosed ? "closed" : "open"
        case .removed(let line):
            question = "line"
            value = "removed"
            lineID = line.uuidString
        case .followUp(let line, let followUp):
            question = "followUp"
            value = followUp.rawValue
            lineID = line.uuidString
        }
        let number = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(answer), 0) + 1 FROM block_review_answer") ?? 1
        let values: [(any DatabaseValueConvertible)?] = [number, blockID.uuidString, question, lineID, value, nowMs]
        try db.execute(
            sql: """
                INSERT INTO block_review_answer (answer, block_id, question, line_id, value, answered_at_ms)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }

    static func insert(_ db: Database, _ draft: TryNextDraft, blockID: UUID, nowMs: Int64) throws {
        let measure: String
        var lift: LiftID?
        switch draft.measure {
        case .coreSessions: measure = "coreSessions"
        case .weeklyRunMinutes: measure = "weeklyRunMinutes"
        case .longestRun: measure = "longestRun"
        case .bestSet(let id):
            measure = "bestSet"
            lift = id
        }
        let values: [(any DatabaseValueConvertible)?] = [
            UUID().uuidString, blockID.uuidString, draft.sport.rawValue, draft.words, measure, lift?.exerciseKey,
            lift?.equipmentKey, lift?.loadConvention.rawValue, lift?.implementCount, draft.exerciseName, nowMs,
        ]
        try db.execute(
            sql: """
                INSERT INTO block_review_line (line_id, block_id, sport, words, measure, exercise_key, equipment_key,
                    load_convention, implement_count, exercise_name, added_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values))
    }
}
