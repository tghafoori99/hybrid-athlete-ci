import Foundation
import TrainingSession
import TrainingStore

// F5-03: the read tools. Pure over one `CoachRead`: no query, no write, small typed inputs and a bounded number of
// facts. No figure is worked out here: they come from `TrainingWeek`, `LiftHistory`, `BlockResults`, `BlockReview` and
// `GymEstimate`, as on the app's own screens (C8).

public enum CoachTool: String, Codable, CaseIterable, Sendable {
    case getTrainingBlock = "get_training_block"
    case getTrainingSummary = "get_training_summary"
    case getExerciseHistory = "get_exercise_history"
    case getBlockReview = "get_block_review"
    case getEquipmentOptions = "get_equipment_options"
    case checkSessionFits = "check_session_fits"

    /// Every class a fact of this tool can have. What a message says is withheld follows from this alone, never from
    /// what was found.
    public var classes: Set<CoachClass> {
        switch self {
        case .getTrainingBlock, .getBlockReview: return [.plan, .logged, .health, .words]
        case .getTrainingSummary: return [.logged, .health, .words]
        case .getExerciseHistory: return [.logged, .words]
        case .getEquipmentOptions, .checkSessionFits: return [.plan, .words]
        }
    }
}

/// An exercise or a workout is named by the ID of a fact that was given before.
public enum CoachCall: Equatable, Sendable {
    case getTrainingBlock
    /// 1 to 12, this week included.
    case getTrainingSummary(weeks: Int)
    case getExerciseHistory(exercise: String)
    case getBlockReview
    case getEquipmentOptions(exercise: String)
    case checkSessionFits(workout: String, minutes: Int64)

    public var tool: CoachTool {
        switch self {
        case .getTrainingBlock: return .getTrainingBlock
        case .getTrainingSummary: return .getTrainingSummary
        case .getExerciseHistory: return .getExerciseHistory
        case .getBlockReview: return .getBlockReview
        case .getEquipmentOptions: return .getEquipmentOptions
        case .checkSessionFits: return .checkSessionFits
        }
    }
}

public struct CoachToolResult: Equatable, Sendable {
    public let call: CoachCall
    public let facts: [CoachFact]
    /// False when an input is out of range, or names a fact that was not given or is not of that kind.
    public let isValid: Bool
}

public enum CoachTools {
    public static let weekRange: ClosedRange<Int> = 1...12
    public static let minuteRange: ClosedRange<Int64> = 1...300
    static let mostWorkouts = 20
    static let mostExercises = 30
    static let mostTrained = 10
    static let mostHistory = 12

    /// `number` is the call's number in the conversation, from 1; `given` are the facts that can be named.
    public static func run(
        _ call: CoachCall, number: Int, read: CoachRead, given: [String: CoachFact]
    ) -> CoachToolResult {
        var sheet = CoachSheet(call: number)
        let isValid: Bool
        switch call {
        case .getTrainingBlock:
            trainingBlock(&sheet, read)
            isValid = true
        case .getTrainingSummary(weeks: let weeks):
            isValid = weekRange.contains(weeks)
            if isValid { summary(&sheet, read, weeks: weeks) }
        case .getExerciseHistory(exercise: let id):
            isValid = given[id].map { fact -> Bool in history(&sheet, read, of: fact) } ?? false
        case .getBlockReview:
            review(&sheet, read)
            isValid = true
        case .getEquipmentOptions(exercise: let id):
            isValid = given[id].map { fact -> Bool in options(&sheet, read, of: fact) } ?? false
        case .checkSessionFits(workout: let id, minutes: let minutes):
            isValid = minuteRange.contains(minutes)
                && given[id].map { fact -> Bool in fits(&sheet, read, fact, minutes: minutes) } ?? false
        }
        return CoachToolResult(call: call, facts: sheet.facts, isValid: isValid)
    }

    // MARK: get_training_block

    /// The active block: this week and the next one, then the workouts of the library that a session can use.
    private static func trainingBlock(_ sheet: inout CoachSheet, _ read: CoachRead) {
        sheet.add(.today, .day(read.today), [.plan])
        guard let facts = read.block, let newest = facts.block.versions.last else {
            sheet.add(.blockVersion, .notKnown, [.plan])
            addWorkouts(&sheet, read, used: [])
            return
        }
        let block = facts.block
        let source = [block.id.uuidString]
        // As the block's card: the version in force today, or on the first day.
        let shownDay = max(read.today, block.startDay)
        let version = block.version(on: shownDay)
        let period = CoachPeriod(block.startDay, block.lastDay)
        let name = sheet.add(.blockName, .text(version.name), [.plan, .words], period: period, sources: source)
        let goal: CoachValue = version.goal.map { words -> CoachValue in .text(words) } ?? .notKnown
        sheet.add(.goal, goal, [.plan, .words], about: name, sources: source)
        sheet.add(.blockVersion, .version(newest.number), [.plan], sources: [newest.id.uuidString])
        sheet.add(.blockWeeks, .count(block.weekCount, .weeks), [.plan], period: period, sources: source)

        let first = shownDay.monday
        let end = min(first.adding(14), block.endDay)
        for week in (first.days(since: block.startDay) / 7)..<(end.days(since: block.startDay) / 7) {
            let sunday = block.startDay.adding(7 * week + 6)
            let efforts = block.efforts(week: week)
            for (index, effort) in efforts.enumerated() {
                let last = index + 1 < efforts.count ? efforts[index + 1].day.adding(-1) : sunday
                sheet.add(
                    .repsInReserve, .reserve(effort.effort), [.plan], sport: .gym,
                    period: CoachPeriod(effort.day, last), sources: source)
            }
        }
        let days = facts.results.filter { result -> Bool in result.day >= first && result.day < end }
        let used = Set(days.flatMap { day -> [UUID] in
            day.sessions.compactMap { item -> UUID? in item.session.workoutID }
        })
        let workouts = addWorkouts(&sheet, read, used: used)
        for result in days {
            let on = CoachPeriod(result.day, result.day)
            if result.day >= read.today { addLimit(&sheet, facts, on) }
            for (index, item) in result.sessions.enumerated() {
                addSession(
                    &sheet, item, on, workouts: workouts, source: block.version(on: result.day).id,
                    place: BlockSessionPlace(day: result.day, index: index))
            }
            for record in result.extras {
                sheet.add(
                    .extra, .count(1, .sessions), [.plan, record.sport == .running ? .health : .logged], sport: record.sport,
                    period: on, sources: [record.id.uuidString])
            }
        }
    }

    /// The gym time of a day: the block's, or less if the owner marked the day so.
    private static func addLimit(_ sheet: inout CoachSheet, _ facts: BlockFacts, _ on: CoachPeriod) {
        let version = facts.block.version(on: on.first)
        var limit = version.gymLimits[on.first.weekday]
        switch facts.marks.first(where: { item -> Bool in item.day == on.first })?.mark {
        case .cannotTrain?: sheet.add(.cannotTrain, .yesNo(true), [.plan], period: on)
        case .gymTime(let minutes)?: limit = min(limit, minutes)
        case nil: break
        }
        sheet.add(.gymLimit, .minutes(limit), [.plan], sport: .gym, period: on, sources: [version.id.uuidString])
    }

    private static func addSession(
        _ sheet: inout CoachSheet, _ item: BlockSessionResult, _ on: CoachPeriod,
        workouts: [UUID: CoachFact], source: UUID, place: BlockSessionPlace
    ) {
        let session = item.session
        let sport = session.activity.sport
        let sources = [source.uuidString]
        let workout = session.workoutID.flatMap { id -> CoachFact? in workouts[id] }
        sheet.add(
            .session, .session(isCore: session.isCore, sport, isLongRun: session.isLongRun), [.plan], sport: sport,
            period: on, about: workout, sources: sources, link: .session(place))
        let record = item.record.map { record -> [String] in [record.id.uuidString] } ?? []
        sheet.add(
            .sessionState, .state(item.state), [.plan, sport == .running ? .health : .logged], sport: sport, period: on,
            about: workout, sources: sources + record)
        switch session.activity {
        case .gym: break
        case .run(isLong: _, minutes: let minutes):
            sheet.add(.sessionMinutes, .minutes(minutes), [.plan, .health], sport: sport, period: on, sources: sources)
        case .bjj(classMinutes: let inClass, sparringMinutes: let sparring):
            sheet.add(.sessionMinutes, .minutes(inClass + sparring), [.plan], sport: sport, period: on, sources: sources)
        }
    }

    /// Names and estimated times: those that `used` names first, then the others that are not archived. Then the
    /// exercises of the used ones, each once.
    @discardableResult
    private static func addWorkouts(_ sheet: inout CoachSheet, _ read: CoachRead, used: Set<UUID>) -> [UUID: CoachFact] {
        let all = read.library.workouts
        let own = all.filter { workout -> Bool in used.contains(workout.id) }
        // One without exercises is not finished yet.
        let others = all.filter { workout -> Bool in
            !used.contains(workout.id) && !workout.isArchived && !workout.details.lines.isEmpty
        }
        var found: [UUID: CoachFact] = [:]
        for workout in (own + others).prefix(mostWorkouts) {
            let sources = [workout.id.uuidString]
            let name = sheet.add(
                .workout, .text(workout.details.name), [.plan, .words], sources: sources, link: .workout(workout.id))
            sheet.add(.workoutMinutes, minutes(workout.details.lines), [.plan], about: name, sources: sources)
            found[workout.id] = name
        }
        var exercises: [String] = []
        for line in own.flatMap({ workout -> [WorkoutLine] in workout.details.lines }) {
            if !exercises.contains(line.exerciseID) { exercises.append(line.exerciseID) }
        }
        for exercise in exercises.prefix(mostExercises).compactMap({ id -> LibraryExercise? in read.library.exercise(id) }) {
            sheet.add(
                .exercise, .text(exercise.details.name), [.plan, .words], sources: [exercise.id],
                link: .exercise(exercise.id))
        }
        return found
    }

    private static func minutes(_ lines: [WorkoutLine]) -> CoachValue {
        lines.isEmpty ? .notKnown : .minutes(GymEstimate.minutes(lines))
    }

    // MARK: get_training_summary

    /// The last weeks as Progress has them, oldest first, and the exercises trained in them.
    private static func summary(_ sheet: inout CoachSheet, _ read: CoachRead, weeks count: Int) {
        let runs = PhoneRuns(read.runs)
        var all: [(id: UUID, session: SportSession)] = []
        for workout in read.workouts {
            for session in SportSession.gym([workout], efforts: read.efforts) {
                all.append((id: workout.workoutID, session: session))
            }
        }
        // Both lists have the same runs in the same order.
        let runEfforts = RunEfforts(ledger: runs.ledger, decisions: runs.decisions, answers: read.efforts.recordings)
        let runSessions = SportSession.runs(runs.ledger, efforts: runEfforts)
        for (run, session) in zip(runs.ledger.countedRuns, runSessions) {
            all.append((id: run.healthUUID, session: session))
        }
        for item in read.bjj {
            for session in SportSession.bjj([item]) { all.append((id: item.sessionID, session: session)) }
        }
        let weeks = TrainingWeek.weeks(
            all.map { item -> SportSession in item.session }, count: count, nowMs: read.nowMs,
            calendar: PhoneClock(timeZone: read.timeZone).calendar)
        for week in weeks {
            let monday = TrainingDay(week.weekStartMs, timeZone: read.timeZone)
            let period = CoachPeriod(monday, monday.adding(6))
            let ofWeek = all.filter { item -> Bool in
                TrainingDay(item.session.startedAtMs, timeZone: read.timeZone).monday == monday
            }
            for sport in Sport.allCases {
                let totals = week.totals(sport)
                let isKnown = sport != .running || runs.isConnected || totals.sessions > 0
                let sources = ofWeek.filter { item -> Bool in item.session.sport == sport }
                    .map { item -> String in item.id.uuidString }
                addTotals(
                    &sheet, isKnown ? totals : nil, sport == .running ? [.logged, .health] : [.logged], sport: sport,
                    period: period, sources: sources)
            }
            addTotals(
                &sheet, week.total, [.logged, .health], sport: nil, period: period,
                sources: ofWeek.map { item -> String in item.id.uuidString })
        }
        let firstMs = weeks.first?.weekStartMs ?? read.nowMs
        let trained = LiftHistory.all(read.workouts.filter { workout -> Bool in workout.startedAtMs >= firstMs })
        for lift in trained.prefix(mostTrained) { addName(&sheet, lift) }
    }

    /// Nil when it is not known whether there was any session.
    private static func addTotals(
        _ sheet: inout CoachSheet, _ totals: SessionTotals?, _ classes: Set<CoachClass>, sport: Sport?,
        period: CoachPeriod, sources: [String]
    ) {
        func add(_ kind: CoachFactKind, _ value: CoachValue) {
            sheet.add(kind, value, classes, sport: sport, period: period, sources: sources)
        }
        guard let totals else {
            add(.sessions, .notKnown)
            return
        }
        add(.sessions, .count(totals.sessions, .sessions))
        guard totals.sessions > 0 else { return }
        add(.minutes, totals.minutes.map { minutes -> CoachValue in .minutes(minutes) } ?? .notKnown)
        if totals.withoutMinutes > 0 { add(.withoutTime, .count(totals.withoutMinutes, .sessions)) }
        add(.rated, .count(totals.rated, .sessions))
        add(.load, totals.load.map { load -> CoachValue in .load(load) } ?? .notKnown)
    }

    @discardableResult
    private static func addName(_ sheet: inout CoachSheet, _ lift: LiftHistory) -> CoachFact {
        sheet.add(
            .exercise, .text(DisplayText.exerciseName(lift.id.exerciseKey, planned: lift.name)), [.logged, .words],
            sources: lift.workouts.map { workout -> String in workout.workoutID.uuidString }, link: .lift(lift.id))
    }

    // MARK: get_exercise_history

    /// One history of Progress: the best set and the estimate of its last workouts, oldest first.
    private static func history(_ sheet: inout CoachSheet, _ read: CoachRead, of fact: CoachFact) -> Bool {
        let all = LiftHistory.all(read.workouts)
        let lift: LiftHistory?
        switch fact.link {
        case .lift(let id)?: lift = all.first { item -> Bool in item.id == id }
        case .exercise(let key)?: lift = all.first { item -> Bool in item.id.exerciseKey == key }
        default: return false
        }
        guard let lift else {
            let name = sheet.add(.exercise, fact.value, [.logged, .words], link: fact.link)
            sheet.add(.bestSet, .notKnown, [.logged], sport: .gym, about: name)
            return true
        }
        let name = addName(&sheet, lift)
        sheet.add(.workoutCount, .count(lift.workouts.count, .workouts), [.logged], sport: .gym, about: name)
        for workout in lift.workouts.suffix(mostHistory) {
            let day = TrainingDay(workout.startedAtMs, timeZone: read.timeZone)
            let on = CoachPeriod(day, day)
            let sources = [workout.workoutID.uuidString]
            sheet.add(
                .bestSet, .set(weightGrams: workout.weightGrams, reps: workout.reps, lift.id.loadConvention), [.logged],
                sport: .gym, period: on, about: name, sources: sources)
            if let estimate = workout.estimate {
                sheet.add(
                    .estimate, .weight(grams: estimate.grams, lift.id.loadConvention), [.logged], sport: .gym, period: on,
                    about: name, sources: sources)
            }
        }
        return true
    }

    // MARK: get_block_review

    private static func review(_ sheet: inout CoachSheet, _ read: CoachRead) {
        guard let review = read.review?.review(today: read.today, timeZone: read.timeZone) else {
            sheet.add(.coreDone, .notKnown, [.plan])
            return
        }
        let sources = [review.block.id.uuidString]
        let period = CoachPeriod(review.block.startDay, review.lastDay)
        sheet.add(.blockName, .text(review.name), [.plan, .words], period: period, sources: sources)
        for sport in review.sports {
            func add(_ kind: CoachFactKind, _ value: CoachValue) {
                sheet.add(
                    kind, value, [.plan, sport.sport == .running ? .health : .logged], sport: sport.sport, period: period,
                    sources: sources)
            }
            guard sport.isKnown else {
                add(.coreDone, .notKnown)
                continue
            }
            if sport.corePlanned > 0 { add(.coreDone, .part(done: sport.coreDone, planned: sport.corePlanned)) }
            add(.optionalDone, .count(sport.optionalDone, .sessions))
            add(.extra, .count(sport.extra, .sessions))
        }
        for lift in review.lifts.prefix(PhoneReview.shownLifts) {
            let name = sheet.add(
                .exercise, .text(DisplayText.exerciseName(lift.id.exerciseKey, planned: lift.name)), [.logged, .words],
                sources: sources, link: .lift(lift.id))
            for (kind, set) in [(CoachFactKind.firstSet, lift.first), (CoachFactKind.lastSet, lift.last)] {
                sheet.add(
                    kind, .set(weightGrams: set.weightGrams, reps: set.reps, lift.id.loadConvention), [.logged], sport: .gym,
                    period: period, about: name, sources: sources)
            }
            let isLighter = lift.first.isInLighterWeek || lift.last.isInLighterWeek
            sheet.add(
                .liftChange, .change(lift.change, isInLighterWeek: isLighter), [.plan, .logged], sport: .gym, period: period,
                about: name, sources: sources)
        }
        addRunning(&sheet, review, sources: sources)
    }

    private static func addRunning(_ sheet: inout CoachSheet, _ review: BlockReview, sources: [String]) {
        guard review.sports.contains(where: { sport -> Bool in sport.sport == .running }) else { return }
        func add(_ kind: CoachFactKind, _ minutes: Int64?, _ period: CoachPeriod) {
            let value: CoachValue = minutes.map { minutes -> CoachValue in .minutes(minutes) } ?? .notKnown
            sheet.add(kind, value, [.plan, .health], sport: .running, period: period, sources: sources)
        }
        let start = review.block.startDay
        let whole = CoachPeriod(start, review.lastDay)
        guard review.runsAreKnown else {
            add(.runMinutes, nil, whole)
            return
        }
        for week in review.weeks {
            let period = CoachPeriod(start.adding(7 * week.number - 7), min(start.adding(7 * week.number - 1), review.lastDay))
            let totals = week.training.totals(.running)
            add(.runMinutes, totals.sessions == 0 ? 0 : totals.minutes, period)
            add(.plannedRunMinutes, week.plannedRunMinutes, period)
        }
        add(.longestRun, review.running.longestMinutes, whole)
    }

    // MARK: get_equipment_options

    /// What the watch would offer instead of an exercise, in the same order. No other exercise stands in for it.
    private static func options(_ sheet: inout CoachSheet, _ read: CoachRead, of fact: CoachFact) -> Bool {
        let id: String
        switch fact.link {
        case .lift(let lift)?: id = lift.exerciseKey
        case .exercise(let key)?: id = key
        default: return false
        }
        let options = read.alternatives[id] ?? []
        let name = sheet.add(.exercise, fact.value, [.plan, .words], sources: [id], link: .exercise(id))
        sheet.add(.alternativeCount, .count(options.count, .exercises), [.plan], about: name, sources: [id])
        for option in options {
            let other = sheet.add(
                .alternative, .text(option.name), [.plan, .words], about: name, sources: [option.id],
                link: .exercise(option.id))
            sheet.add(.checkedAtGym, .yesNo(option.isChecked), [.plan], about: other, sources: [option.id])
        }
        return true
    }

    // MARK: check_session_fits

    /// Seconds are compared, as in the block's own limit (L4).
    private static func fits(_ sheet: inout CoachSheet, _ read: CoachRead, _ fact: CoachFact, minutes: Int64) -> Bool {
        guard case .workout(let id)? = fact.link,
              let workout = read.library.workouts.first(where: { item -> Bool in item.id == id })
        else { return false }
        let sources = [id.uuidString]
        let lines = workout.details.lines
        let name = sheet.add(.workout, .text(workout.details.name), [.plan, .words], sources: sources, link: .workout(id))
        sheet.add(.workoutMinutes, Self.minutes(lines), [.plan], about: name, sources: sources)
        let fits = CoachValue.yesNo(GymEstimate.seconds(lines) <= minutes * 60)
        sheet.add(.fits, lines.isEmpty ? .notKnown : fits, [.plan], about: name, sources: sources)
        return true
    }
}
