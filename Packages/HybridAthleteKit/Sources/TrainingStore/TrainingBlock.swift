import Foundation

// F5-01: a training block as plain values: 4 to 6 weeks of gym, running and BJJ sessions on weekdays.
// Phone only: no operation is written for it, so nothing of it is sent to the watch. What the block asks
// for is here; whether it was done is worked out on read (`BlockResults`) and never stored.

/// One day of the calendar, without a time zone: the number of days since 1 January 1970. A block is
/// planned in these, so a clock change, a trip or the year's end never moves a planned session.
public struct TrainingDay: Hashable, Comparable, Sendable {
    public let number: Int64

    public init(number: Int64) {
        self.number = number
    }

    /// The day on the wall calendar in `timeZone` at that moment.
    public init(_ ms: Int64, timeZone: TimeZone) {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let local = ms + Int64(timeZone.secondsFromGMT(for: date)) * 1000
        let dayMs: Int64 = 86_400_000
        number = local / dayMs - (local % dayMs < 0 ? 1 : 0)
    }

    /// 0 is Monday, 6 is Sunday. Day 0 was a Thursday.
    public var weekday: Int { Int(((number + 3) % 7 + 7) % 7) }

    /// The Monday of this day's week.
    public var monday: TrainingDay { adding(-weekday) }

    public func adding(_ days: Int) -> TrainingDay { TrainingDay(number: number + Int64(days)) }

    public func days(since other: TrainingDay) -> Int { Int(number - other.number) }

    /// This day at 00:00 in UTC, to write it out with a UTC calendar.
    public var utcMs: Int64 { number * 86_400_000 }

    public static func < (one: TrainingDay, other: TrainingDay) -> Bool { one.number < other.number }
}

public enum BlockActivity: Hashable, Sendable {
    /// A workout of the plan library. Its time is an estimate from the workout as it is now
    /// (`GymEstimate`), so it is not stored.
    case gym(workoutID: UUID)
    /// Always at an easy effort.
    case run(isLong: Bool, minutes: Int64)
    case bjj(classMinutes: Int64, sparringMinutes: Int64)

    public var sport: Sport {
        switch self {
        case .gym: return .gym
        case .run: return .running
        case .bjj: return .bjj
        }
    }
}

public struct BlockSession: Hashable, Sendable {
    public var activity: BlockActivity
    /// Otherwise optional: leaving it out is no miss.
    public var isCore: Bool

    public init(_ activity: BlockActivity, isCore: Bool = true) {
        self.activity = activity
        self.isCore = isCore
    }

    public var isLongRun: Bool {
        if case .run(isLong: true, minutes: _) = activity { return true }
        return false
    }

    public var runMinutes: Int64 {
        if case .run(isLong: _, minutes: let minutes) = activity { return minutes }
        return 0
    }

    public var workoutID: UUID? {
        if case .gym(workoutID: let id) = activity { return id }
        return nil
    }
}

/// A week's target for gym work, in repetitions in reserve.
public struct BlockEffort: Hashable, Sendable {
    public static let range: ClosedRange<Int64> = 0...6

    public var low: Int64
    public var high: Int64

    public init(_ low: Int64, _ high: Int64) {
        self.low = low
        self.high = high
    }
}

/// Every day of a block.
public struct BlockPlan: Equatable, Sendable {
    public static let weekRange: ClosedRange<Int> = 4...6
    /// The longest gym time of a day, in minutes.
    public static let gymLimitRange: ClosedRange<Int64> = 30...75
    static let maximumGoalLength = 200

    public var name: String
    /// In the owner's words. Nil when there is none.
    public var goal: String?
    /// A Monday.
    public let startDay: TrainingDay
    public let weekCount: Int
    /// Seven, Monday first.
    public var gymLimits: [Int64]
    /// One per week.
    public var efforts: [BlockEffort]
    /// One list per day from `startDay`, each in the order of the day.
    public var days: [[BlockSession]]

    public init(
        name: String, goal: String? = nil, startDay: TrainingDay, weekCount: Int, gymLimits: [Int64],
        efforts: [BlockEffort], days: [[BlockSession]]
    ) {
        self.name = name
        self.goal = goal
        self.startDay = startDay
        self.weekCount = weekCount
        self.gymLimits = gymLimits
        self.efforts = efforts
        self.days = days
    }

    /// The first day after the block.
    public var endDay: TrainingDay { startDay.adding(7 * weekCount) }

    /// The name and goal as they would be stored, or the short reason they cannot be.
    func checkedWords() throws -> (name: String, goal: String?) {
        let words = (goal ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.unicodeScalars.count <= Self.maximumGoalLength else { throw StoreError.invalid("Use a shorter goal.") }
        return (name: try PlanInput.name(name), goal: words.isEmpty ? nil : words)
    }
}

/// A workout that is not in the library yet. It gets there when the block is approved, and only if a
/// session uses it.
public struct BlockNewWorkout: Equatable, Sendable {
    /// From a template. Its exercise IDs are the ones approval stores.
    public let details: WorkoutDetails
    /// Those of its exercises that approval adds to the library: the others are already there.
    public let newExercises: [String]
    /// Sets left out to fit the day's limit.
    public let droppedSets: Int64

    public init(details: WorkoutDetails, newExercises: [String], droppedSets: Int64) {
        self.details = details
        self.newExercises = newExercises
        self.droppedSets = droppedSets
    }
}

/// One of the owner's workouts that the draft left out, because the day has no time for it.
public struct BlockTooLong: Equatable, Sendable {
    public let workoutID: UUID
    /// 0 is Monday.
    public let weekday: Int
}

/// A block or a change to one, before approval. A value only: nothing of it is stored.
public struct BlockDraft: Equatable, Sendable {
    public let blockID: UUID
    /// Made once per draft, so a repeated approval is the same one (B1).
    public let versionID: UUID
    /// The number of the version it was made from; 0 for a new block (B5).
    public let basedOn: Int64
    /// The first day it counts for. A new block's is its start.
    public var effectiveDay: TrainingDay
    public var plan: BlockPlan
    public var newWorkouts: [BlockNewWorkout]
    /// To say on the review screen.
    public let tooLong: [BlockTooLong]

    public init(
        blockID: UUID, versionID: UUID, basedOn: Int64, effectiveDay: TrainingDay, plan: BlockPlan,
        newWorkouts: [BlockNewWorkout] = [], tooLong: [BlockTooLong] = []
    ) {
        self.blockID = blockID
        self.versionID = versionID
        self.basedOn = basedOn
        self.effectiveDay = effectiveDay
        self.plan = plan
        self.newWorkouts = newWorkouts
        self.tooLong = tooLong
    }
}

/// An approved version. It never changes (B2), and says nothing about the days before `effectiveDay`.
public struct BlockVersion: Equatable, Sendable {
    public let id: UUID
    /// 1, then one more per approved change.
    public let number: Int64
    public let effectiveDay: TrainingDay
    public let name: String
    public let goal: String?
    /// Seven, Monday first.
    public let gymLimits: [Int64]
    /// From the week of `effectiveDay` to the last week.
    public let efforts: [BlockEffort]
    /// From `effectiveDay` to the block's last day.
    public let days: [[BlockSession]]
    public let approvedAtMs: Int64
}

/// A gym effort and the first day of the week it counts for.
public struct BlockEffortFrom: Equatable, Sendable {
    public let day: TrainingDay
    public let effort: BlockEffort
}

public struct BlockEnd: Equatable, Sendable {
    /// The last day that still counts.
    public let lastDay: TrainingDay
    public let endedAtMs: Int64
}

public struct TrainingBlock: Equatable, Sendable {
    public let id: UUID
    public let startDay: TrainingDay
    public let weekCount: Int
    /// In order; never empty.
    public let versions: [BlockVersion]
    /// The owner ended it early.
    public let end: BlockEnd?

    /// The first day after its planned weeks.
    public var endDay: TrainingDay { startDay.adding(7 * weekCount) }

    /// The last day that counts: its planned end, or the day it was ended.
    public var lastDay: TrainingDay { end?.lastDay ?? endDay.adding(-1) }

    /// Approved, not ended, and not over. It may still have to begin.
    public func isActive(on today: TrainingDay) -> Bool { end == nil && today < endDay }

    /// The version a day has: the newest one that counts for it (B6). Before the start, the first one.
    public func version(on day: TrainingDay) -> BlockVersion {
        versions.last { version -> Bool in version.effectiveDay <= day } ?? versions[0]
    }

    /// What was planned for a day, by the version it has. Empty outside the block.
    func sessions(on day: TrainingDay) -> [BlockSession] {
        let version = self.version(on: day)
        let index = day.days(since: version.effectiveDay)
        return version.days.indices.contains(index) ? version.days[index] : []
    }

    /// The gym effort of a week, counted from 0. More than one when a change within the week set another.
    public func efforts(week: Int) -> [BlockEffortFrom] {
        var found: [BlockEffortFrom] = []
        for day in (0..<7).map({ offset -> TrainingDay in startDay.adding(7 * week + offset) }) {
            let version = self.version(on: day)
            let effort = version.efforts[week - version.effectiveDay.days(since: startDay) / 7]
            if found.last?.effort != effort { found.append(BlockEffortFrom(day: day, effort: effort)) }
        }
        return found
    }

    /// The first day after `day` that has another version.
    public func nextChange(after day: TrainingDay) -> TrainingDay? {
        let from = max(day, startDay)
        let current = version(on: from).id
        return (0..<max(0, endDay.days(since: from))).map { offset -> TrainingDay in from.adding(offset) }
            .first { later -> Bool in version(on: later).id != current }
    }

    /// Every day with the version it has. Its name, goal, gym limits and efforts are the newest version's: what
    /// a change starts from.
    public var plan: BlockPlan {
        var days = [[BlockSession]](repeating: [], count: 7 * weekCount)
        var efforts = [BlockEffort](repeating: BlockEffort(0, 0), count: weekCount)
        for version in versions {
            let first = version.effectiveDay.days(since: startDay)
            days.replaceSubrange(first..., with: version.days)
            efforts.replaceSubrange((first / 7)..., with: version.efforts)
        }
        let newest = versions[versions.count - 1]
        return BlockPlan(
            name: newest.name, goal: newest.goal, startDay: startDay, weekCount: weekCount, gymLimits: newest.gymLimits,
            efforts: efforts, days: days)
    }
}

/// Why a draft, an edit or an approval was refused. The first five are the hard limits (B4).
public enum BlockProblem: Error, Hashable, Sendable {
    /// Weeks count from 1.
    case noFreeDay(week: Int)
    case tooManySessions(TrainingDay)
    case longRunAfterLongRun(TrainingDay)
    case gymTooLong(TrainingDay, minutes: Int64, limit: Int64)
    case tooMuchRunning(week: Int, minutes: Int64, ceiling: Int64)

    case noSessions
    case unknownWorkout(TrainingDay)
    case outOfRange
    /// Running days without a weekly time to start from.
    case runMinutesNeeded
    case notFromToday
    /// Days before the first day of a change differ from the approved ones.
    case changesEarlierDays
    case anotherBlockIsActive
    case overlapsEndedBlock
    /// F5-02: what a suggestion was made from is no longer so (A2).
    case factsChanged
}
