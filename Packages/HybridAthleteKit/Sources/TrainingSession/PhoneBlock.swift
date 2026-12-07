import Foundation
import TrainingStore

// F5-01: what the iPhone shows of a training block, without SwiftUI. Colour and icon say the sport and the
// state; every row also has the words for VoiceOver.

public enum BlockText {
    public static let couldNotRead = "Could not read the block"
    public static let notSaved = "Not saved. Try again."
    public static let changed = "The block changed. Open it again."
    /// Once on the review screen, and behind the info button of the week view.
    public static let caution = "Pain that stays, gets worse or sits in one spot: stop adding and get it checked."
    public static let choices = "Cautious choices, not proven best."
    public static let runs = "Runs are easy. Walk breaks are fine."
    public static let endQuestion = "End this block?"
    public static let endMeaning = "Today is its last day. Your training stays."
    public static let noBlockButton = "Plan a block"

    static let weekdayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    /// 0 is "Mon".
    public static func weekday(_ weekday: Int) -> String { String(weekdayName(weekday).prefix(3)) }

    /// 0 is "Monday".
    public static func weekdayName(_ weekday: Int) -> String { weekdayNames[((weekday % 7) + 7) % 7] }

    /// A `TrainingDay` has no time zone, so it is written out in UTC.
    private static var clock: PhoneClock { PhoneClock(timeZone: TimeZone(secondsFromGMT: 0) ?? .current) }

    /// "Wed 2 Dec".
    public static func day(_ day: TrainingDay) -> String { clock.day(day.utcMs) }

    /// "2 Dec".
    public static func date(_ day: TrainingDay) -> String { clock.dayAndMonth(day.utcMs) }

    /// "2–3 reps in reserve".
    public static func effort(_ effort: BlockEffort) -> String {
        if effort.low == effort.high { return PhoneWords.plural(effort.low, "rep in reserve", "reps in reserve") }
        return "\(effort.low)–\(effort.high) reps in reserve"
    }

    /// Why a draft, an edit or an approval was refused.
    public static func problem(_ problem: BlockProblem) -> String {
        switch problem {
        case .noFreeDay(week: let week): return "Week \(week) needs a free day."
        case .tooManySessions(let day): return "Two sessions a day at most: \(self.day(day))."
        case .longRunAfterLongRun(let day): return "No long run right after another: \(self.day(day))."
        case .gymTooLong(let day, minutes: let minutes, limit: let limit):
            return "Gym takes about \(minutes) min, the limit is \(limit): \(self.day(day))."
        case .tooMuchRunning(week: let week, minutes: let minutes, ceiling: let ceiling):
            return "Week \(week) has \(minutes) min of running. The most is \(ceiling)."
        case .noSessions: return "Add a session."
        case .unknownWorkout(let day): return "Pick another workout: \(self.day(day))."
        case .outOfRange: return "Check the minutes."
        case .runMinutesNeeded: return "Set your running per week."
        case .notFromToday: return "Choose a day from today."
        case .changesEarlierDays: return changed
        case .anotherBlockIsActive: return "End the current block first."
        case .overlapsEndedBlock: return "Choose a later start."
        }
    }

    /// Why nothing was stored.
    static func reason(_ error: any Error) -> String {
        if let problem = error as? BlockProblem { return self.problem(problem) }
        if case .conflict? = error as? StoreError { return changed }
        return PlanWords.reason(error)
    }
}

/// What the rows need to know of workouts: the library's, and those a draft would add.
struct BlockWorkouts {
    private var names: [UUID: String] = [:]
    private var minutes: [UUID: Int64] = [:]
    private var archived: Set<UUID> = []

    init(_ library: PlanLibrary?, new: [BlockNewWorkout] = []) {
        for workout in library?.workouts ?? [] {
            names[workout.id] = workout.details.name
            minutes[workout.id] = GymEstimate.minutes(workout.details.lines)
            if workout.isArchived { archived.insert(workout.id) }
        }
        for workout in new {
            names[workout.details.id] = workout.details.name
            minutes[workout.details.id] = GymEstimate.minutes(workout.details.lines)
        }
    }

    func title(_ activity: BlockActivity) -> String {
        switch activity {
        case .gym(workoutID: let id): return names[id] ?? ProgressText.sport(.gym)
        case .run(isLong: let isLong, minutes: _): return isLong ? "Long run" : "Easy run"
        case .bjj: return ProgressText.sport(.bjj)
        }
    }

    /// "About 45 min", "25 min", "60 + 30 min". A workout that was archived since says so (B9).
    func detail(_ activity: BlockActivity) -> String {
        switch activity {
        case .gym(workoutID: let id):
            let time = "About \(minutes[id] ?? 0) min"
            return archived.contains(id) ? "\(time) · Archived" : time
        case .run(isLong: _, minutes: let minutes): return "\(minutes) min"
        case .bjj(classMinutes: let inClass, sparringMinutes: let sparring):
            if inClass == 0 { return "\(sparring) min sparring" }
            return sparring == 0 ? "\(inClass) min" : "\(inClass) + \(sparring) min"
        }
    }

    func extraTitle(_ record: BlockRecord) -> String {
        switch record.sport {
        case .gym: return record.libraryWorkoutID.flatMap { id -> String? in names[id] } ?? ProgressText.sport(.gym)
        case .running: return "Run"
        case .bjj: return ProgressText.sport(.bjj)
        }
    }
}

/// How a session is drawn.
public enum PhoneBlockState: Equatable, Sendable {
    case done, toDo, missed
    /// Optional, on a day that is over.
    case leftOut
    /// Training the block did not ask for.
    case extra
}

public struct PhoneBlockRow: Equatable, Sendable {
    public let sport: Sport
    public let title: String
    public let detail: String
    public let state: PhoneBlockState
    public let isOptional: Bool
    /// "Done", "Done Tue", "To do", "Missed", "Optional", "Extra".
    public let stateText: String
    /// What `Start on watch` asks for. Only for a gym session still to do whose workout the plan has.
    public let plannedSessionID: UUID?

    public var accessibilityText: String {
        var parts = [title, detail]
        if isOptional, stateText != Self.optional { parts.append(Self.optional) }
        parts.append(stateText)
        return parts.joined(separator: ", ")
    }

    static let optional = "Optional"

    /// `doneOn`: the day of what fulfilled it.
    static func make(
        _ session: BlockSession, _ result: BlockSessionState, doneOn: TrainingDay?, on day: TrainingDay,
        workouts: BlockWorkouts, startable: [UUID: UUID]
    ) -> PhoneBlockRow {
        let state: PhoneBlockState
        let text: String
        switch result {
        case .done:
            state = .done
            let other = doneOn.flatMap { done -> String? in done == day ? nil : BlockText.weekday(done.weekday) }
            text = other.map { name -> String in "Done \(name)" } ?? "Done"
        case .toDo:
            state = .toDo
            text = session.isCore ? "To do" : optional
        case .missed:
            state = .missed
            text = "Missed"
        case .leftOut:
            state = .leftOut
            text = optional
        }
        let planned = state == .toDo ? session.workoutID.flatMap { id -> UUID? in startable[id] } : nil
        return PhoneBlockRow(
            sport: session.activity.sport, title: workouts.title(session.activity),
            detail: workouts.detail(session.activity), state: state, isOptional: !session.isCore, stateText: text,
            plannedSessionID: planned)
    }

    static func extra(_ record: BlockRecord, workouts: BlockWorkouts) -> PhoneBlockRow {
        PhoneBlockRow(
            sport: record.sport, title: workouts.extraTitle(record), detail: "Not in the plan", state: .extra,
            isOptional: false, stateText: "Extra", plannedSessionID: nil)
    }
}

public struct PhoneBlockDay: Equatable, Identifiable, Sendable {
    public let day: TrainingDay
    public let isToday: Bool
    /// The sessions in the order of the day.
    public let sessions: [PhoneBlockRow]
    public let extras: [PhoneBlockRow]

    public var id: Int64 { day.number }
    public var weekday: String { BlockText.weekday(day.weekday) }
    public var date: String { BlockText.date(day) }
    public var isFree: Bool { sessions.isEmpty && extras.isEmpty }

    /// "Monday, Gym A, About 45 min, Done".
    public var accessibilityText: String {
        let name = isToday ? "Today" : BlockText.weekdayName(day.weekday)
        if isFree { return "\(name), free" }
        return ([name] + (sessions + extras).map { row -> String in row.accessibilityText }).joined(separator: ", ")
    }
}

public struct PhoneBlockWeek: Equatable, Identifiable, Sendable {
    /// From 1.
    public let number: Int
    /// "Week 2 of 6".
    public let title: String
    /// "7 Dec – 13 Dec".
    public let dates: String
    /// "2–3 reps in reserve".
    public let effort: String
    public let days: [PhoneBlockDay]

    public var id: Int { number }

    static func title(_ number: Int, of count: Int) -> String { "Week \(number) of \(count)" }

    static func make(_ plan: BlockPlan, _ number: Int, days: [PhoneBlockDay]) -> PhoneBlockWeek {
        let first = plan.startDay.adding(7 * (number - 1))
        return PhoneBlockWeek(
            number: number, title: title(number, of: plan.weekCount),
            dates: "\(BlockText.date(first)) – \(BlockText.date(first.adding(6)))",
            effort: BlockText.effort(plan.efforts[number - 1]), days: days)
    }
}

/// The active block: the card on Plan, the week view, and today's rows.
public struct PhoneBlock: Equatable, Sendable {
    public let blockID: UUID
    public let name: String
    public let goal: String?
    /// "Week 2 of 6", or "Starts Mon 14 Dec".
    public let line: String
    public let weeks: [PhoneBlockWeek]
    /// The week of today, or the first one before the start. From 1.
    public let currentWeek: Int
    /// Today's sessions. Empty on a free day and before the start.
    public let today: [PhoneBlockRow]

    /// The week the card on Plan shows.
    public var cardWeek: PhoneBlockWeek { weeks[currentWeek - 1] }

    /// "Training block, Week 2 of 6, 3 done, 1 missed, 2 to do".
    public var cardAccessibilityText: String {
        let states = cardWeek.days.flatMap { day -> [PhoneBlockState] in
            day.sessions.map { row -> PhoneBlockState in row.state }
        }
        let counts: [(PhoneBlockState, String)] = [(.done, "done"), (.missed, "missed"), (.toDo, "to do")]
        var parts = [name, line]
        for (state, word) in counts {
            let count = states.filter { item -> Bool in item == state }.count
            if count > 0 { parts.append("\(count) \(word)") }
        }
        return parts.joined(separator: ", ")
    }

    /// Nil without an active block. Ended blocks and blocks that are over are kept, not shown.
    public static func make(_ read: BlockStoreRead, library: PlanLibrary?, nowMs: Int64, clock: PhoneClock) -> PhoneBlock? {
        let timeZone = clock.calendar.timeZone
        let today = TrainingDay(nowMs, timeZone: timeZone)
        guard let block = read.active(on: today) else { return nil }
        let workouts = BlockWorkouts(library)
        let plan = block.plan
        let days = BlockResults.days(block, records: read.records, today: today, timeZone: timeZone)
            .map { result -> PhoneBlockDay in
                PhoneBlockDay(
                    day: result.day, isToday: result.day == today,
                    sessions: result.sessions.map { item -> PhoneBlockRow in
                        PhoneBlockRow.make(
                            item.session, item.state, doneOn: item.recordDay, on: result.day, workouts: workouts,
                            startable: read.startable)
                    },
                    extras: result.extras.map { record -> PhoneBlockRow in PhoneBlockRow.extra(record, workouts: workouts) })
            }
        let weeks = (1...block.weekCount).map { number -> PhoneBlockWeek in
            PhoneBlockWeek.make(plan, number, days: Array(days[(7 * number - 7)..<(7 * number)]))
        }
        let hasBegun = today >= block.startDay
        let current = hasBegun ? today.days(since: block.startDay) / 7 + 1 : 1
        return PhoneBlock(
            blockID: block.id, name: plan.name, goal: plan.goal,
            line: hasBegun
                ? PhoneBlockWeek.title(current, of: block.weekCount) : "Starts \(BlockText.day(block.startDay))",
            weeks: weeks, currentWeek: current,
            today: days.first { day -> Bool in day.isToday }?.sessions ?? [])
    }
}

public enum BlockEndOutcome: Equatable, Sendable {
    case ended
    case refused(String)

    /// Ends the block. Ending one that has ended is the same end.
    public static func end(
        _ blockID: UUID, on store: AppDatabase?, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) -> BlockEndOutcome {
        guard let store else { return .refused(BlockText.notSaved) }
        do {
            try store.endBlock(blockID, timeZone: timeZone, nowMs: nowMs)
            return .ended
        } catch {
            return .refused(BlockText.notSaved)
        }
    }
}

extension PhoneToday {
    /// The next-up card with a block: the workout that was asked for last while that start is open, so
    /// `Try again` never starts another one; otherwise today's first gym session still to do; otherwise as
    /// without a block. Nil whenever `nextUp` is: nothing can be started then.
    public func nextUpCard(_ plans: [PhonePlannedSession], block: [PhoneBlockRow], asked: UUID?) -> PhoneNextUpCard? {
        guard let usual = nextUp else { return nil }
        let wanted = [asked, block.compactMap { row -> UUID? in row.plannedSessionID }.first]
        for id in wanted.compactMap({ id -> UUID? in id }) {
            if let plan = plans.first(where: { plan -> Bool in plan.plannedSessionID == id }) {
                return PhoneNextUpCard.make(plan)
            }
        }
        return usual
    }
}
