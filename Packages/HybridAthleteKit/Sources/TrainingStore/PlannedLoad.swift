import Foundation

// UI2-1, decision D-V2-01: planned load (`load.planned.v1`), what the week ring holds done load against
// (`docs/design/screens-v2.md` section 5). A pure function of the block, the day, the calendar and the typical
// efforts: worked out again each time and never stored. It is the plan's size in the units of `SessionLoad`, an
// estimate from typical efforts: not a target, not a prescription, and no measure of strain.

/// The effort a session of each kind usually takes, 1 to 10 (D-V2-01 option 1). Nothing stores them yet: their
/// editor and storage come with UI2-5, so until then they are this one value with the defaults, passed in.
public struct TypicalEffort: Equatable, Sendable {
    public static let range: ClosedRange<Int64> = 1...10
    public static let defaults = TypicalEffort()

    public var gym: Int64
    public var easyRun: Int64
    public var longRun: Int64
    public var bjjClass: Int64
    public var bjjSparring: Int64

    public init(gym: Int64 = 6, easyRun: Int64 = 3, longRun: Int64 = 4, bjjClass: Int64 = 4, bjjSparring: Int64 = 7) {
        self.gym = gym
        self.easyRun = easyRun
        self.longRun = longRun
        self.bjjClass = bjjClass
        self.bjjSparring = bjjSparring
    }

    /// In the block's lighter week each one is one lower, never below 1.
    public var lighter: TypicalEffort {
        TypicalEffort(
            gym: Self.lower(gym), easyRun: Self.lower(easyRun), longRun: Self.lower(longRun),
            bjjClass: Self.lower(bjjClass), bjjSparring: Self.lower(bjjSparring))
    }

    private static func lower(_ effort: Int64) -> Int64 { max(range.lowerBound, effort - 1) }
}

/// A load for each sport, in arbitrary units.
public struct SportLoads: Equatable, Sendable {
    public var gym: Int64
    public var running: Int64
    public var bjj: Int64

    public init(gym: Int64 = 0, running: Int64 = 0, bjj: Int64 = 0) {
        self.gym = gym
        self.running = running
        self.bjj = bjj
    }

    public subscript(_ sport: Sport) -> Int64 {
        get {
            switch sport {
            case .gym: return gym
            case .running: return running
            case .bjj: return bjj
            }
        }
        set {
            switch sport {
            case .gym: gym = newValue
            case .running: running = newValue
            case .bjj: bjj = newValue
            }
        }
    }

    public var total: Int64 { gym + running + bjj }
}

/// The plan of the week that holds today.
public struct PlannedWeek: Equatable, Sendable {
    /// The Monday of the week.
    public let monday: TrainingDay
    public let today: TrainingDay
    /// The block's lighter week (G6): the typical efforts were one lower.
    public let isLighter: Bool
    /// `plannedLoad(week)`: the core sessions of the whole week.
    public let planned: SportLoads
    /// `planByToday(week, today)`: the core sessions of the days up to and including today.
    public let byToday: SportLoads

    public var method: String { PlannedLoad.method }
}

/// A part of a session's planned load: its minutes at a typical effort. A BJJ session has two, class and sparring.
public struct PlannedPart: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case gym, easyRun, longRun, bjjClass, bjjSparring
    }

    public let kind: Kind
    public let minutes: Int64
    public let effort: Int64

    public var load: Int64 { minutes * effort }
}

public enum PlannedLoad {
    /// The method and its version. A changed calculation gets a new one.
    public static let method = "load.planned.v1"

    /// Per library workout, the minutes Today shows for it ("About 45 min"): `GymEstimate`, as the block's rows do.
    /// Nil when the library could not be read: then no gym session has known minutes, and there is no plan to show.
    public static func gymMinutes(_ library: PlanLibrary?) -> [UUID: Int64]? {
        guard let library else { return nil }
        var minutes: [UUID: Int64] = [:]
        for workout in library.workouts { minutes[workout.id] = GymEstimate.minutes(workout.details.lines) }
        return minutes
    }

    /// The parts of `plannedLoad(session)`, each its planned minutes at its typical effort. A workout that is not in
    /// the library has no minutes, as its row shows "About 0 min".
    public static func parts(_ session: BlockSession, efforts: TypicalEffort, gymMinutes: [UUID: Int64]) -> [PlannedPart] {
        switch session.activity {
        case .gym(workoutID: let id):
            return [PlannedPart(kind: .gym, minutes: gymMinutes[id] ?? 0, effort: efforts.gym)]
        case .run(isLong: let isLong, minutes: let minutes):
            return [PlannedPart(
                kind: isLong ? .longRun : .easyRun, minutes: minutes,
                effort: isLong ? efforts.longRun : efforts.easyRun)]
        case .bjj(classMinutes: let inClass, sparringMinutes: let sparring):
            return [
                PlannedPart(kind: .bjjClass, minutes: inClass, effort: efforts.bjjClass),
                PlannedPart(kind: .bjjSparring, minutes: sparring, effort: efforts.bjjSparring),
            ]
        }
    }

    /// `plannedLoad(session)`: planned minutes × typical effort. BJJ counts as two parts, class and sparring, each with
    /// its own effort.
    public static func session(_ session: BlockSession, efforts: TypicalEffort, gymMinutes: [UUID: Int64]) -> Int64 {
        parts(session, efforts: efforts, gymMinutes: gymMinutes).reduce(0) { sum, part -> Int64 in sum + part.load }
    }

    /// Whether `day` is in the block's lighter week (G6), the week the block review marks as lighter.
    public static func isLighter(_ day: TrainingDay, in block: TrainingBlock) -> Bool {
        day.monday.days(since: block.startDay.monday) / 7 == BlockRules.lighterWeek
    }

    /// The parts of each session of `day`, in the order of the day and of `PhoneBlock.today`, optional ones too: what
    /// Today's card says a session adds. Empty outside the block.
    public static func dayParts(
        _ day: TrainingDay, block: TrainingBlock, efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> [[PlannedPart]] {
        guard day >= block.startDay, day <= block.lastDay else { return [] }
        let week = typical(on: day, in: block, efforts)
        return block.sessions(on: day).map { session -> [PlannedPart] in
            parts(session, efforts: week, gymMinutes: gymMinutes)
        }
    }

    /// The planned load of each session of `day`, as `dayParts`.
    public static func day(
        _ day: TrainingDay, block: TrainingBlock, efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> [Int64] {
        dayParts(day, block: block, efforts: efforts, gymMinutes: gymMinutes).map { parts -> Int64 in
            parts.reduce(0) { sum, part -> Int64 in sum + part.load }
        }
    }

    /// `plannedLoad(week)`: the sum over the core sessions of the week, Monday to Sunday, that holds `day`. A session
    /// counts on the day the block has it now, so a moved one counts on its new day. A missed session stays in its
    /// week, except one that an approved suggestion planned again (`moves`, F5-02): that is one commitment, and it
    /// counts once, on its new day. Nil when no day of that week is in the block: outside a block there is no planned
    /// load, never 0.
    public static func plannedLoad(
        week day: TrainingDay, block: TrainingBlock?, moves: [BlockMove], efforts: TypicalEffort,
        gymMinutes: [UUID: Int64]
    ) -> SportLoads? {
        sum(week: day, through: nil, block: block, moves: moves, efforts: efforts, gymMinutes: gymMinutes)
    }

    /// `planByToday(week, today)`: the same over the days of today's week up to and including `today`, today in full.
    /// Nil whenever `week` is: before the block's first day, after its last, and once it was ended, as the read of the
    /// active block.
    public static func planByToday(
        _ today: TrainingDay, block: TrainingBlock?, moves: [BlockMove], efforts: TypicalEffort,
        gymMinutes: [UUID: Int64]
    ) -> SportLoads? {
        guard let block, today >= block.startDay, block.isActive(on: today) else { return nil }
        return sum(week: today, through: today, block: block, moves: moves, efforts: efforts, gymMinutes: gymMinutes)
    }

    /// The plan of the week that holds `nowMs` on the wall calendar of `calendar`. Nil without a block, when today is
    /// not one of its days, and once it was ended.
    public static func week(
        _ block: TrainingBlock?, moves: [BlockMove], nowMs: Int64, calendar: Calendar, efforts: TypicalEffort,
        gymMinutes: [UUID: Int64]
    ) -> PlannedWeek? {
        let today = TrainingDay(nowMs, timeZone: calendar.timeZone)
        guard let block,
              let byToday = planByToday(today, block: block, moves: moves, efforts: efforts, gymMinutes: gymMinutes),
              let planned = plannedLoad(week: today, block: block, moves: moves, efforts: efforts, gymMinutes: gymMinutes)
        else { return nil }
        return PlannedWeek(
            monday: today.monday, today: today, isLighter: isLighter(today, in: block), planned: planned,
            byToday: byToday)
    }

    private static func typical(on day: TrainingDay, in block: TrainingBlock, _ efforts: TypicalEffort) -> TypicalEffort {
        isLighter(day, in: block) ? efforts.lighter : efforts
    }

    /// The places of the missed sessions that an approved suggestion planned again. Each is one commitment with its
    /// new session, which stands for it (`TrainingBlock.plannedAgain`).
    private static func replaced(_ block: TrainingBlock, _ moves: [BlockMove]) -> Set<BlockPlace> {
        let count = max(0, block.lastDay.days(since: block.startDay) + 1)
        let days = (0..<count).map { offset -> [BlockSession] in block.sessions(on: block.startDay.adding(offset)) }
        return Set(block.plannedAgain(moves, in: days).keys)
    }

    private static func sum(
        week day: TrainingDay, through last: TrainingDay?, block: TrainingBlock?, moves: [BlockMove],
        efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> SportLoads? {
        guard let block else { return nil }
        let monday = day.monday
        guard monday.adding(6) >= block.startDay, monday <= block.lastDay else { return nil }
        let again = replaced(block, moves)
        var loads = SportLoads()
        for offset in 0..<7 {
            let current = monday.adding(offset)
            if let last, current > last { break }
            // The days after an early end are not the block's.
            guard current >= block.startDay, current <= block.lastDay else { continue }
            let week = typical(on: current, in: block, efforts)
            let number = current.days(since: block.startDay)
            for (index, session) in block.sessions(on: current).enumerated()
            where session.isCore && !again.contains(BlockPlace(day: number, index: index)) {
                // Optional sessions are left out: leaving one out is no miss.
                loads[session.activity.sport] += self.session(session, efforts: week, gymMinutes: gymMinutes)
            }
        }
        return loads
    }
}
