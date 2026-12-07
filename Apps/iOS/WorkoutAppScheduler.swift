import Foundation
import HealthKit
import TrainingSession
import TrainingStore
import WorkoutKit

/// F4-05: WorkoutKit as a `PlannedRunScheduler`. What to add and remove is decided in the package, tested on a
/// host with a fake; this adapter only talks to Apple's frameworks and can be checked only on a phone with a
/// watch. `scheduledWorkouts` holds only what this app scheduled.
struct WorkoutAppScheduler: PlannedRunScheduler {
    private let healthStore = HKHealthStore()

    var limit: Int { WorkoutScheduler.maxAllowedScheduledWorkoutCount }

    func access() async -> PlannedRunAccess {
        guard WorkoutScheduler.isSupported else { return .unavailable }
        return Self.access(await WorkoutScheduler.shared.authorizationState)
    }

    func requestAccess() async -> PlannedRunAccess {
        guard WorkoutScheduler.isSupported else { return .unavailable }
        return Self.access(await WorkoutScheduler.shared.requestAuthorization())
    }

    func held() async -> [HeldRun] {
        await WorkoutScheduler.shared.scheduledWorkouts.map { entry in HeldRun(planID: entry.plan.id, date: entry.date) }
    }

    /// Outdoors, for a time, without a target or an alert. This type of workout takes no name.
    func schedule(_ run: PlannedRun) async {
        let goal = WorkoutGoal.time(Double(run.minutes), .minutes)
        guard SingleGoalWorkout.supportsGoal(goal, activity: .running, location: .outdoor) else { return }
        let workout = SingleGoalWorkout(activity: .running, location: .outdoor, goal: goal)
        await WorkoutScheduler.shared.schedule(WorkoutPlan(.goal(workout), id: run.id), at: run.date)
    }

    func remove(_ entry: HeldRun) async {
        let entries = await WorkoutScheduler.shared.scheduledWorkouts
        guard let found = entries.first(where: { item in item.plan.id == entry.planID && item.date == entry.date }) else {
            return
        }
        await WorkoutScheduler.shared.remove(found.plan, at: found.date)
    }

    /// Reads with the access `Connect runs` asked for, and asks for nothing. A run whose plan cannot be read is
    /// left out, so it does not hold up the others.
    func plans(of runIDs: [UUID]) async throws -> [UUID: UUID] {
        let query = HKSampleQueryDescriptor(
            predicates: [.workout(HKQuery.predicateForObjects(with: Set(runIDs)))], sortDescriptors: [])
        var plans: [UUID: UUID] = [:]
        for workout in try await query.result(for: healthStore) {
            if let plan = try? await workout.workoutPlan { plans[workout.uuid] = plan.id }
        }
        return plans
    }

    private static func access(_ state: WorkoutScheduler.AuthorizationState) -> PlannedRunAccess {
        switch state {
        case .authorized: return .allowed
        case .notDetermined: return .notAsked
        default: return .refused
        }
    }
}
