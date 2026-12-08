import Foundation

// F5-03: a change to the active block that did not come from a rule of F5-02, such as one the coach proposes. It can
// move a session within its week, take it out, shorten a run, or use another workout of the library. It adds no
// session, and it has no way to change an effort. The result is a draft of F5-01 that passed the checks of F5-02.
// Nothing is stored.

/// A session of the active block: its day, and its place in the order of that day.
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
    case shortenRun(BlockSessionPlace, minutes: Int64)
    case useWorkout(BlockSessionPlace, UUID)

    public var place: BlockSessionPlace {
        switch self {
        case .move(let place, toWeekday: _): return place
        case .takeOut(let place): return place
        case .shortenRun(let place, minutes: _): return place
        case .useWorkout(let place, _): return place
        }
    }
}

/// Why the steps make no draft.
public enum BlockStepProblem: String, Error, CaseIterable, Sendable {
    /// Made from a version that is no longer the current one.
    case oldVersion
    /// No such session, day or workout; a step that does not fit the sport; or two steps for one session.
    case notPossible
    /// Classes have fixed times.
    case bjjNeverMoves
    case pastDay
    /// The owner marked the day as `Can't train`.
    case markedDay
    /// L1 to L5, or a gym time the owner gave that day.
    case hardLimit
    /// The other workout leaves out legs, back, or chest and shoulders, which the planned one trains.
    case unsuitableWorkout
    // Those below can follow from runs or from the planned running.
    case notShorter
    /// A day with training would change, a record would count for another session, or runs are awaited.
    case touchesTraining
    case changesNothing

    /// Follows from the plan alone, whatever was trained and however long any run is. Every problem of this kind is
    /// looked for before the others, so which one is found says nothing about a run either.
    public var isFromPlanAlone: Bool {
        switch self {
        case .oldVersion, .notPossible, .bjjNeverMoves, .pastDay, .markedDay, .hardLimit, .unsuitableWorkout: return true
        case .notShorter, .touchesTraining, .changesNothing: return false
        }
    }
}

extension BlockFacts {
    /// The draft these steps make from `version`. Throws a `BlockStepProblem`. `versionID` is the draft's.
    public func draft(_ steps: [BlockStep], version: Int64, versionID: UUID = UUID()) throws -> BlockDraft {
        guard block.versions.last?.number == version else { throw BlockStepProblem.oldVersion }
        let places = Set(steps.map { step -> BlockSessionPlace in step.place })
        guard !steps.isEmpty, places.count == steps.count else { throw BlockStepProblem.notPossible }

        let plan = block.plan
        var days = plan.days.map { sessions -> [BlockSession?] in sessions.map { session -> BlockSession? in session } }
        var arriving: [(day: Int, session: BlockSession)] = []
        var moves: [(from: TrainingDay, to: TrainingDay)] = []
        var touched = Set<Int>()
        /// The days that get another gym session than they had.
        var withNewGym = Set<Int>()
        var isShorter = true
        for step in steps {
            let place = step.place
            let day = place.day.days(since: block.startDay)
            guard plan.days.indices.contains(day), plan.days[day].indices.contains(place.index) else {
                throw BlockStepProblem.notPossible
            }
            guard place.day >= today else { throw BlockStepProblem.pastDay }
            let session = plan.days[day][place.index]
            touched.insert(day)
            switch step {
            case .move(_, toWeekday: let weekday):
                guard session.activity.sport != .bjj else { throw BlockStepProblem.bjjNeverMoves }
                guard (0...6).contains(weekday), weekday != place.day.weekday else { throw BlockStepProblem.notPossible }
                let target = place.day.monday.adding(weekday)
                guard target >= today else { throw BlockStepProblem.pastDay }
                let isMarked = marks.contains { item -> Bool in item.day == target && item.mark == .cannotTrain }
                guard !isMarked else { throw BlockStepProblem.markedDay }
                let index = target.days(since: block.startDay)
                days[day][place.index] = nil
                arriving.append((day: index, session: session))
                moves.append((from: place.day, to: target))
                touched.insert(index)
                if session.workoutID != nil { withNewGym.insert(index) }
            case .takeOut:
                days[day][place.index] = nil
            case .shortenRun(_, minutes: let minutes):
                guard case .run(isLong: let isLong, minutes: let planned) = session.activity,
                      minutes >= BlockRules.shortestRun
                else { throw BlockStepProblem.notPossible }
                if minutes >= planned { isShorter = false }
                // Never longer, so that no limit below can tell how long the run is.
                let run = BlockActivity.run(isLong: isLong, minutes: min(minutes, planned))
                days[day][place.index] = BlockSession(run, isCore: session.isCore)
            case .useWorkout(_, let workoutID):
                // One without exercises cannot be started.
                let isUsable = library.workouts.contains { workout -> Bool in
                    workout.id == workoutID && !workout.isArchived && !workout.details.lines.isEmpty
                }
                guard let planned = session.workoutID, planned != workoutID, isUsable else {
                    throw BlockStepProblem.notPossible
                }
                guard mainAreas(planned).isSubset(of: mainAreas(workoutID)) else { throw BlockStepProblem.unsuitableWorkout }
                days[day][place.index] = BlockSession(.gym(workoutID: workoutID), isCore: session.isCore)
                withNewGym.insert(day)
            }
        }
        var next = plan
        next.days = days.map { sessions -> [BlockSession] in sessions.compactMap { session -> BlockSession? in session } }
        for item in arriving { next.days[item.day].append(item.session) }

        let estimates = BlockDraft(
            blockID: block.id, versionID: versionID, basedOn: version, effectiveDay: today, plan: next
        ).gymSeconds(library)
        guard BlockRules.problems(next, from: today, seconds: estimates).isEmpty else { throw BlockStepProblem.hardLimit }
        for item in marks {
            guard case .gymTime(let minutes) = item.mark, withNewGym.contains(item.day.days(since: block.startDay)) else {
                continue
            }
            let gym = next.days[item.day.days(since: block.startDay)].compactMap { session -> UUID? in session.workoutID }
            let seconds = gym.reduce(Int64(0)) { sum, id -> Int64 in sum + (estimates(id) ?? 0) }
            guard seconds <= minutes * 60 else { throw BlockStepProblem.hardLimit }
        }

        // From here on it can depend on what was trained.
        guard isShorter else { throw BlockStepProblem.notShorter }
        guard next != plan else { throw BlockStepProblem.changesNothing }
        guard let maker = SuggestionMaker(self, versionID: versionID),
              touched.allSatisfy({ day -> Bool in maker.isOpen(day) }),
              !moves.contains(where: { move -> Bool in maker.isEased(move.to, butNot: move.from) }),
              let draft = maker.draft(next)
        else { throw BlockStepProblem.touchesTraining }
        return draft
    }

    /// Of legs, back, and chest or shoulders, those a workout trains: what `BlockRules.fullBodyWorkouts` looks at.
    private func mainAreas(_ workoutID: UUID) -> Set<BodyArea> {
        let lines = library.workouts.first { workout -> Bool in workout.id == workoutID }?.details.lines ?? []
        var areas = Set<BodyArea>()
        for line in lines {
            switch library.exercise(line.exerciseID)?.details.bodyArea {
            case .legs?: areas.insert(.legs)
            case .back?: areas.insert(.back)
            case .chest?, .shoulders?: areas.insert(.chest)
            case .arms?, .core?, nil: break
            }
        }
        return areas
    }
}
