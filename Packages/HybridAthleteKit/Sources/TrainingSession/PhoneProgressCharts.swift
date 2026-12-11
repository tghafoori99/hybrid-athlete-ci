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

    /// "G", "R", "B": the sport's first letter, on its part of a bar and on its marks, so that no mark is its sport by
    /// colour alone.
    public static func letter(_ sport: Sport) -> String { String(ProgressText.sport(sport).prefix(1)) }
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
    /// "Gym 260 AU, 1 of 1 session rated; Running no load; BJJ 180 AU, 1 of 2 sessions rated; total 440 AU; block
    /// plan 1,600 AU": each sport's load and how much of it is rated, as its own bar had it.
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
                    spoken.append(unrated(sport, week.sports.first { item -> Bool in item.sport == sport }))
                    continue
                }
                segments.append(PhoneLoadSegment(sport: sport, load: bar.load, base: base))
                base += bar.load
                // Its load and its coverage, "260 AU, 1 of 1 session rated", as its own bar said them.
                spoken.append("\(ProgressText.sport(sport)) \(bar.accessibilityValue)")
            }
            let total: Int64? = segments.isEmpty ? nil : base
            spoken.append(total.map { value -> String in "total \(ProgressText.load(value))" } ?? "no load")
            if let plan { spoken.append("\(ProgressChartText.blockPlan.lowercased()) \(ProgressText.load(plan))") }
            columns.append(PhoneLoadColumn(
                label: week.label, isCurrent: isLastCurrent && index == part.weeks.count - 1, segments: segments,
                total: total, planned: plan, accessibilityLabel: week.title,
                accessibilityValue: spoken.joined(separator: "; ")))
        }
        let highest = columns.map { column -> Int64 in max(column.total ?? 0, column.planned ?? 0) }.max() ?? 0
        return PhoneLoadChart(columns: columns, top: max(1, highest), note: note)
    }

    /// A sport without a part has no rated session: "Gym no load, 0 of 1 session rated · 1 without time", its whole
    /// coverage as its tile's figures have it; "Gym no load" without a session, and for runs that are not connected.
    static func unrated(_ sport: Sport, _ figures: PhoneSportFigures?) -> String {
        let name = "\(ProgressText.sport(sport)) no load"
        guard let figures, let sessions = Int64(figures.sessions), sessions > 0 else { return name }
        return "\(name), \(figures.coverage)"
    }

    /// `load` on this chart's one scale, `height` points tall.
    public func points(_ load: Int64, height: Double) -> Double { Double(load) / Double(top) * height }

    /// Where each part of a bar is drawn, gym at the baseline first, on the scale `height` points tall. Each part
    /// starts where the one below it was drawn and ends at its true top, its `base + load` on the scale, so the bar's
    /// top is its total and meets a plan line of the same load. The gap under a part with one below it comes out of
    /// its own height, and only when the part is at least twice the gap. A gap never makes a part vanish, and no two
    /// parts share a span: each part with a load is at least a point high.
    ///
    /// The one deviation: a part under a point is drawn a point high, so the bar's top can be above its total by at
    /// most a point for each such part. In every other case the top is exactly the total.
    public func spans(_ segments: [PhoneLoadSegment], height: Double, gap: Double) -> [PhoneBarSpan] {
        var spans: [PhoneBarSpan] = []
        var drawnTop: Double = 0
        for segment in segments {
            let lower = points(segment.base, height: height)
            let upper = points(segment.base + segment.load, height: height)
            let separated = !spans.isEmpty && upper - lower >= 2 * gap
            let bottom = separated ? drawnTop + gap : drawnTop
            let end = segment.load > 0 ? max(upper, bottom + 1) : max(upper, bottom)
            spans.append(PhoneBarSpan(bottom: bottom, height: end - bottom))
            drawnTop = end
        }
        return spans
    }
}

/// A part of a bar, in points up from the baseline.
public struct PhoneBarSpan: Equatable, Sendable {
    public let bottom: Double
    public let height: Double

    public var top: Double { bottom + height }
}

/// The block's planned load for each week Progress shows.
public struct PhoneProgressPlan: Equatable, Sendable {
    /// Oldest first, this week last; nil for a week with no day of the active block. Empty without a plan.
    public let weeks: [Int64?]
    /// Nil without a failure. A read that found no block is none.
    public let note: String?

    /// `blocks` is nil when the read failed; `library` is nil when it could not be read. Only the active block is
    /// drawn, over its weeks among the eight: `PlannedLoad.plannedLoad(week:)` of each, with the typical efforts of
    /// `blocks` (UI2-5, D-V2-01), as on Today.
    public static func make(
        _ blocks: BlockStoreRead?, library: PlanLibrary?, nowMs: Int64, clock: PhoneClock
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
                efforts: blocks.efforts, gymMinutes: gymMinutes)?.total
        }
        return PhoneProgressPlan(weeks: weeks, note: nil)
    }
}

/// The running bars' quiet scale: whole kilometres, its top even so that its middle is whole too.
public struct PhoneDistanceScale: Equatable, Sendable {
    /// The longest week rounded up to an even number of kilometres, at least 2.
    public let top: Int64

    public var middle: Int64 { top / 2 }
    /// "14" and "7", under the card's "km per week".
    public var topText: String { DisplayText.decimal(top, scale: 1) }
    public var middleText: String { DisplayText.decimal(middle, scale: 1) }

    public static func make(_ bars: [PhoneDistanceBar]) -> PhoneDistanceScale {
        let longest = bars.map { bar -> Double in bar.kilometres }.max() ?? 0
        let half = Int64((longest / 2).rounded(.up))
        return PhoneDistanceScale(top: max(2, half * 2))
    }

    /// A week's bar as a share of the scale's height.
    public func fraction(_ kilometres: Double) -> Double { min(max(kilometres, 0) / Double(top), 1) }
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
