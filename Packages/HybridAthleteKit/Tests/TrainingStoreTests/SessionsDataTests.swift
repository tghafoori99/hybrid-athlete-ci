import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-01a host tests: the three-exercise synthetic plan, extra sets, edits after finishing, "+30 s"
/// on the rest, the summary per exercise and per workout, the phone's ingest of the new kind and
/// the v2-to-v3 migration. Linux and macOS; no device.
final class SessionsDataTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func path(_ name: String) -> String {
        dir.appendingPathComponent("\(name).sqlite").path
    }

    private func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1)
    }

    /// The version 1 plan's seed token on the owner's devices since 2 December.
    private let versionOneSeedToken = UUID(uuidString: "5EED0000-0000-4000-8000-000000000001")!

    /// A Gym A workout on a watch store, with its slots by exercise.
    private struct GymA {
        let store: AppDatabase
        let started: StartedWorkout

        var workoutID: UUID { started.workoutID }
        var bench: UUID { started.exercises[0].performedExerciseID }
        var row: UUID { started.exercises[1].performedExerciseID }
        var press: UUID { started.exercises[2].performedExerciseID }

        func slots(_ exercise: Int, _ kind: SlotKind = .working) -> [UUID] {
            started.exercises[exercise].slots.filter { slot -> Bool in slot.kind == kind }
                .map { slot -> UUID in slot.occurrenceID }
        }

        static func start(_ store: AppDatabase, nowMs: Int64 = 500) throws -> GymA {
            let seeded = try store.seedSyntheticPlan(token: UUID(), plan: .gymA)
            return GymA(
                store: store,
                started: try store.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: nowMs))
        }

        @discardableResult
        func log(_ slot: UUID, _ weight: Int64, _ reps: Int64, rir: Int64? = 2, nowMs: Int64 = 1_000) throws -> SetRecord {
            try store.confirmSet(
                token: UUID(), occurrenceID: slot, values: SetValues(weightGrams: weight, reps: reps, rir: rir), nowMs: nowMs)
        }

        func summary(_ exercise: Int) throws -> ExerciseSummary {
            try store.summary(workoutID: workoutID).exercises[exercise]
        }
    }

    /// Ingests `operations` once each, in order, without acknowledging on the watch.
    private func deliver(_ operations: [WorkoutOperation], to phone: AppDatabase, nowMs: Int64 = 50) throws {
        for operation in operations { _ = try phone.ingest(operation, nowMs: nowMs) }
    }

    /// Offers every operation again until none is deferred, each pass in a new random order
    /// (never simply ascending): what the watch's pending list does when deliveries overtake each
    /// other. A refusal fails the test unless `refusals` names that operation. Fails if the phone
    /// does not settle.
    private func settle(
        _ operations: [WorkoutOperation], on phone: AppDatabase, seed: UInt64 = 7, refusals: Set<UUID> = [],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        var random = SplitMix64(state: seed)
        for _ in 0...(operations.count * 4) {
            var waiting = false
            for operation in operations.shuffled(using: &random) {
                let receipt = try phone.ingest(operation, nowMs: 90)
                switch receipt.disposition {
                case .applied:
                    break
                case .deferred:
                    waiting = true
                case .refused:
                    if !refusals.contains(operation.operationID) {
                        XCTFail("\(operation.kind) \(operation.sequence) was refused: \(receipt.reason)", file: file, line: line)
                        return
                    }
                }
            }
            if !waiting { return }
        }
        XCTFail("the phone never settled", file: file, line: line)
    }

    /// The watch's link, modelled: any pending operation, picked at random (so retries of
    /// deferred ones come in no particular order, some twice), is ingested and its receipt
    /// recorded on the watch, until nothing is pending. Every refusal fails the test.
    private func drain(
        _ watch: AppDatabase, into phone: AppDatabase, seed: UInt64, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        var random = SplitMix64(state: seed)
        for step in 1...2_000 {
            let pending = try watch.pendingOperations()
            if pending.isEmpty { return }
            let entry = pending[Int.random(in: 0..<pending.count, using: &random)]
            let receipt = try phone.ingest(entry.operation, nowMs: Int64(step))
            try watch.acknowledge(receipt, nowMs: Int64(step))
            if receipt.disposition == .refused {
                XCTFail("seed \(seed): \(entry.operation.kind) \(entry.operation.sequence) was refused: \(receipt.reason)",
                        file: file, line: line)
                return
            }
        }
        XCTFail("seed \(seed): the watch never settled", file: file, line: line)
    }

    // MARK: The Gym A plan

    func testGymAIsSeededBesideTheVersionOnePlanAndStartsAsTheNewest() throws {
        let watch = try open("watch", .watch)
        XCTAssertNil(try watch.newestPlannedSessionID())
        let versionOne = try watch.seedSyntheticPlan(token: versionOneSeedToken)
        XCTAssertEqual(try watch.newestPlannedSessionID(), versionOne.plannedSessionID, "only version 1 is stored")
        let planRowsBefore = try planRows(watch)

        let gymToken = UUID(uuidString: "5EED0000-0000-4000-8000-000000000002")!
        let gym = try watch.seedSyntheticPlan(token: gymToken, plan: .gymA)
        XCTAssertNotEqual(gym.plannedSessionID, versionOne.plannedSessionID)
        XCTAssertEqual(try watch.seedSyntheticPlan(token: gymToken, plan: .gymA), gym, "seeding is idempotent")
        XCTAssertEqual(try watch.seedSyntheticPlan(token: versionOneSeedToken), versionOne)
        XCTAssertThrowsError(try watch.seedSyntheticPlan(token: gymToken, plan: .benchPress)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertEqual(try watch.newestPlannedSessionID(), gym.plannedSessionID, "the newest programme version")
        let planRowsAfter = try planRows(watch)
        XCTAssertEqual(planRowsAfter.count, planRowsBefore.count + 4)
        XCTAssertTrue(planRowsBefore.allSatisfy { row -> Bool in planRowsAfter.contains(row) }, "the version 1 plan is untouched")

        let started = try watch.startWorkout(token: UUID(), plannedSessionID: gym.plannedSessionID, nowMs: 500)
        XCTAssertEqual(started.exercises.map(\.slots.count), [4, 3, 3])
        XCTAssertEqual(started.exercises[0].slots.map(\.kind), [.warmup, .working, .working, .working])
        XCTAssertEqual(started.exercises[1].slots.map(\.kind), [.working, .working, .working])
        let state = try watch.workoutState(workoutID: started.workoutID)
        XCTAssertEqual(state.exercises.map(\.exerciseKey), ["db-bench-press", "db-row", "db-shoulder-press"])
        XCTAssertEqual(state.exercises.map(\.loadConvention), [.perDumbbell, .perDumbbell, .perDumbbell])
        XCTAssertEqual(state.exercises.map(\.implementCount), [2, 2, 2])
        XCTAssertEqual(state.exercises.map(\.restSeconds), [120, 90, 90])
        XCTAssertEqual(state.exercises.map(\.suggestedWeightGrams), [28_000, 26_000, 18_000])
        XCTAssertEqual(state.exercises.map(\.suggestedReps), [8, 10, 10])
        XCTAssertEqual(state.exercises.map(\.repTargetLow), [8, 8, 8])
        XCTAssertEqual(state.exercises.map(\.repTargetHigh), [12, 12, 12])
        XCTAssertEqual(state.exercises.map(\.warmupSuggestedWeightGrams), [14_000, nil, nil])
        XCTAssertEqual(state.exercises.map(\.warmupSuggestedReps), [10, nil, nil])
        let summary = try watch.summary(workoutID: started.workoutID)
        XCTAssertEqual(summary.exercises.map(\.plannedSetCount), [3, 3, 3], "a warm-up is not a planned working set")
        XCTAssertFalse(summary.isComplete)
        XCTAssertEqual(summary.totalReps, 0)
        XCTAssertEqual(summary.volumeGramReps, 0)
    }

    private func planRows(_ store: AppDatabase) throws -> [DumpRow] {
        try store.dbQueue.read { db -> [DumpRow] in
            try DumpRow.fetchAll(db, "SELECT rowid AS row_id, * FROM planned_session ORDER BY rowid")
                + DumpRow.fetchAll(db, "SELECT rowid AS row_id, * FROM planned_exercise ORDER BY rowid")
        }
    }

    // MARK: F1. Extra sets

    func testAddSetMakesANewSlotAfterEveryOtherAndAnExtraNeverCompletes() throws {
        let watch = try open("watch", .watch)
        let gym = try GymA.start(watch)
        let planned = gym.started.exercises[0].slots.map(\.occurrenceID)

        // A voided planned set does not make its slot free for an added one.
        let voided = try gym.log(gym.slots(0)[0], 28_000, 10)
        _ = try watch.voidSet(token: UUID(), attemptID: voided.attemptID, expectedRevision: 1, nowMs: 1_100)

        let token = UUID()
        let extra = try watch.addSet(token: token, performedExerciseID: gym.bench, kind: .working, nowMs: 1_200)
        XCTAssertEqual(extra.ordinal, 5)
        XCTAssertEqual(extra.kind, .working)
        XCTAssertEqual(extra.workoutID, gym.workoutID)
        XCTAssertFalse(planned.contains(extra.occurrenceID), "a new ID, never a planned slot's")
        XCTAssertEqual(try watch.addSet(token: token, performedExerciseID: gym.bench, kind: .working, nowMs: 1_300), extra,
                       "a retry returns the first result")
        XCTAssertThrowsError(try watch.addSet(token: token, performedExerciseID: gym.bench, kind: .warmup)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertThrowsError(try watch.addSet(token: UUID(), performedExerciseID: UUID(), kind: .working)) {
            XCTAssertEqual($0 as? StoreError, .invalid("unknown exercise"))
        }
        let warmup = try watch.addSet(token: UUID(), performedExerciseID: gym.bench, kind: .warmup, nowMs: 1_400)
        XCTAssertEqual(warmup.ordinal, 6)
        let kinds = try watch.pendingOperations().map(\.operation.kind)
        XCTAssertEqual(Array(kinds.suffix(2)), [.addSet, .addSet], "each added slot is replicated once")

        // Two planned sets and two extra ones: counted, never complete.
        try gym.log(gym.slots(0)[1], 28_000, 9, nowMs: 2_000)
        try gym.log(gym.slots(0)[2], 28_000, 8, nowMs: 3_000)
        try gym.log(extra.occurrenceID, 28_000, 6, nowMs: 4_000)
        let second = try watch.addSet(token: UUID(), performedExerciseID: gym.bench, kind: .working, nowMs: 4_100)
        XCTAssertEqual(second.ordinal, 7)
        try gym.log(second.occurrenceID, 28_000, 5, nowMs: 5_000)
        try gym.log(warmup.occurrenceID, 14_000, 10, nowMs: 6_000)
        var bench = try gym.summary(0)
        XCTAssertEqual(bench.plannedSetCount, 3)
        XCTAssertEqual(bench.loggedPlannedSetCount, 2)
        XCTAssertEqual(bench.extraSets.map(\.occurrenceID), [extra.occurrenceID, second.occurrenceID])
        XCTAssertEqual(bench.sets.map(\.isExtra), [false, false, true, true])
        XCTAssertEqual(bench.sets.map(\.number), [2, 3, 4, 5], "numbered among the working slots")
        XCTAssertEqual(bench.totalReps, 28)
        XCTAssertEqual(bench.volumeGramReps, 28_000 * 2 * 28)
        XCTAssertFalse(bench.isComplete, "an extra set never stands in for a planned one")
        XCTAssertEqual(bench.progression, "INCOMPLETE_SESSION")
        XCTAssertEqual(bench.warmups.map(\.weightGrams), [14_000], "an added warm-up is listed")
        XCTAssertEqual(bench.warmups.map(\.isExtra), [true])
        XCTAssertEqual(bench.warmups.map(\.number), [2])

        try gym.log(gym.slots(0)[0], 28_000, 10, nowMs: 7_000)
        bench = try gym.summary(0)
        XCTAssertTrue(bench.isComplete)
        XCTAssertEqual(bench.loggedPlannedSetCount, 3)
        XCTAssertEqual(bench.totalReps, 38)
    }

    func testWarmUpsAreListedAndNeverCounted() throws {
        let watch = try open("watch", .watch)
        let gym = try GymA.start(watch)
        try gym.log(gym.slots(0, .warmup)[0], 14_000, 10, nowMs: 1_000)
        let bench = try gym.summary(0)
        XCTAssertEqual(bench.warmups.map(\.reps), [10])
        XCTAssertEqual(bench.warmups.map(\.number), [1])
        XCTAssertEqual(bench.sets, [])
        XCTAssertEqual(bench.totalReps, 0)
        XCTAssertEqual(bench.volumeGramReps, 0)
        XCTAssertEqual(bench.loggedPlannedSetCount, 0)
        XCTAssertFalse(bench.isComplete)
    }

    // MARK: F3. Edits after finishing

    func testEditsAndAForgottenSetAfterFinishingAreReplicatedWithoutARest() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let gym = try GymA.start(watch)
        let bench = try gym.log(gym.slots(0)[0], 28_000, 10, nowMs: 1_000)
        let row = try gym.log(gym.slots(1)[0], 26_000, 10, nowMs: 2_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: gym.workoutID, nowMs: 3_000)
        try sync(watch, phone)

        // A correction, a removal, an RIR-only correction and a forgotten set, all after finishing.
        _ = try watch.correctSet(
            token: UUID(), attemptID: bench.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 28_000, reps: 11, rir: 2), nowMs: 4_000)
        _ = try watch.correctSet(
            token: UUID(), attemptID: bench.attemptID, expectedRevision: 2,
            values: SetValues(weightGrams: 28_000, reps: 11, rir: 4), nowMs: 4_100)
        _ = try watch.voidSet(token: UUID(), attemptID: row.attemptID, expectedRevision: 1, nowMs: 4_200)
        let added = try watch.addSet(token: UUID(), performedExerciseID: gym.press, kind: .working, nowMs: 4_300)
        let forgotten = try gym.log(added.occurrenceID, 18_000, 10, nowMs: 4_400)
        XCTAssertNil(forgotten.restDeadlineMs, "no rest starts after finishing")
        let plannedForgotten = try gym.log(gym.slots(2)[0], 18_000, 9, nowMs: 4_500)
        XCTAssertNil(plannedForgotten.restDeadlineMs)
        XCTAssertNil(try watch.restTimer(workoutID: gym.workoutID))
        XCTAssertNil(try watch.activeWorkoutID(), "the workout stays finished")

        let watchSummary = try watch.summary(workoutID: gym.workoutID)
        XCTAssertEqual(watchSummary.status, .finished)
        XCTAssertEqual(watchSummary.exercises[0].sets.map(\.reps), [11])
        XCTAssertEqual(watchSummary.exercises[0].sets.map(\.rir), [4], "the RIR alone changed")
        XCTAssertEqual(watchSummary.exercises[1].sets, [])
        XCTAssertEqual(watchSummary.exercises[2].sets.map(\.reps), [9, 10])
        XCTAssertEqual(watchSummary.exercises[2].extraSets.map(\.reps), [10])

        XCTAssertEqual(
            try watch.pendingOperations().map(\.operation.kind),
            [.correctSet, .correctSet, .voidSet, .addSet, .confirmSet, .confirmSet])
        try sync(watch, phone)
        XCTAssertTrue(try watch.pendingOperations().isEmpty, "every edit was applied on the phone")
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), watchSummary)
        XCTAssertNil(try phone.restTimer(workoutID: gym.workoutID))
    }

    // MARK: F4. The phone's ingest and the oracle

    /// The brief's oracle, logged on the watch.
    private func logOracle(_ watch: AppDatabase) throws -> GymA {
        let gym = try GymA.start(watch, nowMs: 500)
        try gym.log(gym.slots(0, .warmup)[0], 14_000, 10, nowMs: 1_000)
        try gym.log(gym.slots(0)[0], 28_000, 10, nowMs: 2_000)
        try gym.log(gym.slots(0)[1], 28_000, 9, nowMs: 3_000)
        try gym.log(gym.slots(0)[2], 28_000, 8, nowMs: 4_000)
        let extra = try watch.addSet(token: UUID(), performedExerciseID: gym.bench, kind: .working, nowMs: 4_500)
        try gym.log(extra.occurrenceID, 28_000, 6, nowMs: 5_000)
        try gym.log(gym.slots(1)[0], 26_000, 10, nowMs: 6_000)
        try gym.log(gym.slots(1)[1], 26_000, 10, nowMs: 7_000)
        try gym.log(gym.slots(1)[2], 26_000, 9, nowMs: 8_000)
        try gym.log(gym.slots(2)[0], 18_000, 10, nowMs: 9_000)
        try gym.log(gym.slots(2)[1], 18_000, 9, nowMs: 10_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: gym.workoutID, nowMs: 11_000)
        return gym
    }

    private func assertOracle(_ summary: WorkoutSummary, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(summary.exercises.map(\.exerciseKey), ["db-bench-press", "db-row", "db-shoulder-press"], file: file, line: line)
        let bench = summary.exercises[0]
        XCTAssertEqual(bench.warmups.map(\.weightGrams), [14_000], file: file, line: line)
        XCTAssertEqual(bench.warmups.map(\.reps), [10], file: file, line: line)
        XCTAssertEqual(bench.sets.map(\.reps), [10, 9, 8, 6], file: file, line: line)
        XCTAssertEqual(bench.extraSets.map(\.reps), [6], file: file, line: line)
        XCTAssertEqual(bench.totalReps, 33, file: file, line: line)
        XCTAssertEqual(bench.volumeGramReps, 1_848_000, file: file, line: line)
        XCTAssertTrue(bench.isComplete, file: file, line: line)
        XCTAssertEqual(bench.progression, "REP_RANGE_TOP_NOT_MET", "judged on the planned sets", file: file, line: line)
        let row = summary.exercises[1]
        XCTAssertEqual(row.totalReps, 29, file: file, line: line)
        XCTAssertEqual(row.volumeGramReps, 1_508_000, file: file, line: line)
        XCTAssertTrue(row.isComplete, file: file, line: line)
        let press = summary.exercises[2]
        XCTAssertEqual(press.totalReps, 19, file: file, line: line)
        XCTAssertEqual(press.volumeGramReps, 684_000, file: file, line: line)
        XCTAssertEqual(press.loggedPlannedSetCount, 2, file: file, line: line)
        XCTAssertFalse(press.isComplete, "the third press set was not logged", file: file, line: line)
        XCTAssertEqual(summary.totalReps, 81, file: file, line: line)
        XCTAssertEqual(summary.volumeGramReps, 4_040_000, "4,040 kg·reps", file: file, line: line)
        XCTAssertFalse(summary.isComplete, file: file, line: line)
        XCTAssertEqual(summary.status, .finished, file: file, line: line)
    }

    func testTheOracleIsTheSameOnTheWatchAndOnPhonesInAnyOrderWithRepeats() throws {
        let watch = try open("watch", .watch)
        let gym = try logOracle(watch)
        let expected = try watch.summary(workoutID: gym.workoutID)
        assertOracle(expected)
        let operations = try watch.pendingOperations().map(\.operation)
        XCTAssertEqual(operations.count, 13)
        XCTAssertEqual(operations.filter { $0.kind == .addSet }.count, 1)

        // In order, on one phone.
        let inOrder = try open("phone-in-order", .phone)
        try deliver(operations, to: inOrder)
        XCTAssertEqual(try inOrder.summary(workoutID: gym.workoutID), expected)

        // In reverse with every operation twice, on another: everything waits, nothing is invented.
        let reversed = try open("phone-reversed", .phone)
        for operation in operations.reversed() {
            _ = try reversed.ingest(operation, nowMs: 10)
            _ = try reversed.ingest(operation, nowMs: 20)
        }
        XCTAssertEqual(try reversed.syncStatus().deferredCount, 12)
        try settle(operations, on: reversed, seed: 99)
        XCTAssertEqual(try reversed.summary(workoutID: gym.workoutID), expected)
        XCTAssertEqual(try reversed.syncStatus().deferredCount, 0)
        assertOracle(try reversed.summary(workoutID: gym.workoutID))

        for seed in UInt64(1)...12 {
            var random = SplitMix64(state: seed)
            let phone = try open("phone-\(seed)", .phone)
            try deliver((operations + operations).shuffled(using: &random), to: phone)
            try settle(operations, on: phone, seed: seed)
            XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), expected, "seed \(seed)")
            XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_occurrence_added"), 1, "seed \(seed)")
        }
    }

    func testAnExtraSetsAttemptBeforeItsAddSetWaitsAndIsThenApplied() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let gym = try GymA.start(watch)
        let added = try watch.addSet(token: UUID(), performedExerciseID: gym.row, kind: .working, nowMs: 1_000)
        let logged = try gym.log(added.occurrenceID, 26_000, 12, nowMs: 2_000)
        let operations = try watch.pendingOperations().map(\.operation)
        XCTAssertEqual(operations.map(\.kind), [.startWorkout, .addSet, .confirmSet])

        XCTAssertEqual(try phone.ingest(operations[0], nowMs: 10).reason, .committed)
        let early = try phone.ingest(operations[2], nowMs: 20)
        XCTAssertEqual(early.disposition, .deferred)
        XCTAssertEqual(early.reason, .missingSlot, "the slot may still be on its way")
        XCTAssertEqual(try phone.syncStatus().deferredCount, 1)
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID).exercises[1].sets, [])

        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 30).reason, .committed)
        XCTAssertEqual(try phone.ingest(operations[2], nowMs: 40).reason, .committed, "re-offered, now applied")
        XCTAssertEqual(try phone.ingest(operations[2], nowMs: 50).reason, .committed, "a repeat changes nothing")
        let summary = try phone.summary(workoutID: gym.workoutID)
        XCTAssertEqual(summary, try watch.summary(workoutID: gym.workoutID))
        XCTAssertEqual(summary.exercises[1].extraSets.map(\.attemptID), [logged.attemptID])
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)
    }

    func testTheIngestRefusesAnAddedSlotItCannotPlace() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let gym = try GymA.start(watch)
        let added = try watch.addSet(token: UUID(), performedExerciseID: gym.press, kind: .working, nowMs: 1_000)
        try sync(watch, phone)
        let addOperation = try addSetOperation(watch)

        // A second slot claiming an ordinal already taken.
        let taken = AddSetBody(occurrenceID: UUID(), performedExerciseID: gym.press, ordinal: added.ordinal, kind: .working)
        let competing = forge(addOperation, operationID: UUID(), sequence: 3, body: try encoded(taken))
        XCTAssertEqual(try phone.ingest(competing, nowMs: 10).reason, .staleOrCompeting)
        // A slot for an exercise of another workout.
        let stranger = AddSetBody(occurrenceID: UUID(), performedExerciseID: UUID(), ordinal: 9, kind: .working)
        XCTAssertEqual(
            try phone.ingest(forge(addOperation, operationID: UUID(), sequence: 4, body: try encoded(stranger)), nowMs: 11).reason,
            .invalid)
        // An ID already in use.
        let reused = AddSetBody(occurrenceID: gym.slots(0)[0], performedExerciseID: gym.press, ordinal: 10, kind: .working)
        XCTAssertEqual(
            try phone.ingest(forge(addOperation, operationID: UUID(), sequence: 5, body: try encoded(reused)), nowMs: 12).reason,
            .idReusedWithDifferentContent)
        // A set for a slot nobody added, once nothing earlier from the watch is missing.
        let confirmBody = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: UUID(), priorAttemptID: nil, values: lift(8), confirmedAtMs: 2_000)
        let stray = forge(addOperation, operationID: UUID(), sequence: 6, kind: .confirmSet, body: try encoded(confirmBody))
        XCTAssertEqual(try phone.ingest(stray, nowMs: 13).reason, .invalid, "nothing it could wait for is missing")
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), try watch.summary(workoutID: gym.workoutID))
    }

    /// The coordinator's blocker: start = 1, addSet = 2, the set on the added slot = 3, delivered
    /// 2, 1, 3, 2, 3. The addSet is deferred (no workout yet) when the start arrives, so every
    /// earlier sequence is here when the set comes: it must wait for that deferred addSet, not be
    /// refused.
    func testASetOnAnAddedSlotWaitsWhileItsAddSetIsDeferredInTheOrder21323() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let gym = try GymA.start(watch)
        let added = try watch.addSet(token: UUID(), performedExerciseID: gym.bench, kind: .working, nowMs: 1_000)
        try gym.log(added.occurrenceID, 28_000, 6, nowMs: 2_000)
        let operations = try watch.pendingOperations().map(\.operation)
        XCTAssertEqual(operations.map(\.kind), [.startWorkout, .addSet, .confirmSet])

        var reasons: [ReceiptReason] = []
        for (step, index) in [1, 0, 2, 1, 2].enumerated() {
            let receipt = try phone.ingest(operations[index], nowMs: Int64(10 + step))
            try watch.acknowledge(receipt, nowMs: Int64(20 + step))
            reasons.append(receipt.reason)
        }
        XCTAssertEqual(reasons, [.missingWorkout, .committed, .missingSlot, .committed, .committed])
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
        let status = try phone.syncStatus()
        XCTAssertEqual(status.deferredCount, 0)
        XCTAssertEqual(status.refusedCount, 0)
        XCTAssertEqual(status.missingCount, 0)
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), try watch.summary(workoutID: gym.workoutID))
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID).exercises[0].extraSets.map(\.reps), [6])
    }

    /// Deferred operations retried in no particular order (never simply ascending), every receipt
    /// recorded on the watch: nothing is refused, nothing stays deferred, and both devices hold
    /// the oracle.
    func testDeliveriesAndRetriesInAnyOrderLeaveNothingBlockedOrDeferred() throws {
        for seed in UInt64(1)...16 {
            let watch = try open("watch-\(seed)", .watch)
            let phone = try open("phone-\(seed)", .phone)
            let gym = try logOracle(watch)
            var random = SplitMix64(state: seed &* 31)
            // First every operation once, in a random order, before any retry.
            for entry in try watch.pendingOperations().shuffled(using: &random) {
                try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 5), nowMs: 6)
            }
            try drain(watch, into: phone, seed: seed)
            XCTAssertTrue(try watch.pendingOperations().isEmpty, "seed \(seed)")
            XCTAssertTrue(try watch.blockedOperations().isEmpty, "seed \(seed)")
            let status = try phone.syncStatus()
            XCTAssertEqual(status.deferredCount, 0, "seed \(seed)")
            XCTAssertEqual(status.refusedCount, 0, "seed \(seed)")
            XCTAssertEqual(status.missingCount, 0, "seed \(seed)")
            XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), try watch.summary(workoutID: gym.workoutID), "seed \(seed)")
        }
    }

    /// A refused addSet is a terminal refusal of the slot it would add: the set on that slot, and
    /// the correction of that set, are refused (parentRefused), durably, rather than deferred for
    /// ever; also when they arrived first and waited.
    func testARefusedAddSetRefusesTheSetOnItsSlotAndThatSetsCorrection() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let gym = try GymA.start(watch)
        let added = try watch.addSet(token: UUID(), performedExerciseID: gym.press, kind: .working, nowMs: 1_000)
        try sync(watch, phone)
        let addOperation = try addSetOperation(watch)

        // From the watch's writer: an addSet for an ordinal already taken (sequence 3), a set on
        // the slot it would add (4) and a correction of that set (5).
        let competing = AddSetBody(occurrenceID: UUID(), performedExerciseID: gym.press, ordinal: added.ordinal, kind: .working)
        let addition = forge(addOperation, operationID: UUID(), sequence: 3, body: try encoded(competing))
        let setBody = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: competing.occurrenceID, priorAttemptID: nil, values: lift(8), confirmedAtMs: 2_000)
        let extraSet = forge(addOperation, operationID: UUID(), sequence: 4, kind: .confirmSet, body: try encoded(setBody))
        let correctionBody = CorrectSetBody(
            attemptID: setBody.attemptID, occurrenceID: competing.occurrenceID, expectedRevision: 1, values: lift(7))
        let correction = forge(addOperation, operationID: UUID(), sequence: 5, kind: .correctSet, body: try encoded(correctionBody))

        XCTAssertEqual(try phone.ingest(correction, nowMs: 10).reason, .missingAttempt, "the set it corrects may still come")
        XCTAssertEqual(try phone.ingest(extraSet, nowMs: 11).reason, .missingSlot, "its slot may still come")
        XCTAssertEqual(try phone.ingest(addition, nowMs: 12).reason, .staleOrCompeting)
        XCTAssertEqual(try phone.ingest(extraSet, nowMs: 13).reason, .parentRefused, "its slot never will")
        XCTAssertEqual(try phone.ingest(correction, nowMs: 14).reason, .parentRefused, "nor the set it corrects")
        XCTAssertEqual(try phone.ingest(extraSet, nowMs: 15).reason, .parentRefused, "durably")
        let status = try phone.syncStatus()
        XCTAssertEqual(status.deferredCount, 0)
        XCTAssertEqual(status.refusedCount, 3)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM refused_parent"), 2)

        // Arriving after the refusal, another set on that slot is refused for the same reason.
        let lateBody = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: competing.occurrenceID, priorAttemptID: nil, values: lift(9), confirmedAtMs: 3_000)
        let late = forge(addOperation, operationID: UUID(), sequence: 6, kind: .confirmSet, body: try encoded(lateBody))
        XCTAssertEqual(try phone.ingest(late, nowMs: 16).reason, .parentRefused)
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), try watch.summary(workoutID: gym.workoutID))
    }

    /// Fix round 2, item 1. From the watch's installation and epoch but writer generation 2, a
    /// distinct addSet for slot S is refused (wrongWriter) and leaves no mark: the writer's own
    /// stream, delivered 3, 2, 3 after it, settles with nothing blocked or deferred. A mark of
    /// another kind, or of another generation, for S is never consulted either.
    func testAnotherWritersAddSetForASlotNeverRefusesTheWritersOwnSetOnIt() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let gym = try GymA.start(watch)
        let added = try watch.addSet(token: UUID(), performedExerciseID: gym.bench, kind: .working, nowMs: 1_000)
        try gym.log(added.occurrenceID, 28_000, 6, nowMs: 2_000)
        let operations = try watch.pendingOperations().map(\.operation)
        XCTAssertEqual(operations.map(\.kind), [.startWorkout, .addSet, .confirmSet])
        try watch.acknowledge(try phone.ingest(operations[0], nowMs: 10), nowMs: 11)

        // Numbered past anything the watch has sent, so it takes none of the writer's sequences.
        let foreign = forge(operations[1], operationID: UUID(), sequence: 9, generation: 2)
        XCTAssertEqual(try phone.ingest(foreign, nowMs: 12).reason, .wrongWriter)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM refused_parent"), 0, "a wrong writer leaves no mark")
        // Marks the writer's set must not match: another kind, and another generation.
        for (entity, generation) in [("attempt", Int64(1)), ("occurrence", Int64(2))] {
            try phone.rawWrite(
                """
                INSERT INTO refused_parent (entity, workout_id, sender_installation_id, sender_epoch, writer_generation,
                    entity_id, operation_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    entity, gym.workoutID.uuidString, foreign.senderInstallationID.uuidString,
                    foreign.senderEpoch.uuidString, generation, added.occurrenceID.uuidString, UUID().uuidString,
                ])
        }

        var reasons: [ReceiptReason] = []
        for (step, index) in [2, 1, 2].enumerated() {
            let receipt = try phone.ingest(operations[index], nowMs: Int64(20 + step))
            try watch.acknowledge(receipt, nowMs: Int64(30 + step))
            reasons.append(receipt.reason)
        }
        XCTAssertEqual(reasons, [.missingSlot, .committed, .committed])
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID), try watch.summary(workoutID: gym.workoutID))
        XCTAssertEqual(try phone.summary(workoutID: gym.workoutID).exercises[0].extraSets.map(\.reps), [6])
    }

    /// Fix round 2, item 3. The phone holds another payload under the ID of the watch's set, so
    /// that set is refused (idReusedWithDifferentContent): its correction is refused too, never
    /// deferred for ever.
    func testACorrectionOfASetRefusedForItsOperationIDIsRefused() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        try sync(watch, phone)
        let start = try XCTUnwrap(try watch.outbox(.acknowledged).last?.operation)
        let reusedToken = UUID()
        let other = try phone.ingest(forge(start, operationID: reusedToken, sender: UUID(), sequence: 1), nowMs: 15)
        XCTAssertEqual(other.disposition, .refused)

        let set = try watch.confirmSet(token: reusedToken, occurrenceID: workout.slots[0], values: lift(8), nowMs: 2_000)
        _ = try watch.correctSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, values: lift(7), nowMs: 3_000)
        let pending = try workout.pending()
        XCTAssertEqual(pending.map(\.kind), [.confirmSet, .correctSet])
        XCTAssertEqual(try phone.ingest(pending[1], nowMs: 20).reason, .missingAttempt, "the set it corrects may still come")
        XCTAssertEqual(try phone.ingest(pending[0], nowMs: 21).reason, .idReusedWithDifferentContent)
        XCTAssertEqual(try phone.ingest(pending[1], nowMs: 22).reason, .parentRefused, "it never will")
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)
    }

    /// Fix round 2, item 3. The void a re-log follows is refused (its sequence was taken): the
    /// re-log is refused too, never deferred for ever.
    func testAReLogWaitingForAVoidRefusedForItsSequenceIsRefused() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let set = try workout.confirm(0, reps: 8)
        _ = try watch.voidSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, nowMs: 2_000)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: workout.slots[0], values: lift(9), nowMs: 3_000)
        let operations = try workout.pending()
        XCTAssertEqual(operations.map(\.kind), [.startWorkout, .confirmSet, .voidSet, .confirmSet])
        try deliver(Array(operations[0...1]), to: phone, nowMs: 10)

        // From the watch's writer, an unreadable payload numbered as the void: it takes sequence 3.
        let taken = forge(operations[2], operationID: UUID(), kind: .correctSet, body: Data("{}".utf8))
        XCTAssertEqual(try phone.ingest(taken, nowMs: 11).reason, .invalid)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 12).reason, .missingPriorRevision, "the void may still come")
        XCTAssertEqual(try phone.ingest(operations[2], nowMs: 13).reason, .sequenceReused)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 14).reason, .parentRefused, "it never will")
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)
    }

    private func addSetOperation(_ watch: AppDatabase) throws -> WorkoutOperation {
        let all = try watch.dbQueue.read { db -> [Data] in
            try Data.fetchAll(db, sql: "SELECT wire FROM operation_outbox WHERE kind = 'addSet' ORDER BY sequence")
        }
        guard let wire = all.first, case .operation(let operation) = try LinkWire.decode(wire) else {
            throw StoreError.invalid("no addSet operation")
        }
        return operation
    }

    // MARK: F6. "+30 s"

    /// Fix round 2, item 5. A token that seeded a plan never extends a rest, and one spent on a
    /// "+30 s" never seeds a plan. Nothing is written either way, and each token still retries
    /// its own command.
    func testASeedTokenAndARestExtensionTokenAreNeverTheSameCommand() throws {
        let watch = try open("watch", .watch)
        let seedToken = UUID()
        let seeded = try watch.seedSyntheticPlan(token: seedToken, plan: .gymA)
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 500)
        let warmup = try XCTUnwrap(started.exercises[0].slots.first { slot -> Bool in slot.kind == .warmup })
        let logged = try watch.confirmSet(
            token: UUID(), occurrenceID: warmup.occurrenceID, values: SetValues(weightGrams: 14_000, reps: 10, rir: 2),
            nowMs: 1_000_000)
        // F3-01b: a warm-up's rest is the warm-up rest (D5, 1:00), set in the same transaction.
        let deadline = try XCTUnwrap(watch.restTimer(workoutID: started.workoutID)).deadlineMs
        XCTAssertEqual(deadline, 1_060_000)

        // A "+30 s" with the token that seeded the plan.
        XCTAssertThrowsError(try watch.extendRest(
            token: seedToken, workoutID: started.workoutID, attemptID: logged.attemptID, deadlineMs: deadline,
            nowMs: 1_010_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertEqual(try watch.restTimer(workoutID: started.workoutID)?.deadlineMs, deadline)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM rest_extension"), 0)

        // A plan seeded with the token of a "+30 s".
        let extensionToken = UUID()
        let extended = try watch.extendRest(
            token: extensionToken, workoutID: started.workoutID, attemptID: logged.attemptID, deadlineMs: deadline,
            nowMs: 1_020_000)
        let plans = try watch.rawCount("SELECT COUNT(*) FROM planned_session")
        XCTAssertThrowsError(try watch.seedSyntheticPlan(token: extensionToken, plan: .benchPress)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM planned_session"), plans)

        // Each token still retries its own command.
        XCTAssertEqual(try watch.seedSyntheticPlan(token: seedToken, plan: .gymA).plannedSessionID, seeded.plannedSessionID)
        XCTAssertEqual(try watch.extendRest(
            token: extensionToken, workoutID: started.workoutID, attemptID: logged.attemptID, deadlineMs: deadline,
            nowMs: 1_030_000), extended)
    }

    func testExtendRestOncePerTokenOnlyForTheCurrentRestAndDurably() throws {
        let watch = try open("watch", .watch)
        let gym = try GymA.start(watch)
        let logged = try gym.log(gym.slots(0)[0], 28_000, 10, nowMs: 1_000)
        XCTAssertEqual(logged.restDeadlineMs, 121_000)
        let operationsBefore = try watch.pendingOperations()
        let revisionBefore = try watch.summary(workoutID: gym.workoutID).dataRevision

        let token = UUID()
        let extended = try watch.extendRest(
            token: token, workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 121_000, nowMs: 50_000)
        XCTAssertEqual(extended, RestTimer(occurrenceID: gym.slots(0)[0], deadlineMs: 151_000))
        XCTAssertEqual(try watch.restTimer(workoutID: gym.workoutID)?.deadlineMs, 151_000)
        XCTAssertEqual(
            try watch.extendRest(
                token: token, workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 121_000, nowMs: 60_000),
            extended, "the same token extends once")
        XCTAssertEqual(try watch.restTimer(workoutID: gym.workoutID)?.deadlineMs, 151_000)
        XCTAssertThrowsError(try watch.extendRest(
            token: token, workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 151_000, nowMs: 60_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertThrowsError(try watch.extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 121_000, nowMs: 60_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("that rest is no longer the current one"), "drawn for the old end")
        }
        XCTAssertThrowsError(try watch.extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: UUID(), deadlineMs: 151_000, nowMs: 60_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("that rest is no longer the current one"), "another set")
        }
        // A rest already over is extended from now.
        let late = try watch.extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 151_000, nowMs: 200_000)
        XCTAssertEqual(late.deadlineMs, 230_000)

        XCTAssertEqual(try watch.pendingOperations(), operationsBefore, "not replicated: the phone holds no rest")
        XCTAssertEqual(try watch.summary(workoutID: gym.workoutID).dataRevision, revisionBefore)

        let reopened = try open("watch", .watch)
        XCTAssertEqual(try reopened.restTimer(workoutID: gym.workoutID)?.deadlineMs, 230_000, "durable")
        XCTAssertEqual(try reopened.rawCount("SELECT COUNT(*) FROM rest_extension"), 2)

        // A new set replaces the rest; the extension of the old one is refused.
        let next = try reopened.confirmSet(
            token: UUID(), occurrenceID: gym.slots(0)[1], values: lift(9), nowMs: 300_000)
        XCTAssertEqual(next.restDeadlineMs, 420_000)
        XCTAssertThrowsError(try reopened.extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 230_000, nowMs: 300_100))
        // Removing the set clears its rest, and there is nothing to extend.
        _ = try reopened.voidSet(token: UUID(), attemptID: next.attemptID, expectedRevision: 1, nowMs: 300_200)
        XCTAssertThrowsError(try reopened.extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: next.attemptID, deadlineMs: 420_000, nowMs: 300_300)) {
            XCTAssertEqual($0 as? StoreError, .conflict("that rest is no longer the current one"))
        }
        let again = try reopened.confirmSet(
            token: UUID(), occurrenceID: gym.slots(0)[1], values: lift(9), nowMs: 400_000)
        _ = try reopened.finishWorkout(token: UUID(), workoutID: gym.workoutID, nowMs: 400_100)
        XCTAssertThrowsError(try reopened.extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: again.attemptID, deadlineMs: 520_000, nowMs: 400_200)) {
            XCTAssertEqual($0 as? StoreError, .conflict("the workout is finished"))
        }
        XCTAssertThrowsError(try open("phone", .phone).extendRest(
            token: UUID(), workoutID: gym.workoutID, attemptID: again.attemptID, deadlineMs: 520_000, nowMs: 1))
    }

    /// One token is one command: a token spent on "+30 s" never becomes an operation, and one
    /// spent on an operation never extends a rest. Both are checked in the command's transaction;
    /// each token still retries its own command.
    func testOneTokenIsOneCommandAcrossOperationsAndRestExtensions() throws {
        let watch = try open("watch", .watch)
        let gym = try GymA.start(watch)
        let warmup = gym.slots(0, .warmup)[0]
        let logged = try gym.log(warmup, 14_000, 10, nowMs: 1_000_000)
        // F3-01b: a warm-up's rest is the warm-up rest (D5, 1:00), set in the same transaction.
        let deadline = try XCTUnwrap(watch.restTimer(workoutID: gym.workoutID)).deadlineMs
        XCTAssertEqual(deadline, 1_060_000)
        let extensionToken = UUID()
        let extended = try watch.extendRest(
            token: extensionToken, workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: deadline, nowMs: 1_010_000)
        XCTAssertEqual(extended.deadlineMs, 1_090_000)

        // An operation with the token of a "+30 s".
        let outbox = try watch.rawCount("SELECT COUNT(*) FROM operation_outbox")
        XCTAssertThrowsError(try watch.confirmSet(
            token: extensionToken, occurrenceID: gym.slots(0)[0], values: lift(10), nowMs: 1_020_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertThrowsError(try watch.addSet(token: extensionToken, performedExerciseID: gym.row, kind: .working, nowMs: 1_020_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertThrowsError(try watch.finishWorkout(token: extensionToken, workoutID: gym.workoutID, nowMs: 1_020_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM operation_outbox"), outbox)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_attempt"), 1)
        XCTAssertEqual(try watch.summary(workoutID: gym.workoutID).status, .active)

        // A "+30 s" with the token of an operation.
        XCTAssertThrowsError(try watch.extendRest(
            token: logged.operationID, workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: 1_090_000,
            nowMs: 1_030_000)) {
            XCTAssertEqual($0 as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertEqual(try watch.restTimer(workoutID: gym.workoutID)?.deadlineMs, 1_090_000)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM rest_extension"), 1)

        // Each token still retries its own command.
        XCTAssertEqual(try watch.extendRest(
            token: extensionToken, workoutID: gym.workoutID, attemptID: logged.attemptID, deadlineMs: deadline,
            nowMs: 1_040_000), extended)
        let again = try watch.confirmSet(
            token: logged.operationID, occurrenceID: warmup, values: SetValues(weightGrams: 14_000, reps: 10, rir: 2),
            nowMs: 1_050_000)
        XCTAssertEqual(again.attemptID, logged.attemptID)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM operation_outbox"), outbox)
    }

    /// The confirmation time travels in the operation. It is checked before anything is written,
    /// in either state of the workout: a refused call leaves the attempt, the outbox and the
    /// revisions as they were.
    func testASetWithAClockReadingOutOfRangeIsRefusedBeforeAnythingIsWritten() throws {
        let watch = try open("watch", .watch)
        let gym = try GymA.start(watch)
        func state() throws -> [Int] {
            [
                try watch.rawCount("SELECT COUNT(*) FROM set_attempt"),
                try watch.rawCount("SELECT COUNT(*) FROM operation_outbox"),
                try watch.rawCount("SELECT data_revision FROM store_state"),
                Int(try watch.summary(workoutID: gym.workoutID).dataRevision),
            ]
        }
        let active = try state()
        for nowMs in [Int64(-1), Int64.max - 1] {
            XCTAssertThrowsError(try watch.confirmSet(token: UUID(), occurrenceID: gym.slots(0)[0], values: lift(10), nowMs: nowMs)) {
                XCTAssertEqual($0 as? StoreError, .invalid("the clock reading is out of range"))
            }
        }
        XCTAssertEqual(try state(), active)

        _ = try watch.finishWorkout(token: UUID(), workoutID: gym.workoutID, nowMs: 2_000)
        let finished = try state()
        XCTAssertNotEqual(finished, active)
        XCTAssertThrowsError(try watch.confirmSet(token: UUID(), occurrenceID: gym.slots(0)[0], values: lift(10), nowMs: -1)) {
            XCTAssertEqual($0 as? StoreError, .invalid("the clock reading is out of range"), "no rest would start, yet it is checked")
        }
        XCTAssertEqual(try state(), finished)
        XCTAssertEqual(try watch.summary(workoutID: gym.workoutID).exercises[0].sets, [])
        XCTAssertNoThrow(try watch.confirmSet(token: UUID(), occurrenceID: gym.slots(0)[0], values: lift(10), nowMs: 3_000))
    }

    // MARK: F5. The v2-to-v3 migration

    /// The v1 and v2 tables, as the 2 December build wrote them.
    private func v2Tables(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%'
            ORDER BY name
            """)
    }

    /// Every row of every table in `tables`, with its rowid, in rowid order.
    private func dump(_ path: String, _ tables: [String]) throws -> [String: [DumpRow]] {
        let queue = try DatabaseQueue(path: path)
        return try queue.read { db -> [String: [DumpRow]] in
            var rows: [String: [DumpRow]] = [:]
            for table in tables {
                rows[table] = try DumpRow.fetchAll(db, "SELECT rowid AS row_id, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }

    /// A database at `target` with only the v1 and v2 migrations, holding every v1 and v2 row of
    /// `source`: what a store written by the 2 December build holds. Every row keeps its values;
    /// its rowid is copied explicitly and spread out (rowid × 1,000 + 7), so the migration must
    /// keep sparse rowids, not renumber them. A column that is the rowid (an INTEGER PRIMARY
    /// KEY) is copied as itself. The outbox's wire bytes are written as build 5 wrote them:
    /// version 1.
    private func makeVersionTwoCopy(of source: String, at target: String) throws -> [String] {
        let queue = try DatabaseQueue(path: target)
        try AppDatabase.migrator.migrate(queue, upTo: "v2-workout-sets-operations")
        return try queue.writeWithoutTransaction { db -> [String] in
            let tables = try v2Tables(db)
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [source])
            // The v2 migration writes the single `store_state` row; the source's replaces it.
            try db.inTransaction {
                for table in tables {
                    let columns = try Row.fetchAll(db, sql: "PRAGMA main.table_info(\"\(table)\")")
                    let names = columns.map { column -> String in column["name"] }
                    let keys = columns.filter { column -> Bool in (column["pk"] as Int) > 0 }
                    let keyIsRowid = keys.count == 1 && (keys[0]["type"] as String).uppercased() == "INTEGER"
                    let quoted = names.map { name -> String in "\"\(name)\"" }
                    let selected = names.map { name -> String in
                        guard table == "operation_outbox", name == "wire" else { return "\"\(name)\"" }
                        return #"CAST(replace(CAST(wire AS TEXT), '"version":2}', '"version":1}') AS BLOB)"#
                    }
                    let insertColumns = (keyIsRowid ? quoted : ["rowid"] + quoted).joined(separator: ", ")
                    let selectColumns = (keyIsRowid ? selected : ["rowid * 1000 + 7"] + selected).joined(separator: ", ")
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO main."\(table)" (\(insertColumns))
                        SELECT \(selectColumns) FROM source."\(table)" ORDER BY rowid
                        """)
                    let copied = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM main.\"\(table)\"") ?? -1
                    let original = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM source.\"\(table)\"") ?? -2
                    XCTAssertEqual(copied, original, table)
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            XCTAssertEqual(
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"),
                ["v1-installation-launch-probe", "v2-workout-sets-operations"])
            return tables
        }
    }

    /// Fix round 2, item 2. A build 5 phone holds a set it refused (its sequence was taken) and the
    /// correction of that set, waiting. Migrated, the phone marks the refused set (and not the
    /// one another installation sent), and the correction, offered again, is refused.
    func testABuildFivePhonesRefusedSetRefusesItsWaitingCorrectionOnceMigrated() throws {
        let phoneSource = path("source-phone")
        let correction: WorkoutOperation
        do {
            let watch = try open("watch", .watch)
            let phone = try AppDatabase(path: phoneSource, role: .phone, nowMs: 1)
            let workout = try WatchWorkout.start(watch)
            let set = try workout.confirm(0, reps: 8)
            _ = try watch.correctSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, values: lift(7), nowMs: 2_000)
            let operations = try workout.pending()
            XCTAssertEqual(operations.map(\.kind), [.startWorkout, .confirmSet, .correctSet])
            XCTAssertEqual(try phone.ingest(operations[0], nowMs: 10).reason, .committed)
            // From the watch's writer, an unreadable payload numbered as the set: it takes sequence 2.
            let taken = forge(operations[1], operationID: UUID(), kind: .correctSet, body: Data("{}".utf8))
            XCTAssertEqual(try phone.ingest(taken, nowMs: 11).reason, .invalid)
            // From another installation, a set: refused as wrongWriter.
            let foreignBody = ConfirmSetBody(
                attemptID: UUID(), occurrenceID: workout.slots[1], priorAttemptID: nil, values: lift(9), confirmedAtMs: 1_500)
            let foreign = forge(operations[1], operationID: UUID(), sender: UUID(), sequence: 1, body: try encoded(foreignBody))
            XCTAssertEqual(try phone.ingest(foreign, nowMs: 12).reason, .wrongWriter)
            XCTAssertEqual(try phone.ingest(operations[2], nowMs: 13).reason, .missingAttempt)
            XCTAssertEqual(try phone.ingest(operations[1], nowMs: 14).reason, .sequenceReused)
            correction = operations[2]
        }
        let target = path("phone-v2")
        let tables = try makeVersionTwoCopy(of: phoneSource, at: target)
        XCTAssertFalse(tables.contains("refused_parent"), "build 5 has no marks")

        let migrated = try AppDatabase(path: target, role: .phone, nowMs: 2)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM refused_parent"), 1)
        XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM refused_parent WHERE entity = 'attempt'"), 1)
        XCTAssertEqual(try migrated.syncStatus().deferredCount, 1)
        XCTAssertEqual(try migrated.ingest(correction, nowMs: 20).reason, .parentRefused)
        XCTAssertEqual(try migrated.syncStatus().deferredCount, 0)
    }

    func testAVersionTwoStoreWithFinishedWorkoutsMigratesWithEveryRowUnchanged() throws {
        let watchSource = path("source-watch")
        let phoneSource = path("source-phone")
        let workoutIDs: [UUID]
        let watchIdentity: InstallationIdentity
        let phoneIdentity: InstallationIdentity
        let versionOne: SeededPlan
        var summaries: [WorkoutSummary] = []
        let pending: [OutboxEntry]
        let blocked: [OutboxEntry]
        let phoneRead: LatestWorkoutRead
        do {
            // What the owner's devices hold: the version 1 plan, finished workouts with a
            // correction, a void and a re-log, a probe ping, an acknowledged history, operations
            // the phone refused (one from another writer, one reusing a sequence), an operation
            // the watch holds blocked, one the phone holds deferred whose receiver the watch has
            // recorded, and others still pending.
            let watch = try AppDatabase(path: watchSource, role: .watch, nowMs: 1)
            let phone = try AppDatabase(path: phoneSource, role: .phone, nowMs: 1)
            watchIdentity = watch.identity
            phoneIdentity = phone.identity
            _ = try watch.recordLaunch(build: "0.1.0 (5)", nowMs: 2)
            _ = try phone.recordLaunch(build: "0.1.0 (5)", nowMs: 2)
            let ping = try watch.createPing(nowMs: 3)
            _ = try watch.acknowledge(try phone.receive(ping, nowMs: 4), nowMs: 5)
            _ = try watch.createPing(nowMs: 6)
            versionOne = try watch.seedSyntheticPlan(token: versionOneSeedToken)

            let first = try watch.startWorkout(token: UUID(), plannedSessionID: versionOne.plannedSessionID, nowMs: 1_000)
            let firstSlots = first.exercises[0].slots.map(\.occurrenceID)
            let a = try watch.confirmSet(token: UUID(), occurrenceID: firstSlots[0], values: lift(10), nowMs: 2_000)
            _ = try watch.confirmSet(token: UUID(), occurrenceID: firstSlots[1], values: lift(9), nowMs: 3_000)
            let c = try watch.confirmSet(token: UUID(), occurrenceID: firstSlots[2], values: lift(8), nowMs: 4_000)
            _ = try watch.correctSet(token: UUID(), attemptID: a.attemptID, expectedRevision: 1, values: lift(10, rir: 3), nowMs: 5_000)
            _ = try watch.voidSet(token: UUID(), attemptID: c.attemptID, expectedRevision: 1, nowMs: 6_000)
            _ = try watch.confirmSet(token: UUID(), occurrenceID: firstSlots[2], values: lift(7), nowMs: 7_000)
            _ = try watch.finishWorkout(token: UUID(), workoutID: first.workoutID, nowMs: 8_000)
            for entry in try watch.pendingOperations() {
                try watch.acknowledge(try phone.ingest(entry.operation, nowMs: entry.operation.sequence * 100), nowMs: 9_000)
            }
            // An operation from a writer that is not the workout's: refused, and kept on the phone.
            // Its ID is one the watch uses later, so the watch's own operation is refused too.
            let reusedToken = UUID()
            let faulty = CorrectSetBody(
                attemptID: c.attemptID, occurrenceID: firstSlots[2], expectedRevision: 2, values: lift(6))
            let last = try XCTUnwrap(try watch.outbox(.acknowledged).last?.operation)
            XCTAssertEqual(
                try phone.ingest(
                    forge(last, operationID: reusedToken, sender: UUID(), sequence: 1, kind: .correctSet, body: try encoded(faulty)),
                    nowMs: 9_500).reason,
                .wrongWriter)
            // An operation of the watch's writer reusing its sequence 1: refused, kept beside it.
            XCTAssertEqual(
                try phone.ingest(
                    forge(last, operationID: UUID(), sequence: 1, kind: .correctSet, body: try encoded(faulty)),
                    nowMs: 9_600).reason,
                .sequenceReused)

            let second = try watch.startWorkout(token: UUID(), plannedSessionID: versionOne.plannedSessionID, nowMs: 10_000)
            let secondSlots = second.exercises[0].slots.map(\.occurrenceID)
            _ = try watch.confirmSet(token: UUID(), occurrenceID: secondSlots[0], values: lift(10), nowMs: 11_000)
            for entry in try watch.pendingOperations() {
                try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 11_500), nowMs: 11_600)
            }
            // The phone refuses this set (its operation ID is taken): the watch holds it blocked.
            let refusedSet = try watch.confirmSet(token: reusedToken, occurrenceID: secondSlots[2], values: lift(8), nowMs: 11_700)
            let refusal = try phone.ingest(try XCTUnwrap(try watch.pendingOperations().first).operation, nowMs: 11_800)
            XCTAssertEqual(refusal.reason, .idReusedWithDifferentContent)
            XCTAssertEqual(refusal.operationID, refusedSet.operationID)
            XCTAssertTrue(try watch.acknowledge(refusal, nowMs: 11_900))
            let b = try watch.confirmSet(token: UUID(), occurrenceID: secondSlots[1], values: lift(9), nowMs: 12_000)
            _ = try watch.correctSet(token: UUID(), attemptID: b.attemptID, expectedRevision: 1, values: lift(9, rir: 1), nowMs: 12_500)
            _ = try watch.finishWorkout(token: UUID(), workoutID: second.workoutID, nowMs: 13_000)
            // The correction reaches the phone before the set it corrects: deferred there, and the
            // watch records the phone as its receiver.
            let correction = try XCTUnwrap(try watch.pendingOperations().first { $0.operation.kind == .correctSet })
            let deferral = try phone.ingest(correction.operation, nowMs: 13_500)
            XCTAssertEqual(deferral.reason, .missingAttempt)
            XCTAssertFalse(try watch.acknowledge(deferral, nowMs: 13_600))

            workoutIDs = [first.workoutID, second.workoutID]
            for workoutID in workoutIDs { summaries.append(try watch.summary(workoutID: workoutID)) }
            pending = try watch.pendingOperations()
            blocked = try watch.blockedOperations()
            phoneRead = try phone.latestWorkoutRead()
            XCTAssertEqual(pending.count, 3)
            XCTAssertEqual(phoneRead.sync.deferredCount, 1)
            XCTAssertEqual(phoneRead.sync.refusedCount, 2)
            XCTAssertEqual(blocked.count, 1)
        }

        // The 2 December build's files: v1 and v2 only, the same rows.
        let watchPath = path("watch")
        let phonePath = path("phone")
        let watchTables = try makeVersionTwoCopy(of: watchSource, at: watchPath)
        let phoneTables = try makeVersionTwoCopy(of: phoneSource, at: phonePath)
        XCTAssertEqual(watchTables, phoneTables)
        for table in ["installation", "launch", "probe_outbound", "probe_inbound", "planned_session", "workout",
                      "set_attempt", "operation_outbox", "operation_inbox", "sender_progress", "refused_start"] {
            XCTAssertTrue(watchTables.contains(table), table)
        }
        let watchBefore = try dump(watchPath, watchTables)
        let phoneBefore = try dump(phonePath, phoneTables)
        // Totals worked out from the scenario above, not read back from it. Watch: workouts 1
        // and 2; sets a, the second, c (voided), its re-log, then the first of workout 2, the
        // refused one and b; operations 1 to 10 acknowledged, 11 blocked, 12 to 14 pending (13,
        // the correction, with its receiver recorded). Phone: operations 1 to 10 applied, the
        // other writer's and the reused sequence refused, 13 deferred; 11 never stored (its ID
        // was taken).
        let expectedWatch: [String: Int] = [
            "SELECT COUNT(*) FROM workout": 2,
            "SELECT COUNT(*) FROM set_attempt": 7,
            "SELECT COUNT(*) FROM set_attempt WHERE status = 'voided'": 1,
            "SELECT COUNT(*) FROM operation_outbox": 14,
            "SELECT COUNT(*) FROM operation_outbox WHERE status = 'acknowledged'": 10,
            "SELECT COUNT(*) FROM operation_outbox WHERE status = 'blocked'": 1,
            "SELECT COUNT(*) FROM operation_outbox WHERE status = 'pending'": 3,
            "SELECT COUNT(*) FROM operation_outbox WHERE status = 'pending' AND receiver_installation_id IS NOT NULL": 1,
            "SELECT COUNT(*) FROM operation_outbox WHERE CAST(wire AS TEXT) LIKE '%\"version\":1}'": 14,
            "SELECT COUNT(*) FROM probe_outbound": 2,
            "SELECT MIN(rowid) FROM operation_outbox": 1_007,
            "SELECT MAX(rowid) FROM operation_outbox": 14_007,
        ]
        let expectedPhone: [String: Int] = [
            "SELECT COUNT(*) FROM workout": 2,
            "SELECT COUNT(*) FROM set_attempt": 5,
            "SELECT COUNT(*) FROM operation_inbox": 13,
            "SELECT COUNT(*) FROM operation_inbox WHERE disposition = 'applied'": 10,
            "SELECT COUNT(*) FROM operation_inbox WHERE disposition = 'refused'": 2,
            "SELECT COUNT(*) FROM operation_inbox WHERE disposition = 'deferred'": 1,
            "SELECT COUNT(*) FROM operation_inbox WHERE reason = 'sequenceReused'": 1,
            "SELECT COUNT(*) FROM (SELECT sender_installation_id, sequence FROM operation_inbox GROUP BY 1, 2 HAVING COUNT(*) = 2)": 1,
            "SELECT COUNT(*) FROM sender_progress": 2,
            "SELECT COUNT(*) FROM probe_inbound": 1,
            "SELECT MIN(rowid) FROM operation_inbox": 1_007,
            "SELECT MAX(rowid) FROM operation_inbox": 13_007,
        ]
        func counts(_ path: String, _ queries: [String: Int]) throws -> [String: Int] {
            let queue = try DatabaseQueue(path: path)
            return try queue.read { db -> [String: Int] in
                var found: [String: Int] = [:]
                for query in queries.keys { found[query] = try Int.fetchOne(db, sql: query) ?? -1 }
                return found
            }
        }
        XCTAssertEqual(try counts(watchPath, expectedWatch), expectedWatch)
        XCTAssertEqual(try counts(phonePath, expectedPhone), expectedPhone)

        // The F3-01a build opens them.
        let watch = try AppDatabase(path: watchPath, role: .watch, nowMs: 20_000)
        let phone = try AppDatabase(path: phonePath, role: .phone, nowMs: 20_000)
        XCTAssertEqual(try dump(watchPath, watchTables), watchBefore, "no v1 or v2 row of the watch changed")
        XCTAssertEqual(try dump(phonePath, phoneTables), phoneBefore, "no v1 or v2 row of the phone changed")
        XCTAssertEqual(try counts(watchPath, expectedWatch), expectedWatch)
        XCTAssertEqual(try counts(phonePath, expectedPhone), expectedPhone)
        XCTAssertEqual(watch.identity, watchIdentity)
        XCTAssertEqual(phone.identity, phoneIdentity)
        let launches = try watch.launchSummary()
        XCTAssertEqual(launches.launchCount, 1)
        XCTAssertEqual(launches.builds, ["0.1.0 (5)"])
        XCTAssertEqual(
            launches.appliedMigrations,
            ["v1-installation-launch-probe", "v2-workout-sets-operations", "v3-sessions-extra-sets-rest",
             "v4-watch-settings-warmup-rest", "v5-watch-health-workout", "v6-session-figures", "v7-plan-library",
             "v8-health-runs", "v9-bjj-sessions", "v10-session-effort", "v11-training-block", "v12-workout-changes", "v13-recovery", "v14-planned-runs", "v15-adapting-plan", "v16-block-review", "v17-typical-effort"])
        XCTAssertEqual(try watch.pendingPings().count, 1)
        for (index, workoutID) in workoutIDs.enumerated() {
            XCTAssertEqual(try watch.summary(workoutID: workoutID), summaries[index])
        }
        // The same operations; their stored bytes are build 5's (version 1), which this build reads.
        XCTAssertEqual(try watch.pendingOperations().map(\.operation), pending.map(\.operation))
        XCTAssertEqual(try watch.blockedOperations().map(\.operation), blocked.map(\.operation))
        XCTAssertEqual(try watch.blockedOperations().map(\.reason), [.idReusedWithDifferentContent])
        for entry in try watch.pendingOperations() + watch.blockedOperations() {
            XCTAssertEqual(try LinkWire.decodeVersioned(entry.wire).version, 1)
        }
        XCTAssertEqual(try phone.latestWorkoutRead(), phoneRead)
        for store in [watch, phone] {
            try store.dbQueue.read { db -> Void in
                XCTAssertEqual(try String.fetchAll(db, sql: "PRAGMA integrity_check"), ["ok"])
                XCTAssertEqual(try DumpRow.fetchAll(db, "PRAGMA foreign_key_check"), [])
                let objects = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('trigger', 'index')")
                for name in ["operation_outbox_settled_is_final", "operation_outbox_no_delete",
                             "operation_inbox_decided_is_final", "operation_inbox_one_per_sender_sequence"] {
                    XCTAssertTrue(objects.contains(name), name)
                }
            }
        }
        // The rebuilt tables keep their rules.
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM operation_outbox"))
        XCTAssertThrowsError(try watch.rawWrite("UPDATE operation_outbox SET status = 'pending' WHERE status = 'acknowledged'"))
        XCTAssertThrowsError(try phone.rawWrite("UPDATE operation_inbox SET received_at_ms = 0 WHERE disposition = 'applied'"))
        XCTAssertThrowsError(try phone.rawWrite("UPDATE operation_inbox SET received_at_ms = 0 WHERE disposition = 'refused'"))

        // Delivery resumes: the pending operations arrive and the deferred one is applied.
        try sync(watch, phone)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)
        XCTAssertTrue(try watch.blockedOperations().count == 1, "the blocked set stays blocked")
        XCTAssertEqual(try watch.summary(workoutID: workoutIDs[1]).exercises[0].sets.map(\.reps), [10, 9, 8])
        XCTAssertEqual(try phone.summary(workoutID: workoutIDs[1]).exercises[0].sets.map(\.reps), [10, 9], "never the refused set")
        XCTAssertEqual(try phone.summary(workoutID: workoutIDs[1]).exercises[0].sets.map(\.rir), [2, 1])

        // The version 1 plan seeds again to itself and is the one started while nothing is newer.
        XCTAssertEqual(try watch.seedSyntheticPlan(token: versionOneSeedToken), versionOne)
        XCTAssertEqual(try watch.newestPlannedSessionID(), versionOne.plannedSessionID)
        let plansBefore = try planRows(watch)
        let gym = try watch.seedSyntheticPlan(token: UUID(uuidString: "5EED0000-0000-4000-8000-000000000002")!, plan: .gymA)
        let plansAfter = try planRows(watch)
        XCTAssertTrue(plansBefore.allSatisfy { row -> Bool in plansAfter.contains(row) }, "the version 1 plan is untouched")
        XCTAssertEqual(try watch.newestPlannedSessionID(), gym.plannedSessionID)
        let third = try watch.startWorkout(token: UUID(), plannedSessionID: gym.plannedSessionID, nowMs: 30_000)
        let added = try watch.addSet(token: UUID(), performedExerciseID: third.exercises[2].performedExerciseID, kind: .working, nowMs: 31_000)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: added.occurrenceID, values: lift(10, weight: 18_000), nowMs: 32_000)
        try sync(watch, phone)
        XCTAssertEqual(try phone.summary(workoutID: third.workoutID), try watch.summary(workoutID: third.workoutID))
        XCTAssertEqual(try phone.summary(workoutID: workoutIDs[0]), summaries[0], "the earlier workout is as it was")
    }

    /// Delivers every pending operation to the phone in sequence order and records the receipts.
    private func sync(_ watch: AppDatabase, _ phone: AppDatabase) throws {
        for entry in try watch.pendingOperations() {
            try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
        }
    }
}

/// One row as plain values: its column names and its values, in order.
struct DumpRow: Equatable, Sendable {
    let columns: [String]
    let values: [DatabaseValue]

    static func fetchAll(_ db: Database, _ sql: String) throws -> [DumpRow] {
        try Row.fetchAll(db, sql: sql).map { row -> DumpRow in
            DumpRow(columns: Array(row.columnNames), values: Array(row.databaseValues))
        }
    }
}
