import Foundation
import TrainingStore

// F2 brief A: the watch's logging screen as plain state. The SwiftUI view renders `screen` and
// forwards taps and crown turns; every decision is here and checked on a host.
//
// A command runs in two steps so the screen can show "Saving" and refuse a second tap: `begin…`
// returns the command (or nil while one is in flight), the app runs it off the main thread with
// `WatchCommand.run(on:nowMs:)`, and `complete` applies the outcome. "Saved" and the success
// haptic come only from a committed outcome. A failed command keeps the entry's values and its
// token, so a retry is the same logical command and the store records it once.
//
// Every button carries the `ShownKey` of what it showed when it was drawn. A tap whose key no
// longer names what is on screen (it was drawn before the last save moved the screen on, or for
// an editor that has since closed) does nothing.
//
// F3-01a: a workout has several exercises. The screen shows one exercise at a time and its first
// open slot (warm-ups before working sets); the person can move to the next, the previous or any
// exercise without changing a logged set. Logging the last open slot of an exercise moves on to
// the next exercise with an open slot. Extra sets and warm-ups are added with `beginAddSet`, the
// rest is extended with `beginExtendRest` ("+30 s"), and the editor can change the RIR alone. On a
// finished workout (the summary) sets can still be corrected, removed, added and logged; no rest
// is ever started there. Moving between exercises and setting the editor's RIR carry what was on
// screen when the control was drawn (the exercise, the editor's key) and do nothing if that has
// changed since.

/// F3-07a: the app's scene phase, as the model reports it with a tick.
public enum AppScene: String, Equatable, Sendable {
    case active, inactive, background
}

public enum WatchPhase: Equatable, Sendable {
    case start, logging, summary
}

public enum SaveStatus: Equatable, Sendable {
    case idle
    case saving
    /// The last command committed.
    case saved
    /// The last command did not commit. The values and the token are kept for a retry.
    case notSaved(String)
}

public enum WatchHaptic: Equatable, Sendable {
    case success, failure
}

public struct WatchFeedback: Equatable, Sendable {
    public let haptic: WatchHaptic?
    /// A workout start committed and the person has not been asked about notifications yet.
    public let askForNotificationPermission: Bool

    static let nothing = WatchFeedback(haptic: nil, askForNotificationPermission: false)
}

/// What a button showed when it was drawn: the slot, set, editor or workout it acts on, and the
/// token the screen held for it. The token is opaque to the app.
public struct ShownKey: Hashable, Sendable {
    public let target: UUID
    let token: UUID
}

/// One crown turn as the entry drew it: the value, the field the crown was set up for when it
/// produced the value, and the key of the entry it was drawn on (`CurrentSet.key` or
/// `SetEditor.key`).
public struct CrownTurn: Equatable, Sendable {
    public let value: Double
    public let field: EntryField
    public let entry: ShownKey
    /// F3-01b: the screen was dimmed (Always On, wrist down) when the turn arrived. Such a turn
    /// is refused, so a wrist pressing the crown mid-set changes nothing.
    public let whileDimmed: Bool
    /// F3-01b fix round, item 6: the value the crown was set to when it was set up for this entry
    /// and field. Setting the crown up is never input: a "turn" to that value is refused, so a
    /// missing weight stays a dash until the crown really turns.
    public let setUpValue: Double
    /// The entry owned the crown when the turn arrived. A turn after it stopped owning it (the
    /// page swiped to Actions, a sheet over it) is refused.
    public let ownsCrown: Bool

    public init(
        value: Double, field: EntryField, entry: ShownKey, setUpValue: Double, ownsCrown: Bool, whileDimmed: Bool = false
    ) {
        self.value = value
        self.field = field
        self.entry = entry
        self.setUpValue = setUpValue
        self.ownsCrown = ownsCrown
        self.whileDimmed = whileDimmed
    }

    /// The rule the session applies: a turn counts only while the entry owns the crown, the screen
    /// is not dimmed, and the crown moved from where it was set up.
    public var isInput: Bool {
        ownsCrown && !whileDimmed && value != setUpValue
    }
}

/// The open slot on screen and the values the person is about to log.
public struct CurrentSet: Equatable, Sendable {
    public let occurrenceID: UUID
    public let performedExerciseID: UUID
    public let exerciseName: String
    /// A warm-up is always labelled as one and never counted.
    public let kind: SlotKind
    /// The slot was added beyond the plan.
    public let isExtra: Bool
    /// The slot's number among the exercise's slots of its kind, and how many planned slots of
    /// that kind there are.
    public internal(set) var setNumber: Int
    public let setCount: Int
    public let perDumbbell: Bool
    public var entry: SetEntry
    /// The Log button's key. Its token is the one the log command uses.
    public internal(set) var key: ShownKey
    /// F3-01b: how the weight is counted, and the plan's rep range.
    public internal(set) var loadConvention: LoadConvention = .perDumbbell
    public internal(set) var repTargetLow: Int64?
    public internal(set) var repTargetHigh: Int64?
    /// The set an untouched prefill was copied from in this workout ("set 1", "warm-up 1").
    public internal(set) var copiedFrom: String?
    /// F3-03: one step of the exercise, while last time allows more weight. A hint, never filled in.
    public internal(set) var maybeStepGrams: Int64?
    /// F3-03: the exercise this one was swapped in for.
    public internal(set) var standsInForName: String?
    /// This slot's own Log that did not save. It stays with the slot (also as a draft) until its
    /// retry commits, and is shown only where this entry is shown.
    public internal(set) var failure: String?
    /// An extra set or warm-up chosen from Actions: the slot does not exist yet. Its Log adds the
    /// slot and logs it; leaving the entry writes nothing.
    public internal(set) var isPendingAdd = false

    /// Zone 3 of the set entry: "Set 2 of 3 · 8–12 reps", "Warm-up 1"; an added set names its
    /// exercise (fix round 3, d): "Extra · Dumbbell bench press", "Warm-up · Dumbbell row".
    public var setLine: String {
        switch (kind, isExtra) {
        case (.warmup, true): return "Warm-up · \(exerciseName)"
        case (.warmup, false): return "Warm-up \(setNumber)"
        case (.working, true): return "Extra · \(exerciseName)"
        case (.working, false):
            let base = "Set \(setNumber) of \(setCount)"
            if setNumber == 1, let standsInForName { return "\(base) · for \(standsInForName)" }
            guard let range = DisplayText.repRange(repTargetLow, repTargetHigh) else { return base }
            return "\(base) · \(range)"
        }
    }

    /// "Log set" or "Log warm-up".
    public var logLabel: String { kind == .warmup ? "Log warm-up" : "Log set" }

    /// The slot as the Next card names it: "Set 3 of 3", "Warm-up 1", "Extra set 4".
    public var shortName: String {
        switch (kind, isExtra) {
        case (.warmup, _): return "Warm-up \(setNumber)"
        case (.working, true): return "Extra set \(setNumber)"
        case (.working, false): return "Set \(setNumber) of \(setCount)"
        }
    }

    /// The Log button as VoiceOver reads it: "Log set 2, 28 kilograms per dumbbell, 9 reps".
    public var logAccessibilityLabel: String {
        let name = kind == .warmup ? "Log warm-up \(setNumber)" : "Log set \(setNumber)"
        guard !entry.weightMissing else { return "\(name), no weight yet, \(entry.reps) reps" }
        return "\(name), \(DisplayText.spokenWeight(entry.weightGrams, loadConvention)), \(entry.reps) reps"
    }

    /// "Set 2 of 3", "Warm-up 1 of 1", "Set 4 (extra)".
    public var title: String {
        switch (kind, isExtra) {
        case (.warmup, false): return "Warm-up \(setNumber) of \(setCount)"
        case (.warmup, true): return "Warm-up \(setNumber) (extra)"
        case (.working, false): return "Set \(setNumber) of \(setCount)"
        case (.working, true): return "Set \(setNumber) (extra)"
        }
    }
}

/// The line under "Saved" and on the rest screen: what the next set will start from. A prefill is
/// labelled as a suggestion, never as a logged set.
public struct NextSetPreview: Equatable, Sendable {
    public let setNumber: Int
    public let setCount: Int
    public let weightGrams: Int64
    public let reps: Int64
    public let isSuggestion: Bool
    public let isWarmup: Bool
    /// The slot was added beyond the plan.
    public let isExtra: Bool
    /// The exercise's name when the workout has more than one exercise.
    public let exerciseName: String?

    /// "Next: set 2 of 3 · …", "Next: Dumbbell bench press · set 4 (extra) · …".
    public var text: String {
        let label = isSuggestion ? "suggested" : "not logged yet"
        let base = isWarmup ? "warm-up \(setNumber)" : "set \(setNumber)"
        let slot = isExtra ? "\(base) (extra)" : "\(base) of \(setCount)"
        let name = exerciseName.map { name -> String in "\(name) · " } ?? ""
        return "Next: \(name)\(slot) · \(DisplayText.set(weightGrams, reps)) (\(label))"
    }
}

/// A logged set: the live attempt on a slot, as the store holds it.
public struct LoggedSetRow: Equatable, Sendable {
    public let attemptID: UUID
    public let occurrenceID: UUID
    public let performedExerciseID: UUID
    public let exerciseName: String
    /// A warm-up is listed and labelled, never counted.
    public let kind: SlotKind
    public let isExtra: Bool
    /// The slot's number among the exercise's slots of its kind.
    public let setNumber: Int
    public let revision: Int64
    public let weightGrams: Int64
    public let reps: Int64
    public let rir: Int64?
    /// F3-01b: a correction changed its weight or reps, or it re-logs a removed set.
    public internal(set) var isCorrected = false
    /// The phone has acknowledged its log.
    public internal(set) var isOnPhone = false

    /// "28 kg × 10".
    public var valueText: String { DisplayText.set(weightGrams, reps) }

    /// "Set 2, 28 kilograms per dumbbell, 9 reps, logged, corrected".
    public func accessibilityLabel(convention: LoadConvention) -> String {
        var parts = [kind == .warmup ? "Warm-up \(setNumber)" : "Set \(setNumber)"]
        parts.append(DisplayText.spokenWeight(weightGrams, convention))
        parts.append("\(reps) reps")
        parts.append("logged")
        if isCorrected { parts.append("corrected") }
        return parts.joined(separator: ", ")
    }

    /// "Set 2", "Warm-up 1", "Set 4 (extra)".
    public var label: String {
        let base = kind == .warmup ? "Warm-up \(setNumber)" : "Set \(setNumber)"
        return isExtra ? base + " (extra)" : base
    }
}

/// One exercise of the workout, for moving between exercises.
public struct ExerciseOverview: Equatable, Sendable {
    public let performedExerciseID: UUID
    public let name: String
    /// 1-based, in the workout's order.
    public let position: Int
    public let plannedSetCount: Int64
    /// Planned working slots that hold a logged set.
    public let loggedPlannedSetCount: Int64
    /// Slots (warm-up or working, planned or added) still open.
    public let openSlotCount: Int
    /// F3-01b: working slots still open, working sets logged (planned and extra), the plan's rep
    /// range and how the weight is counted.
    public internal(set) var openWorkingSlotCount = 0
    public internal(set) var loggedWorkingSetCount = 0
    public internal(set) var repTargetLow: Int64?
    public internal(set) var repTargetHigh: Int64?
    public internal(set) var loadConvention: LoadConvention = .perDumbbell
    /// F3-01b fix round, item 10: this exercise's own summary facts: working reps, volume (nil
    /// when its load convention has none) and the progression code. Never summed across exercises.
    public internal(set) var totalReps: Int64 = 0
    public internal(set) var volumeGramReps: Int64?
    public internal(set) var progression: String?
    /// F3-02: one step of the crown for this exercise.
    public internal(set) var weightStepGrams = EntryLimits.weightStepGrams
    /// F3-03: what was changed about it today, and its working sets before a swap took the rest.
    public internal(set) var change = ExerciseChange.none
    public internal(set) var originalSetCount: Int64 = 0
    public internal(set) var restSeconds: Int64 = 0
}

/// F3-01b: a slot with no set yet, for the exercise screen's planned rows.
public struct OpenSlotRow: Equatable, Sendable {
    public let occurrenceID: UUID
    public let performedExerciseID: UUID
    public let kind: SlotKind
    public let isExtra: Bool
    public let setNumber: Int
}

/// F3-01b: an extra set or warm-up chosen from Actions and not logged yet. Cancel carries `cancelKey`.
public struct PendingAddInfo: Equatable, Sendable {
    public let kind: SlotKind
    public let cancelKey: ShownKey
}

/// Correcting or removing one logged set.
public struct SetEditor: Equatable, Sendable {
    public let attemptID: UUID
    public let setNumber: Int
    /// The set as the list names it: "Set 2", "Dumbbell bench press · Warm-up 1",
    /// "Dumbbell bench press · Set 4 (extra)" (the exercise when the workout has several).
    public let title: String
    public let revision: Int64
    /// The set as the store holds it when the editor opened.
    public let original: SetValues
    public var entry: SetEntry
    public var status: SaveStatus
    /// The key of the editor's Save and Remove buttons. Its token is the correction's token.
    public let key: ShownKey
    let removeToken: UUID
    /// The RIR a correction writes once the person has set it (`WatchSession.setEditorRIR`).
    public internal(set) var rir: Int64?
    public internal(set) var rirEdited = false
    /// F3-01b: how the weight is counted, for the unit line; the set as the exercise names it
    /// ("Set 2", "Warm-up 1", "Set 4 (extra)") and its exercise.
    public internal(set) var loadConvention: LoadConvention = .perDumbbell
    public internal(set) var shortLabel = ""
    public internal(set) var exerciseName = ""

    /// What a correction writes: the fields the person changed, and every other field exactly as
    /// stored (RIR, and a stored weight the crown could not show).
    public var values: SetValues {
        SetValues(
            weightGrams: entry.editedFields.contains(.weight) ? entry.weightGrams : original.weightGrams,
            reps: entry.editedFields.contains(.reps) ? entry.reps : original.reps,
            rir: rirEdited ? rir : original.rir)
    }

    mutating func setRIR(_ value: Int64?) {
        rir = value
        rirEdited = value != original.rir
    }
}

/// The stored rest: the slot and logged set it follows, when it ends and how long it is.
public struct RestState: Equatable, Sendable {
    public let occurrenceID: UUID
    public let attemptID: UUID
    public let deadlineMs: Int64
    public let restSeconds: Int64

    public var key: RestKey { RestKey(attemptID: attemptID, deadlineMs: deadlineMs) }
}

public struct WatchScreen: Equatable, Sendable {
    public var phase: WatchPhase = .start
    public var title = "Today: synthetic bench press"
    public var workoutID: UUID?
    /// The workout's exercises in order, and the one on screen.
    public var exercises: [ExerciseOverview] = []
    public var exerciseID: UUID?
    /// The open slot of the exercise on screen; nil when it has none.
    public var current: CurrentSet?
    /// Only live attempts from the store, warm-ups included and labelled. An unlogged entry is
    /// never here.
    public var loggedSets: [LoggedSetRow] = []
    /// Working sets only; warm-ups are never counted.
    public var totalReps: Int64 = 0
    /// Nil when a load convention has no volume.
    public var volumeGramReps: Int64?
    /// Every planned working slot holds a logged set.
    public var isComplete = false
    public var progression: [String] = []
    /// The stored rest, if one is running or has just ended.
    public var rest: RestState?
    /// The rest screen is in front. A new rest comes to the front only while it is still running
    /// and not skipped; "Skip rest" and the end of the rest put the set entry in front.
    public var showsRest = false
    /// "Skip rest" was chosen for this rest: no buzz, and the entry screen hides its countdown.
    public var restSkipped = false
    /// The Skip rest button's key: the rest it was drawn for.
    public var skipKey: ShownKey?
    /// The "+30 s" button's key: the rest it was drawn for, while that rest can be extended.
    public var extendRestKey: ShownKey?
    public var status: SaveStatus = .idle
    /// The set the last "Saved" is about.
    public var savedSetNumber: Int?
    /// That set as the list names it, with its exercise when the workout has several.
    public var savedSetLabel: String?
    public var canUndo = false
    /// The Undo button's key, while Undo is offered.
    public var undoKey: ShownKey?
    /// The Finish button's key (Actions, All planned sets logged), while a workout is being
    /// logged. It opens the Finish screen; it never finishes.
    public var finishKey: ShownKey?
    /// F3-01b fix round, item 3: the key of the Finish screen on show, new each time it is
    /// presented. "Finish workout" carries it; Keep going or Back retire it.
    public var finishConfirmKey: ShownKey?
    /// Fix round 3 (b): the last time the end of a rest brought the entry to the front, and which
    /// route did it, for the watch's Diagnostics.
    public var restSwitch: RestSwitch?
    /// Fix round 4 (a, c): the last buzz decision for a rest: the app, the system, or left to the
    /// notification because the app was not in front.
    public var restBuzz: RestBuzzDecision?
    /// F3-01b fix round, item 10: W1's "Last workout" row, when a workout was finished.
    public var lastWorkout: LastWorkout?
    public var lastWorkoutKey: ShownKey?
    /// The "Add set" and "Add warm-up" buttons' keys, for the exercise on screen.
    public var addSetKey: ShownKey?
    public var addWarmupKey: ShownKey?
    /// The outcome of the last "Add set", "Add warm-up" or "+30 s", shown next to those buttons.
    public var sideStatus: SaveStatus = .idle
    public var editor: SetEditor?
    /// The finished workout's own summary.
    public var summary: WorkoutSummary?
    public var restAlertHint: String?
    public var problem: String?
    public var isBusy = false

    // F3-01b (screens v1).
    /// The plan Start begins, for the Today screen.
    public var planName = ""
    public var planExerciseCount = 0
    /// F3-02: the workouts of the plan received from the phone, in its order, and the one Start
    /// begins: the next one up, or the one picked from the list. Both nil until a plan arrived.
    public var planChoices: [PlannedWorkoutChoice]?
    public var planChoice: PlannedWorkoutChoice?
    /// The plan's name for the workout on screen, and when it started and finished.
    public var sessionName: String?
    public var startedAtMs: Int64?
    public var finishedAtMs: Int64?
    /// This workout's operations still waiting for the phone, and those it refused.
    public var pendingOperationCount: Int64 = 0
    public var blockedOperationCount: Int64 = 0
    /// Slots with no set yet, in the order they are worked through.
    public var openSlots: [OpenSlotRow] = []
    /// The setting "Ask effort" (D4).
    public var askEffort = false
    /// The effort question on the rest screen, while it is asked: its key names the set. Nil when
    /// the setting is off, after an answer, and for any set but the last of an exercise.
    public var effortQuestion: ShownKey?
    /// The answer stored for the set just saved: 0, 1, 2 or 3 (shown as "3+").
    public var effortAnswer: Int64?
    /// The second tap of Undo (D6): the "Undo set 2" button's key, for a few seconds after the
    /// first tap. Nil otherwise.
    public var undoConfirmKey: ShownKey?
    /// The set the last "Saved" is about, as the rest screen names it ("Set 2", "Warm-up 1"), and
    /// its exercise.
    public var savedShortLabel: String?
    public var savedExerciseID: UUID?
    /// The main command running or last run: the rest screen tells "Undoing…" and "Undo not
    /// saved" from a Log's states, and Finish its own.
    public var lastMainCommand: MainCommand?
    /// An extra set or warm-up chosen from Actions and not logged yet.
    public var pendingAdd: PendingAddInfo?
    /// The rest whose end brought the set entry to the front (D3), once.
    public var restEndedKey: RestKey?
    /// F3-03: "Swap or skip" while it is open, the change being saved, the last change while it can
    /// be undone, and whether the last change was not saved.
    public internal(set) var swapMenu: SwapMenu?
    public internal(set) var changeInFlight: WorkoutChangeRequest?
    public internal(set) var changeUndo: ChangeUndo?
    public internal(set) var changeFailed = false
    /// F3-03: the workout's time limit, nil for none.
    public internal(set) var timeLimitMinutes: Int64?

    public init() {}

    /// "Set 2 saved", "Dumbbell bench press · Warm-up 1 saved", "Dumbbell bench press · Set 4
    /// (extra) saved", or "Saved" when the set is not known.
    public var savedText: String {
        savedSetLabel.map { label -> String in "\(label) saved" } ?? "Saved"
    }

    /// A logged set as the list names it, with its exercise when the workout has several.
    func name(of row: LoggedSetRow) -> String {
        exercises.count > 1 ? "\(row.exerciseName) · \(row.label)" : row.label
    }

    /// The exercise on screen.
    public var exercise: ExerciseOverview? {
        exercises.first { item -> Bool in item.performedExerciseID == exerciseID }
    }

    public var hasPreviousExercise: Bool {
        guard let position = exercise?.position else { return false }
        return position > 1
    }

    public var hasNextExercise: Bool {
        guard let position = exercise?.position else { return false }
        return position < exercises.count
    }

    /// What the next set starts from, for the Saved and rest screens.
    public var nextSet: NextSetPreview? {
        guard let current else { return nil }
        return NextSetPreview(
            setNumber: current.setNumber, setCount: current.setCount, weightGrams: current.entry.weightGrams,
            reps: current.entry.reps, isSuggestion: current.entry.isSuggestion, isWarmup: current.kind == .warmup,
            isExtra: current.isExtra, exerciseName: exercises.count > 1 ? current.exerciseName : nil)
    }

    /// False while the editor's save runs and after it failed: the sheet stays until the save is
    /// retried or the person cancels explicitly, so a swipe cannot lose the values or the token.
    public var editorCanBeDismissed: Bool {
        guard let editor else { return true }
        switch editor.status {
        case .saving, .notSaved: return false
        case .idle, .saved: return true
        }
    }
}

/// One command, ready to run. Equal commands carry the same token.
public struct WatchCommand: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case start(seedToken: UUID, token: UUID, plan: SyntheticPlan)
        /// F3-02: starts one version of a workout of the received plan: the one Today showed.
        case startPlanned(token: UUID, plannedSessionID: UUID)
        case log(token: UUID, occurrenceID: UUID, values: SetValues)
        case correct(token: UUID, attemptID: UUID, expectedRevision: Int64, values: SetValues)
        case remove(token: UUID, attemptID: UUID, expectedRevision: Int64)
        case finish(token: UUID, workoutID: UUID)
        case addSet(token: UUID, exerciseID: UUID, kind: SlotKind)
        case extendRest(token: UUID, workoutID: UUID, attemptID: UUID, deadlineMs: Int64)
        /// F3-01b: an extra set or warm-up chosen from Actions, written only now: the slot is
        /// added and the set logged in one store transaction. Each step has its own token, so a
        /// retry repeats neither.
        case addAndLog(addToken: UUID, logToken: UUID, exerciseID: UUID, kind: SlotKind, values: SetValues)
        /// F3-01b: the effort answer (D4), a correction of the set's RIR alone.
        case effort(token: UUID, attemptID: UUID, expectedRevision: Int64, values: SetValues)
        /// F3-07b: a start the phone asked for. The store answers it: it starts, or it does not.
        case startRequested(StartRequest)
        /// F3-03: a swap, skip, move or leaving out, or the undo of one.
        case change(token: UUID, workoutID: UUID, request: WorkoutChangeRequest, shownExerciseID: UUID?)
    }

    enum Origin: Equatable, Sendable {
        /// The set entry, Undo and Finish: reported in `screen.status`.
        case main
        /// The correction editor: reported in `screen.editor.status`.
        case editor
        /// Add set, add warm-up and "+30 s": reported in `screen.sideStatus`, so they never
        /// disturb a failed entry waiting for its retry.
        case side
    }

    public let action: Action
    let origin: Origin

    /// A new set, a void, a finish or "+30 s" replaces, clears or moves the stored rest. Its
    /// notification is withdrawn before such a command starts and put back from the store when it
    /// completes.
    var mayChangeRest: Bool {
        switch action {
        case .log, .remove, .finish, .extendRest, .addAndLog: return true
        case .start, .correct, .addSet, .effort: return false
        case .startPlanned: return false
        case .startRequested: return false
        case .change: return false
        }
    }

    /// Runs the command as one store transaction (the start seeds the plan first, idempotently,
    /// and starts the newest plan) and reports whether it committed.
    public func run(on store: AppDatabase, nowMs: Int64) -> WatchOutcome {
        do {
            switch action {
            case .start(let seedToken, let token, let plan):
                let seeded = try store.seedSyntheticPlan(token: seedToken, plan: plan)
                let newest = try store.newestPlannedSessionID() ?? seeded.plannedSessionID
                let started = try store.startWorkout(token: token, plannedSessionID: newest, nowMs: nowMs)
                return .started(started.workoutID)
            case .startPlanned(let token, let plannedSessionID):
                return .started(
                    try store.startWorkout(token: token, plannedSessionID: plannedSessionID, nowMs: nowMs).workoutID)
            case .log(let token, let occurrenceID, let values):
                return .recorded(try store.confirmSet(token: token, occurrenceID: occurrenceID, values: values, nowMs: nowMs))
            case .correct(let token, let attemptID, let expectedRevision, let values):
                return .recorded(try store.correctSet(
                    token: token, attemptID: attemptID, expectedRevision: expectedRevision, values: values, nowMs: nowMs))
            case .remove(let token, let attemptID, let expectedRevision):
                return .recorded(try store.voidSet(token: token, attemptID: attemptID, expectedRevision: expectedRevision, nowMs: nowMs))
            case .finish(let token, let workoutID):
                return .finished(try store.finishWorkout(token: token, workoutID: workoutID, nowMs: nowMs).workoutID)
            case .addSet(let token, let exerciseID, let kind):
                return .added(try store.addSet(token: token, performedExerciseID: exerciseID, kind: kind, nowMs: nowMs))
            case .extendRest(let token, let workoutID, let attemptID, let deadlineMs):
                return .restExtended(try store.extendRest(
                    token: token, workoutID: workoutID, attemptID: attemptID, deadlineMs: deadlineMs, nowMs: nowMs))
            case .addAndLog(let addToken, let logToken, let exerciseID, let kind, let values):
                return .recorded(try store.addAndConfirmSet(
                    addToken: addToken, confirmToken: logToken, performedExerciseID: exerciseID, kind: kind,
                    values: values, nowMs: nowMs))
            case .effort(let token, let attemptID, let expectedRevision, let values):
                return .recorded(try store.correctSet(
                    token: token, attemptID: attemptID, expectedRevision: expectedRevision, values: values, nowMs: nowMs))
            case .startRequested(let request):
                switch try store.answerStartRequest(request, nowMs: nowMs) {
                case .started(let started): return .started(started.workoutID)
                case .refused(let refusal): return .notStarted(refusal)
                }
            case .change(let token, let workoutID, let request, let shownExerciseID):
                return .changed(try store.changeWorkout(
                    token: token, workoutID: workoutID, request, shownExerciseID: shownExerciseID, nowMs: nowMs))
            }
        } catch {
            return .failed(WatchSession.describe(error))
        }
    }
}

public enum WatchOutcome: Equatable, Sendable {
    case started(UUID)
    case recorded(SetRecord)
    case finished(UUID)
    case added(AddedSet)
    case restExtended(RestTimer)
    /// F3-07b: the phone's request started nothing.
    case notStarted(StartRefusal)
    case changed(WorkoutChange)
    case failed(String)
}

public final class WatchSession {
    /// The version 1 synthetic plan is seeded once with this token; seeding again returns the same
    /// plan. Each programme version has its own token (`seedToken(for:)`).
    public static let syntheticSeedToken = UUID(uuidString: "5EED0000-0000-4000-8000-000000000001")!

    /// The seed token of a synthetic plan: one per programme version, so seeding a newer plan
    /// never touches an older one, and version 1 keeps the token it was seeded with on 2 Dec.
    public static func seedToken(for plan: SyntheticPlan) -> UUID {
        let digits = String(plan.programmeVersion % 1_000_000_000_000)
        let padded = String(repeating: "0", count: max(0, 12 - digits.count)) + digits
        return UUID(uuidString: "5EED0000-0000-4000-8000-" + padded) ?? syntheticSeedToken
    }

    private struct UndoTarget: Equatable {
        let attemptID: UUID
        let revision: Int64
    }

    private let store: AppDatabase
    private let plan: SyntheticPlan
    private let alerts: RestAlerts
    public private(set) var screen = WatchScreen()
    /// Called after every command that committed, never after one that failed. The apps pass the
    /// link engine's `flush`, so the new operation is offered to the phone at once.
    public var onCommitted: (() -> Void)?

    // Tokens held by the screen. Each is replaced only after its command committed and moved the
    // screen on; a failed command keeps it. The log token lives in `screen.current.key`.
    private var startToken = UUID()
    /// F3-02: the workout picked from Today's list, until one starts.
    private var pickedWorkoutID: UUID?
    private var undoToken = UUID()
    private var finishToken = UUID()
    private var addSetToken = UUID()
    private var addWarmupToken = UUID()
    private var extendToken = UUID()
    private var undoTarget: UndoTarget?
    /// A log was sent with the current entry's token. Its values and token then stay as they are
    /// until a commit moves the screen on.
    private var currentEntrySent = false
    /// The last command from the main screen was an undo. If it failed, Undo stays offered.
    private var lastMainWasUndo = false
    private var inFlight: WatchCommand?
    /// F3-08: the returns from the phone that the screen shows (`CommandGate`).
    private var returnsRead: Int
    /// The rest on screen, so a new rest can be told from the same one read again.
    private var restOnScreen: RestKey?
    private var skipToken = UUID()
    /// Fix round 4 (a): when the app was last seen coming to the front (from `tickRest`); nil
    /// while it is not active. The app buzzes for a rest only if it was in front since before the
    /// deadline, or since it first saw that rest (fix round 5, a); coming back after the deadline
    /// of a rest seen before going away never buzzes.
    private var activeSinceMs: Int64?
    /// Fix round 5 (a): the last rest the session read, and when, if the app was active then.
    private var restSeen: RestKey?
    private var restSeenActiveAtMs: Int64?
    /// The in-app buzz the last switch decided, until the app takes it (`takeAppBuzz`).
    private var appBuzzDue = false
    /// F3-07a (S4): a workout session runs, and the scene as last reported with a tick.
    private var workoutSessionRunning = false
    private var lastScene: AppScene = .background
    /// F3-07a fix round 3: when the workout session last took the rest buzz. Fix round 4 (1):
    /// kept across processes (`RestAlerts.sessionOwnedSinceMs`), nil while the notification has it.
    private var sessionOwnedSinceMs: Int64? {
        get { alerts.sessionOwnedSinceMs }
        set { alerts.sessionOwnedSinceMs = newValue }
    }
    /// F3-07a fix round 4 (1, 2): a rest that came due while nothing could announce it (a session
    /// of an earlier process owned it, or the announcement made at once was refused with no
    /// session and the app not active). Announced at the first moment something can. Fix round 5
    /// (3): kept across processes (`RestAlerts.unownedRest`).
    private var unownedRest: RestKey? {
        get { alerts.unownedRest }
        set { alerts.unownedRest = newValue }
    }
    /// Fix round 4 (1), the coordinator's ruling: an unowned rest more than 2 minutes overdue
    /// counts as announced, silently.
    static let unownedRestLimitMs: Int64 = 120_000
    /// Tests: reads of the stored rest fail while true.
    var failRestReads = false
    private struct RestReadFailed: Error {}
    /// Fix round 4 (c): the model's scene phase and tick loop as last reported, and its last tick.
    public private(set) var tickState = RestTickState(scenePhase: "not reported", tickRunning: false, lastTickMs: nil)
    // F3-01b fix round. Keys bound to the rest in front (Skip, the effort chips, the Next card)
    // are drawn from these tokens, which are replaced whenever that rest closes, is skipped or is
    // replaced (`refreshRestKeys`); `restKeysFor` is the rest they were issued for.
    private var effortKeyToken = UUID()
    /// Fix round 2 (a): "+30 s" is drawn from this token, bound to the rest in front like Skip.
    /// The store's token for the extension stays `extendToken`.
    private var extendKeyToken = UUID()
    private var restKeysFor: RestKey?
    /// The Undo button's key token: replaced at every arming, so a replayed first tap never arms
    /// again. The void itself keeps `undoToken`.
    private var undoKeyToken = UUID()
    /// Until when the armed "Undo set 2" may act (item 4).
    private var undoArmedUntilMs: Int64?
    /// The Finish screen: the opener's token and the token of the screen on show. The store's
    /// retry token stays `finishToken`.
    private var finishOpenToken = UUID()
    private var finishConfirmToken = UUID()
    private var lastWorkoutToken = UUID()
    /// The exercise on screen. While logging it is never nil once a workout is read; on the
    /// summary it is nil until the person picks an exercise to add or log a forgotten set.
    private var selectedExerciseID: UUID?
    /// Set by a committed log: if the exercise on screen has no open slot left, the next read
    /// moves on to the next exercise that has one.
    private var advanceAfterLog = false
    /// The slot "Add set" or "Add warm-up" added last. While it is open and its exercise is on
    /// screen the entry shows it, so the next Log fills it; an entry left on another slot is kept
    /// as that slot's draft.
    private var addedSlotID: UUID?

    /// An entry left on a slot that is still open, kept for when the screen comes back to it: its
    /// values, its token, whether its log was sent, and its failure.
    private struct Draft {
        let current: CurrentSet
        let sent: Bool
        let failure: String?
    }

    private var drafts: [UUID: Draft] = [:]

    /// F3-01b: an extra set or warm-up chosen from Actions, not written until its Log.
    private struct PendingAdd {
        let exerciseID: UUID
        let kind: SlotKind
        let slotID: UUID
        let addToken: UUID
    }

    private var pendingAdd: PendingAdd?
    /// The token of the "Undo set 2" button while Undo is armed.
    private var undoConfirmToken = UUID()
    /// D6: the second tap of Undo acts for this long after the first.
    public static let undoArmMs: Int64 = 4_000
    /// The set the effort question is about, and the token its answer uses.
    private var effortTarget: UUID?
    private var effortToken = UUID()
    /// The rest whose end already brought the set entry to the front (D3).
    private var restEndSwitched: RestKey?
    /// The facts read with the workout: start and finish, corrected sets, the phone's copy.
    private var facts: WatchWorkoutFacts?
    /// F3-03: last time, per exercise of the workout on screen. Read once for its exercises, not at
    /// every log.
    private var lastTimes: [UUID: LastTime] = [:]
    private var lastTimesReadFor: Set<UUID> = []
    /// F3-03: the token of the next change. Kept for the same change after a failure.
    private var changeToken = UUID()
    private var changeSent: WorkoutChangeRequest?
    private var changeUndoToken = UUID()
    /// S9: a Log just committed, and its haptic has not played.
    private var justLogged = false

    /// `plan` is the synthetic plan seeded at Start (the newest stored plan is started).
    /// `alerts` decides the end-of-rest buzz and the notification; without it the in-app haptic
    /// is the buzz, with an in-memory record of skipped rests and no notifications.
    public init(store: AppDatabase, plan: SyntheticPlan = .benchPress, alerts: RestAlerts? = nil, nowMs: Int64) {
        self.store = store
        self.plan = plan
        self.alerts = alerts ?? RestAlerts.inert()
        returnsRead = store.commandGate.returnCount
        if plan != .benchPress {
            screen.title = "Today: \(plan.sessionName)"
        }
        screen.planName = plan.sessionName
        screen.planExerciseCount = plan.exercises.count
        reload(nowMs: nowMs)
        findUnownedRest(launchMs: nowMs)
    }

    // MARK: Reading the store

    /// Rebuilds the screen from the store: straight into the active workout if there is one, also
    /// after a relaunch. The entry keeps its values and token while it is for the same slot. On
    /// the summary it reads the finished workout again, so an edit after finishing shows at once.
    ///
    /// F3-08: the first read after sets came back from the phone goes to the exercise that the last of them leaves
    /// in front, as after a restart that lost nothing; an extra set already chosen stays. No haptic and no new rest.
    /// Until that read succeeds no command is accepted, and each one tried reads again (`launch`).
    public func reload(nowMs: Int64) {
        let returns = store.commandGate.returnCount
        guard returns != returnsRead else {
            _ = readStore(nowMs: nowMs)
            return
        }
        let selected = selectedExerciseID
        if screen.phase == .logging, pendingAdd == nil { selectedExerciseID = nil }
        guard readStore(nowMs: nowMs) else {
            // The screen still shows that exercise, and its buttons must reach `launch`.
            selectedExerciseID = selected
            return
        }
        returnsRead = returns
        // Only a rest that the return ended: any other keeps its notification as it is. The screen cannot tell: an
        // ordinary read may have seen the return before it was counted. If nothing was matched yet, the first
        // `reconcile` after the launch does it.
        let rest = storedRest()
        guard let followed = alerts.followed, followed != rest else { return }
        alerts.follow(rest: rest, nowMs: nowMs)
        screen.restAlertHint = alerts.hint
    }

    /// F3-08: nobody is left to complete a command that still runs. Returns from the phone go on.
    deinit {
        if inFlight != nil { store.commandGate.endCommand() }
    }

    /// False when the store could not be read.
    private func readStore(nowMs: Int64) -> Bool {
        screen.restAlertHint = alerts.hint
        screen.askEffort = (try? store.watchSettings().askEffort) ?? false
        if screen.phase == .summary {
            guard let workoutID = screen.workoutID else { return true }
            do {
                facts = try store.watchWorkoutFacts(workoutID: workoutID)
                applySummary(try store.workoutState(workoutID: workoutID))
                screen.problem = nil
                return true
            } catch {
                screen.problem = "Could not read the store: \(Self.describe(error))"
                return false
            }
        }
        do {
            guard let workoutID = try store.activeWorkoutID() else {
                showStart()
                if inFlight == nil { showPlan(try store.watchPlan()) }
                screen.lastWorkout = try store.lastFinishedWorkout()
                screen.lastWorkoutKey = screen.lastWorkout.map { last -> ShownKey in
                    ShownKey(target: last.workoutID, token: lastWorkoutToken)
                }
                return true
            }
            screen.phase = .logging
            facts = try store.watchWorkoutFacts(workoutID: workoutID)
            apply(try store.workoutState(workoutID: workoutID), nowMs: nowMs)
            screen.problem = nil
            return true
        } catch {
            screen.problem = "Could not read the store: \(Self.describe(error))"
            return false
        }
    }

    /// F3-02: Today from the received plan. Until one arrived the built-in workout stays.
    private func showPlan(_ read: WatchPlanRead?) {
        guard let read else { return }
        let choice = read.choices.first { item -> Bool in item.workoutID == pickedWorkoutID } ?? read.next
        if choice?.plannedSessionID != screen.planChoice?.plannedSessionID {
            // Another version or workout is another command: the token and a failed start go.
            startToken = UUID()
            if case .notSaved = screen.status { screen.status = .idle }
        }
        screen.planChoices = read.choices
        screen.planChoice = choice
        screen.planName = choice?.name ?? ""
        screen.planExerciseCount = choice?.exerciseCount ?? 0
    }

    /// F3-02: Today's list of workouts: `workoutID` is the one Start begins. Nothing is written.
    @discardableResult
    public func pickWorkout(_ workoutID: UUID, nowMs: Int64) -> Bool {
        guard inFlight == nil, screen.phase == .start,
              screen.planChoices?.contains(where: { item -> Bool in item.workoutID == workoutID }) == true
        else { return false }
        pickedWorkoutID = workoutID
        reload(nowMs: nowMs)
        return true
    }

    private func showStart() {
        screen.phase = .start
        screen.workoutID = nil
        screen.exercises = []
        screen.exerciseID = nil
        screen.current = nil
        screen.loggedSets = []
        screen.totalReps = 0
        screen.volumeGramReps = nil
        screen.isComplete = false
        screen.progression = []
        screen.rest = nil
        screen.showsRest = false
        screen.restSkipped = false
        screen.skipKey = nil
        screen.extendRestKey = nil
        screen.canUndo = false
        screen.undoKey = nil
        screen.finishKey = nil
        screen.addSetKey = nil
        screen.addWarmupKey = nil
        screen.sideStatus = .idle
        screen.editor = nil
        screen.summary = nil
        screen.savedSetNumber = nil
        screen.savedSetLabel = nil
        undoTarget = nil
        currentEntrySent = false
        restOnScreen = nil
        selectedExerciseID = nil
        advanceAfterLog = false
        addedSlotID = nil
        drafts = [:]
        pendingAdd = nil
        effortTarget = nil
        facts = nil
        screen.sessionName = nil
        screen.startedAtMs = nil
        screen.finishedAtMs = nil
        screen.pendingOperationCount = 0
        screen.blockedOperationCount = 0
        screen.openSlots = []
        screen.effortQuestion = nil
        screen.effortAnswer = nil
        screen.undoConfirmKey = nil
        screen.savedShortLabel = nil
        screen.savedExerciseID = nil
        screen.pendingAdd = nil
        screen.restEndedKey = nil
        screen.finishConfirmKey = nil
        screen.lastWorkout = nil
        screen.lastWorkoutKey = nil
        screen.swapMenu = nil
        screen.changeUndo = nil
        screen.changeFailed = false
        screen.timeLimitMinutes = nil
        undoArmedUntilMs = nil
        restKeysFor = nil
    }

    /// The slots of an exercise in the order the person works through them: warm-ups first, then
    /// working sets, each by ordinal (planned slots before added ones).
    static func orderedSlots(_ exercise: ExerciseState) -> [SlotState] {
        exercise.slots.filter { slot -> Bool in slot.kind == .warmup }
            + exercise.slots.filter { slot -> Bool in slot.kind == .working }
    }

    /// The slot the entry shows: the one added last while it is open, otherwise the first open one.
    static func slotForEntry(_ exercise: ExerciseState, added: UUID?) -> SlotState? {
        let open = orderedSlots(exercise).filter { slot -> Bool in slot.live == nil }
        return open.first { slot -> Bool in slot.occurrenceID == added } ?? open.first
    }

    private func apply(_ state: WorkoutState, nowMs: Int64) {
        screen.workoutID = state.workoutID
        screen.finishKey = screen.phase == .logging ? ShownKey(target: state.workoutID, token: finishOpenToken) : nil
        if screen.phase != .logging { screen.finishConfirmKey = nil }
        var rows: [LoggedSetRow] = []
        var openSlots = Set<UUID>()
        var openRows: [OpenSlotRow] = []
        var overviews: [ExerciseOverview] = []
        if let facts, facts.workoutID == state.workoutID {
            screen.sessionName = facts.sessionName
            screen.startedAtMs = facts.startedAtMs
            screen.finishedAtMs = facts.finishedAtMs
            screen.pendingOperationCount = facts.pendingOperationCount
            screen.blockedOperationCount = facts.blockedOperationCount
        }
        // The prefill of each exercise's next slot follows the set of that kind confirmed last.
        var lastConfirmedByExercise: [UUID: [SlotKind: SummarySet]] = [:]
        for (position, exercise) in state.exercises.enumerated() {
            let name = DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName)
            // The prefill follows the set confirmed last, by its first confirmation.
            var lastConfirmed: [SlotKind: (at: Int64, ordinal: Int64, set: SummarySet)] = [:]
            var open = 0
            var openWorking = 0
            var loggedWorking = 0
            for slot in Self.orderedSlots(exercise) {
                guard let live = slot.live else {
                    openSlots.insert(slot.occurrenceID)
                    openRows.append(OpenSlotRow(
                        occurrenceID: slot.occurrenceID, performedExerciseID: exercise.performedExerciseID,
                        kind: slot.kind, isExtra: slot.isExtra, setNumber: Int(slot.number)))
                    open += 1
                    if slot.kind == .working { openWorking += 1 }
                    continue
                }
                if slot.kind == .working { loggedWorking += 1 }
                var row = LoggedSetRow(
                    attemptID: live.attemptID, occurrenceID: slot.occurrenceID,
                    performedExerciseID: exercise.performedExerciseID, exerciseName: name, kind: slot.kind,
                    isExtra: slot.isExtra, setNumber: Int(slot.number), revision: live.revision,
                    weightGrams: live.weightGrams, reps: live.reps, rir: live.rir)
                row.isCorrected = facts?.correctedAttemptIDs.contains(live.attemptID) ?? false
                row.isOnPhone = facts?.attemptsOnPhone.contains(live.attemptID) ?? false
                rows.append(row)
                let at = slot.liveConfirmedAtMs ?? 0
                if let best = lastConfirmed[slot.kind] {
                    if (at, slot.ordinal) > (best.at, best.ordinal) { lastConfirmed[slot.kind] = (at, slot.ordinal, live) }
                } else {
                    lastConfirmed[slot.kind] = (at, slot.ordinal, live)
                }
            }
            lastConfirmedByExercise[exercise.performedExerciseID] = lastConfirmed.mapValues { best -> SummarySet in best.set }
            let summary = state.summary.exercises.first { item -> Bool in
                item.performedExerciseID == exercise.performedExerciseID
            }
            var overview = ExerciseOverview(
                performedExerciseID: exercise.performedExerciseID, name: name, position: position + 1,
                plannedSetCount: summary?.dueSetCount ?? 0,
                loggedPlannedSetCount: summary?.loggedPlannedSetCount ?? 0, openSlotCount: open)
            overview.openWorkingSlotCount = openWorking
            overview.loggedWorkingSetCount = loggedWorking
            overview.repTargetLow = exercise.repTargetLow
            overview.repTargetHigh = exercise.repTargetHigh
            overview.loadConvention = exercise.loadConvention
            overview.totalReps = summary?.totalReps ?? 0
            overview.volumeGramReps = summary?.volumeGramReps
            overview.progression = summary?.progression
            overview.weightStepGrams = Self.crownStep(exercise)
            overview.change = exercise.change
            overview.restSeconds = exercise.restSeconds
            overview.originalSetCount = summary?.plannedSetCount ?? 0
            overviews.append(overview)
        }
        screen.loggedSets = rows
        screen.exercises = overviews
        screen.openSlots = openRows
        readChangeUndo(state)
        if let added = addedSlotID, !openSlots.contains(added) { addedSlotID = nil }

        readLastTimes(state)
        selectExerciseForScreen(overviews)
        var target: CurrentSet?
        if let selected = selectedExerciseID,
           let exercise = state.exercises.first(where: { item -> Bool in item.performedExerciseID == selected }),
           let slot = Self.slotForEntry(exercise, added: addedSlotID)
        {
            // "Set 2 of 3" counts the planned slots of that kind; an added one is "Set 4 (extra)".
            let sameKind = exercise.slots.filter { other -> Bool in other.kind == slot.kind && !other.isExtra }
            target = Self.entry(
                exercise, occurrenceID: slot.occurrenceID, kind: slot.kind, isExtra: slot.isExtra,
                setNumber: Int(slot.number), setCount: sameKind.count,
                lastLogged: lastConfirmedByExercise[selected]?[slot.kind], token: screen.current?.key.token ?? UUID(),
                lastTime: lastTimes[selected])
            target?.standsInForName = screen.exerciseName(exercise.change.standsInFor)
        }
        // An extra set or warm-up chosen from Actions takes the entry while its exercise is on
        // screen; the planned slot's entry is kept as its draft.
        if let pending = pendingAdd {
            if pending.exerciseID == selectedExerciseID,
               let exercise = state.exercises.first(where: { item -> Bool in item.performedExerciseID == pending.exerciseID })
            {
                let planned = exercise.slots.filter { other -> Bool in other.kind == pending.kind && !other.isExtra }
                // As the store will number it: a slot closed by a change counts too.
                let count = exercise.storedSlotCounts[pending.kind] ?? 0
                var added = Self.entry(
                    exercise, occurrenceID: pending.slotID, kind: pending.kind, isExtra: true,
                    setNumber: count + 1, setCount: planned.count,
                    lastLogged: lastConfirmedByExercise[pending.exerciseID]?[pending.kind],
                    token: screen.current?.key.token ?? UUID(), lastTime: lastTimes[pending.exerciseID])
                added.isPendingAdd = true
                target = added
            } else {
                pendingAdd = nil
            }
        }
        screen.pendingAdd = pendingAdd.map { pending -> PendingAddInfo in
            PendingAddInfo(kind: pending.kind, cancelKey: ShownKey(target: pending.slotID, token: pending.addToken))
        }
        screen.exerciseID = selectedExerciseID
        screen.addSetKey = selectedExerciseID.map { id -> ShownKey in ShownKey(target: id, token: addSetToken) }
        screen.addWarmupKey = selectedExerciseID.map { id -> ShownKey in ShownKey(target: id, token: addWarmupToken) }

        if let target {
            if screen.current?.occurrenceID != target.occurrenceID {
                // The screen moves to another slot. An entry left on a slot that is still open (a
                // void of an earlier set reopened that one, or the person moved to another
                // exercise) is kept as a draft, with its token and its failure, and comes back when
                // the screen returns to its slot.
                if let shown = screen.current, openSlots.contains(shown.occurrenceID) {
                    drafts[shown.occurrenceID] = Draft(current: shown, sent: currentEntrySent, failure: mainEntryFailure)
                }
                if case .notSaved = screen.status { screen.status = .idle }
                if let draft = drafts.removeValue(forKey: target.occurrenceID) {
                    var restored = draft.current
                    restored.failure = draft.failure
                    screen.current = restored
                    currentEntrySent = draft.sent
                    // The slot's own failure comes back with its entry, whatever the last command
                    // left on screen: its Log is still not saved. A command that just saved
                    // something else (an extra set, say) keeps its "Saved" and its Undo on its
                    // rest screen (F3-01a carry-over); the failure shows where this entry shows.
                    if let failure = draft.failure, screen.status != .saved { screen.status = .notSaved(failure) }
                } else {
                    // A slot without a draft: a new entry with a new token.
                    var next = target
                    next.key = ShownKey(target: target.occurrenceID, token: UUID())
                    screen.current = next
                    currentEntrySent = false
                }
            }
            if var shown = screen.current {
                // F3-08: an extra set that came back took the number of one chosen here and not logged yet.
                if shown.setNumber != target.setNumber {
                    shown.setNumber = target.setNumber
                    screen.current = shown
                }
                // Values the person changed, and an entry whose log was sent, stay exactly as they
                // are, with their token. An untouched prefill follows the store, so a correction or
                // a void of the set it came from shows at once; the old drawing showed other
                // values, so its key is retired.
                if !currentEntrySent, shown.entry.isSuggestion,
                   shown.entry.values != target.entry.values || shown.entry.source != target.entry.source
                    || shown.entry.weightMissing != target.entry.weightMissing
                {
                    var refreshed = target.entry
                    refreshed.focus = shown.entry.focus
                    shown.entry = refreshed
                    shown.copiedFrom = target.copiedFrom
                    shown.maybeStepGrams = target.maybeStepGrams
                    shown.key = ShownKey(target: shown.occurrenceID, token: UUID())
                    screen.current = shown
                }
            }
        } else {
            // No open slot on screen. An entry left on a slot that is still open elsewhere (the
            // person moved to a fully logged exercise) is kept as a draft, with its failure.
            if let shown = screen.current, openSlots.contains(shown.occurrenceID), drafts[shown.occurrenceID] == nil {
                drafts[shown.occurrenceID] = Draft(current: shown, sent: currentEntrySent, failure: mainEntryFailure)
                if case .notSaved = screen.status { screen.status = .idle }
            }
            screen.current = nil
        }
        drafts = drafts.filter { entry -> Bool in openSlots.contains(entry.key) }

        screen.totalReps = state.summary.totalReps
        screen.volumeGramReps = state.summary.volumeGramReps
        screen.isComplete = state.summary.isComplete
        screen.progression = state.summary.exercises.map { exercise -> String in exercise.progression }

        if let rest = Self.restState(state) {
            let skipped = alerts.isSkipped(rest.key)
            if rest.key != restOnScreen {
                // A new rest, or the first read after a launch: in front only while it is still
                // running and was not skipped, so a relaunch never brings back an old rest.
                // Fix round 3 (e): "+30 s" that commits a future deadline is a new rest too, and
                // shows W3 again even if the end of the old deadline had closed it.
                restOnScreen = rest.key
                extendToken = UUID()
                screen.showsRest = rest.deadlineMs > nowMs && !skipped
            } else if skipped {
                screen.showsRest = false
            }
            screen.rest = rest
            screen.restSkipped = skipped
            decideRestBuzz(nowMs: nowMs)
            switchAtRestEnd(nowMs: nowMs, route: .read)
        } else {
            restOnScreen = nil
            screen.rest = nil
            screen.showsRest = false
            screen.restSkipped = false
        }

        if let undo = undoTarget,
           !rows.contains(where: { row -> Bool in row.attemptID == undo.attemptID && row.revision == undo.revision })
        {
            undoTarget = nil
        }
        var undoOffered = screen.status == .saved
        if case .notSaved = screen.status, lastMainWasUndo { undoOffered = true }
        screen.canUndo = undoTarget != nil && undoOffered
        screen.undoKey = screen.canUndo ? undoTarget.map { undo -> ShownKey in ShownKey(target: undo.attemptID, token: undoKeyToken) } : nil
        if screen.undoConfirmKey?.target != screen.undoKey?.target { disarmUndo() }

        if let target = effortTarget, !rows.contains(where: { row -> Bool in row.attemptID == target }) {
            effortTarget = nil
        }
        refreshRestKeys()
    }

    /// F3-01b fix round, item 5: Skip, "+30 s" and the effort chips act only on the rest in front.
    /// When that rest closes (its end, Skip, an added set), is replaced by another, or comes to the
    /// front, their tokens are replaced, so a key drawn for it no longer acts; an armed Undo is
    /// disarmed with it (item 4). The Next card is a preview with no key (fix round 3, c).
    private func refreshRestKeys() {
        let visible: RestKey? = screen.phase == .logging && screen.showsRest ? screen.rest?.key : nil
        if visible != restKeysFor {
            skipToken = UUID()
            effortKeyToken = UUID()
            extendKeyToken = UUID()
            restKeysFor = visible
            disarmUndo()
        }
        guard visible != nil, let rest = screen.rest else {
            screen.skipKey = nil
            screen.extendRestKey = nil
            screen.effortQuestion = nil
            return
        }
        // Not while "+30 s" runs: a skip would name the deadline the extension replaces.
        screen.skipKey = extendInFlight ? nil : ShownKey(target: rest.attemptID, token: skipToken)
        // Fix round 2 (a): "+30 s" only while its rest is in front (W3 on show).
        screen.extendRestKey = ShownKey(target: rest.attemptID, token: extendKeyToken)
        // D4: the effort question for the set just saved, while its rest is in front, the setting
        // is on and it has not been answered. It never stands in the way of a Log.
        if screen.askEffort, let target = effortTarget, rest.attemptID == target, screen.effortAnswer == nil {
            screen.effortQuestion = ShownKey(target: target, token: effortKeyToken)
        } else {
            screen.effortQuestion = nil
        }
    }

    /// F3-03: a read that fails is tried again with the next one; the entry then has no suggestion.
    private func readLastTimes(_ state: WorkoutState) {
        let exercises = Set(state.exercises.map { item -> UUID in item.performedExerciseID })
        guard exercises != lastTimesReadFor, let read = try? store.lastTimes(workoutID: state.workoutID) else { return }
        lastTimes = read
        lastTimesReadFor = exercises
    }

    /// F3-03: the last change while it can be undone, and a menu left open on an exercise that has
    /// nothing left to swap closes. S9: after a Log there is nothing to undo, so nothing is read
    /// between its commit and its haptic.
    private func readChangeUndo(_ state: WorkoutState) {
        var last: UndoableChange?
        if state.status == .active, state.mayUndoChange, !justLogged {
            last = try? store.undoableChange(workoutID: state.workoutID)
        }
        screen.timeLimitMinutes = state.timeLimitMinutes
        if last?.number != screen.changeUndo?.number { changeUndoToken = UUID() }
        screen.changeUndo = last.map { change -> ChangeUndo in
            ChangeUndo(change, key: ShownKey(target: state.workoutID, token: changeUndoToken))
        }
        if let open = screen.swapMenu, state.status != .active || !screen.exercises.contains(where: { item -> Bool in
            item.performedExerciseID == open.exerciseID && item.openSlotCount > 0
        }) { screen.swapMenu = nil }
    }

    private func disarmUndo() {
        screen.undoConfirmKey = nil
        undoArmedUntilMs = nil
    }

    /// The entry for a slot of `exercise`: its prefill, its rep range and how its weight counts.
    /// `token` is the entry on screen's (A2): only a committed save that moves the screen to
    /// another slot gives the entry a new one, in `apply`.
    static func entry(
        _ exercise: ExerciseState, occurrenceID: UUID, kind: SlotKind, isExtra: Bool, setNumber: Int, setCount: Int,
        lastLogged: SummarySet?, token: UUID, lastTime: LastTime? = nil
    ) -> CurrentSet {
        var entry = CurrentSet(
            occurrenceID: occurrenceID, performedExerciseID: exercise.performedExerciseID,
            exerciseName: DisplayText.exerciseName(exercise.exerciseKey, planned: exercise.exerciseName), kind: kind, isExtra: isExtra,
            setNumber: setNumber, setCount: setCount, perDumbbell: exercise.loadConvention == .perDumbbell,
            entry: lastTimePrefill(exercise, kind: kind, number: setNumber, lastLogged: lastLogged, lastTime: lastTime)
                ?? prefill(exercise, kind: kind, lastLogged: lastLogged),
            key: ShownKey(target: occurrenceID, token: token))
        entry.loadConvention = exercise.loadConvention
        entry.repTargetLow = exercise.repTargetLow
        entry.repTargetHigh = exercise.repTargetHigh
        entry.copiedFrom = lastLogged.map { set -> String in
            kind == .warmup ? "warm-up \(set.number)" : "set \(set.number)"
        }
        entry.maybeStepGrams = maybeStep(exercise, kind: kind, lastLogged: lastLogged, lastTime: lastTime)
        return entry
    }

    /// D3: when the rest in front ends, the set entry comes to the front, once for that rest.
    /// `route` says what noticed the end (fix round 3, b): the model's tick, the rest view's own
    /// countdown reaching 0, or a read of the store. Fix round 5 (a): a UI step only, which acts
    /// only while W3 is showing; the buzz is decided apart from it (`decideRestBuzz`).
    private func switchAtRestEnd(nowMs: Int64, route: RestSwitch.Route) {
        guard screen.phase == .logging, screen.showsRest, let rest = screen.rest, rest.deadlineMs <= nowMs,
              restEndSwitched != rest.key
        else { return }
        restEndSwitched = rest.key
        screen.restEndedKey = rest.key
        screen.showsRest = false
        screen.restSwitch = RestSwitch(route: route, atMs: nowMs, state: tickState)
        refreshRestKeys()
    }

    /// Fix round 5 (a): the app's buzz follows the active workout's stored rest, not the screen
    /// (W3 may be hidden by an added set's entry or another exercise). It buzzes rest K once, when
    /// the app is active, K's deadline has come, K was neither claimed nor skipped, and the app
    /// has been active since before K's deadline or since it first saw K. It then removes the
    /// system's pending and delivered request at once. Coming to the front after the deadline of
    /// a rest seen before going away never buzzes in the app: the notification was the buzz.
    /// True when this call decided the in-app buzz.
    @discardableResult
    private func decideRestBuzz(nowMs: Int64) -> Bool {
        guard screen.phase == .logging, let rest = screen.rest?.key else { return false }
        if restSeen != rest {
            restSeen = rest
            restSeenActiveAtMs = activeSinceMs == nil ? nil : nowMs
        }
        guard rest.deadlineMs <= nowMs, !alerts.hasBuzzed(rest), !alerts.isSkipped(rest) else { return false }
        let seenInFront = restSeenActiveAtMs.map { seenAt -> Bool in (activeSinceMs ?? .max) <= seenAt } ?? false
        guard let since = activeSinceMs, since < rest.deadlineMs || seenInFront else {
            if screen.restBuzz?.rest != rest {
                screen.restBuzz = RestBuzzDecision(rest: rest, source: .notInFront, atMs: nowMs, state: tickState)
            }
            return false
        }
        // Fix round 5b (3): the stored rest is read again right before the claim, so a rest an
        // Undo or "+30 s" replaced in the store (not yet on screen) never buzzes.
        guard isLive(rest), alerts.claimBuzz(rest) else { return false }
        alerts.withdraw()
        screen.restAlertHint = alerts.hint
        screen.restBuzz = RestBuzzDecision(rest: rest, source: .app, atMs: nowMs, state: tickState)
        appBuzzDue = true
        return true
    }

    /// The in-app buzz decided since the last call, once: the app plays `.notification` when true.
    public func takeAppBuzz() -> Bool {
        defer { appBuzzDue = false }
        return appBuzzDue
    }

    /// Fix round 4 (a): watchOS hands a rest notification to the app while it is frontmost, wrist
    /// up, or wrist down with the scene inactive. Fix round 5 (b): presented with sound, a banner
    /// and a list entry only for the live rest (the stored rest of the active workout, read now:
    /// same attempt and deadline) when it was neither claimed nor skipped; with nothing for an
    /// undone or extended rest, another workout's, or one already announced.
    ///
    /// F3-07a fix round 2: the announcement handed over when a workout session stopped after the
    /// rest's end presents once (N1). While a session runs, a rest notification still in delivery
    /// presents nothing and claims nothing: the app's claim and buzz decide (N2).
    public func presentation(forSystemAlert rest: RestKey?, nowMs: Int64) -> Set<ForegroundPresentation> {
        if let rest, isLive(rest), alerts.takeAnnouncedNow(rest) {
            return RestAlerts.systemPresentation
        }
        guard !workoutSessionRunning else { return [] }
        guard let rest, isLive(rest), alerts.claimBuzz(rest) else { return [] }
        screen.restBuzz = RestBuzzDecision(rest: rest, source: .system, atMs: nowMs, state: tickState)
        return RestAlerts.systemPresentation
    }

    /// Fix round 4 (c): the model's scene phase, as it heard it, for Diagnostics.
    public func noteScene(_ phase: String) {
        tickState.scenePhase = phase
    }

    /// Fix round 4 (c): the model's tick loop started or stopped (only the current loop reports).
    public func noteTickLoop(running: Bool) {
        tickState.tickRunning = running
    }

    /// Keeps the exercise on screen, or picks one. While logging: the first exercise with an open
    /// slot when none is chosen yet, and after a committed log that left the exercise on screen
    /// without an open slot, the next exercise (in order, then from the start) that has one. On
    /// the summary nothing is picked for the person.
    private func selectExerciseForScreen(_ overviews: [ExerciseOverview]) {
        if let selected = selectedExerciseID,
           !overviews.contains(where: { item -> Bool in item.performedExerciseID == selected })
        {
            selectedExerciseID = nil
        }
        let advance = advanceAfterLog
        advanceAfterLog = false
        guard screen.phase == .logging else { return }
        guard let selected = selectedExerciseID,
              let index = overviews.firstIndex(where: { item -> Bool in item.performedExerciseID == selected })
        else {
            // F3-03: after a restart, the exercise the last commit left on screen.
            if let workoutID = screen.workoutID, let last = try? store.currentExerciseID(workoutID: workoutID),
               overviews.contains(where: { item -> Bool in item.performedExerciseID == last })
            {
                selectedExerciseID = last
                return
            }
            selectedExerciseID = (overviews.first { item -> Bool in item.openSlotCount > 0 } ?? overviews.first)?
                .performedExerciseID
            return
        }
        guard advance, overviews[index].openSlotCount == 0 else { return }
        let after = overviews[(index + 1)...] + overviews[..<index]
        if let next = after.first(where: { item -> Bool in item.openSlotCount > 0 }) {
            selectedExerciseID = next.performedExerciseID
        }
    }

    /// The finished workout, read again: its sets, totals and summary; no rest, no Finish.
    private func applySummary(_ state: WorkoutState) {
        apply(state, nowMs: 0)
        screen.summary = state.summary
        screen.rest = nil
        screen.showsRest = false
        screen.skipKey = nil
        screen.extendRestKey = nil
        screen.finishKey = nil
        restOnScreen = nil
    }

    /// The stored rest with the set it follows. Nil when there is none, or when that slot has no
    /// live set (the store clears the rest with a void of its set, so this does not happen). Its
    /// length counts a "+30 s".
    static func restState(_ state: WorkoutState) -> RestState? {
        guard let timer = state.restTimer else { return nil }
        for exercise in state.exercises {
            guard let slot = exercise.slots.first(where: { slot -> Bool in slot.occurrenceID == timer.occurrenceID })
            else { continue }
            guard let live = slot.live else { return nil }
            // The whole rest from the set's confirmation to its stored end: a warm-up's rest, and
            // every "+30 s", included.
            var seconds = exercise.restSeconds
            if let confirmedAt = slot.liveConfirmedAtMs, timer.deadlineMs > confirmedAt {
                seconds = (timer.deadlineMs - confirmedAt + 999) / 1000
            }
            return RestState(
                occurrenceID: timer.occurrenceID, attemptID: live.attemptID, deadlineMs: timer.deadlineMs,
                restSeconds: seconds)
        }
        return nil
    }

    /// The first slot of a kind from the plan's suggestion for that kind, later ones from the set
    /// of that kind confirmed last. A warm-up never prefills a working set.
    static func prefill(_ exercise: ExerciseState, kind: SlotKind, lastLogged: SummarySet?) -> SetEntry {
        if let lastLogged {
            return SetEntry(
                weightGrams: lastLogged.weightGrams, reps: lastLogged.reps, source: .lastLoggedSet,
                weightStepGrams: crownStep(exercise), allowsNoLoad: exercise.loadConvention == .bodyweightPlus)
        }
        if kind == .warmup, let weight = exercise.warmupSuggestedWeightGrams ?? exercise.suggestedWeightGrams.map({ $0 / 2 }) {
            return SetEntry(
                weightGrams: weight,
                reps: exercise.warmupSuggestedReps ?? exercise.suggestedReps ?? exercise.repTargetLow ?? 8,
                source: .planSuggestion, weightStepGrams: crownStep(exercise))
        }
        let reps = exercise.suggestedReps ?? exercise.repTargetLow ?? 8
        // No history and no suggestion: no weight is shown, never a sample (rule R7).
        guard let weight = exercise.suggestedWeightGrams else {
            if let step = exercise.loadStepGrams {
                return .withoutWeight(
                    reps: reps, source: .planSuggestion, weightStepGrams: step,
                    allowsNoLoad: exercise.loadConvention == .bodyweightPlus)
            }
            return .withoutWeight(reps: reps, source: .planSuggestion)
        }
        return SetEntry(weightGrams: weight, reps: reps, source: .planSuggestion, weightStepGrams: crownStep(exercise))
    }

    /// F3-02: the exercise's own step, or half a kilogram for a plan without one.
    static func crownStep(_ exercise: ExerciseState) -> Int64 {
        exercise.loadStepGrams ?? EntryLimits.weightStepGrams
    }

    // MARK: Moving between exercises

    /// Shows `exerciseID`: its logged sets stay as they are and its first open slot (or its draft)
    /// comes up. Nothing is written. Also on the summary, to add or log a forgotten set.
    /// `shownExerciseID` is the exercise on screen when the control was drawn (nil on the
    /// summary's list); if another is on screen now, the tap does nothing and this returns false.
    @discardableResult
    public func selectExercise(_ exerciseID: UUID, from shownExerciseID: UUID?, nowMs: Int64) -> Bool {
        guard inFlight == nil, screen.phase != .start, shownExerciseID == screen.exerciseID,
              screen.exercises.contains(where: { item -> Bool in item.performedExerciseID == exerciseID })
        else { return false }
        if pendingAdd?.exerciseID != exerciseID { pendingAdd = nil }
        selectedExerciseID = exerciseID
        screen.showsRest = false
        reload(nowMs: nowMs)
        return true
    }

    /// On the summary: back from an exercise to the list of the finished workout. Nothing is
    /// written; an entry left on an open slot is kept as a draft. `shownExerciseID` is the exercise
    /// on screen when the button was drawn; if another is on screen now (or none), the tap does
    /// nothing and this returns false, like Next and Previous.
    @discardableResult
    public func closeExercise(from shownExerciseID: UUID?, nowMs: Int64) -> Bool {
        guard inFlight == nil, screen.phase == .summary, shownExerciseID != nil, shownExerciseID == screen.exerciseID
        else { return false }
        selectedExerciseID = nil
        reload(nowMs: nowMs)
        return true
    }

    /// The exercise after the one the control was drawn on (`selectExercise` refuses the tap if
    /// that is no longer on screen).
    @discardableResult
    public func nextExercise(from shownExerciseID: UUID?, nowMs: Int64) -> Bool {
        guard let position = screen.exercise?.position, position < screen.exercises.count else { return false }
        return selectExercise(screen.exercises[position].performedExerciseID, from: shownExerciseID, nowMs: nowMs)
    }

    /// The exercise before the one the control was drawn on, refused in the same way.
    @discardableResult
    public func previousExercise(from shownExerciseID: UUID?, nowMs: Int64) -> Bool {
        guard let position = screen.exercise?.position, position > 1 else { return false }
        return selectExercise(screen.exercises[position - 2].performedExerciseID, from: shownExerciseID, nowMs: nowMs)
    }

    // MARK: Commands

    public func beginStart() -> WatchCommand? {
        guard inFlight == nil, screen.phase == .start else { return nil }
        if screen.planChoices != nil {
            guard let choice = screen.planChoice else { return nil }
            return launch(WatchCommand(
                action: .startPlanned(token: startToken, plannedSessionID: choice.plannedSessionID), origin: .main))
        }
        return launch(WatchCommand(
            action: .start(seedToken: Self.seedToken(for: plan), token: startToken, plan: plan), origin: .main))
    }

    /// Logs the entry the Log button showed, with the token the screen holds for it. On the
    /// summary this logs a forgotten set; no rest starts.
    public func beginLog(_ shown: ShownKey?) -> WatchCommand? {
        guard inFlight == nil, screen.phase != .start, let current = screen.current else { return nil }
        // A tap drawn for another slot, or for this slot before its values changed, does nothing.
        guard shown == current.key else { return nil }
        // No weight yet: Log waits until one is set.
        guard !current.entry.weightMissing else { return nil }
        var action = WatchCommand.Action.log(
            token: current.key.token, occurrenceID: current.occurrenceID, values: current.entry.values)
        if current.isPendingAdd, let pending = pendingAdd, pending.slotID == current.occurrenceID {
            action = .addAndLog(
                addToken: pending.addToken, logToken: current.key.token, exerciseID: pending.exerciseID,
                kind: pending.kind, values: current.entry.values)
        }
        guard let command = launch(WatchCommand(action: action, origin: .main)) else { return nil }
        currentEntrySent = true
        screen.current?.failure = nil
        return command
    }

    /// The first tap of Undo (D6): arms it. The "Undo set 2" button then carries
    /// `screen.undoConfirmKey`; only that second tap voids the set. False, and nothing changes, for
    /// a tap drawn for another set or while a command runs.
    ///
    /// F3-01b fix round, item 4: the arming lasts `undoArmMs` from `nowMs` and is kept here, not
    /// in the view. The Undo button's key is replaced at every arming, so a replayed first tap
    /// never arms again; the rest screen closing disarms it.
    @discardableResult
    public func armUndo(_ shown: ShownKey?, nowMs: Int64) -> Bool {
        guard inFlight == nil, screen.canUndo, let shown, shown == screen.undoKey else { return false }
        undoKeyToken = UUID()
        screen.undoKey = ShownKey(target: shown.target, token: undoKeyToken)
        undoConfirmToken = UUID()
        screen.undoConfirmKey = ShownKey(target: shown.target, token: undoConfirmToken)
        undoArmedUntilMs = nowMs + Self.undoArmMs
        return true
    }

    /// "Keep", or the few seconds after the first tap ran out: Undo is no longer armed. Only for
    /// the arming the button was drawn for.
    public func keepSet(_ shown: ShownKey?) {
        guard let shown, shown == screen.undoConfirmKey else { return }
        disarmUndo()
    }

    /// The second tap of Undo: voids the set just logged. Refused unless Undo was armed for that
    /// set, `shown` is the "Undo set 2" button's key and the arming has not run out at `nowMs`
    /// (then it is disarmed).
    public func beginUndo(_ shown: ShownKey?, nowMs: Int64) -> WatchCommand? {
        guard inFlight == nil, screen.canUndo, let undo = undoTarget, let confirm = screen.undoConfirmKey else { return nil }
        guard shown == confirm, confirm.target == undo.attemptID else { return nil }
        guard let until = undoArmedUntilMs, nowMs < until else {
            disarmUndo()
            return nil
        }
        let action = WatchCommand.Action.remove(
            token: undoToken, attemptID: undo.attemptID, expectedRevision: undo.revision)
        guard let command = launch(WatchCommand(action: action, origin: .main)) else { return nil }
        disarmUndo()
        return command
    }

    /// The effort answer (D4) for the set the question names: 0, 1, 2, or 3 for "3+". Writes the
    /// set's RIR through the correction path, keeping its weight and reps. Refused for a stale
    /// question, an answer out of range, or while a command runs.
    public func beginEffort(_ answer: Int64, _ shown: ShownKey?) -> WatchCommand? {
        guard inFlight == nil, (0...3).contains(answer), let question = screen.effortQuestion, shown == question,
              let row = screen.loggedSets.first(where: { row -> Bool in row.attemptID == question.target })
        else { return nil }
        return launch(WatchCommand(
            action: .effort(
                token: effortToken, attemptID: row.attemptID, expectedRevision: row.revision,
                values: SetValues(weightGrams: row.weightGrams, reps: row.reps, rir: answer)),
            origin: .side))
    }

    /// "Add set" or "Warm-up" from Actions (or an exercise): the set entry shows an extra set or
    /// warm-up of the exercise on screen. Nothing is written until it is logged. `shown` is the
    /// cell's key (`addSetKey` or `addWarmupKey`); a repeated tap is refused.
    @discardableResult
    public func addPendingSet(_ shown: ShownKey?, kind: SlotKind, nowMs: Int64) -> Bool {
        guard inFlight == nil, screen.phase != .start, let exerciseID = selectedExerciseID else { return false }
        let token = kind == .warmup ? addWarmupToken : addSetToken
        guard let shown, shown == ShownKey(target: exerciseID, token: token) else { return false }
        if kind == .warmup { addWarmupToken = UUID() } else { addSetToken = UUID() }
        pendingAdd = PendingAdd(exerciseID: exerciseID, kind: kind, slotID: UUID(), addToken: UUID())
        screen.showsRest = false
        reload(nowMs: nowMs)
        return true
    }

    /// Leaves an extra set or warm-up that was not logged: nothing was written, nothing is.
    @discardableResult
    public func cancelPendingSet(_ shown: ShownKey?, nowMs: Int64) -> Bool {
        guard inFlight == nil, let shown, let pending = pendingAdd,
              shown == ShownKey(target: pending.slotID, token: pending.addToken)
        else { return false }
        pendingAdd = nil
        reload(nowMs: nowMs)
        return true
    }

    /// F3-01b fix round, item 3: the Finish button (Actions, All planned sets logged) presents the
    /// Finish screen with a key of its own, new each time. Nothing is written. The Next card is
    /// not a button (fix round 3, c).
    @discardableResult
    public func openFinish(_ shown: ShownKey?) -> Bool {
        guard inFlight == nil, screen.phase == .logging, let workoutID = screen.workoutID, let shown else { return false }
        // Fix round 2 (b): a second tap never replaces the Finish screen already on show.
        guard screen.finishConfirmKey == nil else { return false }
        guard shown == screen.finishKey else { return false }
        finishOpenToken = UUID()
        screen.finishKey = ShownKey(target: workoutID, token: finishOpenToken)
        finishConfirmToken = UUID()
        screen.finishConfirmKey = ShownKey(target: workoutID, token: finishConfirmToken)
        return true
    }

    /// Keep going, or Back: the Finish screen on show closes and its key no longer acts. Not while
    /// its finish saves.
    @discardableResult
    public func closeFinish(_ shown: ShownKey?) -> Bool {
        guard inFlight == nil, let shown, shown == screen.finishConfirmKey else { return false }
        screen.finishConfirmKey = nil
        return true
    }

    /// "Finish workout" on the Finish screen on show. The store's token (`finishToken`) is kept
    /// across presentations until a finish commits, so a retry never finishes twice.
    public func beginFinish(_ shown: ShownKey?) -> WatchCommand? {
        guard inFlight == nil, screen.phase == .logging, let workoutID = screen.workoutID else { return nil }
        guard let shown, shown == screen.finishConfirmKey else { return nil }
        return launch(WatchCommand(action: .finish(token: finishToken, workoutID: workoutID), origin: .main))
    }

    /// F3-01b fix round, item 10: W1's "Last workout" row opens that workout's stored summary, from
    /// which a set can be corrected or added. Nothing is written.
    @discardableResult
    public func openLastWorkout(_ shown: ShownKey?) -> Bool {
        guard inFlight == nil, screen.phase == .start, let shown, shown == screen.lastWorkoutKey else { return false }
        lastWorkoutToken = UUID()
        showSummary(shown.target)
        return screen.phase == .summary
    }

    public func beginCorrect(_ shown: ShownKey?) -> WatchCommand? {
        guard inFlight == nil, let editor = screen.editor else { return nil }
        guard shown == editor.key else { return nil }
        return launch(WatchCommand(
            action: .correct(
                token: editor.key.token, attemptID: editor.attemptID, expectedRevision: editor.revision,
                values: editor.values),
            origin: .editor))
    }

    public func beginRemove(_ shown: ShownKey?) -> WatchCommand? {
        guard inFlight == nil, let editor = screen.editor, shown == editor.key else { return nil }
        return launch(WatchCommand(
            action: .remove(token: editor.removeToken, attemptID: editor.attemptID, expectedRevision: editor.revision),
            origin: .editor))
    }

    /// "Add set" (`.working`) or "Add warm-up" (`.warmup`) on the exercise on screen: a new slot
    /// after every existing one, also on a finished workout. Nothing is logged until the person
    /// logs that slot.
    public func beginAddSet(_ shown: ShownKey?, kind: SlotKind = .working) -> WatchCommand? {
        guard inFlight == nil, screen.phase != .start, let exerciseID = selectedExerciseID else { return nil }
        let token = kind == .warmup ? addWarmupToken : addSetToken
        guard let shown, shown == ShownKey(target: exerciseID, token: token) else { return nil }
        return launch(WatchCommand(action: .addSet(token: token, exerciseID: exerciseID, kind: kind), origin: .side))
    }

    /// "+30 s" for the rest the button showed: refused when that rest is no longer the stored one
    /// or was skipped. The store moves the deadline once per token.
    public func beginExtendRest(_ shown: ShownKey?) -> WatchCommand? {
        guard inFlight == nil, screen.phase == .logging, let workoutID = screen.workoutID, let rest = screen.rest,
              !screen.restSkipped, shown != nil, shown == screen.extendRestKey
        else { return nil }
        return launch(WatchCommand(
            action: .extendRest(token: extendToken, workoutID: workoutID, attemptID: rest.attemptID, deadlineMs: rest.deadlineMs),
            origin: .side))
    }

    /// F3-07b: the phone asks to start a workout. Nil, with nothing on screen changed, when it may
    /// not start: the request is old or was answered before, a workout is open, or the screen is in
    /// the middle of something (a save, an open editor, an entry that did not save). The refusal is
    /// recorded, so the same request never starts one later. A version the watch's plan does not
    /// hold does not start either, but may once the plan arrives. Otherwise the command runs like a
    /// tap on Start. A second copy of the request being answered now is ignored and records nothing.
    public func beginRequestedStart(_ request: StartRequest, nowMs: Int64) -> WatchCommand? {
        if case .startRequested(let running)? = inFlight?.action, running.requestID == request.requestID { return nil }
        let busy = inFlight != nil || screen.phase == .logging || screen.editor != nil || pendingAdd != nil
            || mainEntryFailed
        do {
            guard try store.declineStartRequest(request, busy: busy, nowMs: nowMs) == nil else { return nil }
        } catch {
            return nil
        }
        return launch(WatchCommand(action: .startRequested(request), origin: .main))
    }

    // MARK: F3-03. Swap, skip, do later, do now and their undo

    /// Opens "Swap or skip" for an exercise with sets left. Nothing is written.
    @discardableResult
    public func openSwap(_ exerciseID: UUID) -> Bool {
        guard inFlight == nil, let workoutID = screen.workoutID, screen.canSwapOrSkip(exerciseID),
              let name = screen.exerciseName(exerciseID)
        else { return false }
        do {
            // Only planned sets can be handed over: with none left there is nothing to swap.
            let hasPlannedSet = screen.openSlots.contains { slot -> Bool in
                slot.performedExerciseID == exerciseID && slot.kind == .working && !slot.isExtra
            }
            let choices = try hasPlannedSet ? store.swapChoices(workoutID: workoutID, exerciseID: exerciseID) : []
            screen.changeFailed = false
            screen.swapMenu = SwapMenu(
                exerciseID: exerciseID, exerciseName: name, key: ShownKey(target: exerciseID, token: UUID()),
                emptyText: hasPlannedSet ? SwapMenu.noAlternatives : SwapMenu.noPlannedSet,
                rows: choices.map { choice -> SwapMenuRow in SwapMenuRow(choice) }, choices: choices)
            return true
        } catch {
            screen.problem = "Could not read the store: \(Self.describe(error))"
            return false
        }
    }

    public func closeSwap(_ shown: ShownKey?) {
        guard inFlight == nil, shown != nil, shown == screen.swapMenu?.key else { return }
        screen.swapMenu = nil
        if screen.changeFailed { screen.sideStatus = .idle }
        screen.changeFailed = false
    }

    /// Does the listed exercise instead, for the sets that are left.
    public func beginSwap(_ optionID: String, _ shown: ShownKey?) -> WatchCommand? {
        guard let menu = screen.swapMenu, shown == menu.key,
              let choice = menu.choices.first(where: { item -> Bool in item.option.id == optionID })
        else { return nil }
        return beginChange(.swap(exerciseID: menu.exerciseID, option: choice.option))
    }

    public func beginSkip(_ shown: ShownKey?) -> WatchCommand? {
        guard let menu = screen.swapMenu, shown == menu.key else { return nil }
        return beginChange(.skip(exerciseID: menu.exerciseID))
    }

    public func beginLater(_ shown: ShownKey?) -> WatchCommand? {
        guard let menu = screen.swapMenu, shown == menu.key else { return nil }
        return beginChange(.later(exerciseID: menu.exerciseID))
    }

    /// `shownExerciseID` is the exercise on screen when the button was drawn.
    public func beginDoNow(_ exerciseID: UUID, from shownExerciseID: UUID?) -> WatchCommand? {
        guard shownExerciseID == screen.exerciseID, screen.canDoNow(exerciseID) else { return nil }
        return beginChange(.now(exerciseID: exerciseID))
    }

    public func beginUndoChange(_ shown: ShownKey?) -> WatchCommand? {
        guard let undo = screen.changeUndo, shown == undo.key else { return nil }
        return beginChange(.undo(number: undo.number))
    }

    /// Accepts the sets the time plan proposed, as it was drawn. A tap drawn before one of them was
    /// logged or closed does nothing.
    public func beginLeaveOut(_ plan: TimePlan) -> WatchCommand? {
        let open = Set(screen.openSlots.map { slot -> UUID in slot.occurrenceID })
        guard !plan.leaveOut.isEmpty, Set(plan.leaveOut).isSubset(of: open) else { return nil }
        return beginChange(.leaveOut(slots: plan.leaveOut))
    }

    /// 30, 45 or 60 minutes from the start of the workout, or none. Leaves every set as it is.
    @discardableResult
    public func setTimeLimit(_ minutes: Int64?, nowMs: Int64) -> Bool {
        guard inFlight == nil, screen.phase == .logging, let workoutID = screen.workoutID else { return false }
        do {
            try store.setTimeLimit(workoutID: workoutID, minutes: minutes)
            screen.changeFailed = false
        } catch {
            screen.changeFailed = true
            return false
        }
        reload(nowMs: nowMs)
        return true
    }

    private func beginChange(_ request: WorkoutChangeRequest) -> WatchCommand? {
        guard inFlight == nil, screen.phase == .logging, let workoutID = screen.workoutID else { return nil }
        // The same change after a failure keeps its token; another one is another command.
        if changeSent != request { changeToken = UUID() }
        changeSent = request
        let action = WatchCommand.Action.change(
            token: changeToken, workoutID: workoutID, request: request, shownExerciseID: screen.exerciseID)
        guard let command = launch(WatchCommand(action: action, origin: .side)) else { return nil }
        screen.changeInFlight = request
        screen.changeFailed = false
        return command
    }

    /// The command has the gate until `complete`. Nil, and nothing on screen changes, while sets come back from the
    /// phone (F3-08). Nil too when they are stored and the screen does not show them yet, as after a read that
    /// failed: then the screen reads them now, and the next tap is for what it shows.
    private func launch(_ command: WatchCommand) -> WatchCommand? {
        guard store.commandGate.beginCommand(read: returnsRead) else {
            if store.commandGate.returnCount != returnsRead { reload(nowMs: WallClock.nowMs()) }
            return nil
        }
        inFlight = command
        screen.isBusy = true
        if command.mayChangeRest {
            // Cancel first: the rest's notification goes before the command can replace or clear
            // the rest. `complete` puts back what the store then holds.
            alerts.withdraw()
            screen.restAlertHint = alerts.hint
        }
        switch command.origin {
        case .main:
            screen.status = .saving
            if case .remove = command.action { lastMainWasUndo = true } else { lastMainWasUndo = false }
            screen.lastMainCommand = MainCommand(command.action)
        case .side:
            screen.sideStatus = .saving
        case .editor:
            screen.editor?.status = .saving
        }
        if extendInFlight { screen.skipKey = nil }
        return command
    }

    /// "+30 s" is running.
    private var extendInFlight: Bool {
        if case .extendRest = inFlight?.action { return true }
        return false
    }

    /// Applies the outcome of the command in flight. Anything else is ignored.
    @discardableResult
    public func complete(_ command: WatchCommand, _ outcome: WatchOutcome, nowMs: Int64) -> WatchFeedback {
        guard let inFlight, inFlight == command else { return .nothing }
        // After the screen has read the result, on every way out.
        defer { store.commandGate.endCommand() }
        self.inFlight = nil
        screen.isBusy = false
        screen.changeInFlight = nil

        if case .startRequested = command.action {
            // F3-07b: the phone says when nothing started; here the screen stays as it was.
            guard case .started = outcome else {
                screen.status = .idle
                reload(nowMs: nowMs)
                return .nothing
            }
            // From an earlier workout's summary, straight into the new workout.
            if screen.phase == .summary { showStart() }
        }
        if case .failed(let message) = outcome {
            switch command.action {
            case .log, .addAndLog: screen.current?.failure = message
            case .change: screen.changeFailed = true
            default: break
            }
            switch command.origin {
            case .main: screen.status = .notSaved(message)
            case .side: screen.sideStatus = .notSaved(message)
            case .editor: screen.editor?.status = .notSaved(message)
            }
            reload(nowMs: nowMs)
            putBackRestAlert(after: command, nowMs: nowMs)
            return WatchFeedback(haptic: .failure, askForNotificationPermission: false)
        }

        var ask = false
        switch (command.action, outcome) {
        case (.start, .started), (.startPlanned, .started), (.startRequested, .started):
            startToken = UUID()
            pickedWorkoutID = nil
            screen.status = .idle
            ask = alerts.shouldAskForPermission()
            reload(nowMs: nowMs)
        case (.log, .recorded(let record)), (.addAndLog, .recorded(let record)):
            if case .addAndLog = command.action { pendingAdd = nil }
            undoTarget = UndoTarget(attemptID: record.attemptID, revision: record.revision)
            undoToken = UUID()
            screen.status = .saved
            screen.effortAnswer = nil
            effortTarget = nil
            advanceAfterLog = true
            justLogged = true
            reload(nowMs: nowMs)
            markSaved(record.attemptID)
            askEffortIfLast(record.attemptID, nowMs: nowMs)
            justLogged = false
        case (.correct, .recorded(let record)):
            screen.editor = nil
            undoTarget = nil
            if command.origin == .main || !mainEntryFailed {
                screen.status = .saved
                screen.savedSetNumber = nil
                screen.savedSetLabel = nil
            }
            reload(nowMs: nowMs)
            if screen.status == .saved { markSaved(record.attemptID) }
        case (.remove, .recorded):
            screen.editor = nil
            undoTarget = nil
            if command.origin == .main || !mainEntryFailed { screen.status = .idle }
            reload(nowMs: nowMs)
        case (.finish, .finished(let workoutID)):
            finishToken = UUID()
            showSummary(workoutID)
        case (.addSet(_, _, let kind), .added(let added)):
            if kind == .warmup { addWarmupToken = UUID() } else { addSetToken = UUID() }
            screen.sideStatus = .saved
            // The entry moves to the new slot, so the next Log fills it. An entry left on another
            // open slot is kept as that slot's draft.
            addedSlotID = added.occurrenceID
            if screen.exercises.contains(where: { item -> Bool in item.performedExerciseID == added.performedExerciseID }) {
                selectedExerciseID = added.performedExerciseID
            }
            reload(nowMs: nowMs)
        case (.change(_, _, let request, _), .changed(let change)):
            changeToken = UUID()
            changeSent = nil
            screen.swapMenu = nil
            screen.sideStatus = .idle
            // A change that leaves the exercise on screen leaves its rest, its effort question and
            // an extra set chosen for it too.
            let next = change.currentExerciseID ?? selectedExerciseID
            if next != selectedExerciseID || request.exerciseID == selectedExerciseID {
                pendingAdd = nil
                screen.showsRest = false
                selectedExerciseID = next
            }
            reload(nowMs: nowMs)
        case (.extendRest, .restExtended):
            extendToken = UUID()
            screen.sideStatus = .saved
            reload(nowMs: nowMs)
        case (.effort(_, let attemptID, _, let values), .recorded(let record)):
            effortToken = UUID()
            screen.effortAnswer = values.rir
            // Undo follows the set's new revision.
            if undoTarget?.attemptID == attemptID {
                undoTarget = UndoTarget(attemptID: attemptID, revision: record.revision)
            }
            screen.sideStatus = .saved
            reload(nowMs: nowMs)
        default:
            screen.status = .notSaved("unexpected outcome")
            reload(nowMs: nowMs)
            putBackRestAlert(after: command, nowMs: nowMs)
            return WatchFeedback(haptic: .failure, askForNotificationPermission: false)
        }
        alerts.follow(rest: storedRest(), nowMs: nowMs)
        screen.restAlertHint = alerts.hint
        onCommitted?()
        return WatchFeedback(haptic: .success, askForNotificationPermission: ask)
    }

    /// A log, void, finish or "+30 s" that withdrew the rest's notification did not commit: the
    /// rest the store still holds gets its notification back.
    private func putBackRestAlert(after command: WatchCommand, nowMs: Int64) {
        guard command.mayChangeRest else { return }
        alerts.follow(rest: storedRest(), nowMs: nowMs)
        screen.restAlertHint = alerts.hint
    }

    /// "Saved" names the set: its number, and its label as the list shows it.
    private func markSaved(_ attemptID: UUID) {
        let row = screen.loggedSets.first { row -> Bool in row.attemptID == attemptID }
        screen.savedSetNumber = row?.setNumber
        screen.savedSetLabel = row.map { row -> String in screen.name(of: row) }
        screen.savedShortLabel = row.map { row -> String in row.kind == .warmup ? "Warm-up \(row.setNumber)" : "Set \(row.setNumber)" }
        screen.savedExerciseID = row?.performedExerciseID
    }

    /// D4: after a working set that leaves its exercise without an open working slot, the rest
    /// screen asks for effort (if the setting is on).
    private func askEffortIfLast(_ attemptID: UUID, nowMs: Int64) {
        guard let row = screen.loggedSets.first(where: { row -> Bool in row.attemptID == attemptID }),
              row.kind == .working,
              let exercise = screen.exercises.first(where: { item -> Bool in item.performedExerciseID == row.performedExerciseID }),
              exercise.openWorkingSlotCount == 0
        else { return }
        effortTarget = attemptID
        effortToken = UUID()
        reload(nowMs: nowMs)
    }

    /// The entry's own save failed and waits for its retry. An editor command leaves that shown.
    private var mainEntryFailed: Bool {
        mainEntryFailure != nil
    }

    private var mainEntryFailure: String? {
        screen.current?.failure
    }

    private func showSummary(_ workoutID: UUID) {
        do {
            let state = try store.workoutState(workoutID: workoutID)
            facts = try store.watchWorkoutFacts(workoutID: workoutID)
            undoTarget = nil
            screen.status = .idle
            screen.sideStatus = .idle
            screen.phase = .summary
            selectedExerciseID = nil
            advanceAfterLog = false
            addedSlotID = nil
            pendingAdd = nil
            effortTarget = nil
            screen.current = nil
            drafts = [:]
            screen.editor = nil
            screen.finishConfirmKey = nil
            screen.skipKey = nil
            screen.lastWorkout = nil
            screen.lastWorkoutKey = nil
            applySummary(state)
            screen.canUndo = false
            screen.undoKey = nil
            disarmUndo()
            screen.problem = nil
        } catch {
            screen.problem = "Could not read the store: \(Self.describe(error))"
        }
    }

    /// Leaves the summary for the start screen, where a new workout can be started.
    public func closeSummary(nowMs: Int64) {
        guard screen.phase == .summary, inFlight == nil else { return }
        showStart()
        screen.status = .idle
        reload(nowMs: nowMs)
    }

    // MARK: The entry and the editor

    public func focus(_ field: EntryField) {
        guard inFlight == nil else { return }
        if screen.editor != nil {
            screen.editor?.entry.focus = field
        } else {
            screen.current?.entry.focus = field
        }
    }

    /// The crown moved `turn.field` of the entry `turn.entry` to `turn.value`. Refused (false, and
    /// nothing changes) while a save runs, when that entry is no longer the one on screen (an
    /// editor that closed, an entry the screen moved on from) or when that field is no longer the
    /// highlighted one, so a turn observed late never lands on another field or another entry.
    @discardableResult
    public func setCrownValue(_ turn: CrownTurn) -> Bool {
        guard inFlight == nil, turn.isInput else { return false }
        if let editor = screen.editor {
            guard turn.entry == editor.key else { return false }
            guard turn.field == editor.entry.focus else { return false }
            screen.editor?.entry.setFocused(crownValue: turn.value)
        } else if let current = screen.current {
            guard turn.entry == current.key else { return false }
            guard turn.field == current.entry.focus else { return false }
            screen.current?.entry.setFocused(crownValue: turn.value)
        } else {
            return false
        }
        return true
    }

    public func adjust(by steps: Int64) {
        guard inFlight == nil else { return }
        if screen.editor != nil {
            screen.editor?.entry.adjust(by: steps)
        } else {
            screen.current?.entry.adjust(by: steps)
        }
    }

    /// Opens the editor for a logged set, while logging or on the summary of a finished workout.
    public func openEditor(attemptID: UUID) {
        guard inFlight == nil, screen.phase != .start,
              let row = screen.loggedSets.first(where: { row -> Bool in row.attemptID == attemptID })
        else { return }
        let step = screen.exercises.first { item -> Bool in
            item.performedExerciseID == row.performedExerciseID
        }?.weightStepGrams ?? EntryLimits.weightStepGrams
        let allowsNoLoad = screen.exercises.contains { item -> Bool in
            item.performedExerciseID == row.performedExerciseID && item.loadConvention == .bodyweightPlus
        }
        screen.editor = SetEditor(
            attemptID: row.attemptID, setNumber: row.setNumber, title: screen.name(of: row), revision: row.revision,
            original: SetValues(weightGrams: row.weightGrams, reps: row.reps, rir: row.rir),
            entry: SetEntry(
                weightGrams: row.weightGrams, reps: row.reps, source: .loggedValues, weightStepGrams: step,
                allowsNoLoad: allowsNoLoad),
            status: .idle, key: ShownKey(target: row.attemptID, token: UUID()), removeToken: UUID(),
            rir: row.rir)
        // Read before the write: an optional-chained write holds the screen while its value is
        // computed.
        let convention = screen.exercises.first { item -> Bool in
            item.performedExerciseID == row.performedExerciseID
        }?.loadConvention ?? .perDumbbell
        screen.editor?.loadConvention = convention
        screen.editor?.shortLabel = row.label
        screen.editor?.exerciseName = row.exerciseName
    }

    /// "Set RIR for a logged set": the RIR the open editor's correction writes (nil: not
    /// recorded). Saved with the editor's Save; a correction that changes only the RIR keeps the
    /// weight and reps exactly as stored. `shown` is the key of the editor the control was drawn
    /// on. False, and nothing changes, while a save runs, without an editor, for another editor
    /// than the one drawn, or for a value outside 0 to 10.
    @discardableResult
    public func setEditorRIR(_ rir: Int64?, editor shown: ShownKey?) -> Bool {
        guard inFlight == nil, let editor = screen.editor, let shown, shown == editor.key else { return false }
        if let rir, !SetValues.rirRange.contains(rir) { return false }
        screen.editor?.setRIR(rir)
        return true
    }

    /// The editor's Cancel button: closes it, also after a failed save, but not while one runs.
    public func closeEditor() {
        guard inFlight == nil else { return }
        screen.editor = nil
    }

    /// The sheet was swiped away. Ignored while the editor is saving or holds a failed save.
    public func editorDismissedInteractively() {
        guard inFlight == nil, screen.editorCanBeDismissed else { return }
        screen.editor = nil
    }

    // MARK: Rest

    /// "Skip rest" for the rest the button showed: moves on and silences that rest's buzz, also
    /// after a relaunch. Refused when the rest on screen is no longer the one it was drawn for,
    /// and while "+30 s" runs (it is about to replace that rest's deadline). The stored deadline
    /// does not change.
    @discardableResult
    public func skipRest(_ shown: ShownKey?) -> Bool {
        guard !extendInFlight, let shown, let rest = screen.rest, shown == screen.skipKey else { return false }
        alerts.skip(rest.key)
        screen.restSkipped = true
        screen.showsRest = false
        screen.extendRestKey = nil
        screen.restAlertHint = alerts.hint
        refreshRestKeys()
        return true
    }

    /// Call about once a second from the model's tick loop, and once on every scene-phase change
    /// (`loop: false`). With the app active, the end of the rest in front brings the next set to
    /// the front, once (D3), and decides the buzz. True when this call decided the in-app buzz.
    @discardableResult
    public func tickRest(nowMs: Int64, appIsActive: Bool, loop: Bool = true) -> Bool {
        if loop { tickState.lastTickMs = nowMs }
        if appIsActive {
            if activeSinceMs == nil { activeSinceMs = nowMs }
        } else {
            activeSinceMs = nil
        }
        guard appIsActive else { return false }
        let buzz = decideRestBuzz(nowMs: nowMs)
        switchAtRestEnd(nowMs: nowMs, route: .tick)
        return buzz
    }

    /// F3-07a (S4): the model's tick and scene-phase calls. The app can play the buzz when it is
    /// active, or in any scene while a workout session runs (`canPlayBuzz`); then the build 8
    /// rules apply unchanged (in front since before the deadline or since it first read that
    /// rest, one claim per rest, the live-key reread). Without a session this is exactly
    /// `tickRest(nowMs:appIsActive:)` with the scene's activity. True when this call decided the
    /// in-app buzz.
    @discardableResult
    public func tickRest(nowMs: Int64, scene: AppScene, loop: Bool = true) -> Bool {
        lastScene = scene
        let unowned = announceUnownedRest(nowMs: nowMs, mayNotify: false)
        let ticked = tickRest(
            nowMs: nowMs, appIsActive: Self.canPlayBuzz(scene: scene, sessionRunning: workoutSessionRunning), loop: loop)
        return unowned || ticked
    }

    /// F3-07a (S4): a workout session started or stopped running. The app's eligibility to buzz
    /// follows at once, and so does the notification (fix round 1, 4): withdrawn while a session
    /// runs, since the app is then the only buzz; scheduled again for the live rest when it stops.
    ///
    /// Fix round 2: when a session starts or is recovered, every rest notification is removed
    /// before the app's first tick can claim (N2). When it stops, a live rest that came due and
    /// was not announced is announced at once, by the app or by the system, once (N1).
    ///
    /// Fix round 3, the one rule: a rest is announced once, by whoever owns the buzz when it comes
    /// due. The session owns it from the moment it starts running (`sessionOwnedSinceMs`). When it
    /// stops, a rest that came due since then and is unannounced is handed over (N1, N2); when it
    /// starts, an announcement the system has not accepted is taken back and the app buzzes it.
    ///
    /// Fix round 4, the general rule: a rest is claimed only by something that can actually
    /// announce it now. One that came due while nothing could is announced at the first moment
    /// something can (`announceUnownedRest`).
    public func noteWorkoutSession(running: Bool, nowMs: Int64) {
        let wasRunning = workoutSessionRunning
        // Fix round 4 (2): a refusal reported during the hand-over sees the session stopped.
        if !running { workoutSessionRunning = false }
        if running {
            alerts.setSessionRunning(true)
            if !wasRunning { sessionOwnedSinceMs = nowMs }
            if let rest = alerts.takeOwnership() {
                buzzNow(rest, nowMs: nowMs)
            }
        } else if wasRunning {
            handOverDueRest(nowMs: nowMs)
            sessionOwnedSinceMs = nil
        }
        workoutSessionRunning = running
        tickRest(nowMs: nowMs, scene: lastScene, loop: false)
        alerts.setSessionRunning(running)
        alerts.follow(rest: storedRest(), nowMs: nowMs)
        screen.restAlertHint = alerts.hint
    }

    /// Fix round 2 (N1): the session stopped at or after the end of the live rest, and nothing
    /// announced it. The rest is claimed at once: with the app active (or notifications not
    /// allowed) the app buzzes now; otherwise an announcement delivered at once buzzes. Never
    /// silent, never twice.
    private func handOverDueRest(nowMs: Int64) {
        let rest: RestKey
        do {
            guard let stored = try readStoredRest() else { return }
            rest = stored
        } catch {
            // Fix round 3 (N4): a read that fails counts the rest on screen as live, as `isLive`.
            guard let shown = screen.rest?.key else { return }
            rest = shown
        }
        // Fix round 3 (N2): only a rest that came due while the session owned the buzz; one due
        // before that was the notification's, and counts as announced.
        guard let since = sessionOwnedSinceMs, rest.deadlineMs > since, rest.deadlineMs <= nowMs else { return }
        guard !alerts.hasBuzzed(rest), !alerts.isSkipped(rest) else { return }
        if lastScene == .active {
            buzzNow(rest, nowMs: nowMs)
        } else if alerts.permission == .granted {
            screen.restBuzz = RestBuzzDecision(rest: rest, source: .system, atMs: nowMs, state: tickState)
            alerts.announceNow(rest)
        } else {
            // Fix round 5 (3): nothing can announce it now (no session, the app away, no
            // notifications): not claimed; it waits for the next moment something can.
            unownedRest = rest
            screen.restBuzz = RestBuzzDecision(rest: rest, source: .waiting, atMs: nowMs, state: tickState)
        }
    }

    /// Fix round 3: the app announces `rest` now, once: an announcement taken back or refused,
    /// or a due rest at a stop with the app active.
    @discardableResult
    private func buzzNow(_ rest: RestKey, nowMs: Int64) -> Bool {
        guard isLive(rest) && alerts.claimBuzz(rest) else { return false }
        screen.restBuzz = RestBuzzDecision(rest: rest, source: .app, atMs: nowMs, state: tickState)
        alerts.withdraw()
        screen.restAlertHint = alerts.hint
        self.appBuzzDue = true
        return true
    }

    /// Fix round 4 (1): at launch, the stored rest came due after a workout session of an earlier
    /// process took the buzz and before this process started, and nothing claimed it: no process
    /// owned it at its end. This process owns the buzz from now on.
    private func findUnownedRest(launchMs: Int64) {
        defer { sessionOwnedSinceMs = nil }
        // Fix round 5 (3): one already waiting from an earlier process stays; a read that fails
        // takes the rest on screen (`storedRest`), so it never erases the evidence.
        guard unownedRest == nil, let since = sessionOwnedSinceMs, let rest = storedRest(),
              since < rest.deadlineMs, rest.deadlineMs <= launchMs
        else { return }
        unownedRest = rest
    }

    /// Fix round 4 (1, 2): the unowned rest is announced once, at the first moment something can:
    /// the app when it can play the buzz (active, or a session runs), otherwise an announcement
    /// made at once (`mayNotify`: after a read of the notification setting). More than 2 minutes
    /// overdue it counts as announced, silently. True when the app buzzes it now.
    @discardableResult
    private func announceUnownedRest(nowMs: Int64, mayNotify: Bool) -> Bool {
        guard let rest = unownedRest else { return false }
        guard !alerts.hasBuzzed(rest), !alerts.isSkipped(rest) else {
            unownedRest = nil
            return false
        }
        guard nowMs - rest.deadlineMs <= Self.unownedRestLimitMs else {
            unownedRest = nil
            _ = alerts.claimBuzz(rest)
            return false
        }
        if canPlayBuzzNow {
            unownedRest = nil
            return buzzNow(rest, nowMs: nowMs)
        }
        guard mayNotify, alerts.permission == .granted, isLive(rest) else { return false }
        unownedRest = nil
        screen.restBuzz = RestBuzzDecision(rest: rest, source: .system, atMs: nowMs, state: tickState)
        alerts.announceNow(rest)
        return false
    }

    /// A workout session runs, as last reported.
    public var workoutSessionIsRunning: Bool { workoutSessionRunning }

    /// The app can play the rest-end haptic now (scene and session as last reported).
    public var canPlayBuzzNow: Bool {
        Self.canPlayBuzz(scene: lastScene, sessionRunning: workoutSessionRunning)
    }

    /// F3-07a (S4; fix round 1, 4): the app is active, or a workout session runs, whatever the
    /// scene. With a session the app keeps running with the wrist down and out of front, and it
    /// is the only buzz; without one, build 8: only while active.
    public static func canPlayBuzz(scene: AppScene, sessionRunning: Bool) -> Bool {
        switch scene {
        case .active: return true
        case .inactive: return sessionRunning
        case .background: return sessionRunning
        }
    }

    /// Fix round 3 (b), round 4 (b): the rest view shows 0:00 while W3 is up; it calls this on
    /// every timeline update then. The same end-of-rest path as the tick; once per rest. True when
    /// this call decided the in-app buzz.
    @discardableResult
    public func restReachedZero(nowMs: Int64) -> Bool {
        let buzz = decideRestBuzz(nowMs: nowMs)
        switchAtRestEnd(nowMs: nowMs, route: .zero)
        return buzz
    }

    /// The mechanism that announces the end of a rest now.
    public var restBuzz: RestBuzz { alerts.buzz }

    // MARK: Notifications

    /// Starts a read of the notification setting and of what the system holds. Pass the number
    /// back to `notificationsRead`.
    public func beginNotificationRead() -> Int {
        alerts.beginRead()
    }

    /// The result of a read started with `beginNotificationRead`: on launch, on every return to
    /// the foreground and after the permission question. A read overtaken by a newer one that was
    /// already applied changes nothing. Afterwards the system holds exactly the alert the mode and
    /// the stored rest call for.
    public func notificationsRead(_ read: Int, permission: NotificationPermission, pending: [ScheduledRestAlert], nowMs: Int64) {
        guard alerts.applyRead(read, permission: permission) else { return }
        reconcileRestAlerts(pending: pending, nowMs: nowMs)
    }

    /// A read started and finished at once. For tests and callers without overlapping reads.
    public func returnedToForeground(permission: NotificationPermission, pending: [ScheduledRestAlert], nowMs: Int64) {
        notificationsRead(beginNotificationRead(), permission: permission, pending: pending, nowMs: nowMs)
    }

    /// Makes what the system holds match the stored rest.
    public func reconcileRestAlerts(pending: [ScheduledRestAlert], nowMs: Int64) {
        reload(nowMs: nowMs)
        alerts.reconcile(rest: storedRest(), nowMs: nowMs, pending: pending)
        announceUnownedRest(nowMs: nowMs, mayNotify: true)
        screen.restAlertHint = alerts.hint
    }

    /// The notification adapter's report on a hand-over: nil when it was accepted. A refusal is
    /// shown on the rest screen and the alert is handed over again at the next reconcile; a late
    /// report for an earlier hand-over is ignored.
    public func restAlertScheduleResult(_ request: RestAlertRequest, failure: String?) {
        // Fix round 3 (N1): an announcement the system refused is the app's buzz now. Fix round
        // 4 (2): only if the app can play it; otherwise it is not claimed and waits, unowned.
        if let rest = alerts.announcementResult(request, failure: failure) {
            let nowMs = WallClock.nowMs()
            if canPlayBuzzNow {
                buzzNow(rest, nowMs: nowMs)
            } else {
                unownedRest = rest
                screen.restBuzz = RestBuzzDecision(rest: rest, source: .refused, atMs: nowMs, state: tickState)
            }
        }
        alerts.scheduleResult(request, failure: failure)
        screen.restAlertHint = alerts.hint
    }

    /// The rest the store holds for the active workout, read now. Fix round 4 (3): a read that
    /// fails gives the rest on screen, so following it never withdraws that rest's notification.
    func storedRest() -> RestKey? {
        do {
            return try readStoredRest()
        } catch {
            return screen.rest?.key
        }
    }

    /// The rest the store holds for the active workout, read now.
    private func readStoredRest() throws -> RestKey? {
        if failRestReads { throw RestReadFailed() }
        guard let workoutID = try store.activeWorkoutID() else { return nil }
        return Self.restState(try store.workoutState(workoutID: workoutID))?.key
    }

    /// Fix round 5b (3, 4): `rest` is the stored rest, read now. A read that fails counts as live:
    /// the durable claimed and skipped records still decide, and a possible extra buzz is better
    /// than silence.
    private func isLive(_ rest: RestKey) -> Bool {
        do {
            return try readStoredRest() == rest
        } catch {
            return true
        }
    }

    static func describe(_ error: any Error) -> String {
        if let storeError = error as? StoreError {
            return "\(storeError)"
        }
        return error.localizedDescription
    }
}
