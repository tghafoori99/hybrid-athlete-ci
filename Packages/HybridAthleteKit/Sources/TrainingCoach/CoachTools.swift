import Foundation
import TrainingSession
import TrainingStore

// F5-03: the read tools. Pure over one `CoachRead`: no query, no write, small typed inputs and a bounded number of
// facts. No figure is worked out here: they come from `TrainingWeek`, `LiftHistory`, `BlockResults`, `BlockReview` and
// `GymEstimate`, as on the app's own screens (C8). There is no running in any of them, and so no total over all sports.
// F5-04c: apart from `get_runs` and `get_workout_figures`, which only the owner's second consent offers. They give rows
// of what is stored, and no total either.

public enum CoachTool: String, Codable, CaseIterable, Sendable {
    case getTrainingBlock = "get_training_block"
    case getTrainingSummary = "get_training_summary"
    case getExerciseHistory = "get_exercise_history"
    case getBlockReview = "get_block_review"
    case getEquipmentOptions = "get_equipment_options"
    case checkSessionFits = "check_session_fits"
    /// F5-04c: offered only while the owner's second consent is on (`CoachGate.tools`).
    case getRuns = "get_runs"
    case getWorkoutFigures = "get_workout_figures"

    /// Every class a fact of this tool can have. What a message says is withheld follows from this, never from what was
    /// found.
    public var classes: Set<CoachClass> {
        switch self {
        case .getTrainingBlock, .getBlockReview: return [.plan, .logged, .words]
        case .getTrainingSummary, .getExerciseHistory: return [.logged, .words]
        case .getEquipmentOptions, .checkSessionFits: return [.plan, .words]
        case .getRuns: return [.summaries]
        case .getWorkoutFigures: return [.plan, .logged, .words, .summaries]
        }
    }

    /// F5-04c: a tool of the summaries of runs and workouts.
    public var isSummary: Bool { classes.contains(.summaries) }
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
    /// F5-04c: 1 to 12, this week included.
    case getRuns(weeks: Int)
    case getWorkoutFigures(weeks: Int)

    public var tool: CoachTool {
        switch self {
        case .getTrainingBlock: return .getTrainingBlock
        case .getTrainingSummary: return .getTrainingSummary
        case .getExerciseHistory: return .getExerciseHistory
        case .getBlockReview: return .getBlockReview
        case .getEquipmentOptions: return .getEquipmentOptions
        case .checkSessionFits: return .checkSessionFits
        case .getRuns: return .getRuns
        case .getWorkoutFigures: return .getWorkoutFigures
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
    static let mostAlternatives = 10
    /// F5-04c: rows of `get_runs` and of `get_workout_figures`, the newest ones.
    static let mostRuns = 60
    static let mostWorkoutFigures = 60
    /// Runs are Health's.
    static let sports: [Sport] = [.gym, .bjj]
    /// For an exercise without a name: its key can be a record's ID.
    static let noName = "Unnamed exercise"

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
            let named = given[id].flatMap { fact -> NamedLift? in lift(fact) }
            isValid = named != nil
            if let named { history(&sheet, read, of: named) }
        case .getBlockReview:
            review(&sheet, read)
            isValid = true
        case .getEquipmentOptions(exercise: let id):
            let named = given[id].flatMap { fact -> NamedLift? in lift(fact) }
            isValid = named != nil
            if let named { options(&sheet, read, of: named) }
        case .checkSessionFits(workout: let id, minutes: let minutes):
            let named = given[id].flatMap { fact -> LibraryWorkout? in workout(fact, read) }
            isValid = named != nil && minuteRange.contains(minutes)
            if let named, isValid { fits(&sheet, named, minutes: minutes) }
        case .getRuns(weeks: let weeks):
            // Nothing of them was read without the second consent.
            isValid = weekRange.contains(weeks) && read.summaries != nil
            if isValid, let summaries = read.summaries { runs(&sheet, read, summaries.runs, weeks: weeks) }
        case .getWorkoutFigures(weeks: let weeks):
            isValid = weekRange.contains(weeks) && read.summaries != nil
            if isValid, let summaries = read.summaries {
                workoutFigures(&sheet, read, summaries.workouts, weeks: weeks)
            }
        }
        return CoachToolResult(call: call, facts: sheet.facts, isValid: isValid)
    }

    /// An exercise and the name it was given with.
    private typealias NamedLift = (id: LiftID, name: String)

    private static func lift(_ fact: CoachFact) -> NamedLift? {
        if case .lift(let id)? = fact.link { return (id: id, name: fact.value.text) }
        return nil
    }

    private static func workout(_ fact: CoachFact, _ read: CoachRead) -> LibraryWorkout? {
        guard case .workout(let id)? = fact.link else { return nil }
        return read.library.workouts.first { item -> Bool in item.id == id }
    }

    /// Progress's titles. Those of the plan are made apart (`libraryTitles`): a name would otherwise tell of a history
    /// where only the plan may be known, or the other way round.
    private static func progressTitles(_ read: CoachRead) -> [LiftID: String] {
        trainedTitles(LiftHistory.all(read.workouts).map { history -> TrainedLift in (id: history.id, name: history.name) })
    }

    /// The name in the workouts it was trained in, if they have one.
    private typealias TrainedLift = (id: LiftID, name: String?)

    private static func trainedTitles(_ lifts: [TrainedLift]) -> [LiftID: String] {
        let names = lifts.map { lift -> String in
            let key = lift.id.exerciseKey
            let name = DisplayText.exerciseName(key, planned: lift.name)
            return lift.name == nil && name == key ? noName : name
        }
        return titles(lifts.map { lift -> LiftID in lift.id }, names)
    }

    private static func libraryTitles(_ read: CoachRead) -> [LiftID: String] {
        let all = read.library.exercises.map { exercise -> ExerciseDetails in exercise.details }
        return titles(all.map { details -> LiftID in LiftID(details) }, all.map { details -> String in details.name })
    }

    /// As in Progress, a name that two of them share gets its equipment.
    private static func titles(_ lifts: [LiftID], _ names: [String]) -> [LiftID: String] {
        var found: [LiftID: String] = [:]
        for (index, title) in ProgressText.titles(names, lifts).enumerated() {
            // Equipment without a name of its own is a key too.
            let equipment = lifts[index].equipmentKey
            found[lifts[index]] = PhoneWords.equipmentName(equipment) == equipment ? names[index] : title
        }
        return found
    }

    @discardableResult
    private static func addName(
        _ sheet: inout CoachSheet, _ lift: LiftID, _ title: String?, _ classes: Set<CoachClass>,
        kind: CoachFactKind = .exercise, about: CoachFact? = nil, sources: [String]
    ) -> CoachFact {
        sheet.add(kind, .text(title ?? noName), classes, about: about, sources: sources, link: .lift(lift))
    }

    // MARK: get_training_block

    /// The active block: this week and the next one, then the workouts of the library that a session can use.
    private static func trainingBlock(_ sheet: inout CoachSheet, _ read: CoachRead) {
        sheet.add(.today, .day(read.today), [.plan])
        guard let active = read.block, let newest = active.block.versions.last else {
            sheet.add(.blockVersion, .notKnown, [.plan])
            addWorkouts(&sheet, read, used: [])
            return
        }
        let block = active.block
        let source = [block.id.uuidString]
        // As the block's card: the version in force today, or on the first day.
        let shownDay = max(read.today, block.startDay)
        let version = block.version(on: shownDay)
        let period = CoachPeriod(block.startDay, block.lastDay)
        let name = sheet.add(.blockName, .text(version.name), [.plan, .words], period: period, sources: source)
        let goal: CoachValue = version.goal.map { words -> CoachValue in .text(words) } ?? .notKnown
        sheet.add(.goal, goal, [.plan, .words], period: period, about: name, sources: source)
        sheet.add(
            .blockVersion, .currentVersion, [.plan], period: period, sources: [newest.id.uuidString],
            link: .version(blockID: block.id, number: newest.number))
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
        let days = active.days.filter { result -> Bool in result.day >= first && result.day < end }
        let used = Set(days.flatMap { day -> [UUID] in
            day.sessions.compactMap { item -> UUID? in item.session.workoutID }
        })
        let workouts = addWorkouts(&sheet, read, used: used)
        for result in days {
            let on = CoachPeriod(result.day, result.day)
            if result.day >= read.today { addLimit(&sheet, active, on) }
            for (index, item) in result.sessions.enumerated() {
                addSession(
                    &sheet, item, on, workouts: workouts, source: block.version(on: result.day).id,
                    place: BlockSessionPlace(day: result.day, index: index))
            }
            for record in result.extras {
                sheet.add(
                    .extra, .count(1, .sessions), [.plan, .logged], sport: record.sport, period: on,
                    sources: [record.id.uuidString])
            }
        }
    }

    /// The gym time of a day: the block's, or less if the owner marked the day so.
    private static func addLimit(_ sheet: inout CoachSheet, _ active: CoachBlock, _ on: CoachPeriod) {
        let version = active.block.version(on: on.first)
        var limit = version.gymLimits[on.first.weekday]
        switch active.marks.first(where: { item -> Bool in item.day == on.first })?.mark {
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
            .session, .session(isCore: session.isCore, sport), [.plan], sport: sport, period: on, about: workout,
            sources: sources, link: .session(place))
        let record = item.record.map { record -> [String] in [record.id.uuidString] } ?? []
        sheet.add(
            .sessionState, .state(item.state), [.plan, .logged], sport: sport, period: on, about: workout,
            sources: sources + record)
        if case .bjj(classMinutes: let inClass, sparringMinutes: let sparring) = session.activity {
            sheet.add(.sessionMinutes, .minutes(inClass + sparring), [.plan], sport: sport, period: on, sources: sources)
        }
    }

    /// Names and estimated times: those that `used` names first, then the others that are not archived. Then the
    /// exercises of the used ones, each once. One without exercises cannot be started, so it is not offered either, and
    /// a session with it has no name.
    @discardableResult
    private static func addWorkouts(_ sheet: inout CoachSheet, _ read: CoachRead, used: Set<UUID>) -> [UUID: CoachFact] {
        let all = read.library.workouts.filter { workout -> Bool in !workout.details.lines.isEmpty }
        let own = all.filter { workout -> Bool in used.contains(workout.id) }
        let others = all.filter { workout -> Bool in !used.contains(workout.id) && !workout.isArchived }
        var found: [UUID: CoachFact] = [:]
        for workout in (own + others).prefix(mostWorkouts) { found[workout.id] = addWorkout(&sheet, workout) }
        var exercises: [String] = []
        for line in own.flatMap({ workout -> [WorkoutLine] in workout.details.lines }) {
            if !exercises.contains(line.exerciseID) { exercises.append(line.exerciseID) }
        }
        let titles = libraryTitles(read)
        for exercise in exercises.prefix(mostExercises).compactMap({ id -> LibraryExercise? in read.library.exercise(id) }) {
            let id = LiftID(exercise.details)
            addName(&sheet, id, titles[id], [.plan, .words], sources: [exercise.id])
        }
        return found
    }

    /// Its name and its estimated time.
    private static func addWorkout(_ sheet: inout CoachSheet, _ workout: LibraryWorkout) -> CoachFact {
        let sources = [workout.id.uuidString]
        let name = sheet.add(
            .workout, .text(workout.details.name), [.plan, .words], sources: sources, link: .workout(workout.id))
        let minutes = GymEstimate.minutes(workout.details.lines)
        sheet.add(.workoutMinutes, .minutes(minutes), [.plan], sport: .gym, about: name, sources: sources)
        return name
    }

    // MARK: get_training_summary

    /// The last weeks as Progress has them, oldest first, and the exercises trained in them.
    private static func summary(_ sheet: inout CoachSheet, _ read: CoachRead, weeks count: Int) {
        var all: [(id: UUID, session: SportSession)] = []
        for workout in read.workouts {
            for session in SportSession.gym([workout], efforts: read.efforts) {
                all.append((id: workout.workoutID, session: session))
            }
        }
        for item in read.bjj {
            for session in SportSession.bjj([item]) { all.append((id: item.sessionID, session: session)) }
        }
        let weeks = TrainingWeek.weeks(
            all.map { item -> SportSession in item.session }, count: count, nowMs: read.nowMs,
            calendar: PhoneClock(timeZone: read.timeZone).calendar)
        for week in weeks {
            let monday = TrainingDay(week.weekStartMs, timeZone: read.timeZone)
            let ofWeek = all.filter { item -> Bool in
                TrainingDay(item.session.startedAtMs, timeZone: read.timeZone).monday == monday
            }
            for sport in sports {
                let sources = ofWeek.filter { item -> Bool in item.session.sport == sport }
                    .map { item -> String in item.id.uuidString }
                addTotals(
                    &sheet, week.totals(sport), sport, CoachPeriod(monday, monday.adding(6)), sources: sources)
            }
        }
        let firstMs = weeks.first?.weekStartMs ?? read.nowMs
        let trained = LiftHistory.all(read.workouts.filter { workout -> Bool in workout.startedAtMs >= firstMs })
        let titles = progressTitles(read)
        for lift in trained.prefix(mostTrained) {
            let sources = lift.workouts.map { workout -> String in workout.workoutID.uuidString }
            addName(&sheet, lift.id, titles[lift.id], [.logged, .words], sources: sources)
        }
    }

    private static func addTotals(
        _ sheet: inout CoachSheet, _ totals: SessionTotals, _ sport: Sport, _ period: CoachPeriod, sources: [String]
    ) {
        func add(_ kind: CoachFactKind, _ value: CoachValue) {
            sheet.add(kind, value, [.logged], sport: sport, period: period, sources: sources)
        }
        add(.sessions, .count(totals.sessions, .sessions))
        guard totals.sessions > 0 else { return }
        add(.minutes, totals.minutes.map { minutes -> CoachValue in .minutes(minutes) } ?? .notKnown)
        if totals.withoutMinutes > 0 { add(.withoutTime, .count(totals.withoutMinutes, .sessions)) }
        add(.rated, .count(totals.rated, .sessions))
        add(.load, totals.load.map { load -> CoachValue in .load(load) } ?? .notKnown)
    }

    // MARK: get_exercise_history

    /// One history of Progress: the best set and the estimate of its last workouts, oldest first.
    private static func history(_ sheet: inout CoachSheet, _ read: CoachRead, of named: NamedLift) {
        let id = named.id
        let found = LiftHistory.all(read.workouts).first { item -> Bool in item.id == id }
        let workouts = found?.workouts ?? []
        let name = addName(
            &sheet, id, progressTitles(read)[id] ?? named.name, [.logged, .words],
            sources: workouts.map { workout -> String in workout.workoutID.uuidString })
        func day(_ workout: LiftWorkout) -> TrainingDay { TrainingDay(workout.startedAtMs, timeZone: read.timeZone) }
        guard let first = workouts.first, let last = workouts.last else {
            sheet.add(.bestSet, .notKnown, [.logged], sport: .gym, about: name)
            return
        }
        sheet.add(
            .workoutCount, .count(workouts.count, .workouts), [.logged], sport: .gym,
            period: CoachPeriod(day(first), day(last)), about: name)
        for workout in workouts.suffix(mostHistory) {
            let on = CoachPeriod(day(workout), day(workout))
            let sources = [workout.workoutID.uuidString]
            sheet.add(
                .bestSet, .set(weightGrams: workout.weightGrams, reps: workout.reps, id.loadConvention), [.logged],
                sport: .gym, period: on, about: name, sources: sources)
            if let estimate = workout.estimate {
                sheet.add(
                    .estimate, .weight(grams: estimate.grams, id.loadConvention), [.logged], sport: .gym, period: on,
                    about: name, sources: sources)
            }
        }
    }

    // MARK: get_block_review

    /// Which block it is about and which days count follows from the plan, so every fact has that class.
    private static func review(_ sheet: inout CoachSheet, _ read: CoachRead) {
        guard let review = read.review else {
            sheet.add(.coreDone, .notKnown, [.plan])
            return
        }
        let sources = [review.blockID.uuidString]
        let period = CoachPeriod(review.startDay, review.lastDay)
        sheet.add(.blockName, .text(review.name), [.plan, .words], period: period, sources: sources)
        for sport in review.sports {
            func add(_ kind: CoachFactKind, _ value: CoachValue) {
                sheet.add(kind, value, [.plan, .logged], sport: sport.sport, period: period, sources: sources)
            }
            if sport.corePlanned > 0 { add(.coreDone, .part(done: sport.coreDone, planned: sport.corePlanned)) }
            add(.optionalDone, .count(sport.optionalDone, .sessions))
            add(.extra, .count(sport.extra, .sessions))
        }
        // As on its screen: from the workouts of the review, whatever an exercise was called later.
        let titles = trainedTitles(review.lifts.map { lift -> TrainedLift in (id: lift.id, name: lift.name) })
        for lift in review.lifts.prefix(PhoneReview.shownLifts) {
            let name = addName(&sheet, lift.id, titles[lift.id], [.plan, .logged, .words], sources: sources)
            func add(_ kind: CoachFactKind, _ value: CoachValue) {
                sheet.add(kind, value, [.plan, .logged], sport: .gym, period: period, about: name, sources: sources)
            }
            let convention = lift.id.loadConvention
            add(.firstSet, .set(weightGrams: lift.first.weightGrams, reps: lift.first.reps, convention))
            add(.lastSet, .set(weightGrams: lift.last.weightGrams, reps: lift.last.reps, convention))
            let isLighter = lift.first.isInLighterWeek || lift.last.isInLighterWeek
            add(.liftChange, .change(lift.change, isInLighterWeek: isLighter))
        }
    }

    // MARK: get_equipment_options

    /// What the watch would offer instead of an exercise, in the same order. No other exercise stands in for it.
    private static func options(_ sheet: inout CoachSheet, _ read: CoachRead, of named: NamedLift) {
        let id = named.id
        let titles = libraryTitles(read)
        let key = id.exerciseKey
        let name = addName(&sheet, id, titles[id] ?? named.name, [.plan, .words], sources: [key])
        // The library can have this exercise on other equipment by now. Its list is not for this one then.
        guard let own = read.library.exercise(key), LiftID(own.details) == id else {
            sheet.add(.alternativeCount, .notKnown, [.plan], about: name, sources: [key])
            return
        }
        let options = read.alternatives[key] ?? []
        sheet.add(.alternativeCount, .count(options.count, .exercises), [.plan], about: name, sources: [key])
        for option in options.prefix(mostAlternatives) {
            guard let exercise = read.library.exercise(option.id) else { continue }
            let optionID = LiftID(exercise.details)
            let other = addName(
                &sheet, optionID, titles[optionID], [.plan, .words], kind: .alternative, about: name, sources: [option.id])
            sheet.add(.checkedAtGym, .yesNo(option.isChecked), [.plan], about: other, sources: [option.id])
        }
    }

    // MARK: check_session_fits

    /// Seconds are compared, as in the block's own limit (L4).
    private static func fits(_ sheet: inout CoachSheet, _ workout: LibraryWorkout, minutes: Int64) {
        let name = addWorkout(&sheet, workout)
        let isShort = GymEstimate.seconds(workout.details.lines) <= minutes * 60
        sheet.add(
            .fits, .fits(isShort, minutes: minutes), [.plan], sport: .gym, about: name, sources: [workout.id.uuidString])
    }

    // MARK: get_runs and get_workout_figures (F5-04c)

    /// The last `weeks` weeks, this week included, in the owner's time zone: from their first Monday to the Monday after
    /// them, which is not in it. The rows are of these days, and the period says so.
    private static func window(_ read: CoachRead, weeks: Int) -> (first: TrainingDay, end: TrainingDay) {
        (first: read.today.monday.adding(-7 * (weeks - 1)), end: read.today.monday.adding(7))
    }

    private static func isIn(_ ms: Int64, _ read: CoachRead, _ window: (first: TrainingDay, end: TrainingDay)) -> Bool {
        let day = TrainingDay(ms, timeZone: read.timeZone)
        return day >= window.first && day < window.end
    }

    /// To the nearest second. Less than half a second is no measure (R5 of F4-01/02).
    private static func wholeSeconds(_ ms: Int64) -> Int64? {
        let seconds = (ms + 500) / 1_000
        return seconds > 0 ? seconds : nil
    }

    /// The rows of a result of `get_runs` or `get_workout_figures`.
    static func rows(_ result: CoachToolResult) -> Int {
        result.facts.filter { fact -> Bool in fact.kind == .run || fact.kind == .finishedWorkout }.count
    }

    /// Its first `rows` rows, which are the newest, each with all its facts.
    static func newest(_ result: CoachToolResult, rows: Int) -> CoachToolResult {
        var seen = 0
        let facts = result.facts.filter { fact -> Bool in
            if fact.kind == .run || fact.kind == .finishedWorkout { seen += 1 }
            return seen <= rows
        }
        return CoachToolResult(call: result.call, facts: facts, isValid: result.isValid)
    }

    /// The runs that count, as in every total of the app (`RunLedger`): of a possible duplicate, and of runs that the
    /// owner said are the same one, only the one that counts. Newest first. Each run is a row: its day, then its
    /// distance, duration, pace and average heart rate. Nothing else of Health: no source, device, time of day,
    /// energy, place, other heart rate, and no count. A measure that Health did not give is not known, never 0. Runs
    /// that cannot be read are not known; none in the weeks are no rows.
    private static func runs(_ sheet: inout CoachSheet, _ read: CoachRead, _ stored: HealthRunsRead?, weeks: Int) {
        let span = window(read, weeks: weeks)
        guard let stored else {
            sheet.add(
                .runCount, .notKnown, [.summaries], sport: .running,
                period: CoachPeriod(span.first, span.end.adding(-1)))
            return
        }
        let counted = RunLedger(runs: stored.runs, decisions: stored.decisions).countedRuns.filter { run -> Bool in
            isIn(run.startedAtMs, read, span)
        }
        for run in counted.prefix(mostRuns) {
            let sources = [run.healthUUID.uuidString]
            let row = sheet.add(
                .run, .day(TrainingDay(run.startedAtMs, timeZone: read.timeZone)), [.summaries], sport: .running,
                sources: sources)
            func add(_ kind: CoachFactKind, _ value: CoachValue?) {
                sheet.add(kind, value ?? .notKnown, [.summaries], sport: .running, about: row, sources: sources)
            }
            let metres = run.distanceMeters.flatMap { value -> Int64? in value > 0 ? value : nil }
            add(.distance, metres.map { value -> CoachValue in .metres(value) })
            let seconds = run.durationMs.flatMap { ms -> Int64? in wholeSeconds(ms) }
            add(.duration, seconds.map { value -> CoachValue in .seconds(value) })
            // Only with a duration that is told and a distance, and never one that rounds to 0.
            let pace = seconds != nil && metres != nil ? run.paceSecondsPerKm : nil
            add(.pace, pace.flatMap { value -> CoachValue? in value > 0 ? .pace(secondsPerKm: value) : nil })
            add(.averageHeartRate, run.averageHeartRateBpm.map { bpm -> CoachValue in .heartRate(bpm: bpm) })
        }
    }

    /// Every finished gym workout, newest first, also one without a set. Each is a row: its day, then its name as
    /// `get_training_block` gives it, and the duration and average heart rate that the watch sent (`SessionFigures`).
    /// Not the energy, and no count. A figure that the watch did not send is not known, never 0.
    private static func workoutFigures(
        _ sheet: inout CoachSheet, _ read: CoachRead, _ workouts: [CoachWorkoutFigures], weeks: Int
    ) {
        let span = window(read, weeks: weeks)
        let found = workouts.filter { workout -> Bool in isIn(workout.startedAtMs, read, span) }
        for workout in found.prefix(mostWorkoutFigures) {
            let sources = [workout.workoutID.uuidString]
            let row = sheet.add(
                .finishedWorkout, .day(TrainingDay(workout.startedAtMs, timeZone: read.timeZone)), [.logged, .summaries],
                sport: .gym, sources: sources)
            let library = workout.libraryWorkoutID.flatMap { id -> LibraryWorkout? in
                read.library.workouts.first { item -> Bool in item.id == id }
            }
            // That this workout was done is logged.
            sheet.add(
                .workoutName, library.map { item -> CoachValue in .text(item.details.name) } ?? .notKnown,
                [.plan, .logged, .words, .summaries], sport: .gym, about: row, sources: sources)
            let seconds = workout.figures?.durationSeconds.flatMap { value -> Int64? in value > 0 ? value : nil }
            sheet.add(
                .duration, seconds.map { value -> CoachValue in .seconds(value) } ?? .notKnown, [.logged, .summaries],
                sport: .gym, about: row, sources: sources)
            let bpm = workout.figures?.averageHeartRate.map { value -> Int64 in Int64(value.rounded()) }
            sheet.add(
                .averageHeartRate, bpm.map { value -> CoachValue in .heartRate(bpm: value) } ?? .notKnown,
                [.logged, .summaries], sport: .gym, about: row, sources: sources)
        }
    }
}
