import Foundation
import TrainingStore

// F3-03: what the watch shows for a swap, skip, move, time limit and their undo (screens v1, W4, W5
// and W7). Values only; `WatchSession` decides when a button acts.

/// One exercise to do instead (W7).
public struct SwapMenuRow: Equatable, Sendable, Identifiable {
    /// The exercise's ID in the library.
    public let id: String
    public let name: String
    /// "Same goal · last 45 kg × 10", "Same goal · no history here", "Same goal · not checked here".
    public let detail: String
    /// "Machine chest press, same goal, last time 45 kilograms, 10 reps".
    public let spoken: String

    init(_ choice: SwapChoice) {
        id = choice.option.id
        name = choice.option.name
        if !choice.option.isChecked {
            detail = "Same goal · not checked here"
            spoken = "\(choice.option.name), same goal, not checked here"
        } else if let last = choice.lastTime?.sets.first {
            detail = "Same goal · last \(DisplayText.set(last.weightGrams, last.reps))"
            let weight = DisplayText.spokenWeight(last.weightGrams, choice.option.loadConvention)
            spoken = "\(choice.option.name), same goal, last time \(weight), \(last.reps) reps"
        } else {
            detail = "Same goal · no history here"
            spoken = "\(choice.option.name), same goal, no history here"
        }
    }
}

/// "Swap or skip" for one exercise, while it is open. Its buttons carry `key`.
public struct SwapMenu: Equatable, Sendable {
    public let exerciseID: UUID
    public let exerciseName: String
    public let key: ShownKey
    /// Shown instead of rows when there are none.
    public let emptyText: String
    public let rows: [SwapMenuRow]
    let choices: [SwapChoice]

    /// "INSTEAD OF DUMBBELL BENCH PRESS".
    public var caption: String { "INSTEAD OF \(exerciseName.uppercased())" }
    static let noAlternatives = "No alternatives listed. Add some on the iPhone under Plan."
    static let noPlannedSet = "No planned sets left to swap."
}

/// The last change, while it can be taken back.
public struct ChangeUndo: Equatable, Sendable {
    public let key: ShownKey
    /// "Undo swap", "Undo skip", "Undo move", "Undo left out".
    public let label: String
    let number: Int64

    init(_ change: UndoableChange, key: ShownKey) {
        self.key = key
        number = change.number
        switch change.action {
        case .swap: label = "Undo swap"
        case .skip: label = "Undo skip"
        case .leaveOut: label = "Undo left out"
        case .later, .now, .undo: label = "Undo move"
        }
    }
}

extension WatchScreen {
    public static let changeNotSaved = "Not saved · nothing changed"

    /// The row whose tap is being saved shows "Saving…"; nil while nothing is.
    public var savingSwapID: String? {
        if case .swap(_, let option) = changeInFlight { return option.id }
        return nil
    }

    func exerciseName(_ id: UUID?) -> String? {
        exercises.first { item -> Bool in item.performedExerciseID == id }?.name
    }

    /// The exercise still has sets to do, so it can be swapped, put off or skipped.
    public func canSwapOrSkip(_ exerciseID: UUID?) -> Bool {
        guard phase == .logging, !isBusy else { return false }
        return exercises.contains { item -> Bool in item.performedExerciseID == exerciseID && item.openSlotCount > 0 }
    }

    /// The set entry without a set to enter: what is true of the whole workout.
    public var nothingOpen: (text: String, isAllLogged: Bool) {
        if finishCheck.notDoneCount == 0 { return (text: "All planned sets logged", isAllLogged: true) }
        return (text: openSlots.isEmpty ? "Nothing left to do" : "Nothing left here", isAllLogged: false)
    }

    /// "Do now" is offered for an exercise that is not on screen, also for one that was swapped out
    /// while it has a set to do (a removed one).
    public func canDoNow(_ exerciseID: UUID) -> Bool {
        guard phase == .logging, !isBusy, exerciseID != self.exerciseID else { return false }
        return exercises.contains { item -> Bool in
            item.performedExerciseID == exerciseID && (item.change.swappedFor == nil || item.openSlotCount > 0)
        }
    }

    /// The mark of an exercise that was swapped out or skipped; nil for any other.
    func changedMark(_ item: ExerciseOverview) -> ExerciseMark? {
        if item.change.swappedFor != nil { return .swapped }
        if item.change.isSkipped || (item.change.leftOutSetCount > 0 && item.openSlotCount == 0) { return .skipped }
        return nil
    }

    /// The second line of a changed exercise in the list: "for Dumbbell bench press · 2 of 2",
    /// "1 of 3 · then swapped", "Skipped today", "Moved to the end · 0 of 2", "1 of 3 · 2 left out".
    func changedDetail(_ item: ExerciseOverview, _ detail: String) -> String {
        let change = item.change
        guard change != .none else { return detail }
        let count = item.loggedPlannedSetCount
        if change.swappedFor != nil {
            if count > 0 { return "\(count) of \(item.originalSetCount) · then swapped" }
            return exerciseName(change.swappedFor).map { name -> String in "Swapped for \(name)" } ?? "Swapped"
        }
        if change.isSkipped { return count > 0 ? "\(detail) · then skipped" : "Skipped today" }
        var text = detail
        if change.leftOutSetCount > 0 { text += " · \(change.leftOutSetCount) left out" }
        if let name = exerciseName(change.standsInFor) { return "for \(name) · \(text)" }
        return change.isMoved ? "Moved to the end · \(text)" : text
    }
}
