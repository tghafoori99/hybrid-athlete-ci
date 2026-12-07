import Foundation

// F5-01: the rules that draft a training block, and the hard limits no version may break. Pure: the same
// input always gives the same draft (B3). Every rule has an ID and one sentence of reason.
//
// These are conservative programming choices, not proven optima. No study says that this mix of gym,
// running and BJJ is the best one, and none of these numbers predicts or prevents an injury. They follow
// `docs/research-handover.md` 5.4 to 5.6. The owner can edit everything except the hard limits (L1 to L5).

public enum BlockRule: String, CaseIterable, Sendable {
    case gymSessions = "G1"
    case gymDays = "G2"
    case gymOrder = "G3"
    case gymTime = "G4"
    case gymEffort = "G5"
    case lighterWeek = "G6"
    case runStart = "R1"
    case runGrowth = "R2"
    case longRun = "R3"
    case easyRuns = "R4"
    case dayOrder = "D1"
    case freeDay = "L1"
    case twoADay = "L2"
    case longRunsApart = "L3"
    case gymLimit = "L4"
    case runCeiling = "L5"

    /// L1 to L5. The others are only how a draft begins.
    public var isHardLimit: Bool { rawValue.hasPrefix("L") }

    public var reason: String {
        switch self {
        case .gymSessions: return "Two full-body gym days and at most one optional day leave room for running and BJJ."
        case .gymDays: return "Core gym days lie as far apart as your days allow, so each starts fresher."
        case .gymOrder: return "Compound lifts come first, while you are fresh."
        case .gymTime: return "When time is short a template loses its last sets, never the rest between sets."
        case .gymEffort: return "Early weeks stop further from failure, so you can find your weights."
        case .lighterWeek: return "Week 4 is lighter, to take stock before going on."
        case .runStart: return "Week 1 is what you ran lately, at most 90 minutes."
        case .runGrowth: return "Running grows in small steps and eases off in week 4."
        case .longRun: return "The long run is about half of the week's running, and no more."
        case .easyRuns: return "Every run is easy, because comfortable running comes first. Walk breaks are fine."
        case .dayOrder: return "On a shared day the run comes first and BJJ last; change it as you like."
        case .freeDay: return "One day a week without training leaves time to recover."
        case .twoADay: return "More than two sessions a day is hard to keep up."
        case .longRunsApart: return "Legs get a day between long runs."
        case .gymLimit: return "A gym day that does not fit your time gets cut short or skipped."
        case .runCeiling: return "A ceiling on weekly running keeps the steps small."
        }
    }
}

/// How long a gym workout takes: general warm-up, warm-up sets, working sets, the workout's own rests,
/// changes of equipment and some slack. A scheduling estimate, shown as one; a busy gym takes longer.
///
/// The block and the watch's time limit share `work`. Only the block adds the warm-up allowance: the general
/// warm-up, and the rest of the least time for warm-up sets. So an untouched workout never takes longer on
/// the watch than in the block.
public enum GymEstimate {
    static let generalWarmupSeconds: Int64 = 300
    /// The least time for warm-up sets; more than four of them take longer.
    static let warmupSetsSeconds: Int64 = 300
    /// With its short rest, whatever the watch's setting for that is.
    static let secondsPerWarmupSet: Int64 = 75
    static let secondsPerSet: Int64 = 35
    static let secondsPerChange: Int64 = 60
    static let slackSeconds: Int64 = 180

    /// For the screen: whole minutes, rounded up, so one that shows 45 fits in 45.
    public static func minutes(_ lines: [WorkoutLine]) -> Int64 { minutes(seconds: seconds(lines)) }

    static func minutes(seconds: Int64) -> Int64 { (seconds + 59) / 60 }

    /// What the limits compare. 0 for a workout without exercises.
    public static func seconds(_ lines: [WorkoutLine]) -> Int64 {
        guard !lines.isEmpty else { return 0 }
        var warmups: Int64 = 0
        for line in lines { warmups += line.warmupSets }
        let allowance = generalWarmupSeconds + max(0, warmupSetsSeconds - warmups * secondsPerWarmupSet)
        let parts = lines.map { line -> Part in
            Part(warmupSets: line.warmupSets, workingSets: line.workingSets, restSeconds: line.restSeconds)
        }
        return allowance + work(parts, changes: Int64(lines.count - 1))
    }

    /// The sets of one exercise that are to be done.
    public struct Part: Equatable, Sendable {
        public let warmupSets: Int64
        public let workingSets: Int64
        public let restSeconds: Int64

        public init(warmupSets: Int64, workingSets: Int64, restSeconds: Int64) {
            self.warmupSets = warmupSets
            self.workingSets = workingSets
            self.restSeconds = restSeconds
        }
    }

    /// Sets, rests, `changes` of exercise and slack, in the order of `parts`. 0 without any.
    public static func work(_ parts: [Part], changes: Int64) -> Int64 {
        guard let last = parts.last else { return 0 }
        var seconds = changes * secondsPerChange + slackSeconds
        for part in parts {
            seconds += part.warmupSets * secondsPerWarmupSet
            seconds += part.workingSets * (secondsPerSet + part.restSeconds)
        }
        // After the last set of the workout there is no rest.
        return last.workingSets > 0 ? seconds - last.restSeconds : seconds
    }
}

/// What the owner is asked before a draft. No default is about a person: no day is chosen.
public struct BlockSetup: Equatable, Sendable {
    public var name = ""
    public var goal = ""
    /// A Monday.
    public var startDay: TrainingDay
    public var weekCount = 6
    /// Weekdays, 0 is Monday.
    public var gymDays: Set<Int> = []
    public var coreGymSessions = 2
    /// Seven, Monday first.
    public var gymLimits = [Int64](repeating: 60, count: 7)
    /// Use the full-body workouts of the library. Otherwise, or when there is none, the templates.
    public var usesOwnWorkouts = true
    public var runDays: Set<Int> = []
    /// Nil, or no running day: the last running day of the week.
    public var longRunDay: Int?
    /// The running of week 1. Nil until it is known or given.
    public var weeklyRunMinutes: Int64?
    public var bjjDays: Set<Int> = []
    public var classMinutes: Int64 = 60
    public var sparringMinutes: Int64 = 0

    public init(startDay: TrainingDay) {
        self.startDay = startDay
    }
}

public enum BlockRules {
    // MARK: The tables

    /// The most running per week, in minutes; also the shape of the progression (R2, L5).
    public static let runCeilings: [Int64] = [90, 100, 110, 90, 110, 120]
    /// Repetitions in reserve per week (G5, G6).
    static let efforts: [BlockEffort] = [
        BlockEffort(3, 3), BlockEffort(2, 3), BlockEffort(2, 2), BlockEffort(3, 4), BlockEffort(2, 3), BlockEffort(1, 3),
    ]
    /// Counted from 0: week 4 (G6).
    static let lighterWeek = 3
    static let shortestRun: Int64 = 10
    static let sessionsPerDay = 2
    /// The running a new block can start from.
    public static let runStartRange: ClosedRange<Int64> = 10...90

    // MARK: R1. Where running starts

    /// The average of the last four whole weeks, at most 90 and rounded down to 5. Nil when the owner has to
    /// say it: runs are not connected, the runs do not reach back four weeks, fewer than three of these weeks
    /// have a run, a run's time is not known, or there was hardly any running.
    public static func recentRunMinutes(
        _ ledger: RunLedger, isConnected: Bool, today: TrainingDay, timeZone: TimeZone
    ) -> Int64? {
        guard isConnected else { return nil }
        let thisWeek = today.monday
        let first = thisWeek.adding(-28)
        var totalMs: Int64 = 0
        var reachesBack = false
        var weeks = Set<TrainingDay>()
        for run in ledger.countedRuns {
            let day = TrainingDay(run.startedAtMs, timeZone: timeZone)
            if day < first.adding(7) { reachesBack = true }
            guard day >= first, day < thisWeek else { continue }
            guard let durationMs = run.durationMs else { return nil }
            totalMs += durationMs
            weeks.insert(day.monday)
        }
        guard reachesBack, weeks.count >= 3 else { return nil }
        let start = min(totalMs / 4 / 60_000, runStartRange.upperBound) / 5 * 5
        return start >= runStartRange.lowerBound ? start : nil
    }

    // MARK: R2 and R3. A week's runs

    /// The long run and the short ones, shortest first, for `days` running days. `week` counts from 0.
    /// The long run is half of the week, the short ones share the rest, and none is under 10 minutes, so
    /// little running makes fewer runs. One single run stays within the table's long run.
    static func runs(start: Int64, week: Int, days: Int) -> (long: Int64, short: [Int64]) {
        let total = start * runCeilings[week] / runCeilings[0] / 5 * 5
        let long = (total / 2 + 4) / 5 * 5
        let rest = total - long
        let count = min(Int64(days - 1), rest / shortestRun)
        guard count > 0 else { return (long: min(total, runCeilings[week] / 2), short: []) }
        let each = rest / count / 5 * 5
        let longer = (rest - each * count) / 5
        return (long: long, short: (0..<count).map { index -> Int64 in index >= count - longer ? each + 5 : each })
    }

    // MARK: G1 to G4. Gym workouts

    /// The library's workouts that train legs, back, and chest or shoulders, in the owner's order.
    public static func fullBodyWorkouts(_ library: PlanLibrary) -> [WorkoutDetails] {
        library.workouts.filter { workout -> Bool in
            guard !workout.isArchived else { return false }
            let areas = Set(workout.details.lines.compactMap { line -> BodyArea? in
                library.exercise(line.exerciseID)?.details.bodyArea
            })
            return areas.contains(.legs) && areas.contains(.back) && (areas.contains(.chest) || areas.contains(.shoulders))
        }.map { workout -> WorkoutDetails in workout.details }
    }

    /// A template's lines on the library's exercises: the owner's own with the same name and equipment where
    /// there is one, otherwise the template's own exercise; `new` are those the library does not have yet.
    /// Decided here, once: the review shows these and approval stores these.
    static func placed(_ lines: [WorkoutLine], in library: PlanLibrary) -> (lines: [WorkoutLine], new: [String]) {
        var placed: [WorkoutLine] = []
        var new: [String] = []
        for line in lines {
            guard let starter = BlockTemplate.exercise(line.exerciseID) else { continue }
            let twin = library.exercises.first { item -> Bool in
                !item.isArchived && item.details.id != starter.id && item.details.equipment == starter.equipment
                    && item.details.name.lowercased() == starter.name.lowercased()
            }
            let id = twin?.details.id ?? starter.id
            // Each exercise once per workout.
            guard !placed.contains(where: { item -> Bool in item.exerciseID == id }) else { continue }
            if library.exercise(id) == nil { new.append(id) }
            placed.append(WorkoutLine(
                exerciseID: id, warmupSets: line.warmupSets, workingSets: line.workingSets,
                repTargetLow: line.repTargetLow, repTargetHigh: line.repTargetHigh, restSeconds: line.restSeconds))
        }
        return (lines: placed, new: new)
    }

    /// G4: a template without its last sets, as far as needed to fit. Rests stay as they are. Templates have
    /// their compound lifts first, so these go last. The owner's workouts are never cut.
    static func fitted(_ lines: [WorkoutLine], limit: Int64) -> (lines: [WorkoutLine], dropped: Int64) {
        var left = lines
        var dropped: Int64 = 0
        while GymEstimate.seconds(left) > limit * 60, let last = left.last {
            if last.workingSets > 1 {
                left[left.count - 1].workingSets -= 1
            } else if left.count > 1 {
                left.removeLast()
            } else {
                break
            }
            dropped += 1
        }
        return (lines: left, dropped: dropped)
    }

    /// G2: `count` of the days, as far as possible from each other and from `others`, around the week.
    /// Between equal choices, the earliest days. A choice that with the `taken` days fills the whole week comes
    /// last, however well it is spread.
    static func spread(
        _ days: [Int], _ count: Int, awayFrom others: [Int] = [], taken: Set<Int> = []
    ) -> [Int] {
        guard count > 0, count <= days.count else { return [] }
        var best: [Int] = []
        var bestGap = -1
        func choose(_ first: Int, _ chosen: [Int]) {
            if chosen.count == count {
                let leavesFreeDay = taken.union(chosen).count < 7
                let gap = smallestGap((chosen + others).sorted()) + (leavesFreeDay ? 7 : 0)
                if gap > bestGap {
                    bestGap = gap
                    best = chosen
                }
                return
            }
            for index in first..<days.count { choose(index + 1, chosen + [days[index]]) }
        }
        choose(0, [])
        return best
    }

    private static func smallestGap(_ days: [Int]) -> Int {
        guard let first = days.first, let last = days.last else { return 7 }
        var gap = first + 7 - last
        for (one, next) in zip(days, days.dropFirst()) { gap = min(gap, next - one) }
        return gap
    }

    // MARK: The draft

    /// Drafts a block, or throws the `BlockProblem` that stands in the way. Stores nothing. The IDs are
    /// part of the input, and those of new workouts follow from them.
    public static func draft(
        _ setup: BlockSetup, library: PlanLibrary, blockID: UUID, versionID: UUID
    ) throws -> BlockDraft {
        guard BlockPlan.weekRange.contains(setup.weekCount), setup.gymLimits.count == 7 else {
            throw BlockProblem.outOfRange
        }
        let runDays = setup.runDays.sorted()
        let bjjDays = setup.bjjDays.sorted()
        var runStart: Int64 = 0
        if !runDays.isEmpty {
            guard let given = setup.weeklyRunMinutes, given >= runStartRange.lowerBound else {
                throw BlockProblem.runMinutesNeeded
            }
            runStart = min(given, runStartRange.upperBound) / 5 * 5
        }

        // G1 and G2. A day with a run and BJJ has no room left.
        let gymDays = setup.gymDays.sorted()
        let open = gymDays.filter { day -> Bool in !(setup.runDays.contains(day) && setup.bjjDays.contains(day)) }
        let coreCount = min(max(setup.coreGymSessions, 1), gymDays.count)
        if open.count < coreCount, let full = gymDays.first(where: { day -> Bool in !open.contains(day) }) {
            throw BlockProblem.tooManySessions(setup.startDay.adding(full))
        }
        let coreDays = spread(open, coreCount, taken: setup.runDays.union(setup.bjjDays))
        let used = setup.runDays.union(setup.bjjDays).union(coreDays)
        // The optional day never takes the last free one.
        let spare = open.filter { day -> Bool in !coreDays.contains(day) && used.union([day]).count < 7 }
        let optionalDay = spread(spare, 1, awayFrom: coreDays).first

        // G3 and G4.
        var book = WorkoutBook(library: library, versionID: versionID)
        let own = setup.usesOwnWorkouts ? fullBodyWorkouts(library) : []
        var workouts: [Int: UUID] = [:]
        for (index, day) in coreDays.enumerated() {
            workouts[day] = book.workout(
                own, index, template: index % 2 == 0 ? .gymA : .gymB, weekday: day, limit: setup.gymLimits[day])
        }
        if let optionalDay {
            workouts[optionalDay] = book.workout(
                own, coreDays.count, template: .gymC, weekday: optionalDay, limit: setup.gymLimits[optionalDay])
        }

        // R2 and R3.
        let longDay = setup.longRunDay.flatMap { day -> Int? in runDays.contains(day) ? day : nil } ?? runDays.last
        let shortDays = runDays.filter { day -> Bool in day != longDay }

        var days: [[BlockSession]] = []
        for week in 0..<setup.weekCount {
            var runMinutes: [Int: Int64] = [:]
            if let longDay {
                let split = runs(start: runStart, week: week, days: runDays.count)
                runMinutes[longDay] = split.long
                for (day, minutes) in zip(spread(shortDays, split.short.count, awayFrom: [longDay]), split.short) {
                    runMinutes[day] = minutes
                }
            }
            for day in 0..<7 {
                // D1.
                var sessions: [BlockSession] = []
                if let minutes = runMinutes[day] {
                    sessions.append(BlockSession(.run(isLong: day == longDay, minutes: minutes)))
                }
                if let workoutID = workouts[day], !(day == optionalDay && week == lighterWeek) {
                    sessions.append(BlockSession(.gym(workoutID: workoutID), isCore: day != optionalDay))
                }
                if bjjDays.contains(day) {
                    sessions.append(BlockSession(.bjj(
                        classMinutes: setup.classMinutes, sparringMinutes: setup.sparringMinutes)))
                }
                days.append(sessions)
            }
        }
        let name = setup.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = setup.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan = BlockPlan(
            name: name.isEmpty ? "Training block" : name, goal: goal.isEmpty ? nil : goal, startDay: setup.startDay,
            weekCount: setup.weekCount, gymLimits: setup.gymLimits, efforts: Array(efforts.prefix(setup.weekCount)),
            days: days)
        let draft = BlockDraft(
            blockID: blockID, versionID: versionID, basedOn: 0, effectiveDay: setup.startDay, plan: plan,
            newWorkouts: book.added, tooLong: book.tooLong)
        if let problem = problems(plan, from: setup.startDay, seconds: draft.gymSeconds(library)).first { throw problem }
        return draft
    }

    // MARK: L1 to L5. The hard limits

    /// Everything that keeps `plan` from being approved, in a fixed order; empty when nothing does. Gym time
    /// is checked from `first` on: earlier days keep their approved version, whatever the library says now.
    /// `seconds` gives the estimate of a workout, or nil when there is no such workout.
    public static func problems(
        _ plan: BlockPlan, from first: TrainingDay, seconds: (UUID) -> Int64?
    ) -> [BlockProblem] {
        guard plan.startDay.weekday == 0, BlockPlan.weekRange.contains(plan.weekCount),
              plan.days.count == 7 * plan.weekCount, plan.efforts.count == plan.weekCount, plan.gymLimits.count == 7,
              plan.gymLimits.allSatisfy({ limit -> Bool in BlockPlan.gymLimitRange.contains(limit) }),
              plan.efforts.allSatisfy({ effort -> Bool in
                  effort.low <= effort.high && BlockEffort.range.contains(effort.low)
                      && BlockEffort.range.contains(effort.high)
              }),
              plan.days.allSatisfy({ sessions -> Bool in sessions.allSatisfy(isInRange) })
        else { return [.outOfRange] }

        var found: [BlockProblem] = []
        var hasSession = false
        for week in 0..<plan.weekCount {
            let days = plan.days[(7 * week)..<(7 * week + 7)]
            if days.allSatisfy({ sessions -> Bool in !sessions.isEmpty }) { found.append(.noFreeDay(week: week + 1)) }
            var running: Int64 = 0
            for (index, sessions) in zip(days.indices, days) {
                let day = plan.startDay.adding(index)
                if sessions.count > sessionsPerDay { found.append(.tooManySessions(day)) }
                for session in sessions { running += session.runMinutes }
                let longRuns = sessions.filter { session -> Bool in session.isLongRun }.count
                let afterLongRun = index > 0 && plan.days[index - 1].contains { session -> Bool in session.isLongRun }
                if longRuns > 1 || (longRuns == 1 && afterLongRun) { found.append(.longRunAfterLongRun(day)) }
                guard day >= first else { continue }
                if !sessions.isEmpty { hasSession = true }
                var gym: Int64 = 0
                for workoutID in sessions.compactMap({ session -> UUID? in session.workoutID }) {
                    if let estimate = seconds(workoutID) {
                        gym += estimate
                    } else {
                        found.append(.unknownWorkout(day))
                    }
                }
                let limit = plan.gymLimits[day.weekday]
                if gym > limit * 60 {
                    found.append(.gymTooLong(day, minutes: GymEstimate.minutes(seconds: gym), limit: limit))
                }
            }
            if running > runCeilings[week] {
                found.append(.tooMuchRunning(week: week + 1, minutes: running, ceiling: runCeilings[week]))
            }
        }
        if !hasSession { found.append(.noSessions) }
        return found
    }

    private static func isInRange(_ session: BlockSession) -> Bool {
        switch session.activity {
        case .gym: return true
        case .run(isLong: _, minutes: let minutes): return (1...runCeilings[5]).contains(minutes)
        case .bjj(classMinutes: let inClass, sparringMinutes: let sparring):
            let allowed = 0...BJJEntry.maximumMinutes
            guard allowed.contains(inClass), allowed.contains(sparring) else { return false }
            return (1...BJJEntry.maximumMinutes).contains(inClass + sparring)
        }
    }
}

extension BlockDraft {
    /// The estimate of every workout a session can name: the library's and this draft's new ones.
    public func gymSeconds(_ library: PlanLibrary) -> (UUID) -> Int64? {
        var seconds: [UUID: Int64] = [:]
        for workout in library.workouts { seconds[workout.id] = GymEstimate.seconds(workout.details.lines) }
        for workout in newWorkouts { seconds[workout.details.id] = GymEstimate.seconds(workout.details.lines) }
        let known = seconds
        return { id -> Int64? in known[id] }
    }
}

/// The workouts of one draft: the library's own when they fit the day, otherwise templates with IDs that
/// follow from the draft's, so the same input gives the same draft (B3).
private struct WorkoutBook {
    let library: PlanLibrary
    let versionID: UUID
    private(set) var added: [BlockNewWorkout] = []
    private(set) var tooLong: [BlockTooLong] = []

    init(library: PlanLibrary, versionID: UUID) {
        self.library = library
        self.versionID = versionID
    }

    mutating func workout(
        _ own: [WorkoutDetails], _ index: Int, template: BlockTemplate, weekday: Int, limit: Int64
    ) -> UUID {
        if !own.isEmpty {
            let base = own[index % own.count]
            if GymEstimate.seconds(base.lines) <= limit * 60 { return base.id }
            tooLong.append(BlockTooLong(workoutID: base.id, weekday: weekday))
        }
        let isLong = GymEstimate.seconds(template.long) <= limit * 60
        let placed = BlockRules.placed(isLong ? template.long : template.short, in: library)
        let fit = BlockRules.fitted(placed.lines, limit: limit)
        return add(template.rawValue, fit.lines, new: placed.new, dropped: fit.dropped)
    }

    private mutating func add(_ name: String, _ lines: [WorkoutLine], new: [String], dropped: Int64) -> UUID {
        if let same = added.first(where: { item -> Bool in item.details.lines == lines }) { return same.details.id }
        let taken = Set(
            (library.workouts.map { workout -> String in workout.details.name }
                + added.map { item -> String in item.details.name }).map { text -> String in text.lowercased() })
        var free = name
        var number = 2
        while taken.contains(free.lowercased()) {
            free = "\(name) \(number)"
            number += 1
        }
        var bytes = versionID.uuid
        bytes.15 ^= UInt8(truncatingIfNeeded: added.count + 1)
        let details = WorkoutDetails(id: UUID(uuid: bytes), name: free, lines: lines)
        let used = new.filter { id -> Bool in lines.contains { line -> Bool in line.exerciseID == id } }
        added.append(BlockNewWorkout(details: details, newExercises: used, droppedSets: dropped))
        return details.id
    }
}
