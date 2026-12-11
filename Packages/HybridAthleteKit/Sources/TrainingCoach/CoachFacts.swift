import Foundation
import TrainingSession
import TrainingStore

// F5-03: what a coach can know. Every value a tool returns is a fact with an ID, a typed value, its day or period, the
// records it comes from, and its data classes. A `CoachFact` cannot be encoded: only `CoachGate` writes a message.

/// What kind of data a value was made from. A value made from several has the class of each.
public enum CoachClass: String, CaseIterable, Hashable, Sendable {
    /// Block, workouts, marks.
    case plan
    /// Gym sets, BJJ, effort.
    case logged
    /// Records of Apple Health, running sessions, done or planned, and every figure about running: a draft plans its
    /// runs from the imported ones (R1 in `BlockRules`). No tool makes a fact of this class, and no policy can allow
    /// one. The gym and BJJ plan that the owner approved is `plan`, also where a run had a part in a suggestion. The
    /// summaries that the owner allows apart are `summaries`, never this.
    case health
    /// Names, goals, and anything else the owner typed, also a question.
    case words
    /// F5-04c: the summaries of runs and workouts that the owner's second consent allows: a run's day, distance,
    /// duration, pace and average heart rate, and a workout's day, name, duration and average heart rate. Every fact
    /// of `get_runs` and `get_workout_figures` has it.
    case summaries
}

/// The raw value also says on the screen what a figure is.
public enum CoachFactKind: String, CaseIterable, Sendable {
    case today
    case blockName = "block name"
    case goal
    case blockVersion = "block version"
    case blockWeeks = "block length"
    case repsInReserve = "gym effort"
    case gymLimit = "gym time limit"
    case cannotTrain = "cannot train"
    case session
    case sessionState = "session state"
    case sessionMinutes = "planned time"
    case workout
    case workoutMinutes = "estimated time"
    case exercise
    case sessions
    case minutes = "time"
    case withoutTime = "sessions without time"
    case rated = "rated sessions"
    case load
    case workoutCount = "workouts"
    case bestSet = "best set"
    case estimate = "estimated 1RM"
    case coreDone = "core sessions done"
    case optionalDone = "optional sessions done"
    case extra = "not in the plan"
    case firstSet = "first best set"
    case lastSet = "last best set"
    case liftChange = "change"
    case alternativeCount = "alternatives"
    case alternative
    case checkedAtGym = "checked at the gym"
    case fits
    // F5-04c: a run or a finished workout is a row. Its first fact is its day; the others are about it.
    case runCount = "runs"
    case run
    case finishedWorkout = "finished workout"
    case workoutName = "workout name"
    case distance
    case duration
    case pace
    case averageHeartRate = "average heart rate"

    /// Its value says by itself what it is.
    var isName: Bool {
        switch self {
        case .blockName, .workout, .exercise, .alternative: return true
        default: return false
        }
    }
}

public enum CoachUnit: String, Sendable {
    case sessions, weeks, workouts, exercises, runs
}

public enum CoachValue: Equatable, Sendable {
    /// A name or a goal, in the owner's words.
    case text(String)
    case count(Int, CoachUnit)
    /// The version in force. Its number is not told: it would count the approvals, also those about running.
    case currentVersion
    case minutes(Int64)
    /// `SessionLoad`, in arbitrary units.
    case load(Int64)
    case set(weightGrams: Int64, reps: Int64, LoadConvention)
    case weight(grams: Int64, LoadConvention)
    case reserve(BlockEffort)
    case part(done: Int, planned: Int)
    case day(TrainingDay)
    case session(isCore: Bool, Sport)
    case state(BlockSessionState)
    case change(LiftChange, isInLighterWeek: Bool)
    case yesNo(Bool)
    /// Whether a workout fits in this many minutes.
    case fits(Bool, minutes: Int64)
    /// F5-04c: whole units, each at least 1.
    case metres(Int64)
    case seconds(Int64)
    case pace(secondsPerKm: Int64)
    case heartRate(bpm: Int64)
    /// Missing. Never 0.
    case notKnown

    /// With its unit, as the app's own screens write it.
    public var text: String {
        switch self {
        case .text(let words): return words
        case .count(let count, let unit): return "\(count) \(count == 1 ? String(unit.rawValue.dropLast()) : unit.rawValue)"
        case .currentVersion: return "current"
        case .minutes(let minutes): return ProgressText.minutes(minutes)
        case .load(let load): return ProgressText.load(load)
        case .set(weightGrams: let grams, reps: let reps, let convention): return ProgressText.set(grams, reps, convention)
        case .weight(grams: let grams, let convention): return ProgressText.weight(grams, convention)
        case .reserve(let effort): return BlockText.effort(effort)
        case .part(done: let done, planned: let planned): return "\(done) of \(planned)"
        case .day(let day): return BlockText.day(day)
        case .session(isCore: let isCore, let sport):
            return "\(isCore ? "core" : "optional") \(sport == .bjj ? "BJJ" : "gym") session"
        case .state(let state):
            switch state {
            case .done: return "done"
            case .toDo: return "to do"
            case .missed: return "missed"
            case .leftOut: return "optional, not done"
            }
        case .change(let change, isInLighterWeek: let isLighter):
            let word: String
            switch change {
            case .up: word = "up"
            case .down: word = "down"
            case .same: word = "same"
            case .mixed: word = "mixed"
            }
            return isLighter ? "\(word), lighter week" : word
        case .yesNo(let isSo): return isSo ? "yes" : "no"
        case .fits(let isSo, minutes: let minutes):
            return isSo ? "yes, in \(ProgressText.minutes(minutes))" : "no, not in \(ProgressText.minutes(minutes))"
        case .metres(let metres): return "\(metres) m"
        case .seconds(let seconds): return "\(seconds) s"
        case .pace(secondsPerKm: let seconds): return "\(seconds) s/km"
        case .heartRate(bpm: let bpm): return "\(bpm) bpm"
        case .notKnown: return "not known"
        }
    }
}

public struct CoachPeriod: Equatable, Sendable {
    public let first: TrainingDay
    public let last: TrainingDay

    init(_ first: TrainingDay, _ last: TrainingDay) {
        self.first = first
        self.last = last
    }

    /// "Wed 2 Dec", "30 Nov – 6 Dec".
    var text: String { first == last ? BlockText.day(first) : "\(BlockText.date(first)) – \(BlockText.date(last))" }
}

/// The record a fact names, for a later tool call or a change. It stays on the phone.
public enum CoachLink: Hashable, Sendable {
    case lift(LiftID)
    case workout(UUID)
    case version(blockID: UUID, number: Int64)
    case session(BlockSessionPlace)
}

public struct CoachFact: Equatable, Sendable {
    /// Unique in a conversation. Facts are numbered per call and per set of classes, so the IDs of one set say nothing
    /// about how many facts of another there are.
    public let id: String
    /// The tool call it came from, from 1.
    public let call: Int
    public let kind: CoachFactKind
    public let value: CoachValue
    public let classes: Set<CoachClass>
    /// Nil where there is no sport.
    public let sport: Sport?
    public let period: CoachPeriod?
    /// The ID of the fact with the name of what this one is about.
    public let about: String?
    /// That name, for the screen only.
    public let subject: String?
    /// The IDs of the records it was made from. They stay on the phone.
    public let sources: [String]
    public let link: CoachLink?

    /// As the app writes it in an answer. A figure always says what it is and when it was, so words around it cannot
    /// make another figure of it: "30 kg each × 8 (Press, best set, Mon 7 Dec)".
    public var shown: String {
        if kind.isName { return value.text }
        var details: [String] = []
        if let subject { details.append(subject) }
        if let sport { details.append(ProgressText.sport(sport)) }
        details.append(kind.rawValue)
        if let period { details.append(period.text) }
        return "\(value.text) (\(details.joined(separator: ", ")))"
    }
}

/// The facts of one tool call, in order.
struct CoachSheet {
    let call: Int
    private(set) var facts: [CoachFact] = []
    private var counts: [String: Int] = [:]

    init(call: Int) {
        self.call = call
    }

    /// `classes` is fixed per kind of fact and tool, and never depends on what was found.
    @discardableResult
    mutating func add(
        _ kind: CoachFactKind, _ value: CoachValue, _ classes: Set<CoachClass>, sport: Sport? = nil,
        period: CoachPeriod? = nil, about: CoachFact? = nil, sources: [String] = [], link: CoachLink? = nil
    ) -> CoachFact {
        let group = CoachClass.allCases.filter { item -> Bool in classes.contains(item) }
            .map { item -> String in String(item.rawValue.prefix(1)) }.joined()
        let number = (counts[group] ?? 0) + 1
        counts[group] = number
        let fact = CoachFact(
            id: "\(call)-\(group)-\(number)", call: call, kind: kind, value: value, classes: classes, sport: sport,
            period: period, about: about?.id, subject: about?.value.text, sources: sources, link: link)
        facts.append(fact)
        return fact
    }
}
