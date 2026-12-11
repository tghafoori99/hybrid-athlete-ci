import Foundation
import GRDB

// F5-03: everything the coach's tools are worked out from. In this item the coach knows no running: no record of Health
// is read here, and planned runs are taken out of the block before anything else sees it. So a run, a planned one or a
// broken row of Health changes nothing here by itself. A change to the block that the owner approved can: its gym and
// BJJ, the day it began and a workout that came with it are the plan, also where a run had a part in them.
//
// F5-04c: only while the owner's second consent is on are the runs and the figures of workouts read, apart from the
// rest, in `coachSummaries`.

/// A block without its runs.
public struct CoachBlock: Equatable, Sendable {
    public let block: TrainingBlock
    /// Every day as of today, as the block's screen has them.
    public let days: [BlockDayResult]
    /// From today on, in order.
    public let marks: [BlockMarkedDay]
}

/// `BlockReview` without running.
public struct CoachReview: Equatable, Sendable {
    public let blockID: UUID
    public let name: String
    public let startDay: TrainingDay
    /// The last day that is counted.
    public let lastDay: TrainingDay
    public let sports: [SportReview]
    public let lifts: [LiftReview]
}

public struct CoachRead: Equatable, Sendable {
    public let nowMs: Int64
    public let today: TrainingDay
    public let timeZone: TimeZone
    /// `AppDatabase.changeToken` in the same transaction.
    public let token: Int
    /// Exercises and workouts, as in `BlockFacts`.
    public let library: PlanLibrary
    /// Per exercise, what the watch would offer instead.
    public let alternatives: [String: [SwapOption]]
    /// The active block. Nil without one.
    public let block: CoachBlock?
    /// Of the running block once a whole week of it is over, otherwise of the newest one that is over.
    public let review: CoachReview?
    /// The finished ones, newest first.
    public let workouts: [PhoneWorkoutRead]
    /// Of gym workouts only.
    public let efforts: SessionEfforts
    public let bjj: [BJJSession]
    /// F5-04c: nil unless the owner's second consent was on when this was read.
    public var summaries: CoachSummaryRead? = nil
}

/// F5-04c: runs the read of the summaries that it is given, if that is still allowed, and holds back what would end
/// that meanwhile. Or it gives nil and reads nothing.
public typealias CoachSummaryGuard = @Sendable (_ read: () throws -> CoachSummaryRead) throws -> CoachSummaryRead?

/// F5-04c: what the summaries of runs and workouts are made from. Read only while the owner allows them, in the same
/// transaction as the rest.
public struct CoachSummaryRead: Equatable, Sendable {
    /// Every stored run and the owner's answers about them, as the run screens read them. Nil when they could not be
    /// read.
    public let runs: HealthRunsRead?
    /// Every finished gym workout, also one without a set, newest first.
    public let workouts: [CoachWorkoutFigures]
}

/// A finished gym workout and what the watch sent about it.
public struct CoachWorkoutFigures: Equatable, Sendable {
    public let workoutID: UUID
    public let startedAtMs: Int64
    /// The library workout it was started from, whichever version of it.
    public let libraryWorkoutID: UUID?
    /// Nil when the watch sent none.
    public let figures: SessionFigures?
}

extension LiftID {
    /// The history that a workout with this exercise of the library goes on with.
    public init(_ exercise: ExerciseDetails) {
        self.init(
            exerciseKey: exercise.id, equipmentKey: exercise.equipment.rawValue, loadConvention: exercise.loadConvention,
            implementCount: exercise.loadConvention.libraryImplementCount)
    }
}

extension AppDatabase {
    /// Another one after every commit that changed a row; also after some that were rolled back. For this connection
    /// only, which is the only one of the phone's store.
    public func changeToken() throws -> Int {
        try dbQueue.read { db -> Int in db.totalChangesCount }
    }

    /// Read-only and one read transaction: all finished workouts and BJJ sessions, as Progress reads them. F5-04c: with
    /// `summaries` also the runs and the figures of workouts. Without it nothing of them is read. With `guarded` they
    /// are read only through it, inside this same read; when it gives nil, `summaries` stays nil.
    public func coachRead(
        timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs(), summaries: Bool = false,
        guarded: CoachSummaryGuard? = nil
    ) throws -> CoachRead {
        try dbQueue.read { db -> CoachRead in
            try Self.coachRead(db, timeZone: timeZone, nowMs: nowMs, summaries: summaries, guarded: guarded)
        }
    }

    static func coachRead(
        _ db: Database, timeZone: TimeZone, nowMs: Int64, summaries: Bool = false, guarded: CoachSummaryGuard? = nil
    ) throws -> CoachRead {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        let library = try SuggestionRecords.library(db)
        var alternatives: [String: [SwapOption]] = [:]
        let ids = library.exercises.map { exercise -> String in exercise.id }
        for item in try PlanPublishing.alternatives(db, of: ids) { alternatives[item.exerciseID] = item.options }
        let records = try BlockRecords.trainedWithoutRuns(db)
        // All of them, whatever their day is.
        let workouts = try ReviewRecords.workouts(db, from: TrainingDay(number: 0), to: TrainingDay(number: 100_000))
        let efforts = try sessionEfforts(db, withRuns: false)
        let bjj = try bjjSessions(db)

        var active: CoachBlock?
        if let id = try BlockRecords.activeID(db, on: today), let block = try BlockRecords.blocks(db, only: id).first {
            let days = BlockResults.days(block, records: records, today: today, timeZone: timeZone)
            active = CoachBlock(
                block: block.withoutRuns, days: days.map { day -> BlockDayResult in day.withoutRuns },
                marks: try SuggestionRecords.marks(db, from: today))
        }

        var review: CoachReview?
        let blocks = try ReviewRecords.blocks(db)
        let reviewed = blocks.soFar(on: today) ?? blocks.past(on: today).first
        if let reviewed, let block = try BlockRecords.blocks(db, only: reviewed.id.uuidString).first {
            let approved = try SuggestionRecords.approved(db, of: block.id)
            let none = HealthRunsRead(
                runs: [], decisions: [:],
                status: HealthRunImportStatus(connectedAtMs: nil, anchor: nil, lastImportAtMs: nil))
            let facts = BlockReviewFacts(
                records: records, workouts: workouts, runs: none, awaitsRuns: false, efforts: efforts, bjj: bjj,
                moves: approved.moves, eased: approved.eased)
            review = BlockReview.make(block, facts, today: today, timeZone: timeZone).map { whole -> CoachReview in
                CoachReview(
                    blockID: block.id, name: whole.name, startDay: block.startDay, lastDay: whole.lastDay,
                    sports: whole.sports.filter { item -> Bool in item.sport != .running }, lifts: whole.lifts)
            }
        }
        var read = CoachRead(
            nowMs: nowMs, today: today, timeZone: timeZone, token: db.totalChangesCount, library: library,
            alternatives: alternatives, block: active, review: review, workouts: workouts, efforts: efforts, bjj: bjj)
        if summaries {
            if let guarded {
                read.summaries = try guarded { () throws -> CoachSummaryRead in try coachSummaries(db) }
            } else {
                read.summaries = try coachSummaries(db)
            }
        }
        return read
    }

    /// F5-04c: the runs, and every finished gym workout with what the watch sent about it, if anything. Unlike the
    /// block's count, also a workout without a set. Runs that cannot be read leave the workouts as they are.
    static func coachSummaries(_ db: Database) throws -> CoachSummaryRead {
        let rows = try Row.fetchAll(
            db, sql: """
                SELECT w.id, w.started_at_ms, v.workout_id AS library_workout_id
                FROM workout w LEFT JOIN plan_version v ON v.planned_session_id = w.planned_session_id
                WHERE w.status = 'finished'
                ORDER BY w.started_at_ms DESC, w.id
                """)
        let workouts = try rows.map { row -> CoachWorkoutFigures in
            let id = try uuid(row, "id")
            let startedAtMs: Int64 = row["started_at_ms"]
            let library: String? = row["library_workout_id"]
            return CoachWorkoutFigures(
                workoutID: id, startedAtMs: startedAtMs,
                libraryWorkoutID: library.flatMap { text -> UUID? in UUID(uuidString: text) },
                figures: try sessionFigures(db, workoutID: id))
        }
        return CoachSummaryRead(runs: try? healthRunsRead(db), workouts: workouts)
    }
}

extension TrainingBlock {
    fileprivate var withoutRuns: TrainingBlock {
        let versions = self.versions.map { version -> BlockVersion in
            BlockVersion(
                id: version.id, number: version.number, effectiveDay: version.effectiveDay, name: version.name,
                goal: version.goal, gymLimits: version.gymLimits, efforts: version.efforts,
                days: version.days.map { sessions -> [BlockSession] in
                    sessions.filter { session -> Bool in session.activity.sport != .running }
                },
                approvedAtMs: version.approvedAtMs)
        }
        return TrainingBlock(id: id, startDay: startDay, weekCount: weekCount, versions: versions, end: end)
    }
}

extension BlockDayResult {
    fileprivate var withoutRuns: BlockDayResult {
        BlockDayResult(
            day: day, sessions: sessions.filter { item -> Bool in item.session.activity.sport != .running },
            // Made from records without runs.
            extras: extras)
    }
}
