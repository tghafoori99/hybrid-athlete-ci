import Foundation

/// F3-02: whether starting a plan version fits the one message a start travels in. Checked when the
/// version is made and again when the watch receives it, so a workout that can be planned can always
/// be started. The limits on counts alone do not settle it: a name's size depends on its characters.
enum StartBudget {
    /// The most the start operation can take: every number at its longest, and each character of the
    /// body's base64 that the message has to escape ("/") counted. Where those fall shifts with the
    /// length of the numbers, so the bytes that can give one are counted instead.
    static func encodedBytes(_ plan: PlanRows) throws -> Int {
        var exercises: [PerformedExerciseRow] = []
        for planned in plan.exercises {
            var occurrences: [OccurrenceRow] = []
            for ordinal in 1...max(1, planned.warmupSets + planned.workingSets) {
                let kind: SlotKind = ordinal <= planned.warmupSets ? .warmup : .working
                occurrences.append(OccurrenceRow(id: UUID(), ordinal: ordinal, kind: kind))
            }
            exercises.append(PerformedExerciseRow(
                id: UUID(), plannedExerciseID: planned.id, position: planned.position,
                exerciseKey: planned.exerciseKey, equipmentKey: planned.equipmentKey,
                loadConvention: planned.loadConvention, implementCount: planned.implementCount,
                restSeconds: planned.restSeconds, occurrences: occurrences))
        }
        let body = StartWorkoutBody(
            startedAtMs: Int64.max, plannedSessionID: plan.session.id, plan: plan, exercises: exercises)
        let bytes = try BodyCoding.encode(body)
        let empty = WorkoutOperation(
            operationID: UUID(), senderInstallationID: UUID(), senderEpoch: UUID(), sequence: Int64.max,
            writerGeneration: Int64.max, workoutID: UUID(), kind: .startWorkout, body: Data())
        let escapes = bytes.filter { byte -> Bool in byte & 0x3F == 0x3F || byte >= 0xC0 }.count
        return try LinkWire.encode(.operation(empty)).count + (bytes.count + 2) / 3 * 4 + escapes
    }

    /// False as well when it cannot be encoded at all.
    static func fits(_ plan: PlanRows) -> Bool {
        guard let bytes = try? encodedBytes(plan) else { return false }
        return bytes <= LinkWire.maximumOperationBytes
    }
}
