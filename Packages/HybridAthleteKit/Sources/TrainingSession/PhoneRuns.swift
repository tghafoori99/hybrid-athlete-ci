import Foundation
import TrainingStore

// F4-01 and F4-02: runs on the iPhone as values (design `docs/design/screens-v1.md`, P3, P6 and
// section 8). Every number comes from the phone's own store; a measure Health did not give is a
// dash, never a zero, and pace needs both distance and time (R5).

/// What the run screens hold: the stored runs with their duplicates worked out, and how far the
/// reading has come.
public struct PhoneRuns: Equatable, Sendable {
    public let ledger: RunLedger
    /// F4-04: the owner's answers about duplicates, also about runs that are no longer stored.
    public let decisions: [RunPair: RunPairDecision]
    public let status: HealthRunImportStatus

    public init(_ read: HealthRunsRead) {
        ledger = RunLedger(runs: read.runs, decisions: read.decisions)
        decisions = read.decisions
        status = read.status
    }

    public var isConnected: Bool { status.connectedAtMs != nil }

    /// Health answers an app that may not read with nothing at all, so this never says "refused".
    public static let noRunsTitle = "No runs found"
    public static let checkAccess = "Check access in the Health app: your picture › Apps › Hybrid."
}

public enum RunText {
    /// "5.01 km", rounded to 10 m.
    public static func distance(_ meters: Int64?) -> String {
        guard let meters else { return PhoneText.dash }
        let hundredths = (meters + 5) / 10
        let rest = hundredths % 100
        return "\(hundredths / 100).\(rest < 10 ? "0" : "")\(rest) km"
    }

    /// "27:41", "1:02:03".
    public static func time(_ durationMs: Int64?) -> String {
        guard let durationMs else { return PhoneText.dash }
        return DisplayText.elapsed(durationMs / 1000)
    }

    /// "5:31 /km".
    public static func pace(_ secondsPerKm: Int64?) -> String {
        guard let secondsPerKm else { return PhoneText.dash }
        return "\(DisplayText.clock(secondsPerKm)) /km"
    }

    static func number(_ value: Int64?, _ unit: String) -> String {
        guard let value else { return PhoneText.dash }
        return "\(value) \(unit)"
    }
}

// MARK: P3. History with runs

public enum PhoneHistoryFilter: String, CaseIterable, Hashable, Sendable {
    case all, strength, runs, bjj

    public var title: String {
        switch self {
        case .all: return "All"
        case .strength: return "Strength"
        case .runs: return "Runs"
        case .bjj: return "BJJ"
        }
    }
}

public struct PhoneRunRow: Equatable, Sendable {
    public enum Trailing: Equatable, Sendable {
        case chevron
        /// It clearly overlaps another run and the owner has not answered.
        case possibleDuplicate
        /// The owner's answers about it contradict each other.
        case answersDisagree
        /// The owner said it is the same run as one that counts.
        case notCounted
    }

    public let runID: UUID
    /// "Run", "Indoor run".
    public let title: String
    /// "Apple Watch", "Strava": who recorded it.
    public let source: String
    /// "Mon 30 Nov · 5.01 km · 27:41".
    public let subtitle: String
    public let trailing: Trailing

    public var accessibilityText: String {
        var text = "\(title), \(source), \(subtitle)"
        if trailing == .possibleDuplicate { text += ", possible duplicate" }
        if trailing == .answersDisagree { text += ", answers disagree" }
        if trailing == .notCounted { text += ", not counted" }
        return text
    }

    static func title(_ run: HealthRun) -> String {
        run.isIndoor == true ? "Indoor run" : "Run"
    }

    static func make(_ run: HealthRun, ledger: RunLedger, clock: PhoneClock) -> PhoneRunRow {
        let open = ledger.matches(run.healthUUID).contains { match -> Bool in match.state == .possible }
        let trailing: Trailing
        if ledger.answersDisagree(run.healthUUID) {
            trailing = .answersDisagree
        } else if open {
            trailing = .possibleDuplicate
        } else {
            trailing = ledger.counts(run.healthUUID) ? .chevron : .notCounted
        }
        return PhoneRunRow(
            runID: run.healthUUID, title: title(run), source: run.sourceName,
            subtitle: "\(clock.day(run.startedAtMs)) · \(RunText.distance(run.distanceMeters)) · \(RunText.time(run.durationMs))",
            trailing: trailing)
    }
}

/// One row of History: a gym workout, a run or a BJJ session.
public enum PhoneHistoryItem: Equatable, Sendable {
    case workout(PhoneHistoryRow)
    case run(PhoneRunRow)
    case bjj(PhoneBJJRow)

    public var id: UUID {
        switch self {
        case .workout(let row): return row.workoutID
        case .run(let row): return row.runID
        case .bjj(let row): return row.sessionID
        }
    }
}

public struct PhoneHistoryItems: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        /// "This week", "Last week", "November 2026", as `PhoneHistory` titles them.
        public let title: String
        public let items: [PhoneHistoryItem]
    }

    public let sections: [Section]
    /// What to say when there is no row.
    public let emptyTitle: String
    public let emptyDetail: String
    /// The empty list offers `Connect runs`.
    public let offersConnect: Bool

    public var isEmpty: Bool { sections.isEmpty }

    /// Workouts, runs and BJJ in one list, newest start first. `runs` and `bjj` are nil when they could
    /// not be read.
    public static func make(
        _ read: PhoneStoreRead, runs: PhoneRuns?, bjj: [BJJSession]? = [], filter: PhoneHistoryFilter, nowMs: Int64,
        clock: PhoneClock
    ) -> PhoneHistoryItems {
        let runs = filter == .bjj ? nil : runs
        let sessions = filter == .all || filter == .bjj ? (bjj ?? []) : []
        let workouts = filter == .runs || filter == .bjj ? [] : read.workouts
        let stored = filter == .strength ? [] : (runs?.ledger.runs ?? [])
        // Both are newest first: take the newer head each time, a workout first when they are equal.
        var dated: [(startedAtMs: Int64, item: PhoneHistoryItem)] = []
        var nextRun = 0
        func takeRuns(after startedAtMs: Int64) {
            guard let runs else { return }
            while nextRun < stored.count, stored[nextRun].startedAtMs > startedAtMs {
                let run = stored[nextRun]
                dated.append((run.startedAtMs, .run(PhoneRunRow.make(run, ledger: runs.ledger, clock: clock))))
                nextRun += 1
            }
        }
        for workout in workouts {
            takeRuns(after: workout.startedAtMs)
            dated.append((workout.startedAtMs, .workout(PhoneHistoryRow.make(workout, clock: clock))))
        }
        takeRuns(after: .min)
        let thisWeek = clock.weekStartMs(nowMs)
        let lastWeek = clock.previousWeekStartMs(nowMs)
        var sections: [Section] = []
        for (startedAtMs, item) in PhoneBJJRow.merge(sessions, into: dated, clock: clock) {
            let title: String
            if startedAtMs >= thisWeek {
                title = "This week"
            } else if startedAtMs >= lastWeek {
                title = "Last week"
            } else {
                title = clock.month(startedAtMs)
            }
            if let last = sections.last, last.title == title {
                sections[sections.count - 1] = Section(title: title, items: last.items + [item])
            } else {
                sections.append(Section(title: title, items: [item]))
            }
        }
        if filter == .bjj {
            return PhoneHistoryItems(
                sections: sections, emptyTitle: BJJText.emptyTitle, emptyDetail: BJJText.emptyDetail, offersConnect: false)
        }
        guard filter == .runs else {
            return PhoneHistoryItems(
                sections: sections, emptyTitle: PhoneHistory.emptyTitle, emptyDetail: PhoneHistory.emptyDetail,
                offersConnect: false)
        }
        let connected = runs?.isConnected ?? true
        return PhoneHistoryItems(
            sections: sections, emptyTitle: connected ? PhoneRuns.noRunsTitle : "No runs yet",
            emptyDetail: connected ? PhoneRuns.checkAccess : "Your runs from Health appear here.",
            offersConnect: !connected)
    }
}

// MARK: A run

/// Another run this one overlaps, with the owner's answer.
public struct PhoneRunMatchLine: Equatable, Sendable {
    public let pair: RunPair
    /// "Strava".
    public let source: String
    /// "07:02 – 07:31 · 5.02 km".
    public let detail: String
    public let state: RunMatchState

    /// The ticks: `Two runs` keeps its tick when other answers contradict it.
    public var saysSame: Bool { state == .same }
    public var saysSeparate: Bool { state == .separate || state == .conflicting }
}

public struct PhoneRunDetail: Equatable, Sendable {
    public let runID: UUID
    public let title: String
    /// "Mon 30 Nov · 07:02 – 07:31".
    public let chip: String
    public let source: String
    /// Distance and time.
    public let main: [PhoneMetric]
    /// Average pace, average heart rate and energy.
    public let more: [PhoneMetric]
    /// Waiting for the owner's answer, or the answers contradict each other.
    public let banner: PhoneBanner?
    /// It is kept and shown, and left out of the totals.
    public let isCounted: Bool
    public let matches: [PhoneRunMatchLine]

    public static let sameRun = "Same run"
    public static let twoRuns = "Two runs"
    public static let notCounted = "Not counted"

    /// Nil when the phone does not hold the run (deleted in Health meanwhile).
    public static func make(_ runID: UUID, runs: PhoneRuns, clock: PhoneClock) -> PhoneRunDetail? {
        let ledger = runs.ledger
        guard let run = ledger.runs.first(where: { item -> Bool in item.healthUUID == runID }) else { return nil }
        var lines: [PhoneRunMatchLine] = []
        for match in ledger.matches(runID) {
            guard let other = ledger.runs.first(where: { item -> Bool in item.healthUUID == match.otherID }) else { continue }
            lines.append(PhoneRunMatchLine(
                pair: RunPair(runID, match.otherID), source: other.sourceName,
                detail: span(other, clock) + " · " + RunText.distance(other.distanceMeters), state: match.state))
        }
        var banner: PhoneBanner?
        if ledger.answersDisagree(runID) {
            banner = PhoneBanner(tone: .caution, title: "Answers disagree", detail: "Counted once. Change one answer.")
        } else if lines.contains(where: { line -> Bool in line.state == .possible }) {
            banner = PhoneBanner(tone: .caution, title: "Possible duplicate", detail: "Same run or two? Choose below.")
        }
        return PhoneRunDetail(
            runID: runID, title: PhoneRunRow.title(run), chip: "\(clock.day(run.startedAtMs)) · \(span(run, clock))",
            source: run.sourceName,
            main: [
                PhoneMetric(label: "Distance", value: RunText.distance(run.distanceMeters)),
                PhoneMetric(label: "Time", value: RunText.time(run.durationMs)),
            ],
            more: [
                PhoneMetric(label: "Avg pace", value: RunText.pace(run.paceSecondsPerKm)),
                PhoneMetric(label: "Avg heart rate", value: RunText.number(run.averageHeartRateBpm, "bpm")),
                PhoneMetric(label: "Energy", value: RunText.number(run.activeEnergyKcal, "kcal")),
            ],
            banner: banner, isCounted: ledger.counts(runID), matches: lines)
    }

    private static func span(_ run: HealthRun, _ clock: PhoneClock) -> String {
        PhoneWords.span(startedAtMs: run.startedAtMs, finishedAtMs: run.endedAtMs, clock: clock)
    }
}

// MARK: P6. Settings, Runs

/// What `To check` opens: the run itself, or a list when there are several.
public enum PhoneRunsToCheck: Hashable, Sendable {
    case run(UUID)
    case list

    /// Nil when no run needs an answer.
    public static func make(_ runs: PhoneRuns) -> PhoneRunsToCheck? {
        let open = runIDs(runs)
        guard let first = open.first else { return nil }
        return open.count == 1 ? .run(first) : .list
    }

    /// The runs that need an answer, in History's order and as its rows.
    public static func rows(_ runs: PhoneRuns, clock: PhoneClock) -> [PhoneRunRow] {
        let open = Set(runIDs(runs))
        return runs.ledger.runs
            .filter { run -> Bool in open.contains(run.healthUUID) }
            .map { run -> PhoneRunRow in PhoneRunRow.make(run, ledger: runs.ledger, clock: clock) }
    }

    /// One recording for each open question: the run screen shows both, so the other recording is
    /// left out unless it has a question of its own.
    private static func runIDs(_ runs: PhoneRuns) -> [UUID] {
        var asked: [UUID] = []
        for run in runs.ledger.runs {
            let isOpen = runs.ledger.matches(run.healthUUID).contains { match -> Bool in
                (match.state == .possible || match.state == .conflicting) && !asked.contains(match.otherID)
            }
            if isOpen { asked.append(run.healthUUID) }
        }
        return asked
    }
}

public struct PhoneRunFacts: Equatable, Sendable {
    /// "Not connected", "Connected", "No runs found".
    public let connection: String
    /// "Mon 7 Dec, 10:12", or a dash.
    public let lastImport: String
    /// Runs that count; a dash before connecting.
    public let count: String
    /// Stored runs that a total leaves out. Nil when there are none.
    public let notCounted: String?
    /// Pairs without an answer, or with answers that disagree. Nil when there are none.
    public let toCheck: String?
    /// The second line of the `Runs` row: "Connected · Mon 7 Dec, 10:12".
    public let rowDetail: String

    public static func make(_ runs: PhoneRuns, clock: PhoneClock) -> PhoneRunFacts {
        let stored = runs.ledger.runs.count
        let counted = runs.ledger.countedRuns.count
        let open = runs.ledger.openPairCount
        let lastImport = runs.status.lastImportAtMs.map { ms -> String in "\(clock.day(ms)), \(clock.time(ms))" }
        let connection: String
        if !runs.isConnected {
            connection = "Not connected"
        } else if stored == 0, lastImport != nil {
            connection = PhoneRuns.noRunsTitle
        } else {
            connection = "Connected"
        }
        return PhoneRunFacts(
            connection: connection, lastImport: lastImport ?? PhoneText.dash,
            count: runs.isConnected ? "\(counted)" : PhoneText.dash,
            notCounted: stored > counted ? "\(stored - counted)" : nil, toCheck: open > 0 ? "\(open)" : nil,
            rowDetail: lastImport.map { text -> String in "\(connection) · \(text)" } ?? connection)
    }
}
