import Foundation

// F4-04: sessions, minutes and load per week, for gym, running and BJJ. Pure functions of what is stored,
// worked out again each time and never stored (P1). Load is `SessionLoad`: effort times minutes, in
// arbitrary units. Equal loads from two sports are not the same strain.

public enum Sport: String, CaseIterable, Hashable, Sendable {
    case gym, running, bjj
}

/// What a week needs to know of one session.
public struct SportSession: Equatable, Sendable {
    public let sport: Sport
    public let startedAtMs: Int64
    /// Whole minutes. Nil when the time is not known.
    public let minutes: Int64?
    /// Nil when not given (P2).
    public let effort: Int64?

    public init(sport: Sport, startedAtMs: Int64, minutes: Int64?, effort: Int64?) {
        self.sport = sport
        self.startedAtMs = startedAtMs
        self.minutes = minutes
        self.effort = effort
    }

    /// Nil without effort or without a time.
    public var load: SessionLoad? {
        minutes.flatMap { minutes -> SessionLoad? in SessionLoad.make(minutes: minutes, effort: effort) }
    }

    /// A gym workout longer than this was probably left open. It counts as a session, without a time and
    /// so without a load: its real length is not known.
    public static let longestWorkoutMs: Int64 = 4 * 3_600_000

    /// To the nearest minute. Nil for less than half a minute.
    static func wholeMinutes(_ durationMs: Int64) -> Int64? {
        guard durationMs >= 30_000 else { return nil }
        return durationMs / 60_000 + (durationMs % 60_000 >= 30_000 ? 1 : 0)
    }

    /// Finished workouts with a logged set, working or warm-up. Without one there was no training to count.
    /// Their minutes are finish minus start.
    public static func gym(_ workouts: [PhoneWorkoutRead], efforts: SessionEfforts) -> [SportSession] {
        workouts.compactMap { workout -> SportSession? in
            let hasSet = workout.summary.exercises.contains { exercise -> Bool in
                !exercise.sets.isEmpty || !exercise.warmups.isEmpty
            }
            guard hasSet, let finishedAtMs = workout.finishedAtMs else { return nil }
            let durationMs = finishedAtMs - workout.startedAtMs
            return SportSession(
                sport: .gym, startedAtMs: workout.startedAtMs,
                minutes: durationMs <= longestWorkoutMs ? wholeMinutes(durationMs) : nil,
                effort: efforts.workouts[workout.workoutID]?.effort)
        }
    }

    /// The runs that count (P3), with Health's own duration, without pauses. A duration that no load can be
    /// worked out for is not a known time.
    public static func runs(_ ledger: RunLedger, efforts: RunEfforts) -> [SportSession] {
        ledger.countedRuns.map { run -> SportSession in
            SportSession(
                sport: .running, startedAtMs: run.startedAtMs,
                minutes: run.durationMs.flatMap { durationMs -> Int64? in
                    wholeMinutes(durationMs).flatMap { minutes -> Int64? in
                        SessionLoad.minuteRange.contains(minutes) ? minutes : nil
                    }
                },
                effort: efforts.effort(run.healthUUID))
        }
    }

    /// BJJ sessions that are not deleted.
    public static func bjj(_ sessions: [BJJSession]) -> [SportSession] {
        sessions.map { session -> SportSession in
            SportSession(
                sport: .bjj, startedAtMs: session.entry.startedAtMs, minutes: session.entry.totalMinutes,
                effort: session.entry.effort)
        }
    }
}

/// What some sessions add up to.
public struct SessionTotals: Equatable, Sendable {
    public let sessions: Int
    /// The sum over the sessions with a known time. Nil when none has one.
    public let minutes: Int64?
    public let withoutMinutes: Int
    /// The sessions `load` covers: with an effort and a time. One without a time is never rated.
    public let rated: Int
    /// The sum over the rated sessions. Nil when there is none, never 0 (P2).
    public let load: Int64?

    public init(_ sessions: [SportSession]) {
        let minutes = sessions.compactMap { session -> Int64? in session.minutes }
        let loads = sessions.compactMap { session -> Int64? in session.load?.value }
        self.sessions = sessions.count
        self.minutes = minutes.isEmpty ? nil : minutes.reduce(0, +)
        withoutMinutes = sessions.count - minutes.count
        rated = loads.count
        load = loads.isEmpty ? nil : loads.reduce(0, +)
    }
}

/// One week of training.
public struct TrainingWeek: Equatable, Sendable {
    /// How many weeks the charts show.
    public static let shown = 8

    public let weekStartMs: Int64
    public let total: SessionTotals
    private let bySport: [Sport: SessionTotals]

    public func totals(_ sport: Sport) -> SessionTotals { bySport[sport] ?? SessionTotals([]) }

    init(weekStartMs: Int64, sessions: [SportSession]) {
        self.weekStartMs = weekStartMs
        total = SessionTotals(sessions)
        var bySport: [Sport: SessionTotals] = [:]
        for sport in Sport.allCases {
            bySport[sport] = SessionTotals(sessions.filter { session -> Bool in session.sport == sport })
        }
        self.bySport = bySport
    }

    /// The start of the week that holds `ms`.
    static func start(_ ms: Int64, calendar: Calendar) -> Int64? {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        guard let week = calendar.dateInterval(of: .weekOfYear, for: date) else { return nil }
        return Int64((week.start.timeIntervalSince1970 * 1000).rounded())
    }

    /// The starts of the last `count` weeks, oldest first, this week last. Counted in calendar weeks, not
    /// in hours: a week in which the clocks change has 167 or 169.
    public static func starts(count: Int = TrainingWeek.shown, nowMs: Int64, calendar: Calendar) -> [Int64] {
        guard let thisWeek = start(nowMs, calendar: calendar) else { return [] }
        let first = Date(timeIntervalSince1970: Double(thisWeek) / 1000)
        return (0..<count).reversed().compactMap { back -> Int64? in
            guard let date = calendar.date(byAdding: .day, value: -7 * back, to: first) else { return nil }
            return start(Int64((date.timeIntervalSince1970 * 1000).rounded()), calendar: calendar)
        }
    }

    /// The last `count` weeks, oldest first. A session belongs to the week it started in; a week without
    /// one is there, empty (P6).
    public static func weeks(
        _ sessions: [SportSession], count: Int = TrainingWeek.shown, nowMs: Int64, calendar: Calendar
    ) -> [TrainingWeek] {
        var byWeek: [Int64: [SportSession]] = [:]
        for session in sessions {
            guard let week = start(session.startedAtMs, calendar: calendar) else { continue }
            byWeek[week, default: []].append(session)
        }
        return starts(count: count, nowMs: nowMs, calendar: calendar).map { weekStartMs -> TrainingWeek in
            TrainingWeek(weekStartMs: weekStartMs, sessions: byWeek[weekStartMs] ?? [])
        }
    }
}
