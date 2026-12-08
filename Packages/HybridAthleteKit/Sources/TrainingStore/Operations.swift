import Foundation

// F2: one synthetic strength workout, logged on the watch and replicated to the phone.
// This file holds the value types both devices share and the operation wire format.

/// How a recorded weight relates to the load lifted.
public enum LoadConvention: String, Codable, Sendable, CaseIterable {
    /// The weight is per implement, for example per dumbbell; the implement count multiplies it.
    case perDumbbell
    /// The weight is the whole load. `strength.volume_load.v1` does not compute volume for it.
    case total
    // F3-02: the conventions of the exercise library (screens v1, P5), beside `perDumbbell`.
    /// Bar plus plates.
    case barTotal
    /// The plates loaded on a machine.
    case machinePlates
    /// The pin weight of a machine or cable stack.
    case machineStack
    /// Only the added weight; the body's is not in it, so no volume is computed.
    case bodyweightPlus
}

public enum SlotKind: String, Codable, Sendable, CaseIterable {
    case working, warmup
}

public enum WorkoutStatus: String, Codable, Sendable, CaseIterable {
    case active, finished
}

public enum AttemptStatus: String, Codable, Sendable, CaseIterable {
    case live, voided
}

/// What the person confirmed for one set. Integer grams; reps and RIR as whole numbers.
public struct SetValues: Codable, Equatable, Sendable {
    public let weightGrams: Int64
    public let reps: Int64
    /// Reps in reserve. Absent means not recorded, never zero.
    public let rir: Int64?

    public init(weightGrams: Int64, reps: Int64, rir: Int64? = nil) {
        self.weightGrams = weightGrams
        self.reps = reps
        self.rir = rir
    }

    /// Input limits for this slice, not training prescriptions. The schema repeats them as CHECKs.
    public static let weightGramsRange: ClosedRange<Int64> = 1...500_000
    public static let repsRange: ClosedRange<Int64> = 1...100
    public static let rirRange: ClosedRange<Int64> = 0...10

    var isValid: Bool {
        // F3-02: no added weight. Whether the exercise can have none is checked with its slot.
        if weightGrams == 0 { return SetValues(weightGrams: 1, reps: reps, rir: rir).isValid }
        guard Self.weightGramsRange.contains(weightGrams) else { return false }
        guard Self.repsRange.contains(reps) else { return false }
        if let rir, !Self.rirRange.contains(rir) { return false }
        return true
    }

    func validate() throws {
        guard isValid else { throw StoreError.invalid("weight, reps or RIR is out of range") }
    }
}

public enum OperationKind: String, Codable, Sendable, CaseIterable {
    case startWorkout, confirmSet, correctSet, voidSet, finishWorkout
    /// F3-01a: a set slot added to an exercise beyond the plan (an extra working set or warm-up).
    case addSet
    /// F3-07b: a finished workout's duration, average heart rate and active energy.
    case sessionFigures
    /// F3-03: a swap, skip, move or leaving out in a running workout, or the undo of one.
    case changeWorkout
}

/// One durable change made by the writer, as it travels to the phone.
///
/// The header identifies the operation and its writer. `body` is the kind's content as JSON,
/// encoded once by the writer inside the command's transaction. Both devices store and compare it
/// as bytes; nothing re-encodes it (finding R1).
public struct WorkoutOperation: Codable, Equatable, Sendable {
    /// The caller's token for the command that produced this operation.
    public let operationID: UUID
    public let senderInstallationID: UUID
    public let senderEpoch: UUID
    /// Position in the sender's operation sequence. Never derived from a clock.
    public let sequence: Int64
    public let writerGeneration: Int64
    public let workoutID: UUID
    public let kind: OperationKind
    public let body: Data

    public init(
        operationID: UUID, senderInstallationID: UUID, senderEpoch: UUID, sequence: Int64,
        writerGeneration: Int64, workoutID: UUID, kind: OperationKind, body: Data
    ) {
        self.operationID = operationID
        self.senderInstallationID = senderInstallationID
        self.senderEpoch = senderEpoch
        self.sequence = sequence
        self.writerGeneration = writerGeneration
        self.workoutID = workoutID
        self.kind = kind
        self.body = body
    }
}

public enum OperationDisposition: String, Codable, Sendable, CaseIterable {
    /// Committed on the receiver.
    case applied
    /// Something it depends on has not arrived. The sender keeps it pending and offers it again.
    case deferred
    /// Will never be applied. The sender shows it as blocked.
    case refused
}

public enum ReceiptReason: String, Codable, Sendable, CaseIterable {
    case committed
    // Deferred: the workout, attempt or prior revision it depends on is not here yet.
    case missingWorkout, missingAttempt, missingPriorRevision
    /// Deferred (F3-01a): the set slot is not here yet. An added slot arrives with its `addSet`,
    /// which the writer sent earlier in its sequence.
    case missingSlot
    // Refused. `parentRefused`: the start of this operation's workout was refused.
    case voidedSet, staleOrCompeting, idReusedWithDifferentContent, sequenceReused, wrongWriter, invalid
    case parentRefused

    public var disposition: OperationDisposition {
        switch self {
        case .committed:
            return .applied
        case .missingWorkout, .missingAttempt, .missingPriorRevision, .missingSlot:
            return .deferred
        case .voidedSet, .staleOrCompeting, .idReusedWithDifferentContent, .sequenceReused, .wrongWriter, .invalid,
             .parentRefused:
            return .refused
        }
    }
}

/// Issued by the phone only after its transaction committed.
///
/// It carries the operation exactly as the phone decided it, so it names the operation ID, the
/// sender installation, epoch and sequence, and binds the content: the watch accepts it only if
/// that operation equals its own durable one, field for field and body byte for byte.
public struct OperationReceipt: Codable, Equatable, Sendable {
    public let operation: WorkoutOperation
    public let disposition: OperationDisposition
    public let reason: ReceiptReason
    public let receiverInstallationID: UUID
    public let receiverEpoch: UUID
    /// F3-05: true from a restored store. Nil, and then not in the message, from any other.
    public let isRestored: Bool?

    public init(
        operation: WorkoutOperation, disposition: OperationDisposition, reason: ReceiptReason,
        receiverInstallationID: UUID, receiverEpoch: UUID, isRestored: Bool? = nil
    ) {
        self.operation = operation
        self.disposition = disposition
        self.reason = reason
        self.receiverInstallationID = receiverInstallationID
        self.receiverEpoch = receiverEpoch
        self.isRestored = isRestored
    }

    public var operationID: UUID { operation.operationID }
    public var senderInstallationID: UUID { operation.senderInstallationID }
    public var senderEpoch: UUID { operation.senderEpoch }
    public var sequence: Int64 { operation.sequence }
}

// MARK: Operation bodies (internal; they travel only inside `WorkoutOperation.body`)

struct PlannedSessionRow: Codable, Equatable, Sendable {
    let id: UUID
    let programmeVersion: Int64
    let name: String
}

struct PlannedExerciseRow: Codable, Equatable, Sendable {
    let id: UUID
    let position: Int64
    let exerciseKey: String
    let equipmentKey: String
    let loadConvention: LoadConvention
    let implementCount: Int64
    let warmupSets: Int64
    let workingSets: Int64
    let repTargetLow: Int64
    let repTargetHigh: Int64
    let restSeconds: Int64
    let suggestedWeightGrams: Int64?
    let suggestedReps: Int64?
    /// F3-01a: the plan's suggestion for its warm-up sets. Absent in plans written before, and
    /// then left out of the encoded body, so those bodies keep their exact bytes.
    let warmupSuggestedWeightGrams: Int64?
    let warmupSuggestedReps: Int64?
    /// F3-02: the exercise's name and load step when this plan version was made. Both are set on a
    /// plan made in the phone's library and absent (and left out of the body) on every other one.
    let exerciseName: String?
    let loadStepGrams: Int64?

    init(
        id: UUID, position: Int64, exerciseKey: String, equipmentKey: String, loadConvention: LoadConvention,
        implementCount: Int64, warmupSets: Int64, workingSets: Int64, repTargetLow: Int64, repTargetHigh: Int64,
        restSeconds: Int64, suggestedWeightGrams: Int64?, suggestedReps: Int64?,
        warmupSuggestedWeightGrams: Int64? = nil, warmupSuggestedReps: Int64? = nil,
        exerciseName: String? = nil, loadStepGrams: Int64? = nil
    ) {
        self.id = id
        self.position = position
        self.exerciseKey = exerciseKey
        self.equipmentKey = equipmentKey
        self.loadConvention = loadConvention
        self.implementCount = implementCount
        self.warmupSets = warmupSets
        self.workingSets = workingSets
        self.repTargetLow = repTargetLow
        self.repTargetHigh = repTargetHigh
        self.restSeconds = restSeconds
        self.suggestedWeightGrams = suggestedWeightGrams
        self.suggestedReps = suggestedReps
        self.warmupSuggestedWeightGrams = warmupSuggestedWeightGrams
        self.warmupSuggestedReps = warmupSuggestedReps
        self.exerciseName = exerciseName
        self.loadStepGrams = loadStepGrams
    }

    var isValid: Bool {
        guard position > 0, !exerciseKey.isEmpty, !equipmentKey.isEmpty else { return false }
        guard (1...2).contains(implementCount), (0...10).contains(warmupSets), (1...100).contains(workingSets) else { return false }
        guard repTargetLow >= 1, repTargetLow <= repTargetHigh, repTargetHigh <= 100 else { return false }
        guard (0...3600).contains(restSeconds) else { return false }
        if let suggestedWeightGrams, !SetValues.weightGramsRange.contains(suggestedWeightGrams) { return false }
        if let suggestedReps, !SetValues.repsRange.contains(suggestedReps) { return false }
        if let warmupSuggestedWeightGrams, !SetValues.weightGramsRange.contains(warmupSuggestedWeightGrams) { return false }
        if let warmupSuggestedReps, !SetValues.repsRange.contains(warmupSuggestedReps) { return false }
        guard (exerciseName == nil) == (loadStepGrams == nil) else { return false }
        if let exerciseName, exerciseName.isEmpty { return false }
        if let loadStepGrams, !ExerciseDetails.stepGramsRange.contains(loadStepGrams) { return false }
        return true
    }
}

struct PlanRows: Codable, Equatable, Sendable {
    let session: PlannedSessionRow
    let exercises: [PlannedExerciseRow]
}

struct OccurrenceRow: Codable, Equatable, Sendable {
    let id: UUID
    let ordinal: Int64
    let kind: SlotKind
}

struct PerformedExerciseRow: Codable, Equatable, Sendable {
    let id: UUID
    let plannedExerciseID: UUID?
    let position: Int64
    let exerciseKey: String
    let equipmentKey: String
    let loadConvention: LoadConvention
    let implementCount: Int64
    let restSeconds: Int64
    let occurrences: [OccurrenceRow]

    var isValid: Bool {
        guard position > 0, !exerciseKey.isEmpty, !equipmentKey.isEmpty else { return false }
        guard (1...2).contains(implementCount), (0...3600).contains(restSeconds) else { return false }
        guard (1...110).contains(occurrences.count) else { return false }
        var ordinals = Set<Int64>()
        for occurrence in occurrences {
            guard occurrence.ordinal > 0, ordinals.insert(occurrence.ordinal).inserted else { return false }
        }
        return true
    }
}

/// Carries every parent row the phone needs: the plan it came from, the workout, its performed
/// exercises and their set slots. The writer is the operation's sender.
struct StartWorkoutBody: Codable, Equatable, Sendable {
    let startedAtMs: Int64
    let plannedSessionID: UUID?
    let plan: PlanRows?
    let exercises: [PerformedExerciseRow]

    var isValid: Bool {
        guard startedAtMs >= 0, (1...20).contains(exercises.count) else { return false }
        var ids = Set<UUID>()
        var plannedIDs = Set<UUID>()
        if let plan {
            guard plannedSessionID == plan.session.id, plan.session.programmeVersion > 0,
                  !plan.session.name.isEmpty, !plan.exercises.isEmpty
            else { return false }
            guard ids.insert(plan.session.id).inserted else { return false }
            var positions = Set<Int64>()
            for exercise in plan.exercises {
                guard exercise.isValid, positions.insert(exercise.position).inserted,
                      ids.insert(exercise.id).inserted
                else { return false }
                plannedIDs.insert(exercise.id)
            }
        } else if plannedSessionID != nil {
            return false
        }
        var positions = Set<Int64>()
        for exercise in exercises {
            guard exercise.isValid, positions.insert(exercise.position).inserted,
                  ids.insert(exercise.id).inserted
            else { return false }
            if let planned = exercise.plannedExerciseID, !plannedIDs.contains(planned) { return false }
            for occurrence in exercise.occurrences {
                guard ids.insert(occurrence.id).inserted else { return false }
            }
        }
        return true
    }
}

struct ConfirmSetBody: Codable, Equatable, Sendable {
    let attemptID: UUID
    let occurrenceID: UUID
    /// The voided attempt this one follows on the same slot, if the slot was logged before.
    let priorAttemptID: UUID?
    let values: SetValues
    let confirmedAtMs: Int64

    var isValid: Bool {
        values.isValid && confirmedAtMs >= 0 && priorAttemptID != attemptID
    }
}

struct CorrectSetBody: Codable, Equatable, Sendable {
    let attemptID: UUID
    let occurrenceID: UUID
    let expectedRevision: Int64
    let values: SetValues

    var isValid: Bool { values.isValid && expectedRevision > 0 }
}

struct VoidSetBody: Codable, Equatable, Sendable {
    let attemptID: UUID
    let occurrenceID: UUID
    let expectedRevision: Int64

    var isValid: Bool { expectedRevision > 0 }
}

struct FinishWorkoutBody: Codable, Equatable, Sendable {
    let finishedAtMs: Int64

    var isValid: Bool { finishedAtMs >= 0 }
}

/// F3-01a: a new set slot on an exercise of the workout, with its own ID and the next ordinal. It
/// never reuses a planned or voided slot.
struct AddSetBody: Codable, Equatable, Sendable {
    let occurrenceID: UUID
    let performedExerciseID: UUID
    let ordinal: Int64
    let kind: SlotKind

    /// Slots per exercise, planned and added together.
    static let maximumOrdinal: Int64 = 150

    var isValid: Bool { (1...Self.maximumOrdinal).contains(ordinal) && occurrenceID != performedExerciseID }
}

enum BodyCoding {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ operation: WorkoutOperation) -> T? {
        try? JSONDecoder().decode(type, from: operation.body)
    }
}

// MARK: Wire format

public enum LinkMessage: Equatable, Sendable {
    case ping(ProbePing)
    case receipt(ProbeReceipt)
    case operation(WorkoutOperation)
    case operationReceipt(OperationReceipt)
    /// F3-07b, phone to watch: start this workout. Build 10 and older decline it whole.
    case startRequest(StartRequest)
    /// F3-07b, watch to phone: the watch's Health access. Build 10 and older decline it whole.
    case healthAccess(HealthAccessReport)
    /// F3-07b, phone to watch: the operation kinds it takes. Build 10 and older decline it whole.
    case phoneSupport(PhoneSupport)
    /// F3-05, phone to watch: the phone's store was restored. Build 12 and older decline it whole.
    case phoneHoldings(PhoneHoldings)
    /// F3-08, watch to phone, only to one that said it answers: what came after the watch's newest operation?
    case returnQuestion(ReturnQuestion)
    /// F3-08, phone to watch, only as the reply to a question.
    case returnAnswer(ReturnAnswer)
}

/// The operation wire format. One versioned, size-limited JSON envelope for everything on the
/// link: the F1 probe's pings and receipts (the same bytes `ProbeWire` produces) and the
/// operations and their receipts. Anything malformed, oversized, of an unknown version or carrying
/// other than exactly one item is refused before it reaches the store.
///
/// F3-01a, mixed versions. Build 5 (F2) reads version 1 only: it decodes the envelope (an item
/// with a kind or reason it does not know is "malformed"), then refuses any other version, and in
/// both cases throws before its store is called: no receipt, nothing written. This build writes
/// every operation as version 2. An updated watch's operations
/// therefore wait, pending, until the phone is updated too, and none reaches a build-5 phone in a
/// form it would decode in part (a start's warm-up suggestion) or refuse for ever (an `addSet`, or
/// a set on an added slot, which build 5 refuses as `invalid`). Version 1 is still read: a build-5
/// watch writes it, and an updated watch's outbox may still hold it. A receipt answers in the
/// version of the operation it answers when that version can carry it. Version 1 never carries
/// what build 5 cannot read (`addSet`, `missingSlot`), in either direction.
///
/// F3-07b, mixed versions. Build 10 reads versions 1 and 2. A start request, a Health access report
/// and the phone's support carry none of the four items it knows, so it declines each before its
/// store is called, and nothing waits for an answer. A `sessionFigures` operation is "malformed" to
/// it (an unknown kind), so there is none until the phone has sent its support: build 10 never
/// does. Every set and finish goes on as before (B6).
public enum LinkWire {
    /// Build 5 (F2): pings, and the operations and receipts of the five F2 kinds.
    public static let legacyVersion = 1
    /// F3-01a: every operation this build writes.
    public static let version = 2
    public static let supportedVersions: ClosedRange<Int> = 1...2
    /// Below WatchConnectivity's message limit. A 100-slot start operation needs about 12 KB.
    public static let maximumBytes = 32_768
    /// An operation must leave room for the receipt that carries it back.
    public static let maximumOperationBytes = maximumBytes - 1_024

    private struct Envelope: Codable {
        let version: Int
        let ping: ProbePing?
        let receipt: ProbeReceipt?
        let operation: WorkoutOperation?
        let operationReceipt: OperationReceipt?
        // F3-07b.
        var startRequest: StartRequest? = nil
        var healthAccess: HealthAccessReport? = nil
        var phoneSupport: PhoneSupport? = nil
        // F3-05.
        var phoneHoldings: PhoneHoldings? = nil
        // F3-08.
        var returnQuestion: ReturnQuestion? = nil
        var returnAnswer: ReturnAnswer? = nil

        /// The items that came with F3-07b and later.
        var newerItems: [LinkMessage] {
            var items: [LinkMessage] = []
            if let startRequest { items.append(.startRequest(startRequest)) }
            if let healthAccess { items.append(.healthAccess(healthAccess)) }
            if let phoneSupport { items.append(.phoneSupport(phoneSupport)) }
            if let phoneHoldings { items.append(.phoneHoldings(phoneHoldings)) }
            if let returnQuestion { items.append(.returnQuestion(returnQuestion)) }
            if let returnAnswer { items.append(.returnAnswer(returnAnswer)) }
            return items
        }
    }

    /// Pings and probe receipts keep version 1 (the probe's bytes); operations and their receipts
    /// are version 2.
    public static func encode(_ message: LinkMessage) throws -> Data {
        switch message {
        case .ping, .receipt:
            return try encode(message, version: legacyVersion)
        case .operation, .operationReceipt:
            return try encode(message, version: version)
        case .startRequest, .healthAccess, .phoneSupport, .phoneHoldings, .returnQuestion, .returnAnswer:
            return try encode(message, version: version)
        }
    }

    /// The receipt for an operation that arrived as `answering`: in that version when it can
    /// carry the receipt, otherwise in this build's version (a build-5 watch then declines it and
    /// offers the operation again, which is decided again).
    public static func encodeReceipt(_ receipt: OperationReceipt, answering: Int) throws -> Data {
        let message = LinkMessage.operationReceipt(receipt)
        if answering == legacyVersion, legacyCarries(message) {
            return try encode(message, version: legacyVersion)
        }
        return try encode(message, version: version)
    }

    static func encode(_ message: LinkMessage, version: Int) throws -> Data {
        guard supportedVersions.contains(version) else {
            throw StoreError.invalid("message version \(version) is not supported")
        }
        guard version != legacyVersion || legacyCarries(message) else {
            throw StoreError.invalid("message version \(version) cannot carry this item")
        }
        let envelope: Envelope
        switch message {
        case .ping(let ping):
            envelope = Envelope(version: version, ping: ping, receipt: nil, operation: nil, operationReceipt: nil)
        case .receipt(let receipt):
            envelope = Envelope(version: version, ping: nil, receipt: receipt, operation: nil, operationReceipt: nil)
        case .operation(let operation):
            envelope = Envelope(version: version, ping: nil, receipt: nil, operation: operation, operationReceipt: nil)
        case .operationReceipt(let receipt):
            envelope = Envelope(version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: receipt)
        case .startRequest(let request):
            envelope = Envelope(
                version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: nil, startRequest: request)
        case .healthAccess(let report):
            envelope = Envelope(
                version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: nil, healthAccess: report)
        case .phoneSupport(let support):
            envelope = Envelope(
                version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: nil, phoneSupport: support)
        case .phoneHoldings(let holdings):
            envelope = Envelope(
                version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: nil, phoneHoldings: holdings)
        case .returnQuestion(let question):
            envelope = Envelope(
                version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: nil, returnQuestion: question)
        case .returnAnswer(let answer):
            envelope = Envelope(
                version: version, ping: nil, receipt: nil, operation: nil, operationReceipt: nil, returnAnswer: answer)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(envelope)
        guard data.count <= maximumBytes else {
            throw StoreError.invalid("message is larger than \(maximumBytes) bytes")
        }
        return data
    }

    /// What build 5 decodes: everything but the F3-01a kind and reason, and what F3-07b added.
    static func legacyCarries(_ message: LinkMessage) -> Bool {
        switch message {
        case .ping, .receipt:
            return true
        case .operation(let operation):
            return operation.kind != .addSet && operation.kind != .sessionFigures && operation.kind != .changeWorkout
        case .operationReceipt(let receipt):
            return receipt.operation.kind != .addSet && receipt.reason != .missingSlot
                && receipt.operation.kind != .sessionFigures && receipt.operation.kind != .changeWorkout
        case .startRequest, .healthAccess, .phoneSupport:
            return false
        case .phoneHoldings, .returnQuestion, .returnAnswer:
            return false
        }
    }

    public static func decode(_ data: Data) throws -> LinkMessage {
        try decodeVersioned(data).message
    }

    /// The message and the version it arrived in.
    public static func decodeVersioned(_ data: Data) throws -> (message: LinkMessage, version: Int) {
        guard data.count <= maximumBytes else {
            throw StoreError.invalid("message is larger than \(maximumBytes) bytes")
        }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw StoreError.invalid("message is malformed")
        }
        guard supportedVersions.contains(envelope.version) else {
            throw StoreError.invalid("message version \(envelope.version) is not supported")
        }
        let message: LinkMessage
        let hasOlderItem = envelope.ping != nil || envelope.receipt != nil || envelope.operation != nil
            || envelope.operationReceipt != nil
        let newerItems = envelope.newerItems
        if hasOlderItem, !newerItems.isEmpty {
            throw StoreError.invalid("message must carry exactly one item")
        }
        switch (envelope.ping, envelope.receipt, envelope.operation, envelope.operationReceipt) {
        case (let ping?, nil, nil, nil):
            message = .ping(ping)
        case (nil, let receipt?, nil, nil):
            message = .receipt(receipt)
        case (nil, nil, let operation?, nil):
            message = .operation(operation)
        case (nil, nil, nil, let receipt?):
            message = .operationReceipt(receipt)
        case (nil, nil, nil, nil):
            guard newerItems.count == 1 else {
                throw StoreError.invalid("message must carry exactly one item")
            }
            message = newerItems[0]
        default:
            throw StoreError.invalid("message must carry exactly one item")
        }
        guard envelope.version != legacyVersion || legacyCarries(message) else {
            throw StoreError.invalid("message version \(envelope.version) cannot carry this item")
        }
        return (message, envelope.version)
    }
}
