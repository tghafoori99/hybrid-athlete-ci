import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// A flag a test can flip from outside a database closure.
final class FaultSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(on: Bool) { value = on }
    var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ on: Bool) {
        lock.lock()
        value = on
        lock.unlock()
    }
}

/// A watch store with the synthetic plan seeded and one workout started.
struct WatchWorkout {
    let store: AppDatabase
    let plan: SeededPlan
    let started: StartedWorkout

    var workoutID: UUID { started.workoutID }
    /// The working slots of the first exercise, in order.
    var slots: [UUID] {
        started.exercises[0].slots.filter { slot -> Bool in slot.kind == .working }.map { slot -> UUID in slot.occurrenceID }
    }

    static func start(_ store: AppDatabase, plan: SyntheticPlan = .benchPress, nowMs: Int64 = 500) throws -> WatchWorkout {
        let seeded = try store.seedSyntheticPlan(token: UUID(), plan: plan)
        let started = try store.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: nowMs)
        return WatchWorkout(store: store, plan: seeded, started: started)
    }

    @discardableResult
    func confirm(_ slot: Int, reps: Int64, rir: Int64? = 2, weight: Int64 = 28_000, nowMs: Int64 = 1_000) throws -> SetRecord {
        try store.confirmSet(
            token: UUID(), occurrenceID: slots[slot], values: SetValues(weightGrams: weight, reps: reps, rir: rir), nowMs: nowMs)
    }

    func pending() throws -> [WorkoutOperation] {
        try store.pendingOperations().map { entry -> WorkoutOperation in entry.operation }
    }
}

func lift(_ reps: Int64, rir: Int64? = 2, weight: Int64 = 28_000) -> SetValues {
    SetValues(weightGrams: weight, reps: reps, rir: rir)
}

/// A copy of `base` with some fields replaced, as a faulty or competing writer might send it.
func forge(
    _ base: WorkoutOperation, operationID: UUID? = nil, sender: UUID? = nil, epoch: UUID? = nil,
    sequence: Int64? = nil, generation: Int64? = nil, kind: OperationKind? = nil, body: Data? = nil
) -> WorkoutOperation {
    WorkoutOperation(
        operationID: operationID ?? base.operationID, senderInstallationID: sender ?? base.senderInstallationID,
        senderEpoch: epoch ?? base.senderEpoch, sequence: sequence ?? base.sequence,
        writerGeneration: generation ?? base.writerGeneration, workoutID: base.workoutID, kind: kind ?? base.kind,
        body: body ?? base.body)
}

func encoded<T: Encodable>(_ value: T) throws -> Data {
    try BodyCoding.encode(value)
}

/// Deterministic shuffles for the delivery-order tests.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

extension AppDatabase {
    /// Runs raw SQL against the store, bypassing the Swift layer, to show what the schema refuses.
    func rawWrite(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws {
        try dbQueue.write { db -> Void in
            try db.execute(sql: sql, arguments: arguments)
        }
    }

    func rawCount(_ sql: String) throws -> Int {
        try dbQueue.read { db -> Int in try Int.fetchOne(db, sql: sql) ?? -1 }
    }
}
