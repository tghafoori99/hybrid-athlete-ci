import Foundation
import TrainingStore

// F5-01: the set-up, the review and the editing of a block, without SwiftUI. All of it is a value on
// screen: only `BlockEditor.approve` stores anything (B1), and the store checks everything again (B4).

/// The set-up form: the questions, and what the phone already knows.
public struct PhoneBlockSetup: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var setup: BlockSetup
    public let startChoices: [TrainingDay]
    /// Week 1's running from the imported runs (rule R1). Nil: the owner is asked.
    public let recentRunMinutes: Int64?

    public init(
        _ read: BlockStoreRead, runs: PhoneRuns?, nowMs: Int64, timeZone: TimeZone = .current, id: UUID = UUID()
    ) {
        self.id = id
        let today = TrainingDay(nowMs, timeZone: timeZone)
        startChoices = read.startChoices(today: today)
        recentRunMinutes = runs.flatMap { runs -> Int64? in
            BlockRules.recentRunMinutes(runs.ledger, isConnected: runs.isConnected, today: today, timeZone: timeZone)
        }
        setup = BlockSetup(startDay: startChoices[0])
        setup.weeklyRunMinutes = recentRunMinutes
    }

    /// Under the minutes.
    public var runMinutesSource: String {
        guard let recentRunMinutes else { return "Your usual week, at most 90." }
        return setup.weeklyRunMinutes == recentRunMinutes ? "From your last 4 weeks." : "Your last 4 weeks: \(recentRunMinutes)."
    }

    public var runMinutesText: String {
        setup.weeklyRunMinutes.map { minutes -> String in "\(minutes) min" } ?? PhoneText.dash
    }

    /// 5 minutes more or less. From nothing given, the first step is the least.
    public mutating func stepRunMinutes(_ steps: Int64) {
        let range = BlockRules.runStartRange
        let next = setup.weeklyRunMinutes.map { minutes -> Int64 in minutes + 5 * steps } ?? range.lowerBound
        setup.weeklyRunMinutes = min(max(next, range.lowerBound), range.upperBound)
    }

    public enum Outcome: Equatable, Sendable {
        case review(BlockEditor)
        case refused(String)
    }

    /// The draft to review, or the short reason there is none. Stores nothing.
    public func draft(_ library: PlanLibrary, blockID: UUID = UUID(), versionID: UUID = UUID()) -> Outcome {
        do {
            let draft = try BlockRules.draft(setup, library: library, blockID: blockID, versionID: versionID)
            return .review(BlockEditor(new: draft, library: library))
        } catch {
            return .refused(BlockText.reason(error))
        }
    }
}

public enum BlockApproveOutcome: Equatable, Sendable {
    case approved
    /// Nothing was stored: why, in a few words.
    case refused(String)
}

/// A workout to pick for a gym session.
public struct BlockWorkoutChoice: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// "About 45 min".
    public let detail: String
}

/// A workout the draft would add to the library, to look at before approval.
public struct BlockNewWorkoutLines: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// "About 40 min · 3 sets fewer, to fit".
    public let detail: String
    public let exercises: [PhoneLine]
}

/// A draft on screen. An edit that would break a hard limit changes nothing and says why; one that leaves a
/// problem that was already there is allowed, so a block can be repaired step by step.
public struct BlockEditor: Equatable, Identifiable, Sendable {
    public private(set) var draft: BlockDraft
    /// The plan as approved. Nil for a new block.
    private let approved: BlockPlan?
    /// The first day a change can count from.
    public let firstDay: TrainingDay
    private let library: PlanLibrary

    public var id: UUID { draft.versionID }
    public var isNew: Bool { approved == nil }
    public var plan: BlockPlan { draft.plan }

    public init(new draft: BlockDraft, library: PlanLibrary) {
        self.draft = draft
        approved = nil
        firstDay = draft.effectiveDay
        self.library = library
    }

    /// A change to `block`, from today or its start. Nil when it is not active any more.
    public init?(
        editing block: TrainingBlock, library: PlanLibrary, nowMs: Int64, timeZone: TimeZone = .current,
        versionID: UUID = UUID()
    ) {
        let today = TrainingDay(nowMs, timeZone: timeZone)
        guard block.isActive(on: today), let newest = block.versions.last else { return nil }
        let plan = block.plan
        approved = plan
        firstDay = max(today, block.startDay)
        self.library = library
        draft = BlockDraft(
            blockID: block.id, versionID: versionID, basedOn: newest.number, effectiveDay: firstDay, plan: plan)
    }

    // MARK: What is on screen

    public var name: String {
        get { draft.plan.name }
        set { draft.plan.name = newValue }
    }

    public var goal: String {
        get { draft.plan.goal ?? "" }
        set { draft.plan.goal = newValue.isEmpty ? nil : newValue }
    }

    private func problems(_ plan: BlockPlan) -> [BlockProblem] {
        BlockRules.problems(plan, from: draft.effectiveDay, minutes: draft.gymMinutes(library))
    }

    /// The first thing in the way of an approval.
    public var problem: String? { problems(draft.plan).first.map { problem -> String in BlockText.problem(problem) } }

    public var canApprove: Bool { draft.plan != approved && problems(draft.plan).isEmpty }

    public var weeks: [PhoneBlockWeek] {
        let workouts = BlockWorkouts(library, new: draft.newWorkouts)
        return (1...plan.weekCount).map { number -> PhoneBlockWeek in
            let days = (0..<7).map { weekday -> PhoneBlockDay in
                let day = plan.startDay.adding(7 * (number - 1) + weekday)
                let rows = sessions(on: day).map { session -> PhoneBlockRow in
                    PhoneBlockRow.make(session, .toDo, doneOn: nil, on: day, workouts: workouts, startable: [:])
                }
                return PhoneBlockDay(day: day, isToday: false, sessions: rows, extras: [])
            }
            return PhoneBlockWeek.make(plan, number, days: days)
        }
    }

    /// The workouts an approval adds to the library.
    public var newWorkouts: [BlockNewWorkoutLines] {
        let used = Set(plan.days.joined().compactMap { session -> UUID? in session.workoutID })
        return draft.newWorkouts.filter { item -> Bool in used.contains(item.details.id) }.map { item -> BlockNewWorkoutLines in
            let dropped = PhoneWords.plural(item.droppedSets, "set", "sets")
            let time = "About \(GymEstimate.minutes(item.details.lines)) min"
            let exercises = item.details.lines.map { line -> PhoneLine in
                let exercise = library.exercise(line.exerciseID)?.details ?? BlockTemplate.exercise(line.exerciseID)
                return PhoneLine(title: exercise?.name ?? line.exerciseID, detail: PlanWords.line(line))
            }
            return BlockNewWorkoutLines(
                id: item.details.id, name: item.details.name,
                detail: item.droppedSets == 0 ? time : "\(time) · \(dropped) fewer, to fit", exercises: exercises)
        }
    }

    /// Workouts in use that the library has in its pickers, and this draft's new ones.
    public var workoutChoices: [BlockWorkoutChoice] {
        let own = library.workouts.filter { workout -> Bool in !workout.isArchived && !workout.details.lines.isEmpty }
            .map { workout -> WorkoutDetails in workout.details }
        return (own + draft.newWorkouts.map { item -> WorkoutDetails in item.details }).map { details -> BlockWorkoutChoice in
            BlockWorkoutChoice(
                id: details.id, name: details.name, detail: "About \(GymEstimate.minutes(details.lines)) min")
        }
    }

    public func sessions(on day: TrainingDay) -> [BlockSession] {
        let index = day.days(since: plan.startDay)
        return plan.days.indices.contains(index) ? plan.days[index] : []
    }

    /// Days before the change counts are as approved and cannot be edited.
    public func canEdit(_ day: TrainingDay) -> Bool { day >= draft.effectiveDay && day < plan.endDay }

    // MARK: Edits. Each returns nil, or why nothing changed.

    /// From which day the change counts. Days before it go back to what was approved.
    public mutating func setEffectiveDay(_ day: TrainingDay) -> String? {
        guard let approved, day >= firstDay, day < plan.endDay else { return BlockText.problem(.notFromToday) }
        var next = draft
        next.effectiveDay = day
        let count = day.days(since: plan.startDay)
        next.plan.days.replaceSubrange(0..<count, with: approved.days[0..<count])
        next.plan.efforts.replaceSubrange(0..<(count / 7), with: approved.efforts[0..<(count / 7)])
        draft = next
        return nil
    }

    public mutating func setEffort(_ effort: BlockEffort, week: Int) -> String? {
        edit { plan -> Void in plan.efforts[week - 1] = effort }
    }

    /// The longest gym time of a weekday, 0 for Monday.
    public mutating func setGymLimit(_ minutes: Int64, weekday: Int) -> String? {
        edit { plan -> Void in plan.gymLimits[weekday] = minutes }
    }

    /// `later`: also on this weekday of the later weeks.
    public mutating func add(_ session: BlockSession, on day: TrainingDay, later: Bool) -> String? {
        edit(day, later: later) { week, isFirst -> Void in
            let isThere = week[day.weekday].contains { item -> Bool in Self.isAlike(item, session) }
            if isFirst || !isThere { week[day.weekday].append(session) }
        }
    }

    /// In later weeks a run keeps its own minutes: they grow by week.
    public mutating func replace(_ index: Int, on day: TrainingDay, with session: BlockSession, later: Bool) -> String? {
        guard let old = find(index, on: day) else { return BlockText.changed }
        return edit(day, later: later) { week, isFirst -> Void in
            guard let place = Self.place(of: old, index, in: week[day.weekday], isFirst: isFirst) else { return }
            var next = session
            if !isFirst, case .run(isLong: _, minutes: let minutes) = week[day.weekday][place].activity,
               case .run(isLong: let isLong, minutes: _) = session.activity
            {
                next.activity = .run(isLong: isLong, minutes: minutes)
            }
            week[day.weekday][place] = next
        }
    }

    public mutating func remove(_ index: Int, on day: TrainingDay, later: Bool) -> String? {
        guard let old = find(index, on: day) else { return BlockText.changed }
        return edit(day, later: later) { week, isFirst -> Void in
            guard let place = Self.place(of: old, index, in: week[day.weekday], isFirst: isFirst) else { return }
            week[day.weekday].remove(at: place)
        }
    }

    /// To another day of the same week.
    public mutating func move(_ index: Int, from day: TrainingDay, to weekday: Int, later: Bool) -> String? {
        guard let old = find(index, on: day), (0..<7).contains(weekday) else { return BlockText.changed }
        guard canEdit(day.monday.adding(weekday)) else { return BlockText.problem(.notFromToday) }
        return edit(day, later: later) { week, isFirst -> Void in
            guard let place = Self.place(of: old, index, in: week[day.weekday], isFirst: isFirst) else { return }
            let moved = week[day.weekday].remove(at: place)
            week[weekday].append(moved)
        }
    }

    /// The other order of a day with two sessions.
    public mutating func swapOrder(on day: TrainingDay, later: Bool) -> String? {
        let order = sessions(on: day)
        return edit(day, later: later) { week, _ -> Void in
            let sessions = week[day.weekday]
            // A later week that already has the new order keeps it.
            guard sessions.count == 2, order.count == 2, Self.isAlike(sessions[0], order[0]) else { return }
            week[day.weekday] = [sessions[1], sessions[0]]
        }
    }

    private func find(_ index: Int, on day: TrainingDay) -> BlockSession? {
        let found = sessions(on: day)
        return found.indices.contains(index) ? found[index] : nil
    }

    /// The same session in another week: the same workout, the same kind of run, or BJJ.
    private static func isAlike(_ one: BlockSession, _ other: BlockSession) -> Bool {
        switch (one.activity, other.activity) {
        case (.gym(workoutID: let first), .gym(workoutID: let second)): return first == second
        case (.run(isLong: let first, minutes: _), .run(isLong: let second, minutes: _)): return first == second
        case (.bjj, .bjj): return true
        default: return false
        }
    }

    private static func place(of old: BlockSession, _ index: Int, in sessions: [BlockSession], isFirst: Bool) -> Int? {
        isFirst ? index : sessions.firstIndex { item -> Bool in isAlike(item, old) }
    }

    /// Applies `change` to the week of `day`, and to each later one when asked.
    private mutating func edit(
        _ day: TrainingDay, later: Bool, _ change: (inout [[BlockSession]], Bool) -> Void
    ) -> String? {
        guard canEdit(day) else { return BlockText.problem(.notFromToday) }
        let first = day.days(since: plan.startDay) / 7
        let last = later ? plan.weekCount - 1 : first
        return edit { plan -> Void in
            for number in first...last {
                let range = (7 * number)..<(7 * number + 7)
                var week = Array(plan.days[range])
                change(&week, number == first)
                plan.days.replaceSubrange(range, with: week)
            }
        }
    }

    private mutating func edit(_ change: (inout BlockPlan) -> Void) -> String? {
        var next = draft.plan
        change(&next)
        let before = problems(draft.plan)
        for problem in problems(next) where !before.contains(where: { old -> Bool in Self.isNoWorse(problem, than: old) }) {
            // Taking the last session away is a step on the way to another one; approval still needs one.
            if problem != .noSessions { return BlockText.problem(problem) }
        }
        draft.plan = next
        return nil
    }

    private static func isNoWorse(_ new: BlockProblem, than old: BlockProblem) -> Bool {
        switch (new, old) {
        case (.gymTooLong(let day, minutes: let minutes, limit: let limit),
              .gymTooLong(let oldDay, minutes: let oldMinutes, limit: let oldLimit)):
            return day == oldDay && minutes - limit <= oldMinutes - oldLimit
        case (.tooMuchRunning(week: let week, minutes: let minutes, ceiling: _),
              .tooMuchRunning(week: let oldWeek, minutes: let oldMinutes, ceiling: _)):
            return week == oldWeek && minutes <= oldMinutes
        default: return new == old
        }
    }

    // MARK: Approval

    /// The only call that stores a block. A second tap is the same approval (B1).
    public func approve(
        to store: AppDatabase?, timeZone: TimeZone = .current, nowMs: Int64 = WallClock.nowMs()
    ) -> BlockApproveOutcome {
        guard let store else { return .refused(BlockText.notSaved) }
        do {
            try store.approveBlock(draft, timeZone: timeZone, nowMs: nowMs)
            return .approved
        } catch {
            return .refused(BlockText.reason(error))
        }
    }
}

extension BlockEditor {
    /// Gym effort to pick for a week, hardest first.
    public static let effortChoices: [BlockEffort] = (0...4).flatMap { low -> [BlockEffort] in
        (0...2).map { more -> BlockEffort in BlockEffort(Int64(low), Int64(low + more)) }
    }

    /// The days a change can count from.
    public var effectiveDayChoices: [TrainingDay] {
        (0..<plan.endDay.days(since: firstDay)).map { offset -> TrainingDay in firstDay.adding(offset) }
    }

    /// The week of the first day that can be edited. From 1.
    public var firstWeek: Int { draft.effectiveDay.days(since: plan.startDay) / 7 + 1 }
}
