import Foundation
import TrainingStore

// F4-04: the Progress tab as values: Week, Lifts and Running. The views only lay these out. Everything is
// worked out from the stored sessions each time (P1); what is not known is a dash or is left out, never 0.

public enum ProgressText {
    public static let loadMeaning = "Load = effort × minutes, in arbitrary units (AU)."
    public static let rateFirst = "Rate a session to see load."
    public static let couldNotRead = "Could not read progress"
    public static let noDistance = "No distance in these weeks."
    public static let oneWorkout = "The chart starts with the second workout."

    public static func sport(_ sport: Sport) -> String {
        switch sport {
        case .gym: return "Gym"
        case .running: return "Running"
        case .bjj: return "BJJ"
        }
    }

    /// The week chosen, if it is still one of the weeks shown; nil is this week, the last one.
    static func chosen(_ label: String?, in labels: [String]) -> String? {
        label.flatMap { text -> String? in labels.contains(text) ? text : nil }
    }

    /// The week beside the chosen one; nil at the end, which is this week, and the first one stays the first.
    static func label(_ labels: [String], after label: String?, forward: Bool) -> String? {
        let last = labels.count - 1
        let now = label.flatMap { text -> Int? in labels.firstIndex(of: text) } ?? last
        let next = max(now + (forward ? 1 : -1), 0)
        return next < last ? labels[next] : nil
    }

    /// The titles of histories: a name that more than one has gets its equipment.
    public static func titles(_ names: [String], _ lifts: [LiftID]) -> [String] {
        zip(names, lifts).map { name, lift -> String in
            let isShared = names.filter { other -> Bool in other == name }.count > 1
            return isShared ? "\(name) · \(PhoneWords.equipmentName(lift.equipmentKey))" : name
        }
    }

    public static func minutes(_ minutes: Int64?) -> String {
        minutes.map { value -> String in "\(DisplayText.decimal(value, scale: 1)) min" } ?? PhoneText.dash
    }

    public static func load(_ load: Int64?) -> String {
        load.map { value -> String in "\(DisplayText.decimal(value, scale: 1)) AU" } ?? PhoneText.dash
    }

    /// "5 of 6 sessions rated", and " · 1 without time" when a session's time is not known: it is in
    /// neither the minutes nor the load.
    static func coverage(_ totals: SessionTotals) -> String {
        guard totals.sessions > 0 else { return "No sessions" }
        var text = "\(totals.rated) of \(totals.sessions) \(totals.sessions == 1 ? "session" : "sessions") rated"
        if totals.withoutMinutes > 0 { text += " · \(totals.withoutMinutes) without time" }
        return text
    }

    /// "28 kg each × 10", "60 kg plates × 8", "BW × 12", "BW + 10 kg × 5": as the exercise records it (P4).
    public static func set(_ weightGrams: Int64, _ reps: Int64, _ convention: LoadConvention) -> String {
        "\(weight(weightGrams, convention)) × \(reps)"
    }

    public static func weight(_ grams: Int64, _ convention: LoadConvention) -> String {
        let number = DisplayText.decimal(grams, scale: 1000)
        guard convention == .bodyweightPlus else { return "\(number) \(PhoneWords.unitWords(convention))" }
        return grams == 0 ? DisplayText.noLoad : "\(DisplayText.noLoad) + \(number) kg"
    }
}

/// What an empty part says: what to log first.
public struct PhoneEmptyPart: Equatable, Sendable {
    public let title: String
    public let detail: String
}

// MARK: Week

/// One sport in one week.
public struct PhoneSportFigures: Equatable, Sendable {
    public let sport: Sport
    /// "Gym".
    public let name: String
    /// "3"; a dash for runs that are not connected.
    public let sessions: String
    /// "145 min".
    public let minutes: String
    /// "870 AU".
    public let load: String
    /// "Gym, 3 sessions, 145 min, load 870 AU".
    public let accessibilityText: String
    /// UI2-4: "2 of 3 sessions rated · 1 without time", as `ProgressText.coverage` of the sport's sessions.
    public let coverage: String

    static func make(
        _ sport: Sport, _ totals: SessionTotals, isConnected: Bool, notConnected: String = "not connected"
    ) -> PhoneSportFigures {
        let name = ProgressText.sport(sport)
        let known = isConnected || totals.sessions > 0
        let minutes = ProgressText.minutes(totals.minutes)
        let load = ProgressText.load(totals.load)
        var spoken = [name, known ? PhoneWords.plural(Int64(totals.sessions), "session", "sessions") : notConnected]
        if totals.sessions > 0 {
            spoken.append(totals.minutes == nil ? "time not known" : minutes)
            spoken.append(totals.load == nil ? "no load" : "load \(load)")
        }
        return PhoneSportFigures(
            sport: sport, name: name, sessions: known ? "\(totals.sessions)" : PhoneText.dash, minutes: minutes,
            load: load, accessibilityText: spoken.joined(separator: ", "), coverage: ProgressText.coverage(totals))
    }
}

/// One week's figures.
public struct PhoneWeekFigures: Equatable, Sendable {
    /// "30 Nov", the Monday: the week's place on the time axis.
    public let label: String
    /// "This week", "Last week", "Week of 16 Nov".
    public let title: String
    /// "1,395 AU", or a dash without a rated session.
    public let load: String
    /// "5 of 6 sessions rated".
    public let coverage: String
    /// Gym, running, BJJ.
    public let sports: [PhoneSportFigures]
    /// "This week, load 1,395 AU, 5 of 6 sessions rated".
    public let accessibilityText: String
}

/// One sport's part of a week's bar. There is none without a load.
public struct PhoneLoadBar: Equatable, Sendable {
    public let weekLabel: String
    public let sport: Sport
    public let load: Int64
    /// "Last week, Gym" and "870 AU, 2 of 3 sessions rated".
    public let accessibilityLabel: String
    public let accessibilityValue: String
}

public struct PhoneWeekPart: Equatable, Sendable {
    /// Eight weeks, oldest first, also those without a session (P6).
    public let weeks: [PhoneWeekFigures]
    public let bars: [PhoneLoadBar]
    /// Nil once there is a session in the weeks shown.
    public let empty: PhoneEmptyPart?

    /// The week chosen, for the figures and the bars alike: nil, this week, when `label` is no longer shown.
    public func chosen(_ label: String?) -> String? {
        ProgressText.chosen(label, in: weeks.map { week -> String in week.label })
    }

    /// The week after or before, also when no week has a bar to tap.
    public func label(after label: String?, forward: Bool) -> String? {
        ProgressText.label(weeks.map { week -> String in week.label }, after: label, forward: forward)
    }

    /// The week with this label, or this week.
    public func week(_ label: String?) -> PhoneWeekFigures? {
        weeks.first { week -> Bool in week.label == label } ?? weeks.last
    }

    /// F5-05 has its own words: `describe` says how much of a week is known, `notConnected` that runs are not.
    static func make(
        _ weeks: [TrainingWeek], runsConnected: Bool, nowMs: Int64, clock: PhoneClock,
        describe: (SessionTotals) -> String = { totals -> String in ProgressText.coverage(totals) },
        notConnected: String = "not connected"
    ) -> PhoneWeekPart {
        var figures: [PhoneWeekFigures] = []
        var bars: [PhoneLoadBar] = []
        for week in weeks {
            let label = clock.dayAndMonth(week.weekStartMs)
            let title = clock.weekTitle(week.weekStartMs, nowMs: nowMs)
            let load = ProgressText.load(week.total.load)
            let coverage = describe(week.total)
            figures.append(PhoneWeekFigures(
                label: label, title: title, load: load, coverage: coverage,
                sports: Sport.allCases.map { sport -> PhoneSportFigures in
                    PhoneSportFigures.make(
                        sport, week.totals(sport), isConnected: sport != .running || runsConnected,
                        notConnected: notConnected)
                },
                accessibilityText: "\(title), \(week.total.load == nil ? "no load" : "load \(load)"), \(coverage)"))
            for sport in Sport.allCases {
                let totals = week.totals(sport)
                guard let load = totals.load else { continue }
                bars.append(PhoneLoadBar(
                    weekLabel: label, sport: sport, load: load,
                    accessibilityLabel: "\(title), \(ProgressText.sport(sport))",
                    accessibilityValue: "\(ProgressText.load(load)), \(ProgressText.coverage(totals))"))
            }
        }
        let isEmpty = weeks.allSatisfy { week -> Bool in week.total.sessions == 0 }
        return PhoneWeekPart(
            weeks: figures, bars: bars,
            empty: isEmpty ? PhoneEmptyPart(title: "No sessions yet", detail: "Finish a workout or log BJJ.") : nil)
    }
}

// MARK: Lifts

/// An exercise in one workout.
public struct PhoneLiftPoint: Equatable, Sendable {
    public let workoutID: UUID
    public let startedAtMs: Int64
    /// On the chart's one scale: kilograms, or repetitions.
    public let value: Double
    /// "Mon 30 Nov".
    public let day: String
    /// "28 kg each × 10".
    public let best: String
    /// "est. 1RM 37.33 kg each". Nil when no set allows an estimate (P5).
    public let estimate: String?
    /// "from 28 kg each × 10": the set the estimate comes from.
    public let estimateSource: String?

    /// "28 kg each × 10, est. 1RM 37.33 kg each".
    public var accessibilityValue: String {
        [best, estimate].compactMap { text -> String? in text }.joined(separator: ", ")
    }
}

/// One exercise on one kind of equipment.
public struct PhoneLift: Equatable, Sendable {
    public let id: LiftID
    /// "Dumbbell bench press", with the equipment when two exercises share a name.
    public let title: String
    /// What the chart's one scale is: "Best set, kg each".
    public let scale: String
    /// Oldest first; never empty.
    public let points: [PhoneLiftPoint]
    /// Room around the values, also when all are equal. It need not start at zero.
    public let valueRange: ClosedRange<Double>

    /// One point is no trend.
    public var showsChart: Bool { points.count > 1 }

    /// The point of this workout, or the newest.
    public func point(_ workoutID: UUID?) -> PhoneLiftPoint? {
        points.first { point -> Bool in point.workoutID == workoutID } ?? points.last
    }

    /// The point closest in time to a tap on the chart.
    public func nearest(_ date: Date) -> PhoneLiftPoint? {
        let ms = date.timeIntervalSince1970 * 1000
        return points.min { one, other -> Bool in
            abs(Double(one.startedAtMs) - ms) < abs(Double(other.startedAtMs) - ms)
        }
    }

    static func make(_ lift: LiftHistory, title: String, clock: PhoneClock) -> PhoneLift {
        let convention = lift.id.loadConvention
        // Without added weight in any workout, the weight would be a flat line at zero: repetitions then.
        let countsReps = lift.workouts.allSatisfy { workout -> Bool in workout.weightGrams == 0 }
        let points = lift.workouts.map { workout -> PhoneLiftPoint in
            PhoneLiftPoint(
                workoutID: workout.workoutID, startedAtMs: workout.startedAtMs,
                value: countsReps ? Double(workout.reps) : Double(workout.weightGrams) / 1000,
                day: clock.day(workout.startedAtMs),
                best: ProgressText.set(workout.weightGrams, workout.reps, convention),
                estimate: workout.estimate.map { estimate -> String in
                    "est. 1RM \(ProgressText.weight(estimate.grams, convention))"
                },
                estimateSource: workout.estimate.map { estimate -> String in
                    "from \(ProgressText.set(estimate.weightGrams, estimate.reps, convention))"
                })
        }
        let values = points.map { point -> Double in point.value }
        let low = values.min() ?? 0
        let high = values.max() ?? 0
        let room = max(1, (high - low) / 5)
        let unit = convention == .bodyweightPlus ? "kg added" : PhoneWords.unitWords(convention)
        return PhoneLift(
            id: lift.id, title: title, scale: "Best set, \(countsReps ? "reps" : unit)", points: points,
            valueRange: max(0, low - room)...(high + room))
    }
}

// MARK: Running

/// One week's distance.
public struct PhoneDistanceWeek: Equatable, Sendable {
    public let label: String
    /// "This week".
    public let title: String
    /// "12.40 km"; a dash without a run that has a distance.
    public let distance: String
    /// "2 runs", "3 runs · 1 without distance", "No runs".
    public let detail: String
    /// "This week, 12.40 km, 2 runs".
    public let accessibilityText: String
}

/// A week's bar. There is none without a distance.
public struct PhoneDistanceBar: Equatable, Sendable {
    public let label: String
    public let kilometres: Double
    /// "This week" and "12.40 km, 2 runs".
    public let accessibilityLabel: String
    public let accessibilityValue: String
}

/// One of the latest runs.
public struct PhonePaceRow: Equatable, Sendable {
    public let runID: UUID
    /// "Mon 30 Nov".
    public let day: String
    /// "5.01 km".
    public let distance: String
    /// "5:31 /km", or a dash.
    public let pace: String
    /// "Mon 30 Nov, 5.01 km, 5:31 /km".
    public let accessibilityText: String
}

public struct PhoneRunningPart: Equatable, Sendable {
    /// How many of the latest runs are listed.
    static let latestCount = 5

    /// Eight weeks, oldest first, also those without a run (P6).
    public let weeks: [PhoneDistanceWeek]
    public let bars: [PhoneDistanceBar]
    /// The newest runs that count, newest first.
    public let latest: [PhonePaceRow]
    /// Nil once there is a run.
    public let empty: PhoneEmptyPart?
    /// The empty part offers `Connect runs`.
    public let offersConnect: Bool

    /// As `PhoneWeekPart.chosen`.
    public func chosen(_ label: String?) -> String? {
        ProgressText.chosen(label, in: weeks.map { week -> String in week.label })
    }

    /// As `PhoneWeekPart.label(after:forward:)`.
    public func label(after label: String?, forward: Bool) -> String? {
        ProgressText.label(weeks.map { week -> String in week.label }, after: label, forward: forward)
    }

    /// The week with this label, or this week.
    public func week(_ label: String?) -> PhoneDistanceWeek? {
        weeks.first { week -> Bool in week.label == label } ?? weeks.last
    }

    static func make(_ runs: PhoneRuns, nowMs: Int64, clock: PhoneClock) -> PhoneRunningPart {
        let byWeek = runs.ledger.weeks(calendar: clock.calendar)
        var weeks: [PhoneDistanceWeek] = []
        var bars: [PhoneDistanceBar] = []
        for weekStartMs in TrainingWeek.starts(nowMs: nowMs, calendar: clock.calendar) {
            let label = clock.dayAndMonth(weekStartMs)
            let title = clock.weekTitle(weekStartMs, nowMs: nowMs)
            let week = byWeek.first { item -> Bool in item.weekStartMs == weekStartMs }
            let distance = RunText.distance(week?.distanceMeters)
            var detail = "No runs"
            if let week {
                detail = PhoneWords.plural(Int64(week.count), "run", "runs")
                if week.withoutDistance > 0 { detail += " · \(week.withoutDistance) without distance" }
            }
            let spoken = week?.distanceMeters == nil ? detail : "\(distance), \(detail)"
            weeks.append(PhoneDistanceWeek(
                label: label, title: title, distance: distance, detail: detail,
                accessibilityText: "\(title), \(spoken)"))
            if let meters = week?.distanceMeters {
                bars.append(PhoneDistanceBar(
                    label: label, kilometres: Double(meters) / 1000, accessibilityLabel: title,
                    accessibilityValue: spoken))
            }
        }
        // The store reads runs newest first.
        let latest = runs.ledger.countedRuns.prefix(latestCount).map { run -> PhonePaceRow in
            let day = clock.day(run.startedAtMs)
            let distance = RunText.distance(run.distanceMeters)
            let pace = RunText.pace(run.paceSecondsPerKm)
            return PhonePaceRow(
                runID: run.healthUUID, day: day, distance: distance, pace: pace,
                accessibilityText: [
                    day, run.distanceMeters == nil ? "distance not known" : distance,
                    run.paceSecondsPerKm == nil ? "pace not known" : pace,
                ].joined(separator: ", "))
        }
        return PhoneRunningPart(
            weeks: weeks, bars: bars, latest: latest,
            empty: latest.isEmpty
                ? PhoneEmptyPart(
                    title: runs.isConnected ? PhoneRuns.noRunsTitle : "No runs yet",
                    detail: runs.isConnected ? PhoneRuns.checkAccess : "Connect Health to see your runs.")
                : nil,
            offersConnect: latest.isEmpty && !runs.isConnected)
    }
}

// MARK: The tab

public struct PhoneProgress: Equatable, Sendable {
    public let week: PhoneWeekPart
    /// The last exercise trained first.
    public let lifts: [PhoneLift]
    public let running: PhoneRunningPart

    public static let noLifts = PhoneEmptyPart(title: "No lifts yet", detail: "Finish a gym workout on the watch.")

    /// The exercise with this ID, or the last one trained.
    public func lift(_ id: LiftID?) -> PhoneLift? {
        lifts.first { lift -> Bool in lift.id == id } ?? lifts.first
    }

    /// The sessions the weeks are made of: finished gym workouts, the runs that count and BJJ. UI2-1: Today's week
    /// ring takes the same ones, so the two never disagree. Nil when a part could not be read: a total without one of
    /// the sports would look complete.
    public static func sessions(
        _ read: PhoneStoreRead?, runs: PhoneRuns?, bjj: [BJJSession]?, efforts: SessionEfforts?
    ) -> [SportSession]? {
        guard let read, let runs, let bjj, let efforts else { return nil }
        return SportSession.gym(read.workouts, efforts: efforts)
            + SportSession.runs(runs.ledger, efforts: runs.efforts(efforts)) + SportSession.bjj(bjj)
    }

    /// Nil when a part could not be read: a total without one of the sports would look complete.
    public static func make(
        _ read: PhoneStoreRead?, runs: PhoneRuns?, bjj: [BJJSession]?, efforts: SessionEfforts?, nowMs: Int64,
        clock: PhoneClock
    ) -> PhoneProgress? {
        guard let read, let runs, let all = Self.sessions(read, runs: runs, bjj: bjj, efforts: efforts) else {
            return nil
        }
        let weeks = TrainingWeek.weeks(all, nowMs: nowMs, calendar: clock.calendar)
        return PhoneProgress(
            week: PhoneWeekPart.make(weeks, runsConnected: runs.isConnected, nowMs: nowMs, clock: clock),
            lifts: lifts(read, clock: clock), running: PhoneRunningPart.make(runs, nowMs: nowMs, clock: clock))
    }

    private static func lifts(_ read: PhoneStoreRead, clock: PhoneClock) -> [PhoneLift] {
        let histories = LiftHistory.all(read.workouts)
        let names = histories.map { lift -> String in DisplayText.exerciseName(lift.id.exerciseKey, planned: lift.name) }
        let titles = ProgressText.titles(names, histories.map { lift -> LiftID in lift.id })
        return zip(histories, titles).map { lift, title -> PhoneLift in PhoneLift.make(lift, title: title, clock: clock) }
    }
}

extension PhoneClock {
    /// "30 Nov".
    func dayAndMonth(_ ms: Int64) -> String {
        day(ms).split(separator: " ").dropFirst().joined(separator: " ")
    }

    /// "This week", "Last week", "Week of 16 Nov".
    func weekTitle(_ weekStartMs: Int64, nowMs: Int64) -> String {
        if weekStartMs == self.weekStartMs(nowMs) { return "This week" }
        if weekStartMs == previousWeekStartMs(nowMs) { return "Last week" }
        return "Week of \(dayAndMonth(weekStartMs))"
    }
}
