import Foundation

// Foundation spike: all records are synthetic. Single active-session writer.
public enum FoundationError: Error, Equatable {
    case storage(String), invalid(String), conflict(String), injectedFailure
}
public enum ReplicaRole: String, Codable { case watch, phone }
public enum SetAction: String, Codable, Sendable { case confirm, correct, void }
public enum Disposition: String, Codable, Sendable { case applied, deferred, conflict }
public struct SetResult: Codable, Equatable, Sendable {
    public let weightGramsPerDumbbell: Int
    public let repetitions: Int
    public let rir: Int?
    public init(weightGramsPerDumbbell: Int, repetitions: Int, rir: Int? = nil) {
        self.weightGramsPerDumbbell = weightGramsPerDumbbell
        self.repetitions = repetitions
        self.rir = rir
    }
    public func validate() throws {
        // Explicit spike limits, not exercise or physiological prescriptions.
        guard (1...500_000).contains(weightGramsPerDumbbell),
              (1...100).contains(repetitions), rir.map({ (0...10).contains($0) }) ?? true else {
            throw FoundationError.invalid("Invalid load, repetitions or RIR")
        }
    }
    var volumeGramReps: Int64 { Int64(weightGramsPerDumbbell) * 2 * Int64(repetitions) }
}
public struct SyncOperation: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let operationID: UUID
    public let deviceID: UUID
    public let sequence: Int64
    public let workoutID: UUID
    public let occurrenceID: UUID
    public let expectedRevision: Int
    public let action: SetAction
    public let result: SetResult?
    public init(operationID: UUID = UUID(), deviceID: UUID, sequence: Int64, workoutID: UUID,
                occurrenceID: UUID, expectedRevision: Int, action: SetAction, result: SetResult?) {
        self.schemaVersion = 1; self.operationID = operationID; self.deviceID = deviceID
        self.sequence = sequence; self.workoutID = workoutID; self.occurrenceID = occurrenceID
        self.expectedRevision = expectedRevision; self.action = action; self.result = result
    }
    public func validate() throws {
        guard schemaVersion == 1, sequence > 0, expectedRevision >= 0,
              expectedRevision < Int.max else { throw FoundationError.invalid("Invalid operation envelope") }
        switch action {
        case .confirm:
            guard expectedRevision == 0, let result else { throw FoundationError.invalid("Invalid confirmation") }
            try result.validate()
        case .correct:
            guard expectedRevision > 0, let result else { throw FoundationError.invalid("Invalid correction") }
            try result.validate()
        case .void:
            guard expectedRevision > 0, result == nil else { throw FoundationError.invalid("Invalid void") }
        }
    }
}
public struct Receipt: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let disposition: Disposition
    public let reason: String
    // Receipt binds the exact canonical payload, not just operation ID. Transport authentication is a later gate.
    public let operation: SyncOperation
}
public struct Fixture: Sendable {
    public let workoutID: UUID
    public let planID: UUID
    public let exerciseID: UUID
    public let occurrenceIDs: [UUID]
    public let writerID: UUID
    public init(setCount: Int = 3) {
        precondition((1...1000).contains(setCount))
        workoutID = UUID(); planID = UUID(); exerciseID = UUID(); writerID = UUID()
        occurrenceIDs = (0..<setCount).map { _ in UUID() }
    }
}
public struct ConfirmedSet: Codable, Equatable, Sendable {
    public let occurrenceID: UUID
    public let ordinal: Int
    public let revision: Int
    public let result: SetResult
}
public struct TrainingSummary: Codable, Equatable, Sendable {
    public let workoutID: UUID
    public let performedExerciseID: UUID
    public let dataRevision: Int64
    public let methodID: String
    public let plannedSetCount: Int
    public let confirmedSets: [ConfirmedSet]
    public let repetitions: Int
    public let volumeGramReps: Int64
    public let progression: String
    public let source: String
    public var volumeKgReps: Double { Double(volumeGramReps) / 1000 }
}
public enum Calculations {
    public static func sessionRPE(minutes: Double, rpe: Double?) throws -> Double? {
        guard minutes.isFinite, minutes >= 0 else { throw FoundationError.invalid("Invalid duration") }
        guard let rpe else { return nil }
        guard rpe.isFinite, (0...10).contains(rpe) else { throw FoundationError.invalid("Invalid session RPE") }
        let load = minutes * rpe
        guard load.isFinite else { throw FoundationError.invalid("Session RPE overflow") }
        return load
    }
    public static func paceSecondsPerKm(seconds: Double, metres: Double) throws -> Double {
        guard seconds.isFinite, seconds > 0, metres.isFinite, metres > 0 else {
            throw FoundationError.invalid("Invalid pace inputs")
        }
        let pace = seconds / metres * 1000
        guard pace.isFinite, pace > 0 else { throw FoundationError.invalid("Pace overflow or underflow") }
        return pace
    }
}
