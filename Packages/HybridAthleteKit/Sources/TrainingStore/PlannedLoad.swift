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

public enum PlannedLoad {
    /// The method and its version. A changed calculation gets a new one.
    public static let method = "load.planned.v1"

    /// Per library workout, the minutes Today shows for it ("About 45 min"): `GymEstimate`, as the block's rows do.
    public static func gymMinutes(_ library: PlanLibrary?) -> [UUID: Int64] {
        var minutes: [UUID: Int64] = [:]
        for workout in library?.workouts ?? [] { minutes[workout.id] = GymEstimate.minutes(workout.details.lines) }
        return minutes
    }

    /// `plannedLoad(session)`: planned minutes × planned effort. BJJ counts as two parts, class and sparring, each with
    /// its own effort. A workout that is not in the library has no minutes, as its row shows "About 0 min".
    public static func session(_ session: BlockSession, efforts: TypicalEffort, gymMinutes: [UUID: Int64]) -> Int64 {
        switch session.activity {
        case .gym(workoutID: let id):
            return (gymMinutes[id] ?? 0) * efforts.gym
        case .run(isLong: let isLong, minutes: let minutes):
            return minutes * (isLong ? efforts.longRun : efforts.easyRun)
        case .bjj(classMinutes: let inClass, sparringMinutes: let sparring):
            return inClass * efforts.bjjClass + sparring * efforts.bjjSparring
        }
    }

    /// Whether `day` is in the block's lighter week (G6), the week the block review marks as lighter.
    public static func isLighter(_ day: TrainingDay, in block: TrainingBlock) -> Bool {
        day.monday.days(since: block.startDay.monday) / 7 == BlockRules.lighterWeek
    }

    /// The planned load of each session of `day`, in the order of the day, optional ones too: what Today's card says
    /// a session adds. Empty outside the block.
    public static func day(
        _ day: TrainingDay, block: TrainingBlock, efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> [Int64] {
        planned(on: day, block: block, efforts: efforts, gymMinutes: gymMinutes).map { item -> Int64 in item.load }
    }

    /// `plannedLoad(week)`: the sum over the core sessions of the week, Monday to Sunday, that holds `day`. A session
    /// counts on the day the block has it now, so a moved one counts on its new day, and a missed one stays in its
    /// week. Nil when no day of that week is in the block: outside a block there is no planned load, never 0.
    public static func plannedLoad(
        week day: TrainingDay, block: TrainingBlock?, efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> SportLoads? {
        sum(week: day, through: nil, block: block, efforts: efforts, gymMinutes: gymMinutes)
    }

    /// `planByToday(week, today)`: the same over the days of the week up to and including `today`, today in full.
    public static func planByToday(
        week day: TrainingDay, today: TrainingDay, block: TrainingBlock?, efforts: TypicalEffort,
        gymMinutes: [UUID: Int64]
    ) -> SportLoads? {
        sum(week: day, through: today, block: block, efforts: efforts, gymMinutes: gymMinutes)
    }

    /// The plan of the week that holds `nowMs` on the wall calendar of `calendar`. Nil without a block, and when
    /// today is not in it.
    public static func week(
        _ block: TrainingBlock?, nowMs: Int64, calendar: Calendar, efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> PlannedWeek? {
        let today = TrainingDay(nowMs, timeZone: calendar.timeZone)
        guard let block, today <= block.lastDay,
              let planned = plannedLoad(week: today, block: block, efforts: efforts, gymMinutes: gymMinutes),
              let byToday = planByToday(week: today, today: today, block: block, efforts: efforts, gymMinutes: gymMinutes)
        else { return nil }
        return PlannedWeek(
            monday: today.monday, today: today, isLighter: isLighter(today, in: block), planned: planned,
            byToday: byToday)
    }

    private static func planned(
        on day: TrainingDay, block: TrainingBlock, efforts: TypicalEffort, gymMinutes: [UUID: Int64]
    ) -> [(session: BlockSession, load: Int64)] {
        // The days after an early end are not the block's.
        guard day >= block.startDay, day <= block.lastDay else { return [] }
        let week = isLighter(day, in: block) ? efforts.lighter : efforts
        return block.sessions(on: day).map { session -> (session: BlockSession, load: Int64) in
            (session: session, load: self.session(session, efforts: week, gymMinutes: gymMinutes))
        }
    }

    private static func sum(
        week day: TrainingDay, through last: TrainingDay?, block: TrainingBlock?, efforts: TypicalEffort,
        gymMinutes: [UUID: Int64]
    ) -> SportLoads? {
        guard let block else { return nil }
        let monday = day.monday
        guard monday.adding(6) >= block.startDay, monday <= block.lastDay else { return nil }
        var loads = SportLoads()
        for offset in 0..<7 {
            let current = monday.adding(offset)
            if let last, current > last { break }
            // Optional sessions are left out: leaving one out is no miss.
            for item in planned(on: current, block: block, efforts: efforts, gymMinutes: gymMinutes)
            where item.session.isCore {
                loads[item.session.activity.sport] += item.load
            }
        }
        return loads
    }
}
