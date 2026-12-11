import Foundation
import TrainingStore

// UI2-2: the Plan tab's block card, the block week's ring card and the suggestion sheet's planned load, as values
// (`docs/design/screens-v2.md` section 6, S01 to S03). Planned load is `load.planned.v1` and done load is Progress's
// (`load.session_rpe.v1`, `TrainingWeek`), each a sum the owner can check (V1); every figure has its words for
// VoiceOver. Without a plan there is no figure that says "planned", and what is not known is a dash, never 0.

public enum PlanCardText {
    public static let weeksPlannedLoad = "Week's planned load"
    public static let unchanged = "unchanged"
    /// The label above the bars.
    public static let loadByWeek = "Load by week"
    public static let notTrainedYet = "not trained yet"
    public static let run = "Run"
    /// The Plan card when the training of the block could not be read: no part of it would look complete.
    public static let loadNotRead = "Could not read the block's load"
    /// Runs when Health is not connected: not known, never 0 (as Progress says it).
    public static let notConnected = "not connected"
    /// Runs when no read of Health reached its end yet.
    public static let notReadYet = "not read yet"
    /// Runs when the last read of Health stopped.
    public static let couldNotRead = "could not be read"
    /// A workout tile when the last days could not be read: never "not trained yet".
    public static let lastNotKnown = "last day not known"

    /// "1 without time": runs in neither the minutes nor the load.
    public static func withoutTime(_ count: Int) -> String { "\(count) without time" }

    /// The words of a session with its sport said, when the words do not say it already: "Gym, Push",
    /// "Easy run · 15 min", "BJJ · 60 + 30 min".
    public static func named(_ text: String, sport: Sport) -> String {
        let word: String
        switch sport {
        case .gym: word = "gym"
        case .running: word = "run"
        case .bjj: word = "bjj"
        }
        return text.lowercased().contains(word) ? text : "\(ProgressText.sport(sport)), \(text)"
    }

    /// "Week 3 planned load": a week other than today's.
    public static func plannedLoad(week: Int) -> String { "Week \(week) planned load" }

    /// "40%".
    public static func percent(_ value: Int64) -> String { "\(value)%" }
}

// MARK: Days

/// How a day's node is drawn, apart from the rest of its row.
public struct PhoneDayNode: Equatable, Sendable {
    /// Nil on a free day.
    public let sport: Sport?
    public let state: PhoneNodeState
    public let isToday: Bool
    /// An optional session whose day is over and that was not done: its sport in a dashed outline, which is neither a
    /// free day nor a missed one.
    public let isLeftOut: Bool

    public init(sport: Sport?, state: PhoneNodeState, isToday: Bool, isLeftOut: Bool = false) {
        self.sport = sport
        self.state = state
        self.isToday = isToday
        self.isLeftOut = isLeftOut
    }
}

extension PhoneBlockDay {
    /// The day as a row of the week line: its node, its title and its state, as on Today.
    public func lineDay(today: TrainingDay) -> PhoneLineDay { PhoneLineDay.make(self, today: today) }

    /// The day's node, wherever the day is shown: in a draft as in the block.
    public var node: PhoneDayNode {
        let line = PhoneLineDay.make(self, today: day)
        return PhoneDayNode(sport: line.sport, state: line.state, isToday: isToday)
    }

    /// One node per session, extras too, so that a day with two shows both states. A free day has one, free. An
    /// optional session that was left out keeps its sport, marked as left out.
    public var nodes: [PhoneDayNode] {
        let rows = sessions + extras
        if rows.isEmpty { return [PhoneDayNode(sport: nil, state: .free, isToday: isToday)] }
        return rows.map { row -> PhoneDayNode in
            let state: PhoneNodeState
            switch row.state {
            case .done, .extra: state = .done
            case .toDo: state = .toDo
            case .missed: state = .missed
            case .leftOut: state = .toDo
            }
            return PhoneDayNode(sport: row.sport, state: state, isToday: isToday, isLeftOut: row.state == .leftOut)
        }
    }

    /// "Today, Wed 2 Dec, BJJ, Missed" or "Mon 30 Nov, Gym, Push, Done, Easy run, To do": the date, then each session
    /// with its sport and its state.
    public var datedAccessibilityText: String {
        let name = isToday ? "Today, \(weekday) \(date)" : "\(weekday) \(date)"
        let rows = sessions + extras
        if rows.isEmpty { return "\(name), free" }
        let said = rows.map { row -> String in "\(PlanCardText.named(row.title, sport: row.sport)), \(row.stateText)" }
        return ([name] + said).joined(separator: ", ")
    }

    /// The row of the block week in words: "Today, Wednesday 9 Dec, BJJ, 60 + 30 min, To do", each session with its
    /// sport said where its name does not say it ("Gym, Push, About 45 min, Done").
    public var lineAccessibilityText: String {
        let dated = "\(BlockText.weekdayName(day.weekday)) \(date)"
        let name = isToday ? "Today, \(dated)" : dated
        let rows = sessions + extras
        if rows.isEmpty { return "\(name), free" }
        let said = rows.map { row -> String in PlanCardText.named(row.accessibilityText, sport: row.sport) }
        return ([name] + said).joined(separator: ", ")
    }
}

extension PhoneBlockWeek {
    /// The week's days as rows of the week line, as of `nowMs` on `clock`'s calendar.
    public func lineDays(nowMs: Int64, clock: PhoneClock) -> [PhoneLineDay] {
        let today = TrainingDay(nowMs, timeZone: clock.calendar.timeZone)
        return days.map { day -> PhoneLineDay in day.lineDay(today: today) }
    }

    /// Every day in words, for the dots of the Plan card.
    public var daysAccessibilityText: String {
        days.map { day -> String in day.datedAccessibilityText }.joined(separator: ". ")
    }
}

// MARK: S01, the Plan card

/// Where a week of the block stands: over, this week, or still to come.
public enum PhoneBarKind: Equatable, Sendable {
    case done, current, later
}

/// One bar of the Plan card: a week's done load, or a later week's planned load, dashed.
public struct PhoneBlockBar: Equatable, Identifiable, Sendable {
    /// From 1.
    public let number: Int
    public let kind: PhoneBarKind
    /// `load.planned.v1` of the week.
    public let planned: Int64
    /// Progress's load of the week. Nil for a later week, and when no session of the week is rated.
    public let done: Int64?
    /// Of the tallest bar or plan on the card, 0 to 1. A week that is under way or over: its done load, and a real 0
    /// is no height. A later week, and one whose load is not known: its planned load, drawn as an outline.
    public let height: Double
    /// "Week 1, load 1,520 of 1,610 planned", "Week 4, 1,650 planned".
    public let accessibilityText: String

    public var id: Int { number }

    /// A week under way or over without a rated session: its load is not known, which is not 0.
    public var isUnknown: Bool { kind != .later && done == nil }

    /// An unknown week with no planned load either has no height: a small mark then says it is not known, so that it
    /// never disappears. A real 0 has no height and no mark.
    public var showsMissingMark: Bool { isUnknown && height == 0 }
}

/// The block card's ring and bars: the block's done load against its planned load, week by week.
public struct PhoneBlockLoad: Equatable, Sendable {
    /// The ring at 72 pt: arcs are the block's done load per sport over its planned load, the tick is plan by today,
    /// and the centre is the percentage done.
    public let ring: PhoneWeekRing
    /// The sum of every week's planned load.
    public let planned: Int64
    /// Done load of the weeks so far. Nil when none of their sessions is rated.
    public let done: Int64?
    /// Planned load of the days up to and including today.
    public let byToday: Int64
    /// Done ÷ planned, as a whole percentage rounded down. Nil with `done`.
    public let percent: Int64?
    public let bars: [PhoneBlockBar]
    /// Every bar in words.
    public let barsAccessibilityText: String

    /// Nil without an active block, and when the plan or the training could not be read: a card without a part of the
    /// training would look complete. `blocks` is the read the block came from; `weeks` are Progress's sessions,
    /// grouped once. The typical efforts are the ones of `blocks` (UI2-5, D-V2-01), as on Today.
    public static func make(
        _ blocks: BlockStoreRead?, library: PlanLibrary?, weeks: SessionWeeks?, nowMs: Int64, clock: PhoneClock
    ) -> PhoneBlockLoad? {
        let calendar = clock.calendar
        let today = TrainingDay(nowMs, timeZone: calendar.timeZone)
        guard let blocks, let block = blocks.active(on: today), let gymMinutes = PlannedLoad.gymMinutes(library),
              let weeks
        else { return nil }
        var planned = SportLoads()
        var byToday = SportLoads()
        var done = SportLoads()
        var rated: Set<Sport> = []
        var list: [(number: Int, kind: PhoneBarKind, planned: Int64, done: Int64?)] = []
        for number in 1...block.weekCount {
            let monday = block.startDay.adding(7 * (number - 1))
            let week = PlannedLoad.blockWeek(
                monday, today: today, block: block, moves: blocks.moves, efforts: blocks.efforts,
                gymMinutes: gymMinutes)
            for sport in Sport.allCases {
                planned[sport] += week?.planned[sport] ?? 0
                byToday[sport] += week?.byToday[sport] ?? 0
            }
            let kind: PhoneBarKind = today < monday ? .later : (today > monday.adding(6) ? .done : .current)
            var weekDone: Int64?
            if kind != .later, let training = weeks.week(holding: monday) {
                for sport in Sport.allCases {
                    guard let load = training.totals(sport).load else { continue }
                    done[sport] += load
                    rated.insert(sport)
                }
                weekDone = training.total.load
            }
            list.append((number: number, kind: kind, planned: week?.planned.total ?? 0, done: weekDone))
        }
        let scale = list.map { week -> Int64 in max(week.planned, week.done ?? 0) }.max() ?? 0
        let bars = list.map { week -> PhoneBlockBar in
            let value = week.kind == .later ? week.planned : (week.done ?? week.planned)
            return PhoneBlockBar(
                number: week.number, kind: week.kind, planned: week.planned, done: week.done,
                height: scale > 0 ? Double(value) / Double(scale) : 0,
                accessibilityText: spoken(week.number, week.kind, planned: week.planned, done: week.done))
        }
        let doneTotal: Int64? = rated.isEmpty ? nil : done.total
        let percent = doneTotal.flatMap { value -> Int64? in planned.total > 0 ? value * 100 / planned.total : nil }
        let sportLoads = Sport.allCases.map { sport -> Int64? in rated.contains(sport) ? done[sport] : nil }
        let ring = ringValue(
            done: done, doneTotal: doneTotal, sportLoads: sportLoads, percent: percent, planned: planned.total,
            byToday: byToday.total)
        return PhoneBlockLoad(
            ring: ring, planned: planned.total, done: doneTotal, byToday: byToday.total, percent: percent, bars: bars,
            barsAccessibilityText: bars.map { bar -> String in bar.accessibilityText }.joined(separator: ". "))
    }

    private static func spoken(_ number: Int, _ kind: PhoneBarKind, planned: Int64, done: Int64?) -> String {
        let name = kind == .current ? "Week \(number), this week" : "Week \(number)"
        if kind == .later { return "\(name), \(RingText.number(planned)) planned" }
        let load = done.map { value -> String in RingText.number(value) } ?? "not known"
        return "\(name), load \(load) of \(RingText.number(planned)) planned"
    }

    private static func ringValue(
        done: SportLoads, doneTotal: Int64?, sportLoads: [Int64?], percent: Int64?, planned: Int64, byToday: Int64
    ) -> PhoneWeekRing {
        let sports = zip(Sport.allCases, sportLoads).map { sport, load -> PhoneRingSport in
            PhoneRingSport(
                sport: sport, name: ProgressText.sport(sport),
                load: load.map { value -> String in RingText.number(value) } ?? PhoneText.dash)
        }
        let spokenSports = zip(Sport.allCases, sportLoads).map { sport, load -> String in
            "\(RingText.spokenName(sport)) \(load.map { value -> String in RingText.number(value) } ?? "none")"
        }.joined(separator: ", ")
        let head = percent.map { value -> String in "Block \(PlanCardText.percent(value)) done: load" } ?? "Block load"
        let spokenDone = doneTotal.map { value -> String in RingText.number(value) } ?? "none"
        return PhoneWeekRing(
            done: percent.map { value -> String in PlanCardText.percent(value) } ?? PhoneText.dash, planned: nil,
            geometry: PhoneRingGeometry.make(done: done, planned: planned, byToday: byToday), pace: nil,
            sports: sports, planByToday: RingText.number(byToday), rated: nil, footer: RingText.typicalEfforts,
            accessibilityLabel: "\(head) \(spokenDone) of \(RingText.number(planned)) planned: \(spokenSports). "
                + "\(RingText.planByToday) \(RingText.number(byToday)).",
            doneLoad: doneTotal, sportLoads: sportLoads)
    }
}

/// The block card on Plan: the block's dates from the block read alone, its load when the plan and the training were
/// read, otherwise the note that says which read failed, and the card in words, day by day.
public struct PhoneBlockCard: Equatable, Sendable {
    /// "30 Nov – 10 Jan": the block's first and last day.
    public let dates: String
    /// Nil when the plan or the training could not be read; `note` then says which.
    public let load: PhoneBlockLoad?
    public let note: String?
    /// The week of today, as the dots show it.
    public let days: [PhoneBlockDay]
    /// The whole card: name, week, dates, the ring and the bars, then every day with its date, sports and states.
    public let accessibilityText: String

    /// Nil without an active block. `block` is `PhoneBlock.make` of the same read.
    public static func make(
        _ blocks: BlockStoreRead?, block: PhoneBlock, library: PlanLibrary?, weeks: SessionWeeks?,
        nowMs: Int64, clock: PhoneClock
    ) -> PhoneBlockCard? {
        let today = TrainingDay(nowMs, timeZone: clock.calendar.timeZone)
        guard let active = blocks?.active(on: today) else { return nil }
        let dates = "\(BlockText.date(active.startDay)) – \(BlockText.date(active.lastDay))"
        let load = PhoneBlockLoad.make(blocks, library: library, weeks: weeks, nowMs: nowMs, clock: clock)
        var note: String?
        if weeks == nil {
            note = PlanCardText.loadNotRead
        } else if PlannedLoad.gymMinutes(library) == nil {
            note = RingText.planNotRead
        }
        var spoken = [block.cardAccessibilityText, dates]
        if let load {
            spoken += [load.ring.accessibilityLabel, load.barsAccessibilityText]
        } else if let note {
            spoken.append(note)
        }
        spoken.append(block.cardWeek.daysAccessibilityText)
        return PhoneBlockCard(
            dates: dates, load: load, note: note, days: block.cardWeek.days,
            accessibilityText: spoken.joined(separator: ". "))
    }
}

// MARK: S02, the block week's ring card

/// What is known of the runs, from the same signals as the Runs settings: whether Health is connected, whether a read
/// of it ever reached its end, and whether the last one stopped. Only a read that reached its end gives minutes that are
/// all of the runs; otherwise a total could be 0 or a part and look whole.
public enum RunReadState: Equatable, Sendable {
    case notConnected
    /// Connected, and no read has reached its end: the first page failed, or a later one did.
    case notRead
    /// The last read or Connect stopped (`RunImportOutcome.failed`), so runs may be missing.
    case failed
    case read

    /// `runs`: the run read (`healthRunsRead`), nil when it failed. `failure`: why the last import stopped, nil after
    /// one that reached its end.
    public static func make(_ runs: PhoneRuns?, failure: String?) -> RunReadState {
        guard let runs else { return .failed }
        // A failure is said first: a Connect whose question failed leaves runs not connected, and its reason counts.
        if failure != nil { return .failed }
        guard runs.isConnected else { return .notConnected }
        return runs.status.lastImportAtMs == nil ? .notRead : .read
    }

    /// Said after the dash: "not connected", "not read yet", "could not be read". Nil once read.
    public var reason: String? {
        switch self {
        case .notConnected: return PlanCardText.notConnected
        case .notRead: return PlanCardText.notReadYet
        case .failed: return PlanCardText.couldNotRead
        case .read: return nil
        }
    }
}


/// A sport's sessions or minutes in a week against what the block asks for: "Gym 1 of 3", "Run 14 of 26 min".
public struct PhoneSportCount: Equatable, Sendable {
    public let sport: Sport
    public let text: String
    public let accessibilityText: String
}

/// The ring card of one week of the block: its ring with pace and legend, and the sport counts.
public struct PhoneBlockWeekLoad: Equatable, Sendable {
    /// The week's ring, as Today's: done load against the week's `load.planned.v1`. Without a plan when the library
    /// could not be read. Nil when the training could not be read: a ring without a sport would look complete.
    public let ring: PhoneWeekRing?
    /// Gym, running, BJJ; only the sports the week asks for. Done is Progress's count of the week: every session,
    /// and the running minutes. Empty when the training could not be read.
    public let counts: [PhoneSportCount]
    /// "Gym 1 of 3 · Run 14 of 26 min · BJJ 1 of 2". Empty when the week asks for nothing.
    public let countsText: String
    public let countsAccessibilityText: String
    /// `RingText.couldNotRead` when the training could not be read, `RingText.planNotRead` when the library could not
    /// be read: the ring then has no plan.
    public let note: String?

    /// Week `number` of the active block, from 1. Nil without an active block and for a week it does not have.
    /// `weeks`: Progress's sessions, grouped once; nil when they could not be read. `runs`: what is known of the runs,
    /// so that running is a known figure only after a read of Health that reached its end. The typical efforts are the
    /// ones of `blocks` (UI2-5, D-V2-01), as on Today.
    public static func make(
        _ number: Int, blocks: BlockStoreRead?, library: PlanLibrary?, weeks: SessionWeeks?, runs: RunReadState,
        nowMs: Int64, clock: PhoneClock
    ) -> PhoneBlockWeekLoad? {
        let calendar = clock.calendar
        let today = TrainingDay(nowMs, timeZone: calendar.timeZone)
        guard let blocks, let block = blocks.active(on: today), (1...block.weekCount).contains(number) else { return nil }
        let monday = block.startDay.adding(7 * (number - 1))
        guard let targets = PlannedLoad.targets(week: monday, block: block, moves: blocks.moves) else { return nil }
        let gymMinutes = PlannedLoad.gymMinutes(library)
        let plan = gymMinutes.flatMap { minutes -> PlannedWeek? in
            PlannedLoad.blockWeek(
                monday, today: today, block: block, moves: blocks.moves, efforts: blocks.efforts, gymMinutes: minutes)
        }
        let training = weeks?.week(holding: monday)
        let counts = training.map { week -> [PhoneSportCount] in
            Self.counts(week, targets, runs: runs)
        } ?? []
        var note: String?
        if training == nil {
            note = RingText.couldNotRead
        } else if gymMinutes == nil {
            note = RingText.planNotRead
        }
        return PhoneBlockWeekLoad(
            ring: training.map { week -> PhoneWeekRing in PhoneWeekRing.make(week, plan: plan) }, counts: counts,
            countsText: counts.map { count -> String in count.text }.joined(separator: " · "),
            countsAccessibilityText: counts.map { count -> String in count.accessibilityText }.joined(separator: ", "),
            note: note)
    }

    static func counts(_ week: TrainingWeek, _ targets: BlockWeekTargets, runs: RunReadState) -> [PhoneSportCount] {
        var counts: [PhoneSportCount] = []
        if targets.gymSessions > 0 {
            let done = week.totals(.gym).sessions
            counts.append(PhoneSportCount(
                sport: .gym, text: "\(ProgressText.sport(.gym)) \(done) of \(targets.gymSessions)",
                accessibilityText: "\(ProgressText.sport(.gym)) \(done) of \(targets.gymSessions) sessions"))
        }
        if targets.runMinutes > 0 {
            counts.append(running(week.totals(.running), target: targets.runMinutes, runs: runs))
        }
        if targets.bjjSessions > 0 {
            let done = week.totals(.bjj).sessions
            counts.append(PhoneSportCount(
                sport: .bjj, text: "\(ProgressText.sport(.bjj)) \(done) of \(targets.bjjSessions)",
                accessibilityText: "\(ProgressText.sport(.bjj)) \(done) of \(targets.bjjSessions) sessions"))
        }
        return counts
    }

    /// Only after a read of Health that reached its end: no run is 0 minutes, and the runs are all of it. Otherwise a
    /// dash and why, never a 0 or a part that looks whole. Runs without a known time are said, so that the minutes are
    /// never taken for all of it.
    private static func running(_ running: SessionTotals, target: Int64, runs: RunReadState) -> PhoneSportCount {
        let name = ProgressText.sport(.running)
        let planned = "\(target) minutes planned"
        if let reason = runs.reason {
            return PhoneSportCount(
                sport: .running, text: "\(PlanCardText.run) \(PhoneText.dash) of \(target) min, \(reason)",
                accessibilityText: "\(name) \(planned), \(reason)")
        }
        let minutes: Int64? = running.sessions == 0 ? 0 : running.minutes
        var text = "\(PlanCardText.run) \(minutes.map { value -> String in "\(value)" } ?? PhoneText.dash) of \(target) min"
        var spoken = minutes.map { value -> String in "\(name) \(value) of \(target) minutes" } ?? "\(name) \(planned)"
        if running.withoutMinutes > 0 {
            text += " (\(PlanCardText.withoutTime(running.withoutMinutes)))"
            spoken += ", \(PlanCardText.withoutTime(running.withoutMinutes))"
        }
        return PhoneSportCount(sport: .running, text: text, accessibilityText: spoken)
    }
}

// MARK: S01, workouts

/// A workout of the library as a lettered tile: the letter, the name, its size and when it was last trained.
public struct PhoneWorkoutTile: Equatable, Identifiable, Sendable {
    public let id: UUID
    /// "A" for "Gym A".
    public let letter: String
    public let name: String
    /// "6 exercises · 14 sets".
    public let detail: String
    /// "Fri 4 Dec". Nil when it was never trained; a dash when the days could not be read.
    public let last: String?
    public let accessibilityText: String

    /// `lastTrained`: `AppDatabase.lastTrainedWorkouts`, nil when it could not be read: the tile then says the day
    /// is not known, never "not trained yet".
    public static func make(_ workout: LibraryWorkout, lastTrained: [UUID: Int64]?, clock: PhoneClock) -> PhoneWorkoutTile {
        let detail = PlanWords.summary(workout.details)
        let name = workout.details.name
        guard let lastTrained else {
            return PhoneWorkoutTile(
                id: workout.id, letter: letter(name), name: name, detail: detail, last: PhoneText.dash,
                accessibilityText: "\(name), \(detail), \(PlanCardText.lastNotKnown)")
        }
        let last = lastTrained[workout.id].map { ms -> String in clock.day(ms) }
        var spokenLast = PlanCardText.notTrainedYet
        if let last { spokenLast = "last \(last)" }
        return PhoneWorkoutTile(
            id: workout.id, letter: letter(name), name: name, detail: detail, last: last,
            accessibilityText: "\(name), \(detail), \(spokenLast)")
    }

    /// A short last word, as in "Gym A" or "Gym A2"; otherwise the first letter of the name, in capitals.
    public static func letter(_ name: String) -> String {
        let words = name.split(whereSeparator: { character -> Bool in character.isWhitespace })
        if words.count > 1, let last = words.last, last.count <= 2 { return last.uppercased() }
        guard let first = words.first?.first else { return PhoneText.dash }
        return String(first).uppercased()
    }
}

// MARK: S03, the planned load in the suggestion sheet

/// The planned load of the week a suggestion changes, before and after it (`load.planned.v1`). After is the block as
/// the approval would leave it, with the move it records: a missed session planned again counts once, as on Today.
public struct PhoneSuggestionLoad: Equatable, Sendable {
    /// "Week's planned load", or "Week 3 planned load" for a week other than today's.
    public let title: String
    public let before: Int64
    public let after: Int64
    /// "1,600, unchanged" or "1,600 → 1,520".
    public let text: String
    public let accessibilityText: String

    public var isUnchanged: Bool { before == after }

    /// The week of the first day or the first week's effort that changes, or today's when nothing does. Nil when that
    /// week has no plan.
    static func make(_ suggestion: BlockSuggestion, _ facts: BlockFacts, efforts: TypicalEffort) -> PhoneSuggestionLoad? {
        let planBefore = suggestion.before
        let planAfter = suggestion.draft.plan
        let changedDay = planBefore.days.indices.first { index -> Bool in
            planAfter.days.indices.contains(index) && planBefore.days[index] != planAfter.days[index]
        }.map { index -> TrainingDay in planBefore.startDay.adding(index) }
        // Effort is planned by week: a change of reps in reserve alone is a change of that week.
        let changedWeek = planBefore.efforts.indices.first { week -> Bool in
            planAfter.efforts.indices.contains(week) && planBefore.efforts[week] != planAfter.efforts[week]
        }.map { week -> TrainingDay in planBefore.startDay.adding(7 * week) }
        let day = [changedDay, changedWeek].compactMap { item -> TrainingDay? in item }.min() ?? facts.today
        let gymMinutes = PlannedLoad.gymMinutes(facts.library, adding: suggestion.draft.newWorkouts)
        let approved = PlannedLoad.approving(suggestion, block: facts.block, moves: facts.moves)
        guard let before = PlannedLoad.plannedLoad(
                  week: day, block: facts.block, moves: facts.moves, efforts: efforts, gymMinutes: gymMinutes)?.total,
              let after = PlannedLoad.plannedLoad(
                  week: day, block: approved.block, moves: approved.moves, efforts: efforts, gymMinutes: gymMinutes)?.total
        else { return nil }
        let week = day.monday.days(since: facts.block.startDay.monday) / 7 + 1
        let title = day.monday == facts.today.monday ? PlanCardText.weeksPlannedLoad : PlanCardText.plannedLoad(week: week)
        let was = RingText.number(before)
        let will = RingText.number(after)
        let isSame = before == after
        return PhoneSuggestionLoad(
            title: title, before: before, after: after,
            text: isSame ? "\(was), \(PlanCardText.unchanged)" : "\(was) → \(will)",
            accessibilityText: isSame ? "\(title), \(was), \(PlanCardText.unchanged)" : "\(title), was \(was), will be \(will)")
    }
}
