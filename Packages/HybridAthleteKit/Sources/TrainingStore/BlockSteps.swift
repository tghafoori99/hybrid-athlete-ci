import Foundation

// F5-03: a change to the active block that did not come from a rule of F5-02, such as one the coach proposes. It can
// move a gym session within its week, take a gym or BJJ session out, or use another workout of the library. It adds no
// session, touches no run, and has no way to change an effort. Nothing is stored.
//
// It is checked twice. First on the block without its runs (`CoachBlock.check`): what is wrong there follows from what
// the coach may know. Then on everything (`BlockFacts.draft`), with F5-02's own checks: room, hard limits and records.

/// A session of the active block: its day, and its place among the sessions of that day that are no runs.
public struct BlockSessionPlace: Hashable, Sendable {
    public let day: TrainingDay
    public let index: Int

    public init(day: TrainingDay, index: Int) {
        self.day = day
        self.index = index
    }
}

public enum BlockStep: Hashable, Sendable {
    /// To a weekday of the same week, 0 for Monday. So no session gets the effort of another week.
    case move(BlockSessionPlace, toWeekday: Int)
    case takeOut(BlockSessionPlace)
    case useWorkout(BlockSessionPlace, UUID)

    public var place: BlockSessionPlace {
        switch self {
        case .move(let place, toWeekday: _): return place
        case .takeOut(let place): return place
        case .useWorkout(let place, _): return place
        }
    }
}

/// Why the steps make no draft.
public enum BlockStepProblem: String, Error, CaseIterable, Sendable {
    /// No such session, day or workout; a step that does not fit the sport; two steps for one session; or no change.
    case notPossible
    /// Classes have fixed times.
    case bjjNeverMoves
    case pastDay
    /// The owner marked the day as `Can't train`: sessions can only leave it.
    case markedDay
    /// L1 to L5, or a gym time the owner gave that day.
    case hardLimit
    /// The other workout leaves out legs, back, or chest and shoulders, which the planned one trains.
    case unsuitableWorkout
    // Those below are only found with everything that is stored.
    /// Another block, or a version that is no longer the current one.
    case oldVersion
    /// The session stands for a missed one (`BlockMove`). Elsewhere or changed, the two would count as two.
    case makeUpSession
    /// A day with training would change, a record would count for another session, runs are awaited, or no session
    /// would be left.
    case touchesTraining
}

extension CoachBlock {
    /// Throws a `BlockStepProblem` that follows from this block, its marks and the library alone.
    public func check(_ steps: [BlockStep], library: PlanLibrary, today: TrainingDay) throws {
        _ = try BlockStepChange(steps, of: block, marks: marks, library: library, today: today)
    }
}

extension BlockFacts {
    /// The draft these steps make from `version` of this block. Throws a `BlockStepProblem`. `versionID` is the draft's.
    public func draft(
        _ steps: [BlockStep], of blockID: UUID, version: Int64, versionID: UUID = UUID()
    ) throws -> BlockDraft {
        guard block.id == blockID, block.versions.last?.number == version else { throw BlockStepProblem.oldVersion }
        let change = try BlockStepChange(steps, of: block, marks: marks, library: library, today: today)
        guard makeUps(change.next) == makeUps(block.plan) else { throw BlockStepProblem.makeUpSession }
        guard let maker = SuggestionMaker(self, versionID: versionID),
              change.touched.allSatisfy({ day -> Bool in maker.isOpen(day) }),
              !change.moves.contains(where: { move -> Bool in maker.isEased(move.to, butNot: move.from) }),
              let draft = maker.draft(change.next)
        else { throw BlockStepProblem.touchesTraining }
        return draft
    }

    private struct MakeUp: Equatable {
        let day: Int
        let session: BlockSession
    }

    /// Per missed session, the one that stands for it in `plan`.
    private func makeUps(_ plan: BlockPlan) -> [BlockPlace: MakeUp] {
        var done = Set<BlockPlace>()
        for (day, result) in results.enumerated() {
            for (index, item) in result.sessions.enumerated() where item.state == .done {
                done.insert(BlockPlace(day: day, index: index))
            }
        }
        return block.plannedAgain(moves, in: plan.days, done: done).mapValues { place -> MakeUp in
            MakeUp(day: place.day, session: plan.days[place.day][place.index])
        }
    }
}

/// What steps make of a block's plan. No run is looked at but for the hard limits.
private struct BlockStepChange {
    let next: BlockPlan
    /// Days that change, counted from the first.
    private(set) var touched = Set<Int>()
    private(set) var moves: [(from: TrainingDay, to: TrainingDay)] = []

    init(
        _ steps: [BlockStep], of block: TrainingBlock, marks: [BlockMarkedDay], library: PlanLibrary, today: TrainingDay
    ) throws {
        let places = Set(steps.map { step -> BlockSessionPlace in step.place })
        guard !steps.isEmpty, places.count == steps.count else { throw BlockStepProblem.notPossible }
        func isClosed(_ day: TrainingDay) -> Bool {
            marks.contains { item -> Bool in item.day == day && item.mark == .cannotTrain }
        }

        let plan = block.plan
        var days = plan.days.map { sessions -> [BlockSession?] in sessions.map { session -> BlockSession? in session } }
        var arriving: [(day: Int, session: BlockSession)] = []
        /// The days that get another gym session than they had.
        var withNewGym = Set<Int>()
        for step in steps {
            let place = step.place
            let day = place.day.days(since: block.startDay)
            guard plan.days.indices.contains(day) else { throw BlockStepProblem.notPossible }
            let own = plan.days[day].indices.filter { index -> Bool in plan.days[day][index].activity.sport != .running }
            guard own.indices.contains(place.index) else { throw BlockStepProblem.notPossible }
            guard place.day >= today else { throw BlockStepProblem.pastDay }
            let index = own[place.index]
            let session = plan.days[day][index]
            touched.insert(day)
            switch step {
            case .move(_, toWeekday: let weekday):
                guard session.activity.sport != .bjj else { throw BlockStepProblem.bjjNeverMoves }
                // Its workout can have lost its exercises since. It takes no time then, so it would fit on any day.
                let canBeDone = library.workouts.contains { workout -> Bool in
                    workout.id == session.workoutID && !workout.details.lines.isEmpty
                }
                guard canBeDone else { throw BlockStepProblem.notPossible }
                guard (0...6).contains(weekday), weekday != place.day.weekday else { throw BlockStepProblem.notPossible }
                let target = place.day.monday.adding(weekday)
                guard target >= today else { throw BlockStepProblem.pastDay }
                guard !isClosed(target) else { throw BlockStepProblem.markedDay }
                let targetDay = target.days(since: block.startDay)
                days[day][index] = nil
                arriving.append((day: targetDay, session: session))
                moves.append((from: place.day, to: target))
                touched.insert(targetDay)
                withNewGym.insert(targetDay)
            case .takeOut:
                days[day][index] = nil
            case .useWorkout(_, let workoutID):
                // One without exercises cannot be started.
                let isUsable = library.workouts.contains { workout -> Bool in
                    workout.id == workoutID && !workout.isArchived && !workout.details.lines.isEmpty
                }
                guard let planned = session.workoutID, planned != workoutID, isUsable else {
                    throw BlockStepProblem.notPossible
                }
                guard !isClosed(place.day) else { throw BlockStepProblem.markedDay }
                guard library.mainAreas(planned).isSubset(of: library.mainAreas(workoutID)) else {
                    throw BlockStepProblem.unsuitableWorkout
                }
                days[day][index] = BlockSession(.gym(workoutID: workoutID), isCore: session.isCore)
                withNewGym.insert(day)
            }
        }
        var next = plan
        next.days = days.map { sessions -> [BlockSession] in sessions.compactMap { session -> BlockSession? in session } }
        for item in arriving { next.days[item.day].append(item.session) }
        // Two equal sessions that change places.
        guard next != plan else { throw BlockStepProblem.notPossible }
        self.next = next

        let seconds = library.gymSeconds
        // Without the runs a block can look empty that is not.
        let problems = BlockRules.problems(next, from: today, seconds: { id -> Int64? in seconds[id] })
            .filter { problem -> Bool in problem != .noSessions }
        guard problems.isEmpty else { throw BlockStepProblem.hardLimit }
        for item in marks {
            let day = item.day.days(since: block.startDay)
            guard case .gymTime(let minutes) = item.mark, withNewGym.contains(day) else { continue }
            let gym = next.days[day].compactMap { session -> UUID? in session.workoutID }
            let total = gym.reduce(Int64(0)) { sum, id -> Int64 in sum + (seconds[id] ?? 0) }
            guard total <= minutes * 60 else { throw BlockStepProblem.hardLimit }
        }
    }
}

extension PlanLibrary {
    fileprivate var gymSeconds: [UUID: Int64] {
        var seconds: [UUID: Int64] = [:]
        for workout in workouts { seconds[workout.id] = GymEstimate.seconds(workout.details.lines) }
        return seconds
    }

    /// Of legs, back, and chest or shoulders, those a workout trains: what `BlockRules.fullBodyWorkouts` looks at.
    fileprivate func mainAreas(_ workoutID: UUID) -> Set<BodyArea> {
        let lines = workouts.first { workout -> Bool in workout.id == workoutID }?.details.lines ?? []
        var areas = Set<BodyArea>()
        for line in lines {
            switch exercise(line.exerciseID)?.details.bodyArea {
            case .legs?: areas.insert(.legs)
            case .back?: areas.insert(.back)
            case .chest?, .shoulders?: areas.insert(.chest)
            case .arms?, .core?, nil: break
            }
        }
        return areas
    }
}
