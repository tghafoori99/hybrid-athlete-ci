import Foundation
import TrainingStore

// F3-01b: the iPhone's screens as values (design `docs/design/screens-v1.md`, P1 to P6). The
// views only lay these out. Every number here comes from `PhoneStoreRead`, the phone's own
// store; a value the phone does not hold is a dash (R5, R7), never a zero, a suggestion or a
// guess. Warm-ups are listed and never counted, extras are labelled and counted, and volume is
// only ever per exercise, in that exercise's own load convention (no total across equipment).

/// The dash for a value the phone does not hold.
public enum PhoneText {
    public static let dash = "–"
}

// MARK: Dates, from integers, in English

/// Wall-clock text for the phone. Gregorian, weeks from Monday, 24-hour times, English names, so
/// the screens read the same on every device and in the host tests.
public struct PhoneClock: Sendable {
    public let calendar: Calendar

    public init(timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        self.calendar = calendar
    }

    static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    static let shortMonths = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    static let months = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
        "November", "December",
    ]

    func date(_ ms: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    private func parts(_ ms: Int64) -> DateComponents {
        calendar.dateComponents([.year, .month, .day, .weekday, .hour, .minute, .second], from: date(ms))
    }

    private static func two(_ value: Int?) -> String {
        let number = value ?? 0
        return number < 10 ? "0\(number)" : "\(number)"
    }

    /// "12:02".
    public func time(_ ms: Int64) -> String {
        let value = parts(ms)
        return "\(Self.two(value.hour)):\(Self.two(value.minute))"
    }

    /// "12:31:07".
    public func timeWithSeconds(_ ms: Int64) -> String {
        let value = parts(ms)
        return "\(Self.two(value.hour)):\(Self.two(value.minute)):\(Self.two(value.second))"
    }

    /// "Wed 2 Dec".
    public func day(_ ms: Int64) -> String {
        let value = parts(ms)
        let weekday = Self.weekdays[((value.weekday ?? 1) - 1 + 7) % 7]
        let month = Self.shortMonths[((value.month ?? 1) - 1 + 12) % 12]
        return "\(weekday) \(value.day ?? 1) \(month)"
    }

    /// "November 2026".
    public func month(_ ms: Int64) -> String {
        let value = parts(ms)
        return "\(Self.months[((value.month ?? 1) - 1 + 12) % 12]) \(value.year ?? 0)"
    }

    public func isSameDay(_ first: Int64, _ second: Int64) -> Bool {
        calendar.isDate(date(first), inSameDayAs: date(second))
    }

    /// The start of the week (Monday, 00:00) that holds `ms`, in milliseconds.
    func weekStartMs(_ ms: Int64) -> Int64 {
        guard let interval = calendar.dateInterval(of: .weekOfYear, for: date(ms)) else { return ms }
        return Int64((interval.start.timeIntervalSince1970 * 1000).rounded())
    }

    /// The week before the one that holds `ms`.
    func previousWeekStartMs(_ ms: Int64) -> Int64 {
        let start = date(weekStartMs(ms))
        guard let earlier = calendar.date(byAdding: .day, value: -7, to: start) else { return weekStartMs(ms) }
        return Int64((earlier.timeIntervalSince1970 * 1000).rounded())
    }
}

// MARK: Shared parts

public enum PhoneTone: Equatable, Sendable {
    /// Not final: incomplete, not complete yet, something to check.
    case caution
    /// Not saved, blocked.
    case failed
}

/// A banner above a card or a workout.
public struct PhoneBanner: Equatable, Sendable {
    public let tone: PhoneTone
    public let title: String
    public let detail: String

    /// What VoiceOver reads: "Not complete yet, 2 updates missing, 1 waiting".
    public var accessibilityText: String {
        var text = detail
        while text.hasSuffix(".") { text.removeLast() }
        return "\(title), \(text)"
    }
}

/// One figure in a row of metrics. `value` is a dash until the phone holds it.
public struct PhoneMetric: Equatable, Sendable {
    public let label: String
    public let value: String

    public var isReceived: Bool { value != PhoneText.dash }
}

/// A name with one line of detail: an exercise on a card, a plan line, a past session.
public struct PhoneLine: Equatable, Sendable {
    public let title: String
    public let detail: String
}

/// What the phone knows of the link, for the one-line status.
public enum PhoneLinkState: Equatable, Sendable {
    /// The watch app answers now.
    case connected
    /// A watch with the app is paired but does not answer now; queued updates still arrive.
    case notInReach
    /// No paired watch with the app.
    case noWatchApp
}

public enum PhoneWords {
    static func plural(_ count: Int64, _ one: String, _ many: String) -> String {
        "\(count) \(count == 1 ? one : many)"
    }

    /// "Watch connected · all received so far", "Watch not in reach · 2 updates on the way", or
    /// only "Watch not in reach" when nothing is known to be missing: away from the watch, the
    /// phone cannot know whether anything is still to come.
    public static func linkLine(_ link: PhoneLinkState, onTheWay: Int64) -> String {
        let head: String
        switch link {
        case .connected: head = "Watch connected"
        case .notInReach: head = "Watch not in reach"
        case .noWatchApp: head = "No watch app found"
        }
        if onTheWay > 0 { return "\(head) · \(plural(onTheWay, "update", "updates")) on the way" }
        guard link == .connected else { return head }
        return "\(head) · all received so far"
    }

    /// The "Not complete yet" banner, exactly when the sync status counts an operation missing or
    /// waiting (PS2). `lastUpdate` is added on the workout screen.
    public static func notCompleteBanner(missing: Int64, waiting: Int64, lastUpdate: String? = nil) -> PhoneBanner? {
        guard case .incomplete(let missing, let waiting) = Completeness.of(missing: missing, waiting: waiting) else {
            return nil
        }
        var parts: [String] = []
        if missing > 0 { parts.append(plural(missing, "update", "updates") + " missing") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        var detail = parts.joined(separator: ", ") + "."
        if let lastUpdate { detail += " Last update \(lastUpdate)." }
        return PhoneBanner(tone: .caution, title: "Not complete yet", detail: detail)
    }

    /// The received start and finish times, "12:02 – 12:49"; a dash for a finish not received.
    /// The session's duration is the watch's to send (F3-07), so it is not computed here.
    public static func span(startedAtMs: Int64, finishedAtMs: Int64?, clock: PhoneClock) -> String {
        let finish = finishedAtMs.map { ms -> String in clock.time(ms) } ?? PhoneText.dash
        return "\(clock.time(startedAtMs)) – \(finish)"
    }

    /// "8 of 9 planned · 1 extra"; "8 of 9 planned received · 1 extra" while updates are missing
    /// or waiting, so a set that may still arrive is never called not done.
    static func planned(_ count: PlannedCount, received: Bool) -> String {
        var text = "\(count.logged) of \(count.planned) planned"
        if received { text += " received" }
        if count.extras > 0 { text += " · \(count.extras) extra" }
        return text
    }

    /// " · 1 refused" after a count, when the phone refused updates for the workout; else empty.
    static func refusedNote(_ refused: Int64) -> String {
        refused > 0 ? " · \(refused) refused" : ""
    }

    /// Working sets, one run per weight: "28 kg × 10, 9, 8 · 30 kg × 6". A dash when there are none.
    public static func sets(_ items: [SummarySet]) -> String {
        guard !items.isEmpty else { return PhoneText.dash }
        var runs: [(weight: Int64, reps: [Int64])] = []
        for item in items {
            if let last = runs.last, last.weight == item.weightGrams {
                runs[runs.count - 1].reps.append(item.reps)
            } else {
                runs.append((weight: item.weightGrams, reps: [item.reps]))
            }
        }
        return runs.map { run -> String in
            "\(DisplayText.weight(run.weight)) × " + run.reps.map { reps -> String in "\(reps)" }.joined(separator: ", ")
        }.joined(separator: " · ")
    }

    /// "Dumbbells" for the synthetic plan's equipment key.
    public static func equipmentName(_ key: String) -> String {
        switch key {
        case "two-dumbbells": return "Dumbbells"
        default: return EquipmentKind(rawValue: key).map { kind -> String in PlanWords.equipment(kind) } ?? key
        }
    }

    /// How the load of a convention is counted, as the design's picker names it.
    public static func countedAs(_ convention: LoadConvention) -> String {
        switch convention {
        case .perDumbbell: return "Per dumbbell"
        case .total: return "Total load"
        case .barTotal: return "Bar, total"
        case .machinePlates: return "Plates on a machine"
        case .machineStack: return "Machine stack"
        case .bodyweightPlus: return "Bodyweight plus load"
        }
    }

    /// The unit line the watch shows for a convention.
    public static func unitLine(_ convention: LoadConvention) -> String {
        switch convention {
        case .perDumbbell: return "KG EACH"
        case .total: return "KG"
        case .barTotal, .machinePlates, .machineStack, .bodyweightPlus: return DisplayText.unitLine(convention)
        }
    }

    /// "kg each", "kg".
    static func unitWords(_ convention: LoadConvention) -> String {
        switch convention {
        case .perDumbbell: return "kg each"
        case .total, .barTotal: return "kg"
        case .machinePlates: return "kg plates"
        case .machineStack: return "kg stack"
        case .bodyweightPlus: return "bodyweight + kg"
        }
    }

    /// "Dumbbell bench press · per dumbbell".
    static func exerciseHeader(_ key: String, _ convention: LoadConvention, planned: String? = nil) -> String {
        "\(DisplayText.exerciseName(key, planned: planned)) · \(countedAs(convention).lowercased())"
    }

    /// "8–12", or "10" when the range is one number.
    static func repRange(_ low: Int64, _ high: Int64) -> String {
        low == high ? "\(low)" : "\(low)–\(high)"
    }
}

/// A received workout's name: the plan's, or its exercises' when it came without a plan.
func workoutTitle(_ workout: PhoneWorkoutRead) -> String {
    if let name = workout.planName { return name }
    return workout.summary.exercises
        .map { exercise -> String in DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName) }
        .joined(separator: ", ")
}

/// A workout's planned working sets, how many of them the phone holds, its extras and its reps.
/// Warm-ups are not in any of these.
struct PlannedCount: Equatable, Sendable {
    var planned: Int64 = 0
    var logged: Int64 = 0
    var extras: Int64 = 0
    var reps: Int64 = 0
}

func plannedCount(_ workout: PhoneWorkoutRead) -> PlannedCount {
    var count = PlannedCount()
    for exercise in workout.summary.exercises {
        count.planned += exercise.dueSetCount
        count.logged += exercise.loggedPlannedSetCount
        count.extras += Int64(exercise.extraSets.count)
    }
    count.reps = workout.summary.totalReps
    return count
}

/// No update from the workout's writer is known to be missing or waiting (A5's rule, per
/// writer). Only then may a screen say a planned set was not done.
func isSettled(_ workout: PhoneWorkoutRead) -> Bool {
    Completeness.of(missing: workout.missingCount, waiting: workout.deferredCount) == .complete
}

// MARK: P2. Workout, live or finished

public struct PhoneSetLine: Equatable, Sendable {
    /// "Set 1", "Warm-up", "Warm-up 2".
    public let label: String
    /// "28 kg × 10", or a dash when the phone holds no live set on the slot.
    public let value: String
    /// "extra", "corrected", "1 left" (the received reps in reserve), joined by " · ", or nil.
    public let note: String?
    public let isWarmup: Bool
    public let isReceived: Bool
    /// UI2-3: the slot, so the screen can mark a new best on it.
    public internal(set) var occurrenceID: UUID? = nil

    /// "Set 1, 28 kg × 10, corrected · 1 left"; "Set 3, not received".
    public var accessibilityText: String {
        var parts = [label, isReceived ? value : "not received"]
        if let note { parts.append(note) }
        return parts.joined(separator: ", ")
    }
}

public struct PhoneExerciseBlock: Equatable, Sendable {
    public let performedExerciseID: UUID
    /// "Dumbbell bench press · per dumbbell"; the view sets it in capitals.
    public let header: String
    /// Warm-ups first, then working sets, each in slot order.
    public let rows: [PhoneSetLine]
    /// "27 reps · volume 1,512 kg · warm-up not counted", for this exercise only.
    public let footer: String
    /// F3-03: swapped out, skipped or left out for time.
    public internal(set) var facts: [ChangeFact] = []
}

public struct PhoneWorkoutDetail: Equatable, Sendable {
    public let workoutID: UUID
    public let title: String
    public let isFinished: Bool
    /// "In progress on the watch", or "Finished · Wed 2 Dec · 12:02 – 12:49".
    public let chip: String
    /// "Not complete yet" first, then "Some updates from the watch were refused", then "Incomplete session".
    public let banners: [PhoneBanner]
    public let metrics: [PhoneMetric]
    public let exercises: [PhoneExerciseBlock]

    public static func make(_ workout: PhoneWorkoutRead, clock: PhoneClock) -> PhoneWorkoutDetail {
        let finished = workout.summary.status == .finished
        let settled = isSettled(workout)
        var chip = "In progress on the watch"
        if finished {
            chip = "Finished · \(clock.day(workout.startedAtMs)) · "
                + PhoneWords.span(startedAtMs: workout.startedAtMs, finishedAtMs: workout.finishedAtMs, clock: clock)
        }
        var banners: [PhoneBanner] = []
        if let banner = PhoneWords.notCompleteBanner(
            missing: workout.missingCount, waiting: workout.deferredCount,
            lastUpdate: workout.lastUpdatedAtMs.map { ms -> String in clock.timeWithSeconds(ms) })
        {
            banners.append(banner)
        }
        // Refused updates will never arrive: say so, so a set the phone refused is not taken as skipped.
        if workout.refusedCount > 0 {
            banners.append(PhoneBanner(
                tone: .failed, title: "Some updates from the watch were refused",
                detail: "This phone refused " + PhoneWords.plural(workout.refusedCount, "update", "updates")
                    + " for this workout. See Settings › Diagnostics for the sync status."))
        }
        // A planned set is called not done only once nothing from the writer is missing or waiting,
        // and only when the phone refused nothing for this workout.
        if finished && settled && !workout.summary.isComplete {
            var notDone: Int64 = 0
            for exercise in workout.summary.exercises {
                notDone += max(0, exercise.dueSetCount - exercise.loggedPlannedSetCount)
            }
            let fate = workout.refusedCount > 0 ? " not on this phone." : " not done."
            banners.append(PhoneBanner(
                tone: .caution, title: "Incomplete session",
                detail: PhoneWords.plural(notDone, "planned set", "planned sets") + fate))
        }
        let metrics = [
            // Duration, heart rate and energy come from the watch's workout session (F3-07).
            PhoneMetric(label: "Duration", value: PhoneText.dash),
            PhoneMetric(label: "Avg heart rate", value: PhoneText.dash),
            PhoneMetric(label: "Energy", value: PhoneText.dash),
        ].received(workout)
        var blocks: [PhoneExerciseBlock] = []
        for exercise in workout.exercises {
            let summary = workout.summary.exercises.first { item -> Bool in
                item.performedExerciseID == exercise.performedExerciseID
            }
            blocks.append(block(exercise, summary, settled: settled).showing(summary, of: workout.summary))
        }
        return PhoneWorkoutDetail(
            workoutID: workout.workoutID, title: workoutTitle(workout), isFinished: finished, chip: chip,
            banners: banners, metrics: metrics, exercises: blocks)
    }

    static func block(_ exercise: PhoneExerciseRead, _ summary: ExerciseSummary?, settled: Bool) -> PhoneExerciseBlock {
        let warmups = exercise.slots.filter { slot -> Bool in slot.kind == .warmup }
        let working = exercise.slots.filter { slot -> Bool in slot.kind == .working }
        var rows: [PhoneSetLine] = []
        for slot in warmups {
            rows.append(line(slot, label: warmups.count == 1 ? "Warm-up" : "Warm-up \(slot.number)", warmup: true))
        }
        for slot in working {
            rows.append(line(slot, label: "Set \(slot.number)", warmup: false))
        }
        return PhoneExerciseBlock(
            performedExerciseID: exercise.performedExerciseID,
            header: PhoneWords.exerciseHeader(
                exercise.exerciseKey, exercise.loadConvention, planned: summary?.exerciseName),
            rows: rows, footer: footer(summary, settled: settled))
    }

    static func line(_ slot: PhoneSlot, label: String, warmup: Bool) -> PhoneSetLine {
        var notes: [String] = []
        if slot.isExtra { notes.append("extra") }
        // Corrected: weight or reps changed, or removed and logged again; an effort-only change is not.
        if slot.live != nil, slot.valuesCorrected || slot.followsRemovedSet { notes.append("corrected") }
        if let rir = slot.live?.rir { notes.append("\(rir) left") }
        return PhoneSetLine(
            label: label,
            value: slot.live.map { live -> String in DisplayText.set(live.weightGrams, live.reps) } ?? PhoneText.dash,
            note: notes.isEmpty ? nil : notes.joined(separator: " · "),
            isWarmup: warmup, isReceived: slot.live != nil, occurrenceID: slot.occurrenceID)
    }

    /// This exercise's own totals: its working sets (extras included), never its warm-ups, and
    /// its volume in its own load convention. Nothing is summed across exercises. While updates
    /// are missing or waiting it leads with what has been received.
    static func footer(_ summary: ExerciseSummary?, settled: Bool) -> String {
        guard let summary else { return "No sets received" }
        var parts: [String] = []
        if !settled {
            parts.append("\(summary.loggedPlannedSetCount) of \(summary.plannedSetCount) planned received")
        }
        if summary.sets.isEmpty {
            if parts.isEmpty { parts.append(summary.warmups.isEmpty ? "No sets received" : "No working sets received") }
        } else {
            parts.append(PhoneWords.plural(summary.totalReps, "rep", "reps"))
            if let volume = summary.volumeGramReps {
                parts.append("volume \(DisplayText.decimal(volume, scale: 1000)) kg")
            } else {
                parts.append("volume not computed for this load")
            }
        }
        if !summary.warmups.isEmpty {
            parts.append(summary.warmups.count == 1 ? "warm-up not counted" : "warm-ups not counted")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: P3. History

public struct PhoneHistoryRow: Equatable, Sendable {
    public enum Trailing: Equatable, Sendable {
        /// Finished with every planned set logged.
        case chevron
        /// Running on the watch: the hourglass in Caution.
        case inProgress
        /// Finished, with updates from the watch still missing or waiting: the hourglass in
        /// Caution. Nothing is called not done yet.
        case notCompleteYet
        /// Finished without every planned set, once nothing is missing and nothing was refused:
        /// "Incomplete" in Caution, as P2 says "not done".
        case incomplete
        /// The phone refused updates for this workout, as P2's "Some updates refused" says: the
        /// octagon in Failed. Nothing is called incomplete or not done.
        case refused
    }

    public let workoutID: UUID
    public let title: String
    /// "Mon 30 Nov · 9 of 9 planned · 09:00 – 09:45".
    public let subtitle: String
    public let trailing: Trailing

    public var accessibilityText: String {
        var text = "\(title), \(subtitle)"
        if trailing == .incomplete { text += ", incomplete" }
        if trailing == .notCompleteYet { text += ", not complete yet" }
        if trailing == .refused { text += ", some updates refused" }
        return text
    }

    public static func make(_ workout: PhoneWorkoutRead, clock: PhoneClock) -> PhoneHistoryRow {
        let title = workoutTitle(workout)
        let count = plannedCount(workout)
        // What the phone refused it will never hold: the count stays "received" and says so.
        let note = PhoneWords.refusedNote(workout.refusedCount)
        guard workout.summary.status == .finished else {
            return PhoneHistoryRow(
                workoutID: workout.workoutID, title: title,
                subtitle: "In progress on the watch · " + PhoneWords.planned(count, received: true) + note,
                trailing: .inProgress)
        }
        let span = PhoneWords.span(startedAtMs: workout.startedAtMs, finishedAtMs: workout.finishedAtMs, clock: clock)
        let day = clock.day(workout.startedAtMs)
        // Fix round 3 (phone b): while anything is missing or waiting the hourglass wins the
        // trailing mark, also over a refusal; the subtitle always says what was refused.
        if !isSettled(workout) {
            return PhoneHistoryRow(
                workoutID: workout.workoutID, title: title,
                subtitle: "\(day) · \(PhoneWords.planned(count, received: true))\(note) · \(span)", trailing: .notCompleteYet)
        }
        if !note.isEmpty {
            return PhoneHistoryRow(
                workoutID: workout.workoutID, title: title,
                subtitle: "\(day) · \(PhoneWords.planned(count, received: true))\(note) · \(span)", trailing: .refused)
        }
        return PhoneHistoryRow(
            workoutID: workout.workoutID, title: title,
            subtitle: "\(day) · \(PhoneWords.planned(count, received: false)) · \(span)",
            trailing: workout.summary.isComplete ? .chevron : .incomplete)
    }
}

public struct PhoneHistorySection: Equatable, Sendable {
    /// "This week", "Last week", "November 2026"; the view sets it in capitals.
    public let title: String
    public let rows: [PhoneHistoryRow]
}

public struct PhoneHistory: Equatable, Sendable {
    public let sections: [PhoneHistorySection]

    public static let emptyTitle = "No workouts yet"
    public static let emptyDetail = "Workouts you finish on the watch appear here."

    public var isEmpty: Bool { sections.isEmpty }

    /// Every workout the phone holds, newest first, grouped by week and then by month.
    public static func make(_ read: PhoneStoreRead, nowMs: Int64, clock: PhoneClock) -> PhoneHistory {
        let thisWeek = clock.weekStartMs(nowMs)
        let lastWeek = clock.previousWeekStartMs(nowMs)
        var sections: [PhoneHistorySection] = []
        for workout in read.workouts {
            let title: String
            if workout.startedAtMs >= thisWeek {
                title = "This week"
            } else if workout.startedAtMs >= lastWeek {
                title = "Last week"
            } else {
                title = clock.month(workout.startedAtMs)
            }
            let row = PhoneHistoryRow.make(workout, clock: clock)
            if let last = sections.last, last.title == title {
                sections[sections.count - 1] = PhoneHistorySection(title: title, rows: last.rows + [row])
            } else {
                sections.append(PhoneHistorySection(title: title, rows: [row]))
            }
        }
        return PhoneHistory(sections: sections)
    }
}

// MARK: P1. Today

/// The workout running on the watch, as far as the phone has received it.
public struct PhoneLiveCard: Equatable, Sendable {
    public static let chip = "In progress on the watch"

    public let workoutID: UUID
    public let title: String
    /// "Started 12:02 · last update 12:31:07".
    public let timesLine: String
    /// "Received so far · 2 of 9 planned · 1 extra": warm-ups are not counted.
    public let receivedHeader: String
    /// One line per exercise with its received sets: "warm-up 14 kg × 10 · 28 kg × 10, 9 · extra 28 kg × 6".
    public let exercises: [PhoneLine]
}

/// A workout finished today.
public struct PhoneFinishedCard: Equatable, Sendable {
    public let workoutID: UUID
    /// "Finished 12:49".
    public let chip: String
    public let title: String
    /// The received start and finish, "12:02 – 12:49".
    public let timesLine: String
    public let metrics: [PhoneMetric]
    /// "8 of 9 planned · 1 extra · 81 reps".
    public let totalsLine: String
}

/// The plan the watch starts next, as the phone received it with an earlier start.
public struct PhoneNextUpCard: Equatable, Sendable {
    public static let caption = "Next up"
    public static let startTitle = "Start on watch"

    public let plannedSessionID: UUID
    public let title: String
    /// "3 exercises · 9 sets".
    public let summary: String
    /// "Dumbbell bench press", "1 warm-up · 3 × 8–12".
    public let exercises: [PhoneLine]

    public static func make(_ plan: PhonePlannedSession) -> PhoneNextUpCard {
        var sets: Int64 = 0
        for exercise in plan.exercises { sets += exercise.workingSets }
        return PhoneNextUpCard(
            plannedSessionID: plan.plannedSessionID, title: plan.name,
            summary: PhoneWords.plural(Int64(plan.exercises.count), "exercise", "exercises") + " · "
                + PhoneWords.plural(sets, "set", "sets"),
            exercises: plan.exercises.map { exercise -> PhoneLine in
                var detail = "\(exercise.workingSets) × \(PhoneWords.repRange(exercise.repTargetLow, exercise.repTargetHigh))"
                if exercise.warmupSets > 0 {
                    detail = PhoneWords.plural(exercise.warmupSets, "warm-up", "warm-ups") + " · " + detail
                }
                return PhoneLine(
                    title: DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName), detail: detail)
            })
    }
}

/// Today with no workout on the phone: what to say.
public struct PhoneWaiting: Equatable, Sendable {
    public let title: String
    public let detail: String
    /// Something has arrived early or is known to be missing: the hourglass in Caution.
    public let isCaution: Bool

    /// `waiting` operations arrived and wait for the start they belong to; `missing` are known
    /// not to have arrived. Each count is said for what it is, and nothing is promised.
    public static func make(waiting: Int64, missing: Int64) -> PhoneWaiting {
        var sentences: [String] = []
        if waiting > 0 {
            sentences.append(PhoneWords.plural(waiting, "update", "updates") + " arrived before the workout's start.")
            sentences.append(waiting == 1 ? "It is waiting for the start." : "They are waiting for the start.")
        }
        if missing > 0 { sentences.append(PhoneWords.plural(missing, "update", "updates") + " not received yet.") }
        if sentences.isEmpty {
            return PhoneWaiting(
                title: "Waiting for the watch",
                detail: "Nothing has arrived from the watch yet. Open Hybrid Athlete on the watch once so the two can find each other.",
                isCaution: false)
        }
        return PhoneWaiting(
            title: waiting > 0 ? "Waiting for the workout start" : "Waiting for the watch",
            detail: sentences.joined(separator: " "), isCaution: true)
    }
}

public struct PhoneToday: Equatable, Sendable {
    public enum Main: Equatable, Sendable {
        /// No workout on the phone. `waiting` operations arrived and wait for their start;
        /// `missing` are known not to have arrived. Kept apart, so each is said for what it is.
        case waitingForWatch(waiting: Int64, missing: Int64)
        case inProgress(PhoneLiveCard)
        case finishedToday(PhoneFinishedCard)
        /// Nothing running and nothing finished today: the next-up card leads.
        case idle
    }

    /// Nil while waiting for the watch.
    public let linkLine: String?
    /// "Not complete yet" for the workout on the card, read before the card.
    public let banner: PhoneBanner?
    public let main: Main
    public let nextUp: PhoneNextUpCard?
    /// The newest finished workout that is not on the main card.
    public let lastWorkout: PhoneHistoryRow?

    public static func make(_ read: PhoneStoreRead, link: PhoneLinkState, nowMs: Int64, clock: PhoneClock) -> PhoneToday {
        guard let latest = read.workouts.first else {
            return PhoneToday(
                linkLine: nil, banner: nil,
                main: .waitingForWatch(waiting: read.sync.deferredCount, missing: read.sync.missingCount),
                nextUp: nil, lastWorkout: nil)
        }
        let linkLine = PhoneWords.linkLine(link, onTheWay: read.sync.missingCount + read.sync.deferredCount)
        let banner = PhoneWords.notCompleteBanner(missing: latest.missingCount, waiting: latest.deferredCount)
        let nextUp = read.plans.first.map { plan -> PhoneNextUpCard in PhoneNextUpCard.make(plan) }
        let finished = read.workouts.filter { workout -> Bool in workout.summary.status == .finished }
        if latest.summary.status == .active {
            return PhoneToday(
                linkLine: linkLine, banner: banner, main: .inProgress(live(latest, clock: clock)), nextUp: nil,
                lastWorkout: finished.first.map { workout -> PhoneHistoryRow in PhoneHistoryRow.make(workout, clock: clock) })
        }
        if let finishedAtMs = latest.finishedAtMs, clock.isSameDay(finishedAtMs, nowMs) {
            let earlier = finished.first { workout -> Bool in workout.workoutID != latest.workoutID }
            return PhoneToday(
                linkLine: linkLine, banner: banner, main: .finishedToday(done(latest, clock: clock)), nextUp: nextUp,
                lastWorkout: earlier.map { workout -> PhoneHistoryRow in PhoneHistoryRow.make(workout, clock: clock) })
        }
        return PhoneToday(
            linkLine: linkLine, banner: banner, main: .idle, nextUp: nextUp,
            lastWorkout: PhoneHistoryRow.make(latest, clock: clock))
    }

    static func live(_ workout: PhoneWorkoutRead, clock: PhoneClock) -> PhoneLiveCard {
        var times = "Started \(clock.time(workout.startedAtMs))"
        if let updated = workout.lastUpdatedAtMs { times += " · last update \(clock.timeWithSeconds(updated))" }
        return PhoneLiveCard(
            workoutID: workout.workoutID, title: workoutTitle(workout), timesLine: times,
            receivedHeader: "Received so far · " + PhoneWords.planned(plannedCount(workout), received: false),
            exercises: workout.summary.exercises.map { exercise -> PhoneLine in
                var parts: [String] = []
                if !exercise.warmups.isEmpty {
                    parts.append("warm-up " + PhoneWords.sets(exercise.warmups))
                }
                let planned = exercise.sets.filter { item -> Bool in !item.isExtra }
                if !planned.isEmpty { parts.append(PhoneWords.sets(planned)) }
                if !exercise.extraSets.isEmpty {
                    parts.append("extra " + PhoneWords.sets(exercise.extraSets))
                }
                return PhoneLine(
                    title: DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName),
                    detail: parts.isEmpty ? PhoneText.dash : parts.joined(separator: " · "))
            })
    }

    static func done(_ workout: PhoneWorkoutRead, clock: PhoneClock) -> PhoneFinishedCard {
        let count = plannedCount(workout)
        var totals = PhoneWords.planned(count, received: !isSettled(workout) || workout.refusedCount > 0)
        totals += PhoneWords.refusedNote(workout.refusedCount)
        if count.reps > 0 { totals += " · " + PhoneWords.plural(count.reps, "rep", "reps") }
        return PhoneFinishedCard(
            workoutID: workout.workoutID,
            chip: "Finished " + (workout.finishedAtMs.map { ms -> String in clock.time(ms) } ?? PhoneText.dash),
            title: workoutTitle(workout),
            timesLine: PhoneWords.span(startedAtMs: workout.startedAtMs, finishedAtMs: workout.finishedAtMs, clock: clock),
            metrics: PhoneWorkoutDetail.make(workout, clock: clock).metrics,
            totalsLine: totals)
    }
}

// MARK: P4 and P5. Plan and exercise, read-only

/// One exercise of a plan, and its own screen (P5).
public struct PhonePlanExercise: Equatable, Sendable {
    public let plannedExerciseID: UUID
    public let title: String
    /// On a workout's screen: "3 sets · 8–12 reps · rest 2:00".
    public let planLine: String
    /// In the exercise list: "Dumbbells · kg each".
    public let libraryLine: String
    // P5, group LOAD.
    public let countedAs: String
    /// The load step arrives with the exercise library (F3-02); a dash until then.
    public let step: String
    public let loadFooter: String
    // P5, group DEFAULTS.
    public let reps: String
    public let rest: String
    public let warmups: String
    /// P5, group WHERE: nothing is confirmed yet, so nothing is shown as available.
    public let whereText: String
    /// P5, LAST TIMES ON THIS EQUIPMENT: the newest received workouts with this exercise on this
    /// equipment and load convention, at most five, each with its working sets.
    public let lastTimes: [PhoneLine]

    public static let noHistory = "No history yet."
}

public struct PhonePlanWorkout: Equatable, Sendable {
    public let plannedSessionID: UUID
    public let title: String
    /// "3 exercises · 9 sets".
    public let subtitle: String
    public let exercises: [PhonePlanExercise]
}

public struct PhonePlan: Equatable, Sendable {
    public let workouts: [PhonePlanWorkout]
    /// One row per exercise, equipment and load convention, from the newest plan that has it.
    public let library: [PhonePlanExercise]

    public static let emptyTitle = "No plans yet"
    public static let emptyDetail =
        "The phone learns a plan when a workout from it starts on the watch. Editing plans and the full exercise list arrive with F3-02."
    public static let readOnlyFooter = "Read only. Editing plans and the full exercise list arrive with F3-02."

    public var isEmpty: Bool { workouts.isEmpty }

    public static func make(_ read: PhoneStoreRead, clock: PhoneClock) -> PhonePlan {
        var workouts: [PhonePlanWorkout] = []
        var library: [PhonePlanExercise] = []
        var seen = Set<String>()
        for plan in read.plans {
            let card = PhoneNextUpCard.make(plan)
            let exercises = plan.exercises.map { exercise -> PhonePlanExercise in
                Self.exercise(exercise, read: read, clock: clock)
            }
            workouts.append(PhonePlanWorkout(
                plannedSessionID: plan.plannedSessionID, title: plan.name, subtitle: card.summary, exercises: exercises))
            for (index, exercise) in exercises.enumerated() {
                let source = plan.exercises[index]
                let key = "\(source.exerciseKey)|\(source.equipmentKey)|\(source.loadConvention.rawValue)"
                if seen.insert(key).inserted { library.append(exercise) }
            }
        }
        library.sort { first, second -> Bool in first.title < second.title }
        return PhonePlan(workouts: workouts, library: library)
    }

    static func exercise(_ exercise: PhonePlannedExercise, read: PhoneStoreRead, clock: PhoneClock) -> PhonePlanExercise {
        let range = PhoneWords.repRange(exercise.repTargetLow, exercise.repTargetHigh)
        let rest = DisplayText.clock(exercise.restSeconds)
        var lastTimes: [PhoneLine] = []
        for workout in read.workouts {
            guard lastTimes.count < 5 else { break }
            for summary in workout.summary.exercises
            where summary.exerciseKey == exercise.exerciseKey && summary.loadConvention == exercise.loadConvention
                && !summary.sets.isEmpty
            {
                let performed = workout.exercises.first { item -> Bool in
                    item.performedExerciseID == summary.performedExerciseID
                }
                guard performed?.equipmentKey == exercise.equipmentKey else { continue }
                lastTimes.append(PhoneLine(title: clock.day(workout.startedAtMs), detail: PhoneWords.sets(summary.sets)))
                break
            }
        }
        let loadFooter: String
        switch exercise.loadConvention {
        case .perDumbbell:
            loadFooter = "The watch shows \(PhoneWords.unitLine(.perDumbbell)). Volume counts both dumbbells."
        case .total:
            loadFooter = "The watch shows \(PhoneWords.unitLine(.total)). Volume is not computed for this load."
        case .barTotal, .machinePlates, .machineStack, .bodyweightPlus:
            loadFooter = PlanWords.loadFooter(exercise.loadConvention)
        }
        return PhonePlanExercise(
            plannedExerciseID: exercise.plannedExerciseID, title: DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName),
            planLine: "\(PhoneWords.plural(exercise.workingSets, "set", "sets")) · \(range) reps · rest \(rest)",
            libraryLine: "\(PhoneWords.equipmentName(exercise.equipmentKey)) · \(PhoneWords.unitWords(exercise.loadConvention))",
            countedAs: PhoneWords.countedAs(exercise.loadConvention), step: PhoneText.dash, loadFooter: loadFooter,
            reps: range, rest: rest, warmups: "\(exercise.warmupSets)", whereText: "Not checked", lastTimes: lastTimes)
    }
}

// MARK: P6. Settings, group WATCH

public struct PhoneWatchFacts: Equatable, Sendable {
    /// "Connected", "Not in reach", "No watch app found".
    public let link: String
    /// "Wed 2 Dec, 12:31:07", or a dash when nothing has been applied.
    public let lastReceived: String
    /// "None known", or "3 updates".
    public let waitingToArrive: String
    /// F3-07b: "Allowed", "Off", or "Not known" before the watch reported it.
    public var healthAccess = ReportedHealthAccess.text(nil)

    public static func make(_ read: PhoneStoreRead, link: PhoneLinkState, clock: PhoneClock) -> PhoneWatchFacts {
        let linkText: String
        switch link {
        case .connected: linkText = "Connected"
        case .notInReach: linkText = "Not in reach"
        case .noWatchApp: linkText = "No watch app found"
        }
        let waiting = read.sync.missingCount + read.sync.deferredCount
        return PhoneWatchFacts(
            link: linkText,
            lastReceived: read.lastAppliedAtMs.map { ms -> String in "\(clock.day(ms)), \(clock.timeWithSeconds(ms))" }
                ?? PhoneText.dash,
            waitingToArrive: waiting == 0 ? "None known" : PhoneWords.plural(waiting, "update", "updates"),
            healthAccess: ReportedHealthAccess.text(read.watchHealthAccess))
    }
}

// MARK: Phone haptics

/// One piece of feedback the phone plays. A workout's start and finish are named by the workout,
/// so each is played once.
public enum PhoneHaptic: Hashable, Sendable {
    /// A workout's start has newly arrived: success.
    case started(UUID)
    /// A workout's finish has newly arrived: success.
    case finished(UUID)
    /// "Not complete yet" has appeared: warning.
    case notCompleteYet
    /// F3-07b: "No answer from the watch" has appeared: warning.
    case noAnswer

    public var isWarning: Bool { self == .notCompleteYet || self == .noAnswer }
}

/// The phone's haptics. Each reload returns what is new, in order (starts and finishes, oldest
/// workout first, then "Not complete yet"), each played once, and only while the app is in front.
/// What is in the store at launch and at every return to the front is taken silently as known, by
/// the first read that succeeds after it, so updates that arrived in the background, or arrive
/// again, never play.
public struct PhoneHaptics: Sendable {
    private var seen: Set<PhoneHaptic> = []
    private var gapShown = false
    private var isActive = false
    /// Set at launch and on every return to the front; cleared only by a read that succeeds.
    private var baselinePending = true

    public init() {}

    /// The scene came to the front or left it. Reads nothing: the reload that follows does.
    public mutating func sceneChanged(isActive active: Bool) {
        if active && !isActive { baselinePending = true }
        isActive = active
    }

    static func events(_ read: PhoneStoreRead) -> [PhoneHaptic] {
        var events: [PhoneHaptic] = []
        for workout in read.workouts.reversed() {
            events.append(.started(workout.workoutID))
            if workout.summary.status == .finished { events.append(.finished(workout.workoutID)) }
        }
        return events
    }

    /// The newest workout shows "Not complete yet".
    static func hasGap(_ read: PhoneStoreRead) -> Bool {
        guard let latest = read.workouts.first else { return false }
        return !isSettled(latest)
    }

    /// A reload: `read` is nil when the read failed. Returns the feedback to play, in order.
    public mutating func reloaded(_ read: PhoneStoreRead?) -> [PhoneHaptic] {
        // A failed read leaves a pending baseline pending.
        guard let read else { return [] }
        let events = Self.events(read)
        let gap = Self.hasGap(read)
        if baselinePending {
            seen.formUnion(events)
            gapShown = gap
            baselinePending = false
            return []
        }
        let fresh = events.filter { event -> Bool in !seen.contains(event) }
        for event in fresh { seen.insert(event) }
        let newGap = gap && !gapShown
        gapShown = gap
        guard isActive else { return [] }
        return newGap ? fresh + [.notCompleteYet] : fresh
    }
}


/// The haptics' one playback queue, on the main actor, across reloads. A reload's feedback goes
/// behind what is queued, so a later reload never overtakes; two buzzes are at least
/// `spacingMs` apart; and the app's activity is checked immediately before each buzz: out of
/// front, everything queued is dropped.
public struct PhoneFeedbackQueue: Sendable {
    public static let spacingMs: Int64 = 400

    public enum Step: Equatable, Sendable {
        /// Buzz now.
        case play(PhoneHaptic)
        /// Ask again at this time.
        case wait(untilMs: Int64)
        /// Nothing to play.
        case idle
    }

    private var pending: [PhoneHaptic] = []
    private var lastPlayedMs: Int64?
    private let clocks: PhoneFeedbackClocks

    public init(clocks: PhoneFeedbackClocks) {
        self.clocks = clocks
    }

    public var isEmpty: Bool { pending.isEmpty }

    /// A reload's feedback, in its order, behind everything already queued.
    public mutating func enqueue(_ feedback: [PhoneHaptic]) {
        pending.append(contentsOf: feedback)
    }

    /// Asked immediately before each buzz. Its times are on the monotonic clock (fix round 3,
    /// phone a), so a wall-clock change never stretches or skips the spacing.
    public mutating func next(isActive: Bool) -> Step {
        let nowMs = clocks.monotonicMs()
        guard isActive else {
            pending.removeAll()
            return .idle
        }
        guard let first = pending.first else { return .idle }
        if let last = lastPlayedMs, nowMs < last + Self.spacingMs { return .wait(untilMs: last + Self.spacingMs) }
        pending.removeFirst()
        lastPlayedMs = nowMs
        return .play(first)
    }

    /// How long the player sleeps for `.wait(untilMs:)`: on the same monotonic clock, at least
    /// 1 ms.
    public func sleepMs(until untilMs: Int64) -> Int64 {
        max(1, untilMs - clocks.monotonicMs())
    }
}

/// Fix round 3 (phone a): the clocks the phone's haptic player is given. The spacing and the
/// player's sleep run on the monotonic clock; the wall clock can be set back or forward (time
/// zone, network time, by hand) and is never used for them. The queue holds both so the choice
/// is made, and host-tested, in the package rather than in the app.
public struct PhoneFeedbackClocks: Sendable {
    public let wallMs: @Sendable () -> Int64
    public let monotonicMs: @Sendable () -> Int64

    public init(wallMs: @escaping @Sendable () -> Int64, monotonicMs: @escaping @Sendable () -> Int64) {
        self.wallMs = wallMs
        self.monotonicMs = monotonicMs
    }
}
