import Foundation

// F5-02: one change to the rest of the block, offered when a week goes differently. Pure: the same facts give
// the same suggestion (A6). A suggestion is only a draft of F5-01 with a reason. It is stored by F5-01's
// approval and by nothing else (A1), and every rule has an ID and one sentence of reason.
//
// These are conservative programming choices, not proven optima. No study says that a missed session is best
// done two days later or that 7 easier days are the right number, and nothing here judges health. The rules
// follow `docs/research-handover.md` 5.5 to 5.8: replan the week that is left, never stack, never run more.

public enum SuggestionRule: String, CaseIterable, Sendable {
    case dayFallsAway = "S1"
    case missedSession = "S2"
    case runningNotKeptUp = "S3"
    case takeItEasier = "S4"

    public var reason: String {
        switch self {
        case .dayFallsAway: return "You have less time that day, and core training goes first."
        case .missedSession: return "A free day is left this week, so nothing is stacked."
        case .runningNotKeptUp: return "Last week had under half of its running, so it holds before it grows."
        case .takeItEasier: return "7 days without optional sessions, with easier gym work and short runs."
        }
    }
}

/// What the owner said about a day.
public enum BlockDayMark: Hashable, Sendable {
    case cannotTrain
    /// The gym time of that day, in minutes: one of `gymTimes`.
    case gymTime(Int64)

    public static let gymTimes: [Int64] = [30, 45, 60]
    /// How many days can be marked, today included.
    public static let dayCount = 14
}

public struct BlockMarkedDay: Hashable, Sendable {
    public let day: TrainingDay
    public let mark: BlockDayMark
    /// A day that is marked anew gets its suggestion again, also after `Not now`.
    public let markedAtMs: Int64
}

/// Everything a suggestion is made from, read in one transaction. An approval reads it again in its own (A2).
public struct BlockFacts: Equatable, Sendable {
    /// The time a version approved from these facts gets. Which record counts for which session depends on it.
    public let nowMs: Int64
    public let today: TrainingDay
    public let timeZone: TimeZone
    /// The active one, with every version.
    public let block: TrainingBlock
    /// Every day of it as of `today`.
    public let results: [BlockDayResult]
    /// From today on, in order.
    public let marks: [BlockMarkedDay]
    /// Exercises and workouts only: what the watch said about the plan is no fact here.
    public let library: PlanLibrary
    /// The workouts that came from an approval and were never edited.
    public let asApproved: Set<UUID>
    /// The day runs were last read from Health. Nil when they are not connected, or none was ever read: Health
    /// does not say whether it may be read, so no runs can also mean no access.
    public let runsReadOn: TrainingDay?
    /// The counted running of last week. Nil when a run has no duration.
    public let lastWeekRunMs: Int64?
    /// Runs that were done can be missing: connected or restored, and no read of Health has come to its end since; or
    /// restored, and no run has come back at all, or not one that had a plan.
    public let awaitsRuns: Bool
    /// The day before the block was the last one of another block and had a long run (L3).
    public let followsLongRun: Bool
    /// `Not now`, by `BlockSuggestion.key`.
    public let declined: Set<String>
    /// Where approved suggestions put the sessions of a day, in the order of approval.
    public let moves: [BlockMove]
    /// The versions that came from `Take it easier`.
    public let eased: Set<UUID>
    /// UI2-5, D-V2-01: the stored typical efforts, read with the facts, so that a suggestion's planned load is worked
    /// out as Today, Plan and Progress work it out. No rule uses them.
    public let typicalEfforts: TypicalEffort
}

/// The running of a week, counted from 1, as the rules count it.
public struct BlockWeekMinutes: Equatable, Sendable {
    public let week: Int
    public let before: Int64
    public let after: Int64
}

public enum BlockSuggestionChange: Equatable, Sendable {
    /// `without`: what is taken out of the same day.
    case move([BlockSession], to: TrainingDay, without: [BlockSession])
    case drop([BlockSession], on: TrainingDay)
    case shorterGym(on: TrainingDay)
    /// The weeks that change, this one first.
    case holdRunning([BlockWeekMinutes])
    case easier
}

/// A change to look at. It is approved as it is or not at all: the approval makes it again, and everything in
/// here has to come out the same.
public struct BlockSuggestion: Equatable, Sendable {
    /// A suggestion is approved on the day it was shown. Not part of the key.
    public let madeOn: TrainingDay
    public let rule: SuggestionRule
    public let change: BlockSuggestionChange
    public let before: BlockPlan
    public let draft: BlockDraft
    /// The library's workouts on the days that change, before or after.
    public let workouts: [WorkoutDetails]
    /// The day whose sessions it plans for another one. Only with a `move`.
    public let movedFrom: TrainingDay?
    /// The same for the same suggestion on every read, whatever the draft's IDs are. `Not now` is stored by it.
    public let key: String

    /// The day it plans them for.
    var movedTo: TrainingDay? {
        if case .move(_, to: let day, without: _) = change { return day }
        return nil
    }
}

public enum BlockSuggestions {
    /// The one to show, or nil: first a marked day, then a missed session, then running (A6). `versionID` is the
    /// draft's, as in `BlockRules.draft`.
    public static func next(_ facts: BlockFacts, versionID: UUID = UUID()) -> BlockSuggestion? {
        SuggestionMaker(facts, versionID: versionID)?.next()
    }

    /// What `Take it easier` opens. Nil when there is nothing to make easier.
    public static func easier(_ facts: BlockFacts, versionID: UUID = UUID()) -> BlockSuggestion? {
        SuggestionMaker(facts, versionID: versionID)?.easier()
    }
}

extension PlanLibrary {
    /// Its workouts on the days that differ between two plans of a block, before or after.
    public func details(changing before: BlockPlan, to after: BlockPlan) -> [WorkoutDetails] {
        var used = Set<UUID>()
        for (one, other) in zip(before.days, after.days) where one != other {
            used.formUnion((one + other).compactMap { session -> UUID? in session.workoutID })
        }
        return workouts.map { workout -> WorkoutDetails in workout.details }
            .filter { details -> Bool in used.contains(details.id) }
    }
}

/// F5-03 uses its checks for a change that did not come from a rule (`BlockSteps`).
struct SuggestionMaker {
    private let facts: BlockFacts
    private let versionID: UUID
    private let block: TrainingBlock
    private let plan: BlockPlan
    private let newest: BlockVersion
    /// The days with any training, and those with a session that is done. No suggestion touches them (A4).
    private let trained: Set<TrainingDay>
    /// The first day of the change: today, or tomorrow when today is one of `trained`.
    private let start: TrainingDay

    /// Nil when nothing can be suggested: the block or its newest version has not begun, the block is as good as
    /// over, or runs that were done may be missing. The last one also holds for a change to another sport, which
    /// could give such a run to another session once it is there.
    init?(_ facts: BlockFacts, versionID: UUID) {
        let plan = facts.block.plan
        let today = facts.today
        let hasRuns = plan.days.joined().contains { session -> Bool in session.runMinutes > 0 }
        guard let newest = facts.block.versions.last, newest.effectiveDay <= today, !(facts.awaitsRuns && hasRuns)
        else { return nil }
        var trained = Set<TrainingDay>()
        for result in facts.results {
            if !result.extras.isEmpty { trained.insert(result.day) }
            for recordDay in result.sessions.compactMap({ item -> TrainingDay? in item.recordDay }) {
                trained.insert(result.day)
                trained.insert(recordDay)
            }
        }
        let start = trained.contains(today) ? today.adding(1) : today
        guard start < plan.endDay else { return nil }
        self.facts = facts
        self.versionID = versionID
        self.block = facts.block
        self.plan = plan
        self.newest = newest
        self.trained = trained
        self.start = start
    }

    func next() -> BlockSuggestion? {
        for mark in facts.marks {
            if let found = offered(dayFallsAway(mark)) { return found }
        }
        for day in missedDays() {
            if let found = offered(missedSessions(day)) { return found }
        }
        return offered(runningNotKeptUp())
    }

    private func offered(_ suggestion: BlockSuggestion?) -> BlockSuggestion? {
        guard let suggestion, !facts.declined.contains(suggestion.key) else { return nil }
        return suggestion
    }

    // MARK: What every suggestion has to keep

    /// The draft for `next`, or nil when it would break a hard limit (A3) or change what a record has fulfilled (A4).
    func draft(_ next: BlockPlan, new: [BlockNewWorkout] = []) -> BlockDraft? {
        let draft = BlockDraft(
            blockID: block.id, versionID: versionID, basedOn: newest.number, effectiveDay: start, plan: next,
            newWorkouts: new)
        let problems = BlockRules.problems(next, from: start, seconds: draft.gymSeconds(facts.library))
        let startsWithLongRun = next.days[0].contains { session -> Bool in session.isLongRun }
        guard problems.isEmpty, !(facts.followsLongRun && startsWithLongRun), keepsRecords(draft) else { return nil }
        return draft
    }

    /// The suggestion for `next`, or nil when it changes nothing or has no draft.
    private func make(
        _ rule: SuggestionRule, _ change: BlockSuggestionChange, _ next: BlockPlan, about: [String] = [],
        new: [BlockNewWorkout] = [], movedFrom: TrainingDay? = nil
    ) -> BlockSuggestion? {
        guard next != plan, let draft = self.draft(next, new: new) else { return nil }

        var key = [rule.rawValue, newest.id.uuidString] + about
        for index in plan.days.indices where next.days[index] != plan.days[index] {
            let after = next.days[index].map { session -> String in text(session, new) }
            key.append("\(index):" + after.joined(separator: "+"))
        }
        return BlockSuggestion(
            madeOn: facts.today, rule: rule, change: change, before: plan, draft: draft,
            workouts: facts.library.details(changing: plan, to: next), movedFrom: movedFrom, key: key.joined(separator: " "))
    }

    /// A session in the key. A new workout has another ID each time, so its name stands for it.
    private func text(_ session: BlockSession, _ new: [BlockNewWorkout]) -> String {
        switch session.activity {
        case .gym(workoutID: let id):
            return new.first { item -> Bool in item.details.id == id }?.details.name ?? id.uuidString
        case .run(isLong: let isLong, minutes: let minutes): return "\(isLong ? "long" : "easy")\(minutes)"
        case .bjj: return "bjj"
        }
    }

    private struct Fulfilled: Equatable {
        let record: UUID
        let day: TrainingDay
        let place: Int
        let session: BlockSession
    }

    /// After the approval each record would fulfil the session it fulfils now, worked out by F5-01's own rules: a
    /// new version frees the records of the days it replaces and ends Apple's links to their runs, so the nearest
    /// day could give one to another session.
    private func keepsRecords(_ draft: BlockDraft) -> Bool {
        let version = BlockRecords.makeVersion(
            draft, words: (name: plan.name, goal: plan.goal), approvedAtMs: facts.nowMs)
        let after = TrainingBlock(
            id: block.id, startDay: block.startDay, weekCount: block.weekCount, versions: block.versions + [version],
            end: nil)
        var records: [BlockRecord] = []
        for result in facts.results {
            records += result.extras
            records += result.sessions.compactMap { item -> BlockRecord? in item.record }
        }
        let results = BlockResults.days(after, records: records, today: facts.today, timeZone: facts.timeZone)
        return Self.fulfilled(results) == Self.fulfilled(facts.results)
    }

    private static func fulfilled(_ results: [BlockDayResult]) -> [Fulfilled] {
        var found: [Fulfilled] = []
        for result in results {
            for (place, item) in result.sessions.enumerated() {
                guard let record = item.record else { continue }
                found.append(Fulfilled(record: record.id, day: result.day, place: place, session: item.session))
            }
        }
        return found
    }

    // MARK: Reading the facts

    private func offset(_ day: TrainingDay) -> Int { day.days(since: block.startDay) }

    /// A day that may change: all of its sessions are still to do.
    func isOpen(_ index: Int) -> Bool {
        let day = block.startDay.adding(index)
        return day >= start && day < block.endDay && !trained.contains(day)
    }

    /// Core, and not BJJ: a class has a fixed time, so it is never moved.
    private func canMove(_ session: BlockSession) -> Bool { session.isCore && session.activity.sport != .bjj }

    private func gymSeconds(_ sessions: [BlockSession]) -> Int64 {
        var seconds: Int64 = 0
        for id in sessions.compactMap({ session -> UUID? in session.workoutID }) {
            seconds += GymEstimate.seconds(lines(id))
        }
        return seconds
    }

    private func lines(_ workoutID: UUID) -> [WorkoutLine] {
        facts.library.workouts.first { workout -> Bool in workout.id == workoutID }?.details.lines ?? []
    }

    /// `target` is one of the 7 days of an approved `Take it easier`, and `day` is not. A session from there was not
    /// made easier. The days count from the first one of that version, so no time zone changes them.
    func isEased(_ target: TrainingDay, butNot day: TrainingDay) -> Bool {
        block.versions.contains { version -> Bool in
            guard facts.eased.contains(version.id) else { return false }
            let first = version.effectiveDay
            let days = first..<first.adding(7)
            return days.contains(target) && !days.contains(day)
        }
    }

    /// Where `sessions` of `day` can go: the open days of the same week without a session, not marked as
    /// `Can't train`, and with the gym time for them. The nearest first, the later one before the earlier.
    private func freeDays(near day: TrainingDay, for sessions: [BlockSession]) -> [TrainingDay] {
        let week = (0..<7).map { weekday -> TrainingDay in day.monday.adding(weekday) }
        let free = week.filter { other -> Bool in
            guard isOpen(offset(other)), plan.days[offset(other)].isEmpty, !isEased(other, butNot: day) else { return false }
            switch facts.marks.first(where: { item -> Bool in item.day == other })?.mark {
            case nil: return true
            case .cannotTrain?: return false
            case .gymTime(let minutes)?: return gymSeconds(sessions) <= minutes * 60
            }
        }
        return free.sorted { one, other -> Bool in
            let first = abs(one.days(since: day))
            let second = abs(other.days(since: day))
            return first == second ? one > other : first < second
        }
    }

    // MARK: S1. A day falls away

    /// Core sessions move together to one free day. Optional ones and BJJ are taken out. With less gym time only
    /// gym sessions are looked at: a template gets shorter by G4; the owner's own workout moves, or a template
    /// takes its place.
    private func dayFallsAway(_ marked: BlockMarkedDay) -> BlockSuggestion? {
        let index = offset(marked.day)
        guard isOpen(index) else { return nil }
        var gymTime: Int64?
        if case .gymTime(let minutes) = marked.mark { gymTime = minutes }
        let affected = plan.days[index].filter { session -> Bool in gymTime == nil || session.workoutID != nil }
        let others = plan.days[index].filter { session -> Bool in gymTime != nil && session.workoutID == nil }
        let moving = affected.filter { session -> Bool in canMove(session) }
        let dropped = affected.filter { session -> Bool in !canMove(session) }
        if let gymTime, gymSeconds(affected) <= gymTime * 60 { return nil }
        let about = ["\(marked.day.number)", "\(marked.markedAtMs)"]

        let fits = gymTime.map { minutes -> Bool in gymSeconds(moving) <= minutes * 60 } ?? moving.isEmpty
        if !fits {
            let onlyGym = gymTime != nil && moving.count == 1 ? moving.first : nil
            if let gymTime, let onlyGym, let template = templateOf(onlyGym) {
                return shorter(marked.day, template, minutes: gymTime, about: about)
            }
            for target in freeDays(near: marked.day, for: moving) {
                var next = plan
                next.days[index] = others
                next.days[offset(target)] = moving
                let change = BlockSuggestionChange.move(moving, to: target, without: dropped)
                if let found = make(.dayFallsAway, change, next, about: about, movedFrom: marked.day) { return found }
            }
            if let gymTime, onlyGym != nil {
                // Gym A, or B when the week has A already.
                let week = (7 * (index / 7))..<(7 * (index / 7) + 7)
                let used = plan.days[week].joined().compactMap { session -> BlockTemplate? in templateOf(session) }
                let template = used.contains(.gymA) ? BlockTemplate.gymB : BlockTemplate.gymA
                return shorter(marked.day, template, minutes: gymTime, about: about)
            }
        }
        var next = plan
        next.days[index].removeAll { session -> Bool in dropped.contains(session) }
        return make(.dayFallsAway, .drop(dropped, on: marked.day), next, about: about)
    }

    /// The template a session's workout is, if it still is exactly as an approval added it. Any other workout is
    /// the owner's and never cut, also a template that the owner changed.
    private func templateOf(_ session: BlockSession) -> BlockTemplate? {
        guard let workoutID = session.workoutID, facts.asApproved.contains(workoutID) else { return nil }
        let own = lines(workoutID)
        return BlockTemplate.allCases.first { template -> Bool in
            [template.long, template.short].contains { form -> Bool in
                let placed = BlockRules.placed(form, in: facts.library).lines
                return BlockPlan.gymLimitRange.contains(where: { limit -> Bool in
                    BlockRules.fitted(placed, limit: limit).lines == own
                })
            }
        }
    }

    /// The day's core gym session becomes `template` in at most `minutes`, and an optional one goes. A workout of
    /// the library with the same lines is used again, so the library does not fill up.
    private func shorter(
        _ day: TrainingDay, _ template: BlockTemplate, minutes: Int64, about: [String]
    ) -> BlockSuggestion? {
        let limit = min(minutes, plan.gymLimits[day.weekday])
        var book = WorkoutBook(library: facts.library, versionID: versionID)
        var workoutID = book.workout([], 0, template: template, weekday: day.weekday, limit: limit)
        var new = book.added
        let same = facts.library.workouts.first { workout -> Bool in
            !workout.isArchived && workout.details.lines == new.first?.details.lines
        }
        if let same {
            workoutID = same.id
            new = []
        }
        var next = plan
        next.days[offset(day)] = plan.days[offset(day)].compactMap { session -> BlockSession? in
            guard session.workoutID != nil else { return session }
            return session.isCore ? BlockSession(.gym(workoutID: workoutID)) : nil
        }
        return make(.dayFallsAway, .shorterGym(on: day), next, about: about, new: new)
    }

    // MARK: S2. Missed sessions

    /// The days of this week that are over and still have the current version, earliest first. After any later
    /// approval the owner has dealt with them: one that planned the session again, or any other.
    private func missedDays() -> [TrainingDay] {
        (0..<facts.today.weekday).map { weekday -> TrainingDay in facts.today.monday.adding(weekday) }
            .filter { day -> Bool in block.version(on: day).id == newest.id }
    }

    /// The missed core sessions of a day go to one free day of the same week, or nowhere. The missed day itself
    /// stays as it is. A run can only be missed after a read of Health since that day. Until then nothing of the day
    /// is offered, so that its sessions stay together. One that was planned again and done early, so that it counts for
    /// the day it was missed on, is not missed on its new day.
    private func missedSessions(_ day: TrainingDay) -> BlockSuggestion? {
        let knowsRuns = facts.runsReadOn.map { readOn -> Bool in readOn > day } ?? false
        let commitments = block.commitments(facts.results, facts.moves)
        let missed = commitments[offset(day)].filter { item -> Bool in
            item.state == .missed && canMove(item.session)
        }.map { item -> BlockSession in item.session }
        let hasRun = missed.contains { session -> Bool in session.runMinutes > 0 }
        guard !missed.isEmpty, knowsRuns || !hasRun else { return nil }
        for target in freeDays(near: day, for: missed) {
            var next = plan
            next.days[offset(target)] = missed
            let found = make(
                .missedSession, .move(missed, to: target, without: []), next, about: ["\(day.number)"], movedFrom: day)
            if let found { return found }
        }
        return nil
    }

    // MARK: S3. Running was not kept up

    /// What is planned for a week. A run that was planned again is in the week twice and counts once, with the minutes
    /// of the new one.
    private func runMinutes(_ plan: BlockPlan, week: Int) -> Int64 {
        let again = block.plannedAgain(facts.moves, in: plan.days)
        var sum: Int64 = 0
        for day in (7 * week)..<(7 * week + 7) {
            for (index, session) in plan.days[day].enumerated() where again[BlockPlace(day: day, index: index)] == nil {
                sum += session.runMinutes
            }
        }
        return sum
    }

    private func runningNotKeptUp() -> BlockSuggestion? {
        guard facts.today >= block.startDay.adding(7), let readOn = facts.runsReadOn, readOn >= facts.today.monday,
              let ranMs = facts.lastWeekRunMs
        else { return nil }
        let week = offset(facts.today) / 7
        let last = runMinutes(plan, week: week - 1)
        guard ranMs * 2 < last * 60_000, last < runMinutes(plan, week: week) else { return nil }
        var next = plan
        for number in week..<plan.weekCount {
            hold(&next, week: number, at: last * BlockRules.runCeilings[number] / BlockRules.runCeilings[week] / 5 * 5)
        }
        let weeks = (week..<plan.weekCount).map { number -> BlockWeekMinutes in
            BlockWeekMinutes(
                week: number + 1, before: runMinutes(plan, week: number), after: runMinutes(next, week: number))
        }.filter { item -> Bool in item.before != item.after }
        // With this week's running done there is nothing to hold.
        guard weeks.first?.week == week + 1 else { return nil }
        return make(.runningNotKeptUp, .holdRunning(weeks), next)
    }

    /// Shortens the runs of a week that are still open, each by its share and in steps of 5, until the week has
    /// `target`. None gets longer, and one that would be under 10 minutes goes, as in a draft (R2).
    private func hold(_ next: inout BlockPlan, week: Int, at target: Int64) {
        var open: [(index: Int, place: Int, minutes: Int64)] = []
        for index in (7 * week)..<(7 * week + 7) where isOpen(index) {
            for (place, session) in plan.days[index].enumerated() where session.runMinutes > 0 {
                open.append((index: index, place: place, minutes: session.runMinutes))
            }
        }
        let total = open.reduce(Int64(0)) { sum, run -> Int64 in sum + run.minutes }
        let room = max(0, target - (runMinutes(plan, week: week) - total))
        guard total > room else { return }
        var minutes = open.map { run -> Int64 in run.minutes * room / total / 5 * 5 }
        // What the rounding left over, earliest run first.
        var spare = room - minutes.reduce(0, +)
        for index in minutes.indices where spare >= 5 && minutes[index] + 5 <= open[index].minutes {
            minutes[index] += 5
            spare -= 5
        }
        // From the last one back, so that each place still is the run it was.
        for (run, length) in zip(open, minutes).reversed() {
            if length < BlockRules.shortestRun {
                next.days[run.index].remove(at: run.place)
            } else if case .run(isLong: let isLong, minutes: _) = next.days[run.index][run.place].activity {
                next.days[run.index][run.place].activity = .run(isLong: isLong, minutes: length)
            }
        }
    }

    // MARK: S4. Take it easier

    /// For 7 days from the first day of the change: no optional sessions, runs no longer than in week 1, and gym work
    /// 1 rep further from failure. Effort is planned by week, so it changes for the whole rest of each week with a gym
    /// session in these days, once per week, and not while a gym session of that rest is done already.
    func easier() -> BlockSuggestion? {
        var next = plan
        var weeks = Set<Int>()
        for index in plan.days.indices where isOpen(index) && index < offset(start) + 7 {
            next.days[index] = plan.days[index].compactMap { session -> BlockSession? in
                session.isCore ? noLongerThanInWeekOne(session) : nil
            }
            if next.days[index].contains(where: { session -> Bool in session.workoutID != nil }) { weeks.insert(index / 7) }
        }
        for (index, result) in facts.results.enumerated() where result.day >= start {
            if result.sessions.contains(where: { item -> Bool in item.record?.sport == .gym }) { weeks.remove(index / 7) }
        }
        for week in weeks.subtracting(block.easedWeeks(facts.eased)) {
            let effort = plan.efforts[week]
            // At most what the editor offers.
            next.efforts[week] = BlockEffort(max(effort.low, min(effort.low + 1, 4)), min(effort.high + 1, 6))
        }
        return make(.takeItEasier, .easier, next)
    }

    /// Compared with week 1 as it was first approved, so that the cap never moves: with the same kind of run, or with
    /// the longest one when there is none of its kind. Nil when that week had no run at all.
    private func noLongerThanInWeekOne(_ session: BlockSession) -> BlockSession? {
        guard case .run(isLong: let isLong, minutes: let minutes) = session.activity else { return session }
        let runs = block.versions[0].days.prefix(7).joined().filter { item -> Bool in item.runMinutes > 0 }
        let alike = runs.filter { item -> Bool in item.isLongRun == isLong }
        let longest = (alike.isEmpty ? runs : alike).map { item -> Int64 in item.runMinutes }.max()
        return longest.map { most -> BlockSession in BlockSession(.run(isLong: isLong, minutes: min(minutes, most))) }
    }
}
