import Foundation
import TrainingStore

// UI2-3: History in design v2 (`docs/design/screens-v2.md` section 6, S04), as values. The rows, their order and the
// filters are `PhoneHistoryItems` as built; they are grouped by week, and each week's header carries its load. A
// session's load is Progress's (`load.session_rpe.v1`, the same `SportSession` for the same stored session), so a
// week's header equals Progress's load for that week (UIH-T1). A session without an effort adds nothing, and a week
// with none rated says a dash, never 0 (J2).

public enum HistoryText {
    public static let incomplete = "Incomplete"
    public static let possibleDuplicate = "Possible duplicate"
    public static let answersDisagree = "Answers disagree"

    /// "load 1,395".
    public static func load(_ load: Int64) -> String { "load \(RingText.number(load))" }

    /// A week without a rated session (J2).
    public static let noLoad = "load \(PhoneText.dash)"
}

/// One row of History: the built row, and what design v2 shows beside it.
public struct PhoneHistoryEntry: Equatable, Identifiable, Sendable {
    /// The row as built: what it opens, its title and its state.
    public let item: PhoneHistoryItem
    public let sport: Sport
    /// Done; to do while the workout runs on the watch.
    public let node: PhoneNodeState
    public let title: String
    /// Who recorded a run: "Apple Watch". Nil for the others.
    public let source: String?
    /// "Mon 30 Nov · 9 of 9 planned · 09:00 – 09:45"; "Mon 30 Nov · 27:41 · 5:31 /km";
    /// "Mon 30 Nov · class 45 · sparring 30".
    public let line: String
    /// The key figure: "45 min", "5.01 km", "75 min". Nil when not known, as while a workout runs.
    public let figure: String?
    /// "Incomplete", "Possible duplicate", "Answers disagree", in Caution.
    public let caution: String?
    /// "Not counted", in Quiet.
    public let quietNote: String?
    /// "load 260". Nil without one: no effort, no time, or not counted.
    public let load: String?
    /// The session as Progress counts it. Nil when Progress does not count it.
    public let session: SportSession?
    public let startedAtMs: Int64
    /// The built row's words, and its load.
    public let accessibilityText: String

    public var id: UUID { item.id }
}

/// One week of History.
public struct PhoneHistoryWeek: Equatable, Sendable {
    /// The Monday, 00:00, in the phone's calendar.
    public let weekStartMs: Int64
    /// "This week", "Last week", "Week of 16 Nov", and the year when it is not this year's.
    public let title: String
    /// The week's load as Progress has it, for the sports shown. Nil when none of them is rated, or not known.
    public let loadValue: Int64?
    /// "load 1,395"; "load –" when no session shown is rated; nil when a part could not be read, so a total without
    /// one of the sports never looks complete.
    public let load: String?
    public let entries: [PhoneHistoryEntry]
    /// "This week, load 1,395".
    public let accessibilityText: String
}

public struct PhoneHistoryWeeks: Equatable, Sendable {
    /// Newest week first, each with its rows newest first.
    public let weeks: [PhoneHistoryWeek]
    /// As built: the rows in their order, what to say when there is none, and `Connect runs`.
    public let items: PhoneHistoryItems

    public var isEmpty: Bool { weeks.isEmpty }

    /// `runs`, `bjj` and `efforts` are nil when they could not be read. A week's load is the sum over the sports the
    /// filter shows: every sport under All, as Progress's weekly load; one sport under its own filter, as Progress's
    /// load of that sport.
    public static func make(
        _ read: PhoneStoreRead, runs: PhoneRuns?, bjj: [BJJSession]?, efforts: SessionEfforts?,
        filter: PhoneHistoryFilter, nowMs: Int64, clock: PhoneClock
    ) -> PhoneHistoryWeeks {
        let items = PhoneHistoryItems.make(read, runs: runs, bjj: bjj, filter: filter, nowMs: nowMs, clock: clock)
        let known = isKnown(filter, runs: runs, bjj: bjj, efforts: efforts)
        // The runs that count, with the session Progress makes of each.
        var runSessions: [UUID: SportSession] = [:]
        if let runs, let efforts {
            let counted = runs.ledger.countedRuns
            for (run, session) in zip(counted, SportSession.runs(runs.ledger, efforts: runs.efforts(efforts))) {
                runSessions[run.healthUUID] = session
            }
        }
        var weeks: [PhoneHistoryWeek] = []
        var pending: [PhoneHistoryEntry] = []
        var openWeek: Int64?
        func close() {
            guard let week = openWeek else { return }
            weeks.append(Self.week(week, pending, known: known, nowMs: nowMs, clock: clock))
            pending = []
        }
        for item in items.sections.flatMap({ section -> [PhoneHistoryItem] in section.items }) {
            let entry: PhoneHistoryEntry?
            switch item {
            case .workout(let row):
                entry = read.workouts.first { workout -> Bool in workout.workoutID == row.workoutID }
                    .map { workout -> PhoneHistoryEntry in Self.workout(row, workout, efforts: efforts) }
            case .run(let row):
                entry = runs?.ledger.runs.first { run -> Bool in run.healthUUID == row.runID }
                    .map { run -> PhoneHistoryEntry in
                        Self.run(row, run, session: runSessions[run.healthUUID], clock: clock)
                    }
            case .bjj(let row):
                entry = bjj?.first { session -> Bool in session.sessionID == row.sessionID }
                    .map { session -> PhoneHistoryEntry in Self.bjj(row, session, clock: clock) }
            }
            guard let entry else { continue }
            let week = clock.weekStartMs(entry.startedAtMs)
            if week != openWeek {
                close()
                openWeek = week
            }
            pending.append(entry)
        }
        close()
        return PhoneHistoryWeeks(weeks: weeks, items: items)
    }

    /// The reads a week's load under `filter` needs: a total without one of its sports would look complete.
    static func isKnown(_ filter: PhoneHistoryFilter, runs: PhoneRuns?, bjj: [BJJSession]?, efforts: SessionEfforts?)
        -> Bool
    {
        switch filter {
        case .all: return runs != nil && bjj != nil && efforts != nil
        case .strength: return efforts != nil
        case .runs: return runs != nil && efforts != nil
        case .bjj: return bjj != nil
        }
    }

    static func week(_ weekStartMs: Int64, _ entries: [PhoneHistoryEntry], known: Bool, nowMs: Int64, clock: PhoneClock)
        -> PhoneHistoryWeek
    {
        let title = Self.title(weekStartMs, nowMs: nowMs, clock: clock)
        guard known else {
            return PhoneHistoryWeek(
                weekStartMs: weekStartMs, title: title, loadValue: nil, load: nil, entries: entries,
                accessibilityText: title)
        }
        let sessions = entries.compactMap { entry -> SportSession? in entry.session }
        let value = SessionTotals(sessions).load
        let text = value.map { load -> String in HistoryText.load(load) } ?? HistoryText.noLoad
        return PhoneHistoryWeek(
            weekStartMs: weekStartMs, title: title, loadValue: value, load: text, entries: entries,
            accessibilityText: "\(title), \(value == nil ? "no load" : text)")
    }

    /// Progress's week titles, with the year for a week of another year.
    static func title(_ weekStartMs: Int64, nowMs: Int64, clock: PhoneClock) -> String {
        let title = clock.weekTitle(weekStartMs, nowMs: nowMs)
        let year = clock.calendar.component(.year, from: clock.date(weekStartMs))
        let thisYear = clock.calendar.component(.year, from: clock.date(nowMs))
        guard year != thisYear, weekStartMs < clock.previousWeekStartMs(nowMs) else { return title }
        return "\(title) \(year)"
    }

    static func entryAccessibility(_ text: String, load: String?) -> String {
        load.map { value -> String in "\(text), \(value)" } ?? text
    }

    static func workout(_ row: PhoneHistoryRow, _ workout: PhoneWorkoutRead, efforts: SessionEfforts?)
        -> PhoneHistoryEntry
    {
        // Progress's session of the workout: finished, with a logged set. Its minutes need no effort.
        let timed = SportSession.gym([workout], efforts: SessionEfforts()).first
        let session = efforts.flatMap { known -> SportSession? in SportSession.gym([workout], efforts: known).first }
        let load = session?.load.map { value -> String in HistoryText.load(value.value) }
        return PhoneHistoryEntry(
            item: .workout(row), sport: .gym, node: row.trailing == .inProgress ? .toDo : .done, title: row.title,
            source: nil, line: row.subtitle,
            figure: timed?.minutes.map { minutes -> String in "\(minutes) min" },
            caution: row.trailing == .incomplete ? HistoryText.incomplete : nil, quietNote: nil, load: load,
            session: session, startedAtMs: workout.startedAtMs,
            accessibilityText: entryAccessibility(row.accessibilityText, load: load))
    }

    static func run(_ row: PhoneRunRow, _ run: HealthRun, session: SportSession?, clock: PhoneClock)
        -> PhoneHistoryEntry
    {
        var caution: String?
        var quietNote: String?
        switch row.trailing {
        case .chevron: break
        case .possibleDuplicate: caution = HistoryText.possibleDuplicate
        case .answersDisagree: caution = HistoryText.answersDisagree
        case .notCounted: quietNote = PhoneRunDetail.notCounted
        }
        let load = session?.load.map { value -> String in HistoryText.load(value.value) }
        return PhoneHistoryEntry(
            item: .run(row), sport: .running, node: .done, title: row.title, source: row.source,
            line: "\(clock.day(run.startedAtMs)) · \(RunText.time(run.durationMs)) · \(RunText.pace(run.paceSecondsPerKm))",
            figure: RunText.distance(run.distanceMeters), caution: caution, quietNote: quietNote, load: load,
            session: session, startedAtMs: run.startedAtMs,
            accessibilityText: entryAccessibility(row.accessibilityText, load: load))
    }

    static func bjj(_ row: PhoneBJJRow, _ session: BJJSession, clock: PhoneClock) -> PhoneHistoryEntry {
        let entry = session.entry
        let counted = SportSession.bjj([session]).first
        let load = counted?.load.map { value -> String in HistoryText.load(value.value) }
        return PhoneHistoryEntry(
            item: .bjj(row), sport: .bjj, node: .done, title: row.title, source: nil,
            line: "\(clock.day(entry.startedAtMs)) · class \(entry.classMinutes) · sparring \(entry.sparringMinutes)",
            figure: "\(entry.totalMinutes) min", caution: nil, quietNote: nil, load: load, session: counted,
            startedAtMs: entry.startedAtMs, accessibilityText: entryAccessibility(row.accessibilityText, load: load))
    }
}
