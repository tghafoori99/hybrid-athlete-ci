import Foundation

// F5-05: what a block came to. Worked out from the stored records on every read and never stored, so an edited,
// deleted, corrected or imported record changes it on the next read (R1). What is done, missed or extra comes
// from `BlockResults`; the best sets from `LiftHistory`; minutes, load and their coverage from `SportSession` and
// `TrainingWeek`; the runs that count from `RunLedger`. Nothing here says why a figure changed.

/// What was trained, for one block or for two that follow each other.
public struct BlockReviewFacts: Equatable, Sendable {
    /// As `BlockStoreRead.records`.
    let records: [BlockRecord]
    /// The finished ones, newest first.
    let workouts: [PhoneWorkoutRead]
    let runs: HealthRunsRead
    /// F5-02's rule: runs may still be missing, after a restore or a first connection.
    let awaitsRuns: Bool
    let efforts: SessionEfforts
    let bjj: [BJJSession]
    /// F5-02: what approved suggestions did, in the order of approval.
    let moves: [BlockMove]
    let eased: Set<UUID>
}

public enum ReviewMarkState: Equatable, Sendable {
    case done
    /// A core session of a day that is over.
    case missed
    /// Optional and not done: no miss.
    case leftOut
    /// Training the block did not ask for.
    case extra
    /// A planned run, and running is not known.
    case unknown
}

public struct ReviewMark: Equatable, Sendable {
    public let sport: Sport
    /// Never for extra training.
    public let isCore: Bool
    public let state: ReviewMarkState
}

/// One sport over the days counted.
public struct SportReview: Equatable, Sendable {
    public let sport: Sport
    public let coreDone: Int
    public let corePlanned: Int
    public let optionalDone: Int
    public let extra: Int
    /// False for running that is not known.
    public let isKnown: Bool

    var allCoreDone: Bool { corePlanned > 0 && coreDone == corePlanned }
    var isUnderTwoThirds: Bool { coreDone * 3 < corePlanned * 2 }
}

public struct ReviewWeek: Equatable, Sendable {
    /// From 1.
    public let number: Int
    /// In the order of the days.
    public let marks: [ReviewMark]
    public let isLighter: Bool
    /// Every day of it is counted. Not so for the last week of a block that was ended within it.
    public let isWhole: Bool
    /// Of the core runs: leaving an optional one out never makes the week fall short (R4).
    public let plannedRunMinutes: Int64
    /// Sessions, minutes and load of the counted days, as in Progress.
    public let training: TrainingWeek
}

/// The best set of an exercise in one workout.
public struct ReviewSet: Equatable, Sendable {
    public let weightGrams: Int64
    public let reps: Int64
    /// Nil when it was not recorded (R6).
    public let rir: Int64?
    public let isInLighterWeek: Bool
}

public enum LiftChange: Equatable, Sendable {
    case up, down, same, mixed

    /// `up` when the load or the repetitions rose and neither fell; `down` the reverse. With at least 2 fewer in
    /// reserve a higher set is no clear rise.
    static func make(_ first: ReviewSet, _ last: ReviewSet) -> LiftChange {
        let load = last.weightGrams - first.weightGrams
        let reps = last.reps - first.reps
        if load == 0, reps == 0 { return .same }
        if load <= 0, reps <= 0 { return .down }
        guard load >= 0, reps >= 0 else { return .mixed }
        if let before = first.rir, let after = last.rir, before - after >= 2 { return .mixed }
        return .up
    }
}

/// One history of Progress, in its first and its last workout of the block (R5).
public struct LiftReview: Equatable, Sendable {
    public let id: LiftID
    /// The name in the newest workout's plan, if it has one.
    public let name: String?
    public let workouts: Int
    public let first: ReviewSet
    public let last: ReviewSet
    public let change: LiftChange
    /// The last workout was in the lighter week, or in one that an approved `Take it easier` made easier: less weight
    /// was planned.
    public let isMeantEasier: Bool
}

public struct ReviewPace: Equatable, Sendable {
    public let day: TrainingDay
    public let secondsPerKm: Int64
}

public struct RunningReview: Equatable, Sendable {
    public let runs: Int
    public let withoutTime: Int
    /// Of the runs with a time.
    public let longestMinutes: Int64?
    /// Two runs that can be compared. Empty when there are none.
    public let pace: [ReviewPace]
}

/// What is looked at again after the next block.
public enum ReviewMeasure: Hashable, Sendable {
    /// Of the line's sport.
    case coreSessions
    case bestSet(LiftID)
    case weeklyRunMinutes
    case longestRun
}

/// A measure in one block.
public enum ReviewFigure: Equatable, Sendable {
    case sessions(done: Int, planned: Int)
    case bestSet(ReviewSet, LoadConvention)
    case minutes(Int64)
}

public enum ReviewCandidateRule: Equatable, Sendable {
    case planFewer, holdTheWeight, keepAsItIs
}

/// What the app offers to try next, with the fact it comes from.
public struct ReviewCandidate: Equatable, Sendable {
    public let rule: ReviewCandidateRule
    public let sport: SportReview
    /// Only for `holdTheWeight`.
    public let lift: LiftReview?

    public var measure: ReviewMeasure {
        lift.map { lift -> ReviewMeasure in .bestSet(lift.id) } ?? .coreSessions
    }
}

public struct BlockReview: Equatable, Sendable {
    public let block: TrainingBlock
    /// The last day that is counted.
    public let lastDay: TrainingDay
    /// The block still runs: only its whole weeks that are over are counted (R3).
    public let isSoFar: Bool
    /// Health gave at least one run, and none is awaited. A read without runs can also mean that Health gives no
    /// access.
    public let runsAreKnown: Bool
    /// Those with a planned or a done session. One that was planned again counts once, and the weeks' marks show both.
    public let sports: [SportReview]
    public let weeks: [ReviewWeek]
    /// Exercises of at least 2 workouts, the most often trained first.
    public let lifts: [LiftReview]
    public let running: RunningReview

    public var isEndedEarly: Bool { block.end != nil && lastDay < block.endDay.adding(-1) }
    /// The name and the goal the block had on that day.
    public var name: String { block.version(on: lastDay).name }
    public var goal: String? { block.version(on: lastDay).goal }

    /// How many of the block's days count: all up to its end, or its whole weeks that are over.
    static func countedDays(_ block: TrainingBlock, today: TrainingDay) -> Int {
        if block.isActive(on: today) { return max(0, today.days(since: block.startDay)) / 7 * 7 }
        return max(0, block.lastDay.days(since: block.startDay) + 1)
    }

    /// Nil while no day counts. UI2-4: with `doneByMs`, the weeks count only the sessions that ended by then, each as
    /// Progress resolves it; nil counts every one.
    public static func make(
        _ block: TrainingBlock, _ facts: BlockReviewFacts, today: TrainingDay, timeZone: TimeZone,
        doneByMs: Int64? = nil
    ) -> BlockReview? {
        let count = countedDays(block, today: today)
        guard count > 0 else { return nil }
        let lastDay = block.startDay.adding(count - 1)
        let runsAreKnown = !facts.runs.runs.isEmpty && !facts.awaitsRuns
        func isCounted(_ startedAtMs: Int64) -> Bool {
            let day = TrainingDay(startedAtMs, timeZone: timeZone)
            return day >= block.startDay && day <= lastDay
        }

        let ledger = RunLedger(runs: facts.runs.runs, decisions: facts.runs.decisions)
        let efforts = RunEfforts(ledger: ledger, decisions: facts.runs.decisions, answers: facts.efforts.recordings)
        // A part of the runs is no figure of a week, so none is counted while running is not known.
        let runSessions = runsAreKnown ? SportSession.runs(ledger, efforts: efforts) : []
        let sessions = EndedSession.all(facts, runs: runSessions, ledger: ledger).filter { item -> Bool in
            isCounted(item.session.startedAtMs) && item.isEnded(by: doneByMs)
        }.map { item -> SportSession in item.session }
        let training = trainingWeeks(sessions, count: (count + 6) / 7, lastDay: lastDay, timeZone: timeZone)

        let days = BlockResults.days(block, records: facts.records, today: today, timeZone: timeZone).prefix(count)
        let commitments = block.commitments(Array(days), facts.moves)
        let weeks = training.enumerated().map { index, week -> ReviewWeek in
            let ofWeek = days.dropFirst(7 * index).prefix(7)
            let planned = Array(commitments.dropFirst(7 * index).prefix(7).joined())
            return ReviewWeek(
                number: index + 1, marks: ofWeek.flatMap { day -> [ReviewMark] in marks(day, runsAreKnown: runsAreKnown) },
                isLighter: index == BlockRules.lighterWeek, isWhole: ofWeek.count == 7,
                plannedRunMinutes: plannedRunMinutes(planned), training: week)
        }
        var counted = days.flatMap { day -> [ReviewMark] in extras(day) }
        for item in commitments.joined() {
            if let found = mark(item.session, item.state, runsAreKnown: runsAreKnown) { counted.append(found) }
        }
        // Pace needs a time that Progress accepts. Both lists have the same runs in the same order.
        let timedRuns = zip(ledger.countedRuns, runSessions).filter { run, session -> Bool in
            isCounted(run.startedAtMs) && session.minutes != nil
        }.map { run, _ -> HealthRun in run }
        return BlockReview(
            block: block, lastDay: lastDay, isSoFar: block.isActive(on: today), runsAreKnown: runsAreKnown,
            sports: Sport.allCases.compactMap { sport -> SportReview? in
                sportReview(sport, counted, isKnown: sport != .running || runsAreKnown)
            },
            weeks: weeks,
            lifts: lifts(
                facts.workouts.filter { workout -> Bool in isCounted(workout.startedAtMs) }, block: block,
                easierWeeks: block.easedWeeks(facts.eased).union([BlockRules.lighterWeek]), timeZone: timeZone),
            running: running(sessions, pace: pace(timedRuns, efforts: efforts, timeZone: timeZone)))
    }

    /// The block's weeks as Progress makes them, counted back from the middle of the last day.
    private static func trainingWeeks(
        _ sessions: [SportSession], count: Int, lastDay: TrainingDay, timeZone: TimeZone
    ) -> [TrainingWeek] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        let noonMs = lastDay.utcMs + 43_200_000
        let offset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(noonMs) / 1000))
        return TrainingWeek.weeks(sessions, count: count, nowMs: noonMs - Int64(offset) * 1000, calendar: calendar)
    }

    // MARK: Done

    /// What happened on a day.
    private static func marks(_ day: BlockDayResult, runsAreKnown: Bool) -> [ReviewMark] {
        let planned = day.sessions.compactMap { item -> ReviewMark? in
            mark(item.session, item.state, runsAreKnown: runsAreKnown)
        }
        return planned + extras(day)
    }

    private static func extras(_ day: BlockDayResult) -> [ReviewMark] {
        day.extras.map { record -> ReviewMark in ReviewMark(sport: record.sport, isCore: false, state: .extra) }
    }

    /// Nil for a session of today that is still to do: it is neither done nor missed (R3).
    private static func mark(
        _ session: BlockSession, _ result: BlockSessionState, runsAreKnown: Bool
    ) -> ReviewMark? {
        let sport = session.activity.sport
        let state: ReviewMarkState
        switch result {
        case .toDo: return nil
        case .done: state = .done
        case .missed: state = .missed
        case .leftOut: state = .leftOut
        }
        let isUnknown = sport == .running && !runsAreKnown
        return ReviewMark(sport: sport, isCore: session.isCore, state: isUnknown ? .unknown : state)
    }

    private static func plannedRunMinutes(_ commitments: [BlockCommitment]) -> Int64 {
        commitments.filter { item -> Bool in item.session.isCore && item.state != .toDo }
            .reduce(0) { sum, item -> Int64 in sum + item.session.runMinutes }
    }

    private static func sportReview(_ sport: Sport, _ marks: [ReviewMark], isKnown: Bool) -> SportReview? {
        let own = marks.filter { mark -> Bool in mark.sport == sport }
        guard !own.isEmpty else { return nil }
        let core = own.filter { mark -> Bool in mark.isCore }
        let other = own.filter { mark -> Bool in !mark.isCore }
        return SportReview(
            sport: sport, coreDone: core.filter { mark -> Bool in mark.state == .done }.count, corePlanned: core.count,
            optionalDone: other.filter { mark -> Bool in mark.state == .done }.count,
            extra: other.filter { mark -> Bool in mark.state == .extra }.count, isKnown: isKnown)
    }

    // MARK: Gym

    private static func lifts(
        _ workouts: [PhoneWorkoutRead], block: TrainingBlock, easierWeeks: Set<Int>, timeZone: TimeZone
    ) -> [LiftReview] {
        func week(_ item: LiftWorkout) -> Int {
            TrainingDay(item.startedAtMs, timeZone: timeZone).days(since: block.startDay) / 7
        }
        func best(_ id: LiftID, _ item: LiftWorkout?) -> ReviewSet? {
            guard let item, let workout = workouts.first(where: { other -> Bool in other.workoutID == item.workoutID })
            else { return nil }
            return ReviewSet(
                weightGrams: item.weightGrams, reps: item.reps, rir: LiftHistory.bestSet(sets(id, in: workout))?.rir,
                isInLighterWeek: week(item) == BlockRules.lighterWeek)
        }
        let found = LiftHistory.all(workouts).compactMap { lift -> LiftReview? in
            guard lift.workouts.count >= 2, let newest = lift.workouts.last,
                  let first = best(lift.id, lift.workouts.first), let last = best(lift.id, newest)
            else { return nil }
            return LiftReview(
                id: lift.id, name: lift.name, workouts: lift.workouts.count, first: first, last: last,
                change: LiftChange.make(first, last), isMeantEasier: easierWeeks.contains(week(newest)))
        }
        // Equally often: in the order of Progress.
        return found.enumerated().sorted { one, other -> Bool in
            if one.element.workouts != other.element.workouts { return one.element.workouts > other.element.workouts }
            return one.offset < other.offset
        }.map { item -> LiftReview in item.element }
    }

    /// The working sets `LiftHistory` takes the best one of, in the same order.
    private static func sets(_ id: LiftID, in workout: PhoneWorkoutRead) -> [SummarySet] {
        workout.summary.exercises.filter { exercise -> Bool in
            let performed = workout.exercises.first { item -> Bool in
                item.performedExerciseID == exercise.performedExerciseID
            }
            return performed?.equipmentKey == id.equipmentKey && exercise.exerciseKey == id.exerciseKey
                && exercise.loadConvention == id.loadConvention && exercise.implementCount == id.implementCount
        }.flatMap { exercise -> [SummarySet] in exercise.sets }
    }

    // MARK: Running

    private static func running(_ sessions: [SportSession], pace: [ReviewPace]) -> RunningReview {
        let runs = sessions.filter { session -> Bool in session.sport == .running }
        let minutes = runs.compactMap { run -> Int64? in run.minutes }
        return RunningReview(
            runs: runs.count, withoutTime: runs.count - minutes.count, longestMinutes: minutes.max(), pace: pace)
    }

    private struct PacedRun {
        let startedAtMs: Int64
        let durationMs: Int64
        let secondsPerKm: Int64
        let effort: Int64

        /// Rated within 1, and the longer one at most a quarter longer.
        func isComparable(_ other: PacedRun) -> Bool {
            let longer = max(durationMs, other.durationMs)
            let shorter = min(durationMs, other.durationMs)
            return abs(effort - other.effort) <= 1 && longer * 4 <= shorter * 5
        }
    }

    /// The earliest run that a later one can be compared with, and the latest one it can be compared with. A run
    /// without an effort, a time or a distance is in no pair (R6).
    private static func pace(_ runs: [HealthRun], efforts: RunEfforts, timeZone: TimeZone) -> [ReviewPace] {
        let paced = runs.compactMap { run -> PacedRun? in
            guard let durationMs = run.durationMs, let secondsPerKm = run.paceSecondsPerKm,
                  let effort = efforts.effort(run.healthUUID)
            else { return nil }
            return PacedRun(
                startedAtMs: run.startedAtMs, durationMs: durationMs, secondsPerKm: secondsPerKm, effort: effort)
        }.sorted { one, other -> Bool in one.startedAtMs < other.startedAtMs }
        for (index, first) in paced.enumerated() {
            let later = paced.dropFirst(index + 1)
            guard let last = later.last(where: { run -> Bool in run.isComparable(first) }) else { continue }
            return [first, last].map { run -> ReviewPace in
                ReviewPace(day: TrainingDay(run.startedAtMs, timeZone: timeZone), secondsPerKm: run.secondsPerKm)
            }
        }
        return []
    }

    // MARK: Decisions

    /// At most one per sport, and never more running or more load. A lift that is down in a week that was meant to be
    /// easier is no reason to hold the weight.
    public var candidates: [ReviewCandidate] {
        sports.compactMap { sport -> ReviewCandidate? in
            guard sport.isKnown else { return nil }
            if sport.isUnderTwoThirds { return ReviewCandidate(rule: .planFewer, sport: sport, lift: nil) }
            let fallen = lifts.first { lift -> Bool in lift.change == .down && !lift.isMeantEasier }
            if sport.sport == .gym, let fallen {
                return ReviewCandidate(rule: .holdTheWeight, sport: sport, lift: fallen)
            }
            return sport.allCoreDone ? ReviewCandidate(rule: .keepAsItIs, sport: sport, lift: nil) : nil
        }
    }

    /// The measure in this block, or nil when there is too little to tell. A run without a time on any counted day
    /// makes the minutes and the longest run unknown, not smaller (R6).
    public func figure(_ measure: ReviewMeasure, sport: Sport) -> ReviewFigure? {
        switch measure {
        case .coreSessions:
            guard let own = sports.first(where: { item -> Bool in item.sport == sport }), own.isKnown,
                  own.corePlanned > 0
            else { return nil }
            return .sessions(done: own.coreDone, planned: own.corePlanned)
        case .bestSet(let id):
            return lifts.first { lift -> Bool in lift.id == id }.map { lift -> ReviewFigure in
                .bestSet(lift.last, id.loadConvention)
            }
        case .weeklyRunMinutes:
            let totals = weeks.filter { week -> Bool in week.isWhole }.map { week -> SessionTotals in
                week.training.totals(.running)
            }
            guard runsAreKnown, running.withoutTime == 0, !totals.isEmpty else { return nil }
            let sum = totals.reduce(0) { sum, total -> Int64 in sum + (total.minutes ?? 0) }
            let count = Int64(totals.count)
            return .minutes((sum + count / 2) / count)
        case .longestRun:
            guard runsAreKnown, running.withoutTime == 0 else { return nil }
            return running.longestMinutes.map { minutes -> ReviewFigure in .minutes(minutes) }
        }
    }
}
