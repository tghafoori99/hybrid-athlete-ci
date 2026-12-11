import Foundation
import GRDB

// UI2-2: what the Plan card, the block week and the suggestion sheet need of `load.planned.v1` and of Progress's
// sums, for any week of the block (`docs/design/screens-v2.md` section 6, S01 to S03). Nothing here is a new method:
// each week is `PlannedLoad`'s, each done figure is `TrainingWeek`'s, worked out again each time and never stored.

/// What a week of the block asks for, counted from its core sessions as planned load counts them: an optional session
/// is left out, and a missed session that an approved suggestion planned again counts once, on its new day.
public struct BlockWeekTargets: Equatable, Sendable {
    public let gymSessions: Int
    public let runMinutes: Int64
    public let bjjSessions: Int
}

extension PlannedLoad {
    /// The plan of any week of the block, the one that holds `day`. Plan by today is the whole week for a week that is
    /// over, today's `planByToday` for the week that holds today, and nothing yet for a later week. Nil when no day of
    /// the week is in the block, and when the block is no longer active today.
    public static func blockWeek(
        _ day: TrainingDay, today: TrainingDay, block: TrainingBlock, moves: [BlockMove], efforts: TypicalEffort,
        gymMinutes: [UUID: Int64]
    ) -> PlannedWeek? {
        let monday = day.monday
        guard block.isActive(on: today),
              let planned = plannedLoad(week: monday, block: block, moves: moves, efforts: efforts, gymMinutes: gymMinutes)
        else { return nil }
        let byToday: SportLoads
        if today < monday {
            byToday = SportLoads()
        } else if today > monday.adding(6) {
            byToday = planned
        } else {
            guard let sofar = planByToday(today, block: block, moves: moves, efforts: efforts, gymMinutes: gymMinutes)
            else { return nil }
            byToday = sofar
        }
        return PlannedWeek(
            monday: monday, today: today, isLighter: isLighter(monday, in: block), planned: planned, byToday: byToday)
    }

    /// The week's core sessions by sport, and its core running in minutes. Nil when no day of the week is in the block.
    public static func targets(week day: TrainingDay, block: TrainingBlock, moves: [BlockMove]) -> BlockWeekTargets? {
        let monday = day.monday
        guard monday.adding(6) >= block.startDay, monday <= block.lastDay else { return nil }
        let count = max(0, block.lastDay.days(since: block.startDay) + 1)
        let days = (0..<count).map { offset -> [BlockSession] in block.sessions(on: block.startDay.adding(offset)) }
        let again = Set(block.plannedAgain(moves, in: days).keys)
        var gym = 0
        var running: Int64 = 0
        var bjj = 0
        for offset in 0..<7 {
            let current = monday.adding(offset)
            guard current >= block.startDay, current <= block.lastDay else { continue }
            let number = current.days(since: block.startDay)
            for (index, session) in block.sessions(on: current).enumerated()
            where session.isCore && !again.contains(BlockPlace(day: number, index: index)) {
                switch session.activity {
                case .gym: gym += 1
                case .run(isLong: _, minutes: let minutes): running += minutes
                case .bjj: bjj += 1
                }
            }
        }
        return BlockWeekTargets(gymSessions: gym, runMinutes: running, bjjSessions: bjj)
    }

    /// `gymMinutes` with the workouts a draft would add: a suggestion's shorter workout is not in the library yet.
    public static func gymMinutes(_ library: PlanLibrary, adding new: [BlockNewWorkout]) -> [UUID: Int64] {
        var minutes = gymMinutes(library) ?? [:]
        for workout in new { minutes[workout.details.id] = GymEstimate.minutes(workout.details.lines) }
        return minutes
    }

    /// The block and its moves as they would be once `suggestion` is approved: its draft as the newest version, and,
    /// for a move, the move the approval records (`SuggestionRecords.approved`), so that a missed session planned again
    /// counts once, as on Today. Nothing is stored.
    public static func approving(
        _ suggestion: BlockSuggestion, block: TrainingBlock, moves: [BlockMove]
    ) -> (block: TrainingBlock, moves: [BlockMove]) {
        let draft = suggestion.draft
        let first = draft.effectiveDay.days(since: draft.plan.startDay)
        let version = BlockVersion(
            id: draft.versionID, number: (block.versions.last?.number ?? 0) + 1, effectiveDay: draft.effectiveDay,
            name: draft.plan.name, goal: draft.plan.goal, gymLimits: draft.plan.gymLimits,
            efforts: Array(draft.plan.efforts.dropFirst(first / 7)), days: Array(draft.plan.days.dropFirst(first)),
            approvedAtMs: 0)
        let after = TrainingBlock(
            id: block.id, startDay: block.startDay, weekCount: block.weekCount, versions: block.versions + [version],
            end: block.end)
        var next = moves
        if let from = suggestion.movedFrom, let to = suggestion.movedTo {
            next.append(BlockMove(
                versionID: draft.versionID, from: from, to: to, wasMissed: suggestion.rule == .missedSession))
        }
        return (block: after, moves: next)
    }
}

/// Sessions grouped into calendar weeks once, exactly as `TrainingWeek.weeks` groups them for Progress: a session belongs
/// to the week it started in. Any week can then be had without going through every session again.
public struct SessionWeeks: Equatable, Sendable {
    public let calendar: Calendar
    private let byWeek: [Int64: [SportSession]]

    public init(_ sessions: [SportSession], calendar: Calendar) {
        var byWeek: [Int64: [SportSession]] = [:]
        for session in sessions {
            guard let start = TrainingWeek.start(session.startedAtMs, calendar: calendar) else { continue }
            byWeek[start, default: []].append(session)
        }
        self.calendar = calendar
        self.byWeek = byWeek
    }

    /// The calendar week that holds `day`: also a week that is over or still to come. Nil only when the calendar
    /// cannot place the day.
    public func week(holding day: TrainingDay) -> TrainingWeek? {
        guard let zero = TimeZone(secondsFromGMT: 0) else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = zero
        let parts = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(day.utcMs) / 1000))
        guard let date = calendar.date(from: parts),
              let weekStartMs = TrainingWeek.start(Int64((date.timeIntervalSince1970 * 1000).rounded()), calendar: calendar)
        else { return nil }
        return TrainingWeek(weekStartMs: weekStartMs, sessions: byWeek[weekStartMs] ?? [])
    }
}

extension TrainingWeek {
    /// The calendar week that holds `day`, made of `sessions` exactly as `weeks` makes the weeks of Progress. For more
    /// than one week, group once with `SessionWeeks`.
    public static func week(holding day: TrainingDay, _ sessions: [SportSession], calendar: Calendar) -> TrainingWeek? {
        SessionWeeks(sessions, calendar: calendar).week(holding: day)
    }
}

/// What `AppDatabase.lastTrainedWorkouts` depends on, taken from the phone's training read that the screens already
/// have: the workouts that count, those finished with a logged set, each with its plan. It changes exactly when a last
/// day can change, whatever the clocks did: not when a workout starts or gets its first set, and not for figures or
/// links that change no day.
public struct LastTrainedKey: Equatable, Sendable {
    private struct Workout: Equatable, Sendable {
        let id: UUID
        let plannedSessionID: UUID?
    }

    private let workouts: [Workout]

    public init(_ read: PhoneStoreRead) {
        workouts = read.workouts.filter { workout -> Bool in
            workout.summary.status == .finished && workout.summary.exercises.contains { exercise -> Bool in
                !exercise.sets.isEmpty || !exercise.warmups.isEmpty
            }
        }.map { workout -> Workout in Workout(id: workout.workoutID, plannedSessionID: workout.plannedSessionID) }
    }
}

/// The last days the Plan tab shows, read again only when their key changed. Without a key, because the training
/// read failed, nothing is known: no day is kept from before, since a workout may have finished since.
public struct LastTrainedCache: Sendable {
    /// Nil when not known: the tiles then say so, never "not trained yet" and never an old day.
    public private(set) var days: [UUID: Int64]?
    private var key: LastTrainedKey?

    public init() {}

    /// `read`: `AppDatabase.lastTrainedWorkouts`, called only when the key changed or the last read failed.
    public mutating func update(for key: LastTrainedKey?, read: () throws -> [UUID: Int64]) {
        guard let key else {
            days = nil
            self.key = nil
            return
        }
        if days != nil, self.key == key { return }
        days = try? read()
        self.key = key
    }
}

extension AppDatabase {
    /// Per library workout, when it was last trained: the newest start of a finished workout with a logged set, from
    /// any version of it. A workout without one was no training, as in Progress. Read-only, one read transaction.
    public func lastTrainedWorkouts() throws -> [UUID: Int64] {
        try dbQueue.read { db -> [UUID: Int64] in
            var found: [UUID: Int64] = [:]
            for row in try Row.fetchAll(
                db, sql: """
                    SELECT v.workout_id AS library_workout_id, MAX(w.started_at_ms) AS last_ms
                    FROM workout w JOIN plan_version v ON v.planned_session_id = w.planned_session_id
                    WHERE w.status = 'finished' AND EXISTS (
                        SELECT 1 FROM performed_exercise e JOIN set_occurrence o ON o.performed_exercise_id = e.id
                        JOIN set_attempt a ON a.occurrence_id = o.id
                        WHERE e.workout_id = w.id AND a.status = 'live')
                    GROUP BY v.workout_id
                    """)
            {
                let text: String = row["library_workout_id"]
                let lastMs: Int64 = row["last_ms"]
                if let id = UUID(uuidString: text) { found[id] = lastMs }
            }
            return found
        }
    }
}
