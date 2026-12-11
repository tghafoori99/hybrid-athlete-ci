import Foundation
import TrainingStore

// F5-05: every text of a block review, in this one file (R9). The texts say what was planned and what was done.
// None of them says why: a test reads this file and the finished screens for words that would.

public enum ReviewText {
    public static let title = "Review"
    public static let soFar = "So far"
    public static let pastBlocks = "Past blocks"
    public static let couldNotRead = "Could not read the review"
    public static let readAgain = "Try again"
    public static let notSaved = "Not saved. Try again."
    public static let nothingYet = "No whole week yet"

    public static let done = "Done"
    public static let allLifts = "All"
    public static let noLifts = "No exercise in 2 workouts."
    public static let effort = "Effort"
    public static let runsUnknown = "Runs not known: none from Health, or not all yet."

    public static let tried = "Tried"
    public static let triedNote = "Other things changed too, so this shows what happened, not why."
    public static let notEnough = "Not enough to tell"

    public static let goalQuestion = "Goal reached?"
    public static let tryNext = "Try next"
    public static let writeOne = "Write one"
    public static let whatToChange = "What to change"
    public static let sportLabel = "Sport"
    public static let measureLabel = "Measure"
    public static let add = "Add"
    public static let cancel = "Cancel"
    public static let remove = "Remove"
    public static let close = "Close review"
    public static let openAgain = "Open again"
    public static let closed = "Closed"
    public static let planNext = "Plan the next block"

    static let optional = "optional"
    static let extra = "extra"
    static let lighterWeek = "lighter week"
    static let noSessions = "No sessions in these weeks."
    static let noOtherSessions = "No gym or BJJ in these weeks. Runs not known."
    static let notKnown = "not known"
    static let noReserve = "Reps in reserve not recorded"
    static let noPace = "Pace: no two runs alike with effort rated"

    // MARK: Days

    /// "7 Dec – 3 Jan".
    static func dates(_ first: TrainingDay, _ last: TrainingDay) -> String {
        "\(BlockText.date(first)) – \(BlockText.date(last))"
    }

    static func endedEarly(_ day: TrainingDay) -> String { "Ended early. Counted to \(BlockText.day(day))." }

    static func wholeWeeks(_ count: Int) -> String { PhoneWords.plural(Int64(count), "whole week", "whole weeks") }

    static func week(_ number: Int) -> String { "Week \(number)" }

    // MARK: Done

    /// "7 of 9".
    static func part(_ done: Int, _ planned: Int) -> String { "\(done) of \(planned)" }

    static func coreSessions(_ done: Int, _ planned: Int) -> String { "\(part(done, planned)) core sessions done" }

    /// "2 optional · 1 extra", or nil.
    static func besides(optional count: Int, extra extras: Int) -> String? {
        var parts: [String] = []
        if count > 0 { parts.append("\(count) \(optional)") }
        if extras > 0 { parts.append("\(extras) \(extra)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func state(_ mark: ReviewMark) -> String {
        switch mark.state {
        case .done: return mark.isCore ? "done" : "optional, done"
        case .missed: return "missed"
        case .leftOut: return "optional, not done"
        case .extra: return extra
        case .unknown: return notKnown
        }
    }

    // MARK: Effort

    /// As in Progress. "1 of 1 session rated · runs not known": a run that is missing is in no count.
    static func coverage(_ totals: SessionTotals, runsAreKnown: Bool) -> String {
        let text = ProgressText.coverage(totals)
        if runsAreKnown { return text }
        return totals.sessions == 0 ? "No gym or BJJ · runs not known" : "\(text) · runs not known"
    }

    // MARK: UI2-4, week by week

    public static let weekByWeek = "Done week by week"
    public static let triedLast = "Tried last block"
    public static let tryNextBlock = "Try next block"
    public static let now = "Now"

    /// "W1": under a week's ring.
    static func shortWeek(_ number: Int) -> String { "W\(number)" }

    /// "Week 1, load 1,520 AU of 1,500 AU planned", "Week 3, now, no load of 1,600 AU planned", "Week 4, lighter week,
    /// 1,100 AU planned". Without a plan, only what was done.
    static func ring(_ week: ReviewWeekLoad) -> String {
        var spoken = [self.week(week.number)]
        if week.kind == .now { spoken.append(now.lowercased()) }
        if week.isLighter { spoken.append(lighterWeek) }
        let planned = week.planned.map { value -> String in "\(ProgressText.load(value)) planned" }
        if week.kind == .planned {
            spoken.append(planned ?? "plan not known")
        } else {
            let done = week.done.map { value -> String in "load \(ProgressText.load(value))" } ?? "no load"
            spoken.append(planned.map { plan -> String in "\(done) of \(plan)" } ?? done)
        }
        return spoken.joined(separator: ", ")
    }

    // MARK: Gym

    static func change(_ change: LiftChange) -> String {
        switch change {
        case .up: return "up"
        case .down: return "down"
        case .same: return "same"
        case .mixed: return "mixed"
        }
    }

    static func from(_ first: String, to last: String) -> String { "\(first) → \(last)" }

    static func spokenFrom(_ first: String, to last: String) -> String { "from \(first) to \(last)" }

    /// "Reps in reserve 3 → 1". Both or neither: one alone compares nothing.
    static func reserve(_ first: Int64?, _ last: Int64?) -> String {
        guard let first, let last else { return noReserve }
        return "Reps in reserve \(first) → \(last)"
    }

    // MARK: Running

    /// "58 of 70 min", "58 min" without a plan, and what is not in it.
    static func runMinutes(_ minutes: Int64?, planned: Int64, withoutTime: Int) -> String {
        let done = minutes.map { value -> String in "\(value)" } ?? PhoneText.dash
        let text = planned > 0 ? "\(done) of \(planned) min" : "\(done) min"
        return withoutTime > 0 ? "\(text) · \(withoutTime) without time" : text
    }

    static func longestRun(_ running: RunningReview) -> String {
        let minutes = running.longestMinutes.map { value -> String in "\(value) min" } ?? PhoneText.dash
        let text = "Longest run \(minutes)"
        return running.withoutTime > 0 ? "\(text) · \(running.withoutTime) without time" : text
    }

    static func pace(_ pace: [ReviewPace]) -> String {
        guard let first = pace.first, let last = pace.last else { return noPace }
        let change = from(RunText.pace(first.secondsPerKm), to: RunText.pace(last.secondsPerKm))
        return "Pace \(change) · \(dates(first.day, last.day))"
    }

    // MARK: Decisions

    public static func goal(_ answer: GoalAnswer) -> String {
        switch answer {
        case .yes: return "Yes"
        case .partly: return "Partly"
        case .no: return "No"
        }
    }

    public static func followUp(_ answer: FollowUpAnswer) -> String {
        switch answer {
        case .keep: return "Keep"
        case .drop: return "Drop"
        case .again: return "Try again"
        }
    }

    static func candidate(_ rule: ReviewCandidateRule) -> String {
        switch rule {
        case .planFewer: return "Plan fewer"
        case .holdTheWeight: return "Hold the weight"
        case .keepAsItIs: return "Keep it as it is"
        }
    }

    static func measure(_ measure: ReviewMeasure, exerciseName: String?) -> String {
        switch measure {
        case .coreSessions: return "Core sessions done"
        case .bestSet(let id): return "Best set: \(history(id, exerciseName: exerciseName))"
        case .weeklyRunMinutes: return "Running per week"
        case .longestRun: return "Longest run"
        }
    }

    /// "Row · Barbell · bar, total": what tells one history from another.
    private static func history(_ id: LiftID, exerciseName: String?) -> String {
        var parts = [
            DisplayText.exerciseName(id.exerciseKey, planned: exerciseName), PhoneWords.equipmentName(id.equipmentKey),
            PhoneWords.countedAs(id.loadConvention).lowercased(),
        ]
        if id.implementCount != id.loadConvention.libraryImplementCount { parts.append("× \(id.implementCount)") }
        return parts.joined(separator: " · ")
    }

    static func figure(_ figure: ReviewFigure) -> String {
        switch figure {
        case .sessions(done: let done, planned: let planned): return part(done, planned)
        case .bestSet(let set, let convention):
            let text = ProgressText.set(set.weightGrams, set.reps, convention)
            return set.isInLighterWeek ? "\(text) (\(lighterWeek))" : text
        case .minutes(let minutes): return "\(minutes) min"
        }
    }

    /// Why nothing was stored.
    static func reason(_ error: any Error) -> String {
        guard let problem = error as? ReviewProblem else { return notSaved }
        switch problem {
        case .noWords: return "Say what to change."
        case .tooManyWords: return "Use fewer words."
        case .full: return "Three at most. Take one out first."
        case .notOver: return "This block still runs."
        case .unknownLine: return "The review changed. Open it again."
        case .nextHasBegun: return "The next block has begun."
        }
    }
}
