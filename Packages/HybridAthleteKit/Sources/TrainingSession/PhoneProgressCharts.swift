import Foundation
import TrainingStore

// UI2-4: the Progress tab in design v2 (`docs/design/screens-v2.md` section 6, S08) as values: the load by week as
// stacked bars with the block's planned load, the sport tiles, and the lift's estimate as a figure. Every bar is made
// of the figures `PhoneProgress` already has (`load.session_rpe.v1`), and the plan is `load.planned.v1`, so nothing
// here is a new sum (V1). The views only draw these.

public enum ProgressChartText {
    public static let loadByWeek = "Load by week"
    public static let loadSum = "effort × minutes"
    public static let blockPlan = "Block plan"
    public static let lifts = "Lifts"
    public static let running = "Running"
    public static let kmPerWeek = "km per week"
    public static let latestRuns = "Latest runs"
    public static let hrZones = "HR zones"
    public static let hrvAndSleep = "HRV and sleep"
    public static let estimate = "est. 1RM"
}

// MARK: Load by week

/// One sport's part of a week's bar: from `base` to `base + load`, on the chart's one scale.
public struct PhoneLoadSegment: Equatable, Sendable {
    public let sport: Sport
    public let load: Int64
    /// The load of the parts below it.
    public let base: Int64
}

/// One week's bar.
public struct PhoneLoadColumn: Equatable, Identifiable, Sendable {
    /// "30 Nov", as `PhoneWeekFigures.label`.
    public let label: String
    /// This week: its label is white.
    public let isCurrent: Bool
    /// Gym at the bottom, then running, then BJJ on top. A sport without a rated session has no part (P2).
    public let segments: [PhoneLoadSegment]
    /// The sum of the parts. Nil when no session is rated.
    public let total: Int64?
    /// The block's planned load of the week (`load.planned.v1`). Nil for a week with no day of the block.
    public let planned: Int64?
    /// "This week".
    public let accessibilityLabel: String
    /// "Gym 260 AU, Running 200 AU, BJJ 180 AU, total 640 AU, block plan 1,600 AU".
    public let accessibilityValue: String

    public var id: String { label }
}

/// Eight stacked bars on one scale, and the block's plan over its weeks.
public struct PhoneLoadChart: Equatable, Sendable {
    /// Oldest first, as `PhoneWeekPart.weeks`.
    public let columns: [PhoneLoadColumn]
    /// The top of the one scale: the highest bar or plan, at least 1.
    public let top: Int64
    /// Why there is no plan line though a block may run: its read or its plan's failed. Nil otherwise.
    public let note: String?

    /// The legend has the plan only when a line is drawn.
    public var hasPlan: Bool { columns.contains { column -> Bool in column.planned != nil } }

    /// `planned` is in the order of the weeks; a missing one is no plan. `isLastCurrent`: the last week is this week,
    /// as on Progress; a review's last week is not.
    public static func make(
        _ part: PhoneWeekPart, planned: [Int64?] = [], isLastCurrent: Bool = true, note: String? = nil
    ) -> PhoneLoadChart {
        var columns: [PhoneLoadColumn] = []
        for (index, week) in part.weeks.enumerated() {
            let plan = index < planned.count ? planned[index] : nil
            var segments: [PhoneLoadSegment] = []
            var base: Int64 = 0
            var spoken: [String] = []
            for sport in Sport.allCases {
                let bar = part.bars.first { item -> Bool in item.weekLabel == week.label && item.sport == sport }
                guard let bar else {
                    spoken.append("\(ProgressText.sport(sport)) no load")
                    continue
                }
                segments.append(PhoneLoadSegment(sport: sport, load: bar.load, base: base))
                base += bar.load
                spoken.append("\(ProgressText.sport(sport)) \(ProgressText.load(bar.load))")
            }
            let total: Int64? = segments.isEmpty ? nil : base
            spoken.append(total.map { value -> String in "total \(ProgressText.load(value))" } ?? "no load")
            if let plan { spoken.append("\(ProgressChartText.blockPlan.lowercased()) \(ProgressText.load(plan))") }
            columns.append(PhoneLoadColumn(
                label: week.label, isCurrent: isLastCurrent && index == part.weeks.count - 1, segments: segments,
                total: total, planned: plan, accessibilityLabel: week.title,
                accessibilityValue: spoken.joined(separator: ", ")))
        }
        let highest = columns.map { column -> Int64 in max(column.total ?? 0, column.planned ?? 0) }.max() ?? 0
        return PhoneLoadChart(columns: columns, top: max(1, highest), note: note)
    }
}

/// The block's planned load for each week Progress shows.
public struct PhoneProgressPlan: Equatable, Sendable {
    /// Oldest first, this week last; nil for a week with no day of the active block. Empty without a plan.
    public let weeks: [Int64?]
    /// Nil without a failure. A read that found no block is none.
    public let note: String?

    /// `blocks` is nil when the read failed; `library` is nil when it could not be read. Only the active block is
    /// drawn, over its weeks among the eight: `PlannedLoad.plannedLoad(week:)` of each.
    public static func make(
        _ blocks: BlockStoreRead?, library: PlanLibrary?, efforts: TypicalEffort = .defaults, nowMs: Int64,
        clock: PhoneClock
    ) -> PhoneProgressPlan {
        let calendar = clock.calendar
        guard let blocks else { return PhoneProgressPlan(weeks: [], note: BlockText.couldNotRead) }
        guard let active = blocks.active(on: TrainingDay(nowMs, timeZone: calendar.timeZone)) else {
            return PhoneProgressPlan(weeks: [], note: nil)
        }
        guard let gymMinutes = PlannedLoad.gymMinutes(library) else {
            return PhoneProgressPlan(weeks: [], note: RingText.planNotRead)
        }
        let weeks = TrainingWeek.starts(nowMs: nowMs, calendar: calendar).map { weekStartMs -> Int64? in
            PlannedLoad.plannedLoad(
                week: TrainingDay(weekStartMs, timeZone: calendar.timeZone), block: active, moves: blocks.moves,
                efforts: efforts, gymMinutes: gymMinutes)?.total
        }
        return PhoneProgressPlan(weeks: weeks, note: nil)
    }
}

/// A sport's tile under the bars: its name, its load, and its sessions and minutes.
public struct PhoneSportTile: Equatable, Sendable {
    public let sport: Sport
    /// "Gym".
    public let name: String
    /// "870 AU", or a dash.
    public let load: String
    /// "3 sessions · 145 min"; "0 sessions"; a dash for runs that are not connected.
    public let line: String
    /// As `PhoneSportFigures.accessibilityText`.
    public let accessibilityText: String

    public static func make(_ figures: PhoneSportFigures) -> PhoneSportTile {
        var line = figures.sessions
        if let count = Int64(figures.sessions) {
            let sessions = PhoneWords.plural(count, "session", "sessions")
            line = count == 0 ? sessions : "\(sessions) · \(figures.minutes)"
        }
        return PhoneSportTile(
            sport: figures.sport, name: figures.name, load: figures.load, line: line,
            accessibilityText: figures.accessibilityText)
    }
}

// MARK: Lifts

/// The shown workout's estimated one-repetition maximum as the lift's figure, and how it changed.
public struct PhoneLiftFigure: Equatable, Sendable {
    /// "37.33".
    public let value: String
    /// "kg each, est. 1RM".
    public let unit: String
    /// "+2.67 in 4": since the first workout with an estimate, counting the workouts from it to the shown one. Nil
    /// when the shown one is the first with an estimate.
    public let change: String?
    /// "est. 1RM 37.33 kg each, up 2.67 kg each over 4 workouts".
    public let accessibilityText: String

    /// The histories of the read, by lift, to find a lift's estimates.
    public static func histories(_ read: PhoneStoreRead?) -> [LiftID: LiftHistory] {
        var found: [LiftID: LiftHistory] = [:]
        for history in LiftHistory.all(read?.workouts ?? []) { found[history.id] = history }
        return found
    }

    /// Nil when the shown workout has no estimate (P5): its best set stays the figure, as before.
    public static func make(_ lift: PhoneLift, shown workoutID: UUID?, history: LiftHistory?) -> PhoneLiftFigure? {
        guard let history, let point = lift.point(workoutID),
              let last = history.workouts.lastIndex(where: { item -> Bool in item.workoutID == point.workoutID }),
              let estimate = history.workouts[last].estimate
        else { return nil }
        let convention = lift.id.loadConvention
        let unit = PhoneWords.unitWords(convention)
        let value = DisplayText.decimal(estimate.grams, scale: 1000)
        var spoken = "\(ProgressChartText.estimate) \(value) \(unit)"
        var change: String?
        let first = history.workouts.prefix(last).firstIndex { item -> Bool in item.estimate != nil }
        if let first, let before = history.workouts[first].estimate {
            let workouts = last - first + 1
            let difference = estimate.grams - before.grams
            let amount = DisplayText.decimal(abs(difference), scale: 1000)
            if difference > 0 {
                change = "+\(amount) in \(workouts)"
                spoken += ", up \(amount) \(unit) over \(workouts) workouts"
            } else if difference < 0 {
                change = "\u{2212}\(amount) in \(workouts)"
                spoken += ", down \(amount) \(unit) over \(workouts) workouts"
            } else {
                change = "\u{00B1}0 in \(workouts)"
                spoken += ", the same over \(workouts) workouts"
            }
        }
        return PhoneLiftFigure(
            value: value, unit: "\(unit), \(ProgressChartText.estimate)", change: change, accessibilityText: spoken)
    }
}
