import Foundation

// F3-03: changes to a running workout: swap, skip, do later, do now, leave sets out for time, and
// the undo of one. Each is one `changeWorkout` operation, kept as it was made and numbered 1, 2, 3
// within its workout. What the workout looks like today is worked out from the changes in the order
// of their numbers (`WorkoutLayout`), by the same code on both devices, so it does not matter in
// which order they arrive.
//
// Nothing here touches a set, a planned row or an exercise already stored. A swap adds an exercise
// with its own slots; a swap, a skip and the time limit close slots that hold no set. A slot with a
// live set is never closed or hidden. The plan is not changed: the next workout starts from it.

public enum WorkoutChangeAction: String, Codable, Sendable, CaseIterable {
    case swap, skip, later, now, leaveOut, undo
}

/// The exercise a swap adds, with what a planned one has in its plan.
struct SwapRow: Codable, Equatable, Sendable {
    let exercise: PerformedExerciseRow
    let name: String
    let loadStepGrams: Int64
    let repTargetLow: Int64
    let repTargetHigh: Int64

    var isValid: Bool {
        guard exercise.isValid, exercise.plannedExerciseID == nil, !name.isEmpty else { return false }
        guard ExerciseDetails.stepGramsRange.contains(loadStepGrams) else { return false }
        guard repTargetLow >= 1, repTargetLow <= repTargetHigh, repTargetHigh <= 100 else { return false }
        return exercise.occurrences.allSatisfy { slot -> Bool in slot.kind == .working }
    }
}

struct ChangeWorkoutBody: Codable, Equatable, Sendable {
    /// 1, 2, 3 within the workout, in the order the changes were made.
    let number: Int64
    let action: WorkoutChangeAction
    /// The exercise swapped, skipped or moved.
    let exerciseID: UUID?
    /// The slots it closes, all without a set when the change was made.
    let slots: [UUID]
    let swap: SwapRow?
    /// The number of the change an undo takes back.
    let undoes: Int64?
    /// The exercise on the watch after the change, for a restart of the app.
    let currentExerciseID: UUID?
    /// The exercise on the watch before it, for the undo.
    let priorExerciseID: UUID?
    let changedAtMs: Int64

    /// The exercise and the slots a swap adds. Empty for any other change.
    var added: [UUID] {
        guard let exercise = swap?.exercise else { return [] }
        return [exercise.id] + exercise.occurrences.map { slot -> UUID in slot.id }
    }

    var isValid: Bool {
        guard number > 0, changedAtMs >= 0, Set(slots).count == slots.count else { return false }
        guard (action == .swap) == (swap != nil), (action == .undo) == (undoes != nil) else { return false }
        switch action {
        case .swap:
            guard let swap, swap.isValid, let exerciseID, !slots.isEmpty else { return false }
            return Set(added).count == added.count && Set(added).isDisjoint(with: slots + [exerciseID])
        case .skip:
            return exerciseID != nil && !slots.isEmpty
        case .later, .now:
            return exerciseID != nil && slots.isEmpty
        case .leaveOut:
            return exerciseID == nil && !slots.isEmpty
        case .undo:
            guard let undoes else { return false }
            return exerciseID == nil && slots.isEmpty && undoes > 0 && undoes < number
        }
    }
}

/// What was changed about one exercise of a workout. All unset for an exercise as planned.
public struct ExerciseChange: Equatable, Sendable {
    /// This exercise was swapped in: the one it stands in for.
    public internal(set) var standsInFor: UUID?
    /// This exercise was swapped out: the one done instead.
    public internal(set) var swappedFor: UUID?
    public internal(set) var isSkipped = false
    public internal(set) var isMoved = false
    /// Working sets left out for time.
    public internal(set) var leftOutSetCount: Int64 = 0
    /// Planned working sets a swap handed to the exercise done instead.
    public internal(set) var handedOverSetCount: Int64 = 0

    public init() {}

    public static let none = ExerciseChange()
}

struct WorkoutLayout: Equatable {
    struct Slot: Equatable {
        let id: UUID
        let kind: SlotKind
        /// Added beyond the plan.
        let isExtra: Bool
        let isLive: Bool
    }

    struct Exercise: Equatable {
        let id: UUID
        let slots: [Slot]
    }

    /// The exercises to show, in today's order. One whose swap was undone is not among them.
    private(set) var order: [UUID] = []
    /// Slots without a set that are not to be done today.
    private(set) var closedSlots: Set<UUID> = []
    private(set) var changes: [UUID: ExerciseChange] = [:]
    /// Slots still to be done, per exercise.
    private(set) var openSlots: [UUID: [Slot]] = [:]
    /// The last change is one that an undo can take back, unless a set was logged after it.
    let mayUndo: Bool

    /// `exercises` in stored order, `bodies` in any order. A change whose exercise is not here yet
    /// has no effect until it is.
    init(_ exercises: [Exercise], _ bodies: [ChangeWorkoutBody]) {
        mayUndo = Self.lastUndoable(bodies) != nil
        let undone = Set(bodies.compactMap { body -> Int64? in body.undoes })
        let swappedIn = Set(bodies.compactMap { body -> UUID? in body.swap?.exercise.id })
        let known = Set(exercises.map { item -> UUID in item.id })
        order = exercises.map { item -> UUID in item.id }.filter { id -> Bool in !swappedIn.contains(id) }
        var closedBy: [UUID: WorkoutChangeAction] = [:]
        let inOrder = bodies.sorted { first, second -> Bool in first.number < second.number }
        for body in inOrder where !undone.contains(body.number) {
            for slot in body.slots { closedBy[slot] = body.action }
            switch body.action {
            case .swap:
                guard let old = body.exerciseID, let new = body.swap?.exercise.id, known.contains(old), known.contains(new)
                else { continue }
                let place = order.firstIndex(of: old).map { index -> Int in index + 1 } ?? order.count
                order.insert(new, at: place)
                changes[old, default: .none].swappedFor = new
                changes[new, default: .none].standsInFor = old
            case .skip:
                if let id = body.exerciseID { changes[id, default: .none].isSkipped = true }
            case .later:
                guard let id = body.exerciseID, let index = order.firstIndex(of: id) else { continue }
                order.remove(at: index)
                order.append(id)
                changes[id, default: .none].isMoved = true
            case .now:
                // Doing it after all opens what a skip or the time limit had closed.
                guard let exercise = exercises.first(where: { item -> Bool in item.id == body.exerciseID }) else { continue }
                for slot in exercise.slots where closedBy[slot.id] != .swap { closedBy[slot.id] = nil }
                changes[exercise.id, default: .none].isSkipped = false
            case .leaveOut, .undo:
                break
            }
        }
        // A logged set is never hidden, whatever the changes say.
        for exercise in exercises where !order.contains(exercise.id) {
            if exercise.slots.contains(where: { slot -> Bool in slot.isLive }) { order.append(exercise.id) }
        }
        for exercise in exercises {
            let waiting = exercise.slots.filter { slot -> Bool in !slot.isLive }
            openSlots[exercise.id] = waiting.filter { slot -> Bool in closedBy[slot.id] == nil }
            for slot in waiting where closedBy[slot.id] != nil { closedSlots.insert(slot.id) }
            let leftOut = waiting.filter { slot -> Bool in slot.kind == .working && closedBy[slot.id] == .leaveOut }
            if !leftOut.isEmpty { changes[exercise.id, default: .none].leftOutSetCount = Int64(leftOut.count) }
            // By the slots themselves: a set left out, skipped or removed stays this exercise's own.
            let handed = waiting.filter { slot -> Bool in
                slot.kind == .working && !slot.isExtra && closedBy[slot.id] == .swap
            }
            if !handed.isEmpty { changes[exercise.id, default: .none].handedOverSetCount = Int64(handed.count) }
        }
    }

    /// The last swap, skip, move or leaving out that was not undone. `bodies` in order.
    static func lastUndoable(_ bodies: [ChangeWorkoutBody]) -> ChangeWorkoutBody? {
        let undone = Set(bodies.compactMap { body -> Int64? in body.undoes })
        return bodies.last { body -> Bool in
            body.action != .undo && body.action != .now && !undone.contains(body.number)
        }
    }

    func hasOpenSlots(_ id: UUID) -> Bool { !(openSlots[id] ?? []).isEmpty }

    func change(_ id: UUID) -> ExerciseChange { changes[id] ?? .none }

    /// Puts rows of exercises in today's order and drops the hidden ones.
    func arrange<Item>(_ rows: [(id: UUID, item: Item)]) -> [Item] {
        var arranged: [Item] = []
        for id in order {
            if let row = rows.first(where: { row -> Bool in row.id == id }) { arranged.append(row.item) }
        }
        return arranged
    }

    /// The exercise to go on with from `id`: itself while it has an open slot, otherwise the next
    /// one in `places` that has, then from the start.
    func next(from id: UUID, in places: [UUID]) -> UUID {
        hasOpenSlots(id) ? id : other(than: id, in: places) ?? id
    }

    /// The next exercise after `id` in `places`, then from the start, that has an open slot.
    func other(than id: UUID, in places: [UUID]) -> UUID? {
        guard let index = places.firstIndex(of: id) else { return nil }
        let others = Array(places[(index + 1)...]) + Array(places[..<index])
        return others.first { item -> Bool in hasOpenSlots(item) }
    }
}
