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

/// A session by its day and its place in the day, from 0.
public struct BlockPlace: Hashable, Sendable {
    public let day: TrainingDay
    public let place: Int
}

/// Everything a suggestion is made from, read in one transaction. An approval reads it again in its own and
/// refuses the suggestion if anything in it differs (A2).
public struct BlockFacts: Equatable, Sendable {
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
    /// The day runs were last read from Health. Nil when they are not connected, or none was ever read: Health
    /// does not say whether it may be read, so no runs can also mean no access.
    public let runsReadOn: TrainingDay?
    /// The counted running of last week. Nil when a run has no duration.
    public let lastWeekRunMs: Int64?
    /// The day before the block was the last one of another block and had a long run (L3).
    public let followsLongRun: Bool
    /// `Not now`, by `BlockSuggestion.key`.
    public let declined: Set<String>
    /// Missed sessions that an approved suggestion moved. They stay missed on their day.
    public let moved: Set<BlockPlace>
    /// The versions that came from `Take it easier`.
    public let eased: Set<UUID>
}

public enum BlockSuggestionChange: Equatable, Sendable {
    case move([BlockSession], to: TrainingDay)
    case drop([BlockSession], on: TrainingDay)
    case shorterGym(on: TrainingDay)
    /// This week's running from now on.
    case holdRunning(minutes: Int64)
    case easier
}

/// A change to look at. Nothing of it is stored before an answer.
public struct BlockSuggestion: Equatable, Sendable {
    public let rule: SuggestionRule
    public let change: BlockSuggestionChange
    public let facts: BlockFacts
    /// A change to the current version, from the first day that differs.
    public let draft: BlockDraft
    /// The missed session it moves.
    public let missed: BlockPlace?
    /// The same for the same suggestion on every read, whatever the draft's IDs are. `Not now` is stored by it.
    public let key: String
}

public enum BlockSuggestions {
    /// The one to show, or nil: first a marked day, then a missed session, then running (A6). `versionID` is the
    /// draft's, as in `BlockRules.draft`.
    public static func next(_ facts: BlockFacts, versionID: UUID = UUID()) -> BlockSuggestion? {
        SuggestionMaker(facts, versionID: versionID).next()
    }

    /// What `Take it easier` opens. Nil when there is nothing to make easier.
    public static func easier(_ facts: BlockFacts, versionID: UUID = UUID()) -> BlockSuggestion? {
        SuggestionMaker(facts, versionID: versionID).easier()
    }
}

private struct SuggestionMaker {
    private let facts: BlockFacts
    private let versionID: UUID
    private let block: TrainingBlock
    private let plan: BlockPlan
    /// The first day a change can count from.
    private let firstDay: TrainingDay

    init(_ facts: BlockFacts, versionID: UUID) {
        self.facts = facts
        self.versionID = versionID
        block = facts.block
        plan = facts.block.plan
        firstDay = max(facts.today, facts.block.startDay)
    }

    func next() -> BlockSuggestion? {
        for mark in facts.marks {
            if let found = offered(dayFallsAway(mark)) { return found }
        }
        for place in missedPlaces() {
            if let found = offered(missedSession(place)) { return found }
        }
        return offered(runningNotKeptUp())
    }

    private func offered(_ suggestion: BlockSuggestion?) -> BlockSuggestion? {
        guard let suggestion, !facts.declined.contains(suggestion.key) else { return nil }
        return suggestion
    }

    // MARK: What every suggestion has to keep

    /// The suggestion for `next`, or nil when it changes nothing, would break a hard limit (A3), or would take
    /// what was done away from its session (A4).
    private func make(
        _ rule: SuggestionRule, _ change: BlockSuggestionChange, _ next: BlockPlan, about: [String],
        new: [BlockNewWorkout] = [], missed: BlockPlace? = nil
    ) -> BlockSuggestion? {
        guard let newest = block.versions.last, let first = firstChange(next) else { return nil }
        let draft = BlockDraft(
            blockID: block.id, versionID: versionID, basedOn: newest.number, effectiveDay: first, plan: next,
            newWorkouts: new)
        let problems = BlockRules.problems(next, from: first, seconds: draft.gymSeconds(facts.library))
        let startsWithLongRun = next.days[0].contains { session -> Bool in session.isLongRun }
        guard problems.isEmpty, !(facts.followsLongRun && startsWithLongRun), keepsDone(draft) else { return nil }
        let key = ([rule.rawValue, newest.id.uuidString] + about).joined(separator: " ")
        return BlockSuggestion(rule: rule, change: change, facts: facts, draft: draft, missed: missed, key: key)
    }

    /// The first day that differs. Days before it keep their version, and with it their runs in the Workout app.
    private func firstChange(_ next: BlockPlan) -> TrainingDay? {
        var days: [TrainingDay] = []
        for index in plan.days.indices where next.days[index] != plan.days[index] {
            days.append(block.startDay.adding(index))
        }
        for week in plan.efforts.indices where next.efforts[week] != plan.efforts[week] {
            days.append(max(firstDay, block.startDay.adding(7 * week)))
        }
        return days.min()
    }

    /// After the approval each record would stand where it stands now, worked out by F5-01's own rules: a new
    /// version frees the records of the days it replaces, and the nearest day could then give one to another
    /// session.
    private func keepsDone(_ draft: BlockDraft) -> Bool {
        let version = BlockRecords.makeVersion(
            draft, words: (name: plan.name, goal: plan.goal), approvedAtMs: Int64.max)
        let after = TrainingBlock(
            id: block.id, startDay: block.startDay, weekCount: block.weekCount, versions: block.versions + [version],
            end: nil)
        var records: [BlockRecord] = []
        for result in facts.results {
            records += result.extras
            records += result.sessions.compactMap { item -> BlockRecord? in item.record }
        }
        let results = BlockResults.days(after, records: records, today: facts.today, timeZone: facts.timeZone)
        return Self.done(results) == Self.done(facts.results)
    }

    /// Per day, the records that fulfil its sessions.
    private static func done(_ results: [BlockDayResult]) -> [[UUID]] {
        results.map { result -> [UUID] in result.sessions.compactMap { item -> UUID? in item.record?.id } }
    }

    // MARK: Reading the facts

    private func offset(_ day: TrainingDay) -> Int { day.days(since: block.startDay) }

    private func isToDo(_ index: Int, _ place: Int) -> Bool { facts.results[index].sessions[place].state == .toDo }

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

    /// Where the sessions of `day` can go: the days of the same week from today on without a session, without
    /// any training and not marked as `Can't train`. The nearest first, the later one before the earlier.
    private func freeDays(near day: TrainingDay) -> [TrainingDay] {
        var trained = Set<TrainingDay>()
        for result in facts.results {
            if !result.extras.isEmpty { trained.insert(result.day) }
            for item in result.sessions {
                if let recordDay = item.recordDay { trained.insert(recordDay) }
            }
        }
        let week = (0..<7).map { offset -> TrainingDay in day.monday.adding(offset) }
        let free = week.filter { other -> Bool in
            other >= firstDay && facts.results[offset(other)].sessions.isEmpty && !trained.contains(other)
                && !facts.marks.contains { item -> Bool in item.day == other && item.mark == .cannotTrain }
        }
        return free.sorted { one, other -> Bool in
            let first = abs(one.days(since: day))
            let second = abs(other.days(since: day))
            return first == second ? one > other : first < second
        }
    }

    /// A shorter gym time of `day` holds for what is moved there too.
    private func fitsMark(_ sessions: [BlockSession], on day: TrainingDay) -> Bool {
        for item in facts.marks where item.day == day {
            if case .gymTime(let minutes) = item.mark { return gymSeconds(sessions) <= minutes * 60 }
        }
        return true
    }

    // MARK: S1. A day falls away

    /// Core sessions move together to one free day, optional ones are dropped. With less gym time only gym
    /// sessions are looked at: a template gets shorter by G4; the owner's own workout moves, or a template takes
    /// its place. What is done stays.
    private func dayFallsAway(_ marked: BlockMarkedDay) -> BlockSuggestion? {
        let index = offset(marked.day)
        guard marked.day >= firstDay, plan.days.indices.contains(index) else { return nil }
        let sessions = plan.days[index]
        var gymTime: Int64?
        if case .gymTime(let minutes) = marked.mark { gymTime = minutes }
        let open = sessions.indices.filter { place -> Bool in
            isToDo(index, place) && (gymTime == nil || sessions[place].workoutID != nil)
        }
        let core = open.filter { place -> Bool in sessions[place].isCore }
        let coreSessions = core.map { place -> BlockSession in sessions[place] }
        let dropped = open.filter { place -> Bool in !sessions[place].isCore }
        if let gymTime {
            guard gymSeconds(open.map { place -> BlockSession in sessions[place] }) > gymTime * 60 else { return nil }
        }
        let places = open.map { place -> String in "\(place)" }.joined(separator: "+")
        let time = gymTime.map { minutes -> String in "\(minutes)" } ?? "off"
        let about: [String] = ["\(marked.day.number)", time, "\(marked.markedAtMs)", places]

        let coreFits = gymTime.map { minutes -> Bool in gymSeconds(coreSessions) <= minutes * 60 } ?? core.isEmpty
        if coreFits {
            var next = plan
            next.days[index] = Self.without(dropped, sessions)
            let gone = dropped.map { place -> BlockSession in sessions[place] }
            return make(.dayFallsAway, .drop(gone, on: marked.day), next, about: about + ["drop"])
        }
        let onlyGym = core.count == 1 ? core.first : nil
        if let gymTime, let place = onlyGym, let template = templateOf(sessions[place]) {
            return shorter(marked.day, place, template, minutes: gymTime, dropping: dropped, about: about)
        }
        for target in freeDays(near: marked.day) where fitsMark(coreSessions, on: target) {
            var next = plan
            next.days[index] = Self.without(open, sessions)
            next.days[offset(target)] = coreSessions
            let found = make(
                .dayFallsAway, .move(coreSessions, to: target), next, about: about + ["to", "\(target.number)"])
            if let found { return found }
        }
        guard let gymTime, let place = onlyGym else { return nil }
        // Gym A, or B when the week has A already.
        let week = (7 * (index / 7))..<(7 * (index / 7) + 7)
        let used = plan.days[week].joined().compactMap { session -> BlockTemplate? in templateOf(session) }
        let template = used.contains(.gymA) ? BlockTemplate.gymB : BlockTemplate.gymA
        return shorter(marked.day, place, template, minutes: gymTime, dropping: dropped, about: about)
    }

    private static func without(_ places: [Int], _ sessions: [BlockSession]) -> [BlockSession] {
        sessions.indices.filter { place -> Bool in !places.contains(place) }
            .map { place -> BlockSession in sessions[place] }
    }

    /// The template a session's workout is, whole or cut by G4 as a draft cuts it. Nil for every other workout,
    /// also for a template that the owner changed: it is the owner's and never cut.
    private func templateOf(_ session: BlockSession) -> BlockTemplate? {
        guard let workoutID = session.workoutID else { return nil }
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

    /// The gym session at `place` becomes `template` in at most `minutes`. A workout of the library with the same
    /// lines is used again, so the library does not fill up.
    private func shorter(
        _ day: TrainingDay, _ place: Int, _ template: BlockTemplate, minutes: Int64, dropping dropped: [Int],
        about: [String]
    ) -> BlockSuggestion? {
        let index = offset(day)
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
        var sessions = plan.days[index]
        sessions[place].activity = .gym(workoutID: workoutID)
        var next = plan
        next.days[index] = Self.without(dropped, sessions)
        return make(
            .dayFallsAway, .shorterGym(on: day), next, about: about + [template.rawValue, "\(limit)"], new: new)
    }

    // MARK: S2. A missed session

    /// The missed core sessions of this week that nothing has taken the place of, earliest first. A session is
    /// moved once. And a sport that has as many core sessions done or to do as a version planned for the week
    /// needs no other one: the owner may have added it, or done it on another day.
    private func missedPlaces() -> [BlockPlace] {
        guard facts.today >= block.startDay else { return [] }
        let week = offset(facts.today) / 7
        var places: [BlockPlace] = []
        for index in (7 * week)..<offset(facts.today) {
            let day = block.startDay.adding(index)
            for (place, item) in facts.results[index].sessions.enumerated() where item.state == .missed {
                let found = BlockPlace(day: day, place: place)
                let sport = item.session.activity.sport
                guard !facts.moved.contains(found), coreLeft(week, sport) < corePlanned(week, sport) else { continue }
                // Without a read of Health after that day nobody knows whether the run was missed.
                if sport == .running {
                    guard let readOn = facts.runsReadOn, readOn > day else { continue }
                }
                places.append(found)
            }
        }
        return places
    }

    private func isCore(_ session: BlockSession, _ sport: Sport) -> Bool {
        session.isCore && session.activity.sport == sport
    }

    /// Done or still to do.
    private func coreLeft(_ week: Int, _ sport: Sport) -> Int {
        facts.results[(7 * week)..<(7 * week + 7)].reduce(0) { count, result -> Int in
            count + result.sessions.filter { item -> Bool in
                isCore(item.session, sport) && (item.state == .done || item.state == .toDo)
            }.count
        }
    }

    /// The most that one version planned for its own days of the week.
    private func corePlanned(_ week: Int, _ sport: Sport) -> Int {
        let monday = block.startDay.adding(7 * week)
        let counts = block.versions.map { version -> Int in
            var count = 0
            for (offset, sessions) in version.days.enumerated()
            where version.effectiveDay.adding(offset).monday == monday {
                count += sessions.filter { session -> Bool in isCore(session, sport) }.count
            }
            return count
        }
        return counts.max() ?? 0
    }

    /// On a free day of the same week, or nowhere. The missed day itself stays as it is.
    private func missedSession(_ place: BlockPlace) -> BlockSuggestion? {
        let session = plan.days[offset(place.day)][place.place]
        for target in freeDays(near: place.day) where fitsMark([session], on: target) {
            var next = plan
            next.days[offset(target)] = [session]
            let found = make(
                .missedSession, .move([session], to: target), next,
                about: ["\(place.day.number)", "\(place.place)", "to", "\(target.number)"], missed: place)
            if let found { return found }
        }
        return nil
    }

    // MARK: S3. Running was not kept up

    /// What is planned for a week. A missed run that was moved is in the week twice and counts once.
    private func runMinutes(_ plan: BlockPlan, week: Int) -> Int64 {
        var sum: Int64 = 0
        for index in (7 * week)..<(7 * week + 7) {
            for (place, session) in plan.days[index].enumerated() where !wasMoved(index, place) { sum += session.runMinutes }
        }
        return sum
    }

    private func wasMoved(_ index: Int, _ place: Int) -> Bool {
        facts.moved.contains(BlockPlace(day: block.startDay.adding(index), place: place))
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
            let target = last * BlockRules.runCeilings[number] / BlockRules.runCeilings[week] / 5 * 5
            hold(&next, week: number, at: target)
        }
        let minutes = runMinutes(next, week: week)
        // With this week's running done there is nothing to hold.
        guard minutes < runMinutes(plan, week: week) else { return nil }
        return make(.runningNotKeptUp, .holdRunning(minutes: minutes), next, about: ["\(week + 1)", "\(last)"])
    }

    /// Shortens the runs of a week that are still to do, each by its share and in steps of 5, until the week has
    /// `target`. None gets longer, and one that would be under 10 minutes goes, as in a draft (R2).
    private func hold(_ next: inout BlockPlan, week: Int, at target: Int64) {
        var open: [(index: Int, place: Int, minutes: Int64)] = []
        var fixed: Int64 = 0
        for index in (7 * week)..<(7 * week + 7) {
            for (place, session) in plan.days[index].enumerated() where session.runMinutes > 0 {
                if isToDo(index, place) {
                    open.append((index: index, place: place, minutes: session.runMinutes))
                } else if !wasMoved(index, place) {
                    fixed += session.runMinutes
                }
            }
        }
        let room = max(0, target - fixed)
        let total = open.reduce(Int64(0)) { sum, run -> Int64 in sum + run.minutes }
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

    /// For 7 days from today: no optional sessions, runs no longer than in week 1, and gym work 1 rep further from
    /// failure. Effort is planned by week, so it changes for the whole rest of each week with a gym session in
    /// these days, and once per week.
    func easier() -> BlockSuggestion? {
        let first = offset(firstDay)
        let end = min(offset(facts.today) + 7, plan.days.count)
        guard first < end else { return nil }
        var next = plan
        var weeks = Set<Int>()
        for index in first..<end {
            var kept: [BlockSession] = []
            for (place, session) in plan.days[index].enumerated() {
                guard isToDo(index, place) else {
                    kept.append(session)
                    continue
                }
                guard session.isCore else { continue }
                if session.workoutID != nil { weeks.insert(index / 7) }
                kept.append(noLongerThanInWeekOne(session))
            }
            next.days[index] = kept
        }
        for week in weeks.subtracting(easedWeeks()) {
            let effort = plan.efforts[week]
            // At most what the editor offers.
            next.efforts[week] = BlockEffort(max(effort.low, min(effort.low + 1, 4)), min(effort.high + 1, 6))
        }
        return make(.takeItEasier, .easier, next, about: ["\(firstDay.number)"])
    }

    /// Compared with the same kind of run, or with the longest one when week 1 has none of its kind.
    private func noLongerThanInWeekOne(_ session: BlockSession) -> BlockSession {
        guard case .run(isLong: let isLong, minutes: let minutes) = session.activity else { return session }
        let runs = plan.days[0..<7].joined().filter { item -> Bool in item.runMinutes > 0 }
        let alike = runs.filter { item -> Bool in item.isLongRun == isLong }
        let longest = (alike.isEmpty ? runs : alike).map { item -> Int64 in item.runMinutes }.max()
        guard let longest else { return session }
        return BlockSession(.run(isLong: isLong, minutes: min(minutes, longest)), isCore: session.isCore)
    }

    /// The weeks whose effort an earlier `Take it easier` changed.
    private func easedWeeks() -> Set<Int> {
        var weeks = Set<Int>()
        for (index, version) in block.versions.enumerated() where index > 0 && facts.eased.contains(version.id) {
            let before = efforts(after: index)
            let after = efforts(after: index + 1)
            for week in before.indices where before[week] != after[week] { weeks.insert(week) }
        }
        return weeks
    }

    private func efforts(after count: Int) -> [BlockEffort] {
        TrainingBlock(
            id: block.id, startDay: block.startDay, weekCount: block.weekCount,
            versions: Array(block.versions.prefix(count)), end: nil
        ).plan.efforts
    }
}
