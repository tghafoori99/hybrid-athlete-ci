import Foundation
import HealthKit
import TrainingSession
import TrainingStore

/// F4-01: HealthKit as a `HealthRunSource`. Every decision (when to ask, how far to read, what is a
/// run, what an empty answer means) is in the package, tested on a host with a fake; this adapter
/// only talks to HealthKit and can be checked only on a phone. It asks to write nothing and reads no
/// route and no single sample: only each workout and the statistics Health keeps with it.
struct HealthRunReader: HealthRunSource {
    private let healthStore = HKHealthStore()

    private static var distanceType: HKQuantityType { HKQuantityType(.distanceWalkingRunning) }
    private static var heartRateType: HKQuantityType { HKQuantityType(.heartRate) }
    private static var energyType: HKQuantityType { HKQuantityType(.activeEnergyBurned) }

    func requestAccess() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw HealthRunSourceError.unavailable }
        let share: Set<HKSampleType> = []
        let read: Set<HKObjectType> = [
            HKObjectType.workoutType(), Self.distanceType, Self.heartRateType, Self.energyType,
        ]
        do {
            try await healthStore.requestAuthorization(toShare: share, read: read)
        } catch {
            throw Self.failure(error)
        }
    }

    func changes(after anchor: Data?, limit: Int) async throws -> HealthRunPage {
        guard HKHealthStore.isHealthDataAvailable() else { throw HealthRunSourceError.unavailable }
        var start: HKQueryAnchor?
        if let anchor {
            // An anchor that cannot be read back is as good as a rejected one.
            guard let stored = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: anchor) else {
                throw HealthRunSourceError.anchorRejected
            }
            start = stored
        }
        let query = HKAnchoredObjectQueryDescriptor(
            predicates: [.workout(HKQuery.predicateForWorkouts(with: .running))], anchor: start, limit: limit)
        do {
            let result = try await query.result(for: healthStore)
            return HealthRunPage(
                added: result.addedSamples.map { workout in Self.sample(workout) },
                deleted: result.deletedObjects.map { object in object.uuid },
                anchor: try NSKeyedArchiver.archivedData(withRootObject: result.newAnchor, requiringSecureCoding: true))
        } catch let error as HKError where error.code == .errorInvalidArgument && start != nil {
            throw HealthRunSourceError.anchorRejected
        } catch {
            throw Self.failure(error)
        }
    }

    private static func sample(_ workout: HKWorkout) -> HealthRunSample {
        let source = workout.sourceRevision.source
        // Some apps save only the totals, without samples for a statistic.
        let distance = workout.statistics(for: distanceType)?.sumQuantity() ?? workout.totalDistance
        let heartRate = workout.statistics(for: heartRateType)?.averageQuantity()
        let energy = workout.statistics(for: energyType)?.sumQuantity()
            ?? (workout as any WorkoutEnergyTotal).totalEnergyBurned
        return HealthRunSample(
            healthUUID: workout.uuid,
            activity: workout.workoutActivityType == .running ? .running : .other,
            sourceName: source.name,
            sourceBundle: source.bundleIdentifier,
            device: workout.device?.name ?? workout.device?.model,
            startedAtMs: milliseconds(workout.startDate),
            endedAtMs: milliseconds(workout.endDate),
            durationSeconds: workout.duration,
            distanceMeters: distance?.doubleValue(for: .meter()),
            averageHeartRate: heartRate?.doubleValue(for: HKUnit.count().unitDivided(by: .minute())),
            activeEnergyKilocalories: energy?.doubleValue(for: .kilocalorie()),
            isIndoor: (workout.metadata?[HKMetadataKeyIndoorWorkout] as? NSNumber)?.boolValue)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// The error's domain and code only: no description, so no health value can be in it.
    private static func failure(_ error: Error) -> HealthRunSourceError {
        let error = error as NSError
        return .failed("\(error.domain) \(error.code)")
    }
}

/// `totalEnergyBurned` is the workout's total active energy, deprecated in iOS 18 in favour of the
/// statistic. A workout saved with only a total has no statistic, so it is still read, through this
/// protocol so that the build has no deprecation warning.
private protocol WorkoutEnergyTotal {
    var totalEnergyBurned: HKQuantity? { get }
}

extension HKWorkout: WorkoutEnergyTotal {}
