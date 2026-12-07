import Foundation
import TrainingStore

// F3-01b: what the watch's screens of `docs/design/screens-v1.md` show, as values computed from
// `WatchScreen`. The SwiftUI views draw these and decide nothing; every wording and every state
// here is checked on a host.

/// The main command running or last run (`WatchScreen.lastMainCommand`).
public enum MainCommand: String, Equatable, Sendable {
    case start, log, undo, finish, other

    init(_ action: WatchCommand.Action) {
        switch action {
        case .start, .startPlanned: self = .start
        case .startRequested: self = .start
        case .log, .addAndLog: self = .log
        case .remove: self = .undo
        case .finish: self = .finish
        case .correct, .addSet, .extendRest, .effort: self = .other
        case .change: self = .other
        }
    }
}

/// The icon of a state line (screens v1, 3.2).
public enum StateIcon: String, Sendable, CaseIterable {
    /// `circle.dashed`: not logged.
    case notLogged
    /// A spinner.
    case progress
    /// `exclamationmark.triangle`.
    case warning
    /// `checkmark.circle`.
    case logged
}

/// The colour role of a line: Suggested (blue), Quiet, Failed (red) or Saved (green).
public enum LineTone: String, Sendable, CaseIterable {
    case suggested, quiet, failed, saved
}

/// One line with an icon: the state line under the fields, the rest screen's status row.
public struct StateLine: Equatable, Sendable {
    public let icon: StateIcon
    public let text: String
    public let tone: LineTone

    public init(icon: StateIcon, text: String, tone: LineTone) {
        self.icon = icon
        self.text = text
        self.tone = tone
    }
}

/// What a primary or confirming button looks like (screens v1, 3.3): green with a black label
/// when it will write, Raised with a spinner while its save runs, Raised and Off label when it
/// cannot act. Only `.write` acts on a tap.
public enum ButtonRole: String, Sendable, CaseIterable {
    case write, busy, off
}

public struct PrimaryButton: Equatable, Sendable {
    public let label: String
    public let role: ButtonRole

    public init(label: String, role: ButtonRole) {
        self.label = label
        self.role = role
    }

    public var isEnabled: Bool { role == .write }
}

/// The top-left of a workout page (screens v1, 3.4), in its order of priority.
public enum TopClock: Equatable, Sendable {
    /// From the end of the rest until the next set is logged.
    case restOver
    /// A rest is running and the rest screen is not in front.
    case rest(secondsLeft: Int64)
    /// Time since the workout started, from the stored start (no workout session yet).
    case elapsed(seconds: Int64)
    case hidden

    public var text: String? {
        switch self {
        case .restOver: return "REST OVER"
        case .rest(let seconds): return "Rest \(DisplayText.clock(seconds))"
        case .elapsed(let seconds): return DisplayText.elapsed(seconds)
        case .hidden: return nil
        }
    }
}

/// One value on the Next card: its text and its own tone, as the entry draws that field (W2).
public struct NextValue: Equatable, Sendable {
    /// "28 kg", "– –", "9".
    public let text: String
    public let tone: FieldTone

    public init(text: String, tone: FieldTone) {
        self.text = text
        self.tone = tone
    }
}

/// The rest screen's Next card (W3). Fix round 3 (c): a preview only. It is not a button, has
/// no key and plays no click; Skip shows the entry at once.
public struct NextCard: Equatable, Sendable {
    /// "NEXT · SET 3 OF 3", "NEXT · DUMBBELL ROW" when the exercise changes, "NEXT · FINISH".
    public let caption: String
    /// The weight and the reps, each coloured as the entry colours it (F3-01b fix round, item 8);
    /// nil for Finish.
    public let weight: NextValue?
    public let reps: NextValue?
    /// "suggested" when both values are the app's, otherwise "not logged".
    public let note: String?
    /// Nothing is left: the card reads NEXT · FINISH, with no value. Finish is reached from the
    /// all-logged entry or from Actions.
    public let isFinish: Bool
    /// "Next, set 3 of 3, 28 kilograms per dumbbell, 9 reps, suggested."; a value the person
    /// changed is said as the entry says it ("9 reps, changed from 10").
    public let accessibilityLabel: String

    public init(
        caption: String, weight: NextValue?, reps: NextValue?, note: String?, isFinish: Bool, accessibilityLabel: String
    ) {
        self.caption = caption
        self.weight = weight
        self.reps = reps
        self.note = note
        self.isFinish = isFinish
        self.accessibilityLabel = accessibilityLabel
    }

    /// "28 kg × 9", or nil for Finish.
    public var value: String? {
        guard let weight, let reps else { return nil }
        return "\(weight.text) × \(reps.text)"
    }
}

/// The mark left of an exercise in the workout list (W5).
public enum ExerciseMark: String, Sendable, CaseIterable {
    /// Green tick: every planned set logged.
    case done
    /// White NOW capsule.
    case current
    /// Grey ring: started or not, not the current one.
    case open
    /// F3-03: swapped out, and skipped or left out for time.
    case swapped, skipped
}

public struct ExerciseRow: Equatable, Sendable {
    public let performedExerciseID: UUID
    public let name: String
    public let mark: ExerciseMark
    /// "2 of 3", with " · +1 extra" and " · 1 warm-up" when there are (fix round 3, d).
    public let detail: String
    /// "Dumbbell bench press, done, 3 of 3 sets".
    public let accessibilityLabel: String
}

/// One row of the exercise screen (W5): a logged set, or a slot with no set yet.
public struct SetRow: Equatable, Sendable {
    public let occurrenceID: UUID
    /// The logged set, if any; a logged row opens the editor.
    public let attemptID: UUID?
    /// The disc: "1", "2", or "W" for a warm-up.
    public let badge: String
    /// Fix round 3 (d): "Warm-up", "Extra" for an added set, "Set 2" for a planned one.
    public let label: String
    /// "28 kg × 10", or "Planned · 8–12 reps".
    public let text: String
    /// "corrected", or nil.
    public let detail: String?
    public let isLogged: Bool
    public let accessibilityLabel: String
}

/// The phone's copy, in Quiet: "iPhone has 4 of 5 sets · 1 waiting". `isBlocked` turns it to
/// Failed: the phone refused something.
public struct PhoneCopyLine: Equatable, Sendable {
    public let text: String
    public let isBlocked: Bool

    public init(text: String, isBlocked: Bool) {
        self.text = text
        self.isBlocked = isBlocked
    }
}

/// What the Finish screen says before the workout ends (W9).
public struct FinishCheck: Equatable, Sendable {
    /// Planned working sets with no set.
    public let notDoneCount: Int64
    /// "4 planned sets not done:" or "9 of 9 sets logged".
    public let headline: String
    /// "Dumbbell row 2 · Dumbbell shoulder press 1", when sets are not done.
    public let notDoneList: String?

    public init(notDoneCount: Int64, headline: String, notDoneList: String?) {
        self.notDoneCount = notDoneCount
        self.headline = headline
        self.notDoneList = notDoneList
    }
}

/// One effort chip (D4): the RIR it stores and its label.
public struct EffortChoice: Equatable, Sendable {
    public let value: Int64
    public let label: String
}

/// The summary's line for one exercise (W9).
public struct SummaryRow: Equatable, Sendable {
    public let exerciseID: UUID
    public let name: String
    /// "28 kg × 10, 9, 8", "No sets".
    public let sets: String
    /// F3-01b fix round, item 10: this exercise's own facts: "27 reps · 756 kg·reps" (volume only
    /// where its load convention has one, never summed across exercises), and its progression.
    public let facts: String
    public let progression: String?

    public init(exerciseID: UUID, name: String, sets: String, facts: String, progression: String?) {
        self.exerciseID = exerciseID
        self.name = name
        self.sets = sets
        self.facts = facts
        self.progression = progression
    }
}

/// The haptic for an event (screens v1, 2.5). `.click` is played by the view on the tap itself.
public enum WatchHapticEvent: String, Sendable, CaseIterable {
    case start, success, failure, directionDown, stop
}

extension WatchFeedback {
    /// The haptic after `command` completed with this feedback: `.start` after a start, `.stop`
    /// after a finish, `.directionDown` after an undo or removal, `.success` after a set, warm-up
    /// or correction, `.failure` when Not saved appears, and nothing after "+30 s" or an effort
    /// answer (their click played on the tap).
    public func event(after command: WatchCommand) -> WatchHapticEvent? {
        switch haptic {
        case nil: return nil
        case .failure?: return .failure
        case .success?:
            switch command.action {
            case .start, .startPlanned: return .start
            case .startRequested: return .start
            case .finish: return .stop
            case .remove: return .directionDown
            case .log, .addAndLog, .correct, .addSet: return .success
            case .extendRest, .effort: return nil
            case .change(_, _, let request, _): return request.action == .undo ? .directionDown : .success
            }
        }
    }
}

extension WatchScreen {
    // MARK: Set entry (W2, W8)

    /// The line under the fields (3.2). Nil without an entry.
    public var entryStateLine: StateLine? {
        guard let current else { return nil }
        let entry = current.entry
        if status == .saving, lastMainCommand == .log {
            return StateLine(icon: .progress, text: "Saving…", tone: .quiet)
        }
        if current.failure != nil {
            return StateLine(icon: .warning, text: "Not saved · numbers kept", tone: .failed)
        }
        if entry.weightMissing {
            let text = current.kind == .warmup ? "No warm-up history · set weight" : "No history here · set weight"
            return StateLine(icon: .notLogged, text: text, tone: .quiet)
        }
        if entry.isChanged(.weight) || entry.isChanged(.reps) {
            return StateLine(icon: .notLogged, text: "Changed · not logged", tone: .quiet)
        }
        switch entry.origin {
        case .lastLoggedSet:
            let from = current.copiedFrom.map { set -> String in "Same as \(set)" } ?? "From last time"
            return StateLine(icon: .notLogged, text: "\(from) · not logged", tone: .suggested)
        case .planSuggestion:
            return StateLine(icon: .notLogged, text: "Suggested · not logged", tone: .suggested)
        case .lastTime:
            return StateLine(icon: .notLogged, text: current.lastTimeText, tone: .suggested)
        case .adjusted, .loggedValues:
            return StateLine(icon: .notLogged, text: "Changed · not logged", tone: .quiet)
        }
    }

    /// The set entry's one button: "Log set" or "Log warm-up"; "Saving…" while it saves; "Try
    /// again" after its own failure; off while there is no weight or another command runs.
    public var logButton: PrimaryButton? {
        guard let current else { return nil }
        if isBusy {
            if status == .saving, lastMainCommand == .log { return PrimaryButton(label: "Saving…", role: .busy) }
            return PrimaryButton(label: current.logLabel, role: .off)
        }
        if current.entry.weightMissing { return PrimaryButton(label: current.logLabel, role: .off) }
        if current.failure != nil { return PrimaryButton(label: "Try again", role: .write) }
        return PrimaryButton(label: current.logLabel, role: .write)
    }

    /// The rest ended and the next set is not logged yet (not a skipped rest).
    public func restIsOver(nowMs: Int64) -> Bool {
        guard phase == .logging, let rest, !restSkipped, current != nil else { return false }
        return rest.deadlineMs <= nowMs
    }

    /// The top-left of a workout page.
    public func topClock(nowMs: Int64, onRestScreen: Bool) -> TopClock {
        guard phase == .logging else { return .hidden }
        if restIsOver(nowMs: nowMs) { return .restOver }
        if let rest, !restSkipped, rest.deadlineMs > nowMs, !onRestScreen {
            return .rest(secondsLeft: RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: nowMs))
        }
        return elapsedSeconds(nowMs: nowMs).map { seconds -> TopClock in .elapsed(seconds: seconds) } ?? .hidden
    }

    /// Seconds since the stored start, or nil before a workout.
    public func elapsedSeconds(nowMs: Int64) -> Int64? {
        guard let startedAtMs else { return nil }
        return max(0, nowMs - startedAtMs) / 1000
    }

    /// The time over the rest on the set line: "+0:05", while the rest is over.
    public func timeOverText(nowMs: Int64) -> String? {
        guard restIsOver(nowMs: nowMs), let rest else { return nil }
        return "+" + DisplayText.clock((nowMs - rest.deadlineMs) / 1000)
    }

    // MARK: Rest (W3)

    /// The rest screen's status row: "Set 2 saved", "Set 3 saved · 2 left", "Undoing…",
    /// "Undo not saved".
    public var restStatus: StateLine {
        if lastMainCommand == .undo {
            if status == .saving { return StateLine(icon: .progress, text: "Undoing…", tone: .quiet) }
            if case .notSaved = status { return StateLine(icon: .warning, text: "Undo not saved", tone: .failed) }
        }
        var text = savedShortLabel.map { label -> String in "\(label) saved" } ?? "Saved"
        if let answer = effortAnswer {
            text += " · \(Self.effortText(answer)) left"
        }
        return StateLine(icon: .logged, text: text, tone: .saved)
    }

    /// "0", "1", "2", "3+".
    public static func effortText(_ answer: Int64) -> String {
        answer >= 3 ? "3+" : "\(answer)"
    }

    /// The four effort chips, in order: the value each stores and its label.
    public static let effortChoices: [EffortChoice] = [
        EffortChoice(value: 0, label: "0"), EffortChoice(value: 1, label: "1"),
        EffortChoice(value: 2, label: "2"), EffortChoice(value: 3, label: "3+"),
    ]

    /// "Undo set 2", the second tap's label.
    public var undoConfirmLabel: String {
        guard let label = savedShortLabel else { return "Undo" }
        return "Undo " + label.prefix(1).lowercased() + label.dropFirst()
    }

    /// The Next card, while a workout is logged.
    public var nextCard: NextCard? {
        guard phase == .logging else { return nil }
        guard let current else {
            return NextCard(
                caption: "NEXT · FINISH", weight: nil, reps: nil, note: nil, isFinish: true,
                accessibilityLabel: "Next, finish.")
        }
        let otherExercise = savedExerciseID != nil && savedExerciseID != current.performedExerciseID
        let caption = "NEXT · " + (otherExercise ? current.exerciseName : current.shortName).uppercased()
        let entry = current.entry
        let weight = NextValue(
            text: entry.weightMissing ? DisplayText.dash : DisplayText.weight(entry.weightGrams), tone: entry.tone(.weight))
        let reps = NextValue(text: "\(entry.reps)", tone: entry.tone(.reps))
        let suggested = weight.tone == .suggested && reps.tone == .suggested
        let spokenName = otherExercise ? current.exerciseName : current.shortName.lowercased()
        // A preview: each field as the entry says it, without "not logged"; "suggested" once
        // when both values are the app's.
        let spokenWeight = Self.preview(entry.accessibilityValue(.weight, convention: current.loadConvention, inEditor: false))
        let spokenReps = Self.preview(entry.accessibilityValue(.reps, convention: current.loadConvention, inEditor: false))
        let spoken: String
        if suggested {
            let weightValue = spokenWeight.replacingOccurrences(of: ", suggested", with: "")
            let repsValue = spokenReps.replacingOccurrences(of: ", suggested", with: "")
            spoken = "\(weightValue), \(repsValue), suggested"
        } else {
            spoken = "\(spokenWeight); \(spokenReps)"
        }
        return NextCard(
            caption: caption, weight: weight, reps: reps, note: suggested ? "suggested" : "not logged", isFinish: false,
            accessibilityLabel: "Next, \(spokenName), \(spoken).")
    }

    /// A field's spoken value on the Next card: as the entry says it, less "not logged".
    static func preview(_ spoken: String) -> String {
        spoken.hasSuffix(", not logged") ? String(spoken.dropLast(", not logged".count)) : spoken
    }

    /// F3-01b fix round, item 7: the rest screen's alert line. The rest-alert hint when there is
    /// one (notifications not allowed, an alert the system did not take), otherwise "Buzz may be
    /// late": with no workout session (F3-07) the notification is the wrist-down buzz.
    public var restNote: String {
        restAlertHint ?? "Buzz may be late"
    }

    // MARK: Workout list and exercise (W5)

    /// "GYM A (SYNTHETIC) · 5 OF 9 SETS": planned working sets logged of those planned.
    public var workoutCaption: String {
        let planned = exercises.reduce(Int64(0)) { total, item -> Int64 in total + item.plannedSetCount }
        let logged = exercises.reduce(Int64(0)) { total, item -> Int64 in total + item.loggedPlannedSetCount }
        let name = (sessionName ?? "Workout").uppercased()
        return "\(name) · \(logged) OF \(planned) SETS"
    }

    /// One row per exercise, in the workout's order.
    public var exerciseRows: [ExerciseRow] {
        exercises.map { item -> ExerciseRow in
            let mark: ExerciseMark
            if phase == .logging, item.performedExerciseID == exerciseID {
                mark = .current
            } else if let changed = changedMark(item) {
                mark = changed
            } else if item.plannedSetCount > 0, item.loggedPlannedSetCount >= item.plannedSetCount {
                mark = .done
            } else {
                mark = .open
            }
            let extras = max(0, Int64(item.loggedWorkingSetCount) - item.loggedPlannedSetCount)
            let warmups = loggedSets.filter { row -> Bool in
                row.performedExerciseID == item.performedExerciseID && row.kind == .warmup
            }.count
            var detail = "\(item.loggedPlannedSetCount) of \(item.plannedSetCount)"
            var spokenDetail = "\(item.loggedPlannedSetCount) of \(item.plannedSetCount) sets"
            if extras > 0 {
                detail += " · +\(extras) extra"
                spokenDetail += ", \(extras) extra"
            }
            if warmups > 0 {
                let word = warmups == 1 ? "warm-up" : "warm-ups"
                detail += " · \(warmups) \(word)"
                spokenDetail += ", \(warmups) \(word)"
            }
            let state: String
            switch mark {
            case .done: state = "done"
            case .current: state = "now"
            case .open: state = item.loggedWorkingSetCount > 0 ? "started" : "not started"
            case .swapped: state = "swapped out"
            case .skipped: state = "not done today"
            }
            if item.change != .none {
                detail = changedDetail(item, detail)
                spokenDetail = detail
            }
            return ExerciseRow(
                performedExerciseID: item.performedExerciseID, name: item.name, mark: mark, detail: detail,
                accessibilityLabel: "\(item.name), \(state), \(spokenDetail)")
        }
    }

    /// The exercise screen's rows: every logged set and every slot with no set yet, warm-ups
    /// first, in the order they are worked through.
    public func setRows(for exerciseID: UUID) -> [SetRow] {
        guard let item = exercises.first(where: { item -> Bool in item.performedExerciseID == exerciseID }) else {
            return []
        }
        struct Entry {
            let kind: SlotKind
            let isExtra: Bool
            let number: Int
            let row: SetRow
            /// What VoiceOver says after the row's spoken label.
            let spokenTail: String
        }
        var entries: [Entry] = []
        for logged in loggedSets where logged.performedExerciseID == exerciseID {
            let badge = logged.kind == .warmup ? "W" : "\(logged.setNumber)"
            let label = Self.rowLabel(kind: logged.kind, isExtra: logged.isExtra, number: logged.setNumber)
            var spoken = [DisplayText.spokenWeight(logged.weightGrams, item.loadConvention)]
            spoken += ["\(logged.reps) reps", "logged"]
            if logged.isCorrected { spoken.append("corrected") }
            entries.append(Entry(kind: logged.kind, isExtra: logged.isExtra, number: logged.setNumber, row: SetRow(
                occurrenceID: logged.occurrenceID, attemptID: logged.attemptID, badge: badge, label: label,
                text: logged.valueText, detail: logged.isCorrected ? "corrected" : nil, isLogged: true,
                accessibilityLabel: ""), spokenTail: spoken.joined(separator: ", ")))
        }
        for slot in openSlots where slot.performedExerciseID == exerciseID {
            let badge = slot.kind == .warmup ? "W" : "\(slot.setNumber)"
            let label = Self.rowLabel(kind: slot.kind, isExtra: slot.isExtra, number: slot.setNumber)
            let what: String
            if slot.kind == .warmup {
                what = slot.isExtra ? "Added warm-up" : "Planned warm-up"
            } else if slot.isExtra {
                what = "Added"
            } else {
                what = "Planned" + (DisplayText.repRange(item.repTargetLow, item.repTargetHigh).map { " · \($0)" } ?? "")
            }
            entries.append(Entry(kind: slot.kind, isExtra: slot.isExtra, number: slot.setNumber, row: SetRow(
                occurrenceID: slot.occurrenceID, attemptID: nil, badge: badge, label: label, text: what, detail: nil,
                isLogged: false, accessibilityLabel: ""),
                spokenTail: "\(what.lowercased().replacingOccurrences(of: "–", with: " to ")), not logged"))
        }
        // Warm-ups first; then by number (an extra's number follows the planned ones). Fix round
        // 4 (d): VoiceOver says each warm-up and extra with its ordinal ("Extra 2, …"), so two rows
        // with the same values are told apart.
        var warmups = 0
        var extras = 0
        return entries.sorted { left, right -> Bool in
            if left.kind != right.kind { return left.kind == .warmup }
            return left.number < right.number
        }.map { entry -> SetRow in
            var spoken = entry.row.label
            if entry.kind == .warmup {
                warmups += 1
                spoken = "Warm-up \(warmups)"
            } else if entry.isExtra {
                extras += 1
                spoken = "Extra \(extras)"
            }
            let row = entry.row
            return SetRow(
                occurrenceID: row.occurrenceID, attemptID: row.attemptID, badge: row.badge, label: row.label,
                text: row.text, detail: row.detail, isLogged: row.isLogged,
                accessibilityLabel: "\(spoken), \(entry.spokenTail)")
        }
    }

    /// A set row's label (fix round 3, d): every warm-up "Warm-up", an added working set
    /// "Extra", a planned one "Set 2".
    static func rowLabel(kind: SlotKind, isExtra: Bool, number: Int) -> String {
        if kind == .warmup { return "Warm-up" }
        return isExtra ? "Extra" : "Set \(number)"
    }

    /// "5 sets · 47 reps": working sets logged (planned and extra) and their reps.
    public var soFarLine: String {
        let sets = exercises.reduce(0) { total, item -> Int in total + item.loggedWorkingSetCount }
        return "\(sets) \(sets == 1 ? "set" : "sets") · \(totalReps) reps"
    }

    /// "iPhone has 4 of 5 sets · 1 waiting": the logged sets whose log the phone acknowledged,
    /// and the operations still on their way. Nil before anything is logged or waiting.
    public var phoneLine: PhoneCopyLine? {
        let total = loggedSets.count
        guard total > 0 || pendingOperationCount > 0 || blockedOperationCount > 0 else { return nil }
        let onPhone = loggedSets.filter { row -> Bool in row.isOnPhone }.count
        var text = "iPhone has \(onPhone) of \(total) \(total == 1 ? "set" : "sets")"
        if pendingOperationCount > 0 { text += " · \(pendingOperationCount) waiting" }
        if blockedOperationCount > 0 { text += " · \(blockedOperationCount) blocked" }
        return PhoneCopyLine(text: text, isBlocked: blockedOperationCount > 0)
    }

    // MARK: Actions (W4)

    /// Fix round 3 (d): Actions' buttons name the exercise on screen: "+ Set · Dumbbell bench
    /// press", "Add warm-up · Dumbbell bench press".
    public var addSetLabel: String { "+ Set" + (exerciseOnScreenName.map { " · \($0)" } ?? "") }
    public var addWarmupLabel: String { "Add warm-up" + (exerciseOnScreenName.map { " · \($0)" } ?? "") }
    /// "Add a set to Dumbbell bench press".
    public var addSetAccessibilityLabel: String { "Add a set" + (exerciseOnScreenName.map { " to \($0)" } ?? "") }
    public var addWarmupAccessibilityLabel: String {
        "Add a warm-up" + (exerciseOnScreenName.map { " to \($0)" } ?? "")
    }

    /// The exercise on screen: what "+ Set" and "+ Warm-up" add to. Fix round 6 (3): W4 shows
    /// it above the two cells.
    public var exerciseOnScreenName: String? {
        guard let exerciseID else { return nil }
        return exercises.first { item -> Bool in item.performedExerciseID == exerciseID }?.name
    }

    /// "Add set" and "Warm-up" act on the exercise on screen; off without one.
    public var canAddToExercise: Bool {
        !isBusy && exerciseID != nil && addSetKey != nil
    }

    // MARK: Finish and summary (W9)

    /// What finishing leaves not done: the planned working sets with no set, per exercise.
    public var finishCheck: FinishCheck {
        var parts: [String] = []
        var missing: Int64 = 0
        var logged: Int64 = 0
        var planned: Int64 = 0
        for item in exercises {
            let left = max(0, item.plannedSetCount - item.loggedPlannedSetCount)
            missing += left
            logged += item.loggedPlannedSetCount
            planned += item.plannedSetCount
            if left > 0 { parts.append("\(item.name) \(left)") }
        }
        if missing > 0 {
            return FinishCheck(
                notDoneCount: missing,
                headline: "\(missing) planned \(missing == 1 ? "set" : "sets") not done:",
                notDoneList: parts.joined(separator: " · "))
        }
        return FinishCheck(notDoneCount: 0, headline: "\(logged) of \(planned) sets logged", notDoneList: nil)
    }

    /// The Finish screen's button: "Finish workout", "Finishing…" while it saves, "Try again"
    /// after it did not save.
    public var finishButton: PrimaryButton {
        if lastMainCommand == .finish {
            if status == .saving { return PrimaryButton(label: "Finishing…", role: .busy) }
            if case .notSaved = status { return PrimaryButton(label: "Try again", role: finishConfirmKey == nil ? .off : .write) }
        }
        if isBusy || finishConfirmKey == nil { return PrimaryButton(label: "Finish workout", role: .off) }
        return PrimaryButton(label: "Finish workout", role: .write)
    }

    /// The finish did not save: "Not saved · still running".
    public var finishFailed: Bool {
        guard lastMainCommand == .finish, case .notSaved = status else { return false }
        return true
    }

    /// The summary's duration, from the stored start and finish: "47:12". A dash without both.
    public var durationText: String {
        guard let startedAtMs, let finishedAtMs, finishedAtMs >= startedAtMs else { return DisplayText.dash }
        return DisplayText.elapsed((finishedAtMs - startedAtMs) / 1000)
    }

    /// The summary's line per exercise: "28 kg × 10, 9, 8"; a new weight starts a new group
    /// ("28 kg × 10, 26 kg × 9"). Working sets only; warm-ups are counted after: "+ 1 warm-up".
    public var summaryRows: [SummaryRow] {
        exercises.map { item -> SummaryRow in
            let rows = loggedSets.filter { row -> Bool in row.performedExerciseID == item.performedExerciseID }
            var text = ""
            var lastWeight: Int64?
            for row in rows where row.kind == .working {
                if row.weightGrams == lastWeight {
                    text += ", \(row.reps)"
                } else {
                    text += (text.isEmpty ? "" : ", ") + DisplayText.set(row.weightGrams, row.reps)
                    lastWeight = row.weightGrams
                }
            }
            if text.isEmpty { text = "No sets" }
            let warmups = rows.filter { row -> Bool in row.kind == .warmup }.count
            if warmups > 0 { text += " · + \(warmups) warm-up\(warmups == 1 ? "" : "s")" }
            var facts = "\(item.totalReps) reps"
            facts += " · " + (item.volumeGramReps.map(DisplayText.volume) ?? "no volume for this load")
            return SummaryRow(
                exerciseID: item.performedExerciseID, name: item.name, sets: text, facts: facts,
                progression: item.progression.map(DisplayText.shortProgression))
        }
    }

    /// W1's "Last: Gym A (synthetic)" row; its date is drawn from `lastWorkout.finishedAtMs`.
    public var lastWorkoutLine: String? {
        lastWorkout.map { last -> String in "Last: \(last.sessionName ?? "Workout")" }
    }

    /// "4 planned sets not done" when planned sets have no set; a fact, not an error (fix round 5,
    /// 5: shorter).
    public var incompleteNotice: String? {
        let check = finishCheck
        guard check.notDoneCount > 0 else { return nil }
        return "\(check.notDoneCount) planned \(check.notDoneCount == 1 ? "set" : "sets") not done"
    }

    /// Working sets logged, for the summary's "Sets" figure.
    public var workingSetCount: Int {
        exercises.reduce(0) { total, item -> Int in total + item.loggedWorkingSetCount }
    }

    // MARK: Today (W1)

    /// "3 exercises".
    public var todaySupportingLine: String {
        "\(planExerciseCount) \(planExerciseCount == 1 ? "exercise" : "exercises")"
    }

    /// F3-02: the received plan has no workout: Today says so and offers no Start.
    public var hasNoWorkouts: Bool { planChoices?.isEmpty == true }
    public static let noWorkoutsTitle = "No workouts yet"
    public static let noWorkoutsDetail = "Add your workouts on the iPhone: Plan, then Workouts."

    /// The other workouts of the received plan, for the list behind "Other workouts".
    public var otherWorkouts: [PlannedWorkoutChoice] {
        (planChoices ?? []).filter { choice -> Bool in choice.workoutID != planChoice?.workoutID }
    }

    /// "Start", "Starting…" while it saves, "Try again" after it did not.
    public var startButton: PrimaryButton {
        guard problem == nil, !hasNoWorkouts else { return PrimaryButton(label: "Start", role: .off) }
        if status == .saving { return PrimaryButton(label: "Starting…", role: .busy) }
        if case .notSaved = status { return PrimaryButton(label: "Try again", role: .write) }
        return PrimaryButton(label: "Start", role: .write)
    }
}

extension SetEditor {
    /// The editor's state line (3.2).
    public var stateLine: StateLine {
        switch status {
        case .saving: return StateLine(icon: .progress, text: "Saving…", tone: .quiet)
        case .notSaved: return StateLine(icon: .warning, text: "Not saved · try again", tone: .failed)
        case .idle, .saved:
            if entry.isChanged(.weight) || entry.isChanged(.reps) {
                return StateLine(icon: .notLogged, text: "Changed · not saved", tone: .quiet)
            }
            return StateLine(icon: .logged, text: "Logged values", tone: .saved)
        }
    }

    /// "Save change": off until a value differs from the logged one; "Saving…"; "Try again".
    public var saveButton: PrimaryButton {
        switch status {
        case .saving: return PrimaryButton(label: "Saving…", role: .busy)
        case .notSaved: return PrimaryButton(label: "Try again", role: .write)
        case .idle, .saved:
            return PrimaryButton(label: "Save change", role: values == original ? .off : .write)
        }
    }

    /// The editor's line: "Set 2 · Dumbbell bench press".
    public var line: String {
        exerciseName.isEmpty ? shortLabel : "\(shortLabel) · \(exerciseName)"
    }

    /// "Remove set 2?".
    public var removeQuestion: String {
        "Remove \(shortLabel.prefix(1).lowercased() + shortLabel.dropFirst())?"
    }

    /// "28 kg × 9 stops counting. You can log it again."
    public var removeExplanation: String {
        "\(DisplayText.set(original.weightGrams, original.reps)) stops counting. You can log it again."
    }
}
