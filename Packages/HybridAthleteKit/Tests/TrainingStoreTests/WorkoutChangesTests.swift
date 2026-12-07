import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-03 host tests for swap, skip, do later, do now, leaving out and undo in the store (S1 to S8
/// and S10). Synthetic data; Linux and macOS; no device.
final class WorkoutChangesTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    private let machine = SwapOption(
        id: "machine-press", name: "Machine press", equipmentKey: "stack-machine", loadConvention: .machineStack,
        loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)

    /// A started workout of three exercises: one warm-up and 3 sets, 3 sets, 3 sets.
    private func begin(_ store: AppDatabase) throws -> WatchWorkout {
        try WatchWorkout.start(store, plan: .gymA)
    }

    private func exercise(_ workout: WatchWorkout, _ index: Int) -> UUID {
        workout.started.exercises[index].performedExerciseID
    }

    private func working(_ workout: WatchWorkout, _ index: Int) -> [UUID] {
        workout.started.exercises[index].slots.filter { slot -> Bool in slot.kind == .working }
            .map { slot -> UUID in slot.occurrenceID }
    }

    @discardableResult
    private func change(
        _ workout: WatchWorkout, _ request: WorkoutChangeRequest, shown: UUID?, token: UUID = UUID()
    ) throws -> WorkoutChange {
        try workout.store.changeWorkout(
            token: token, workoutID: workout.workoutID, request, shownExerciseID: shown, nowMs: 2_000)
    }

    private func openWorking(_ store: AppDatabase, _ workout: WatchWorkout, _ exerciseID: UUID) throws -> [UUID] {
        let state = try store.workoutState(workoutID: workout.workoutID)
        let item = state.exercises.first { item -> Bool in item.performedExerciseID == exerciseID }
        return (item?.slots ?? []).filter { slot -> Bool in slot.kind == .working && slot.live == nil }
            .map { slot -> UUID in slot.occurrenceID }
    }

    private func rows(_ store: AppDatabase, _ tables: [String]) throws -> [[DumpRow]] {
        let all = try dumpAll(store)
        return tables.map { table -> [DumpRow] in all[table] ?? [] }
    }

    private let setTables = ["set_attempt", "confirm_rest"]
    private let planTables = [
        "planned_session", "planned_exercise", "planned_exercise_detail",
        "planned_warmup_suggestion", "plan_version",
    ]

    private func supportEverything(_ watch: AppDatabase, _ phone: AppDatabase) throws {
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 5)
    }

    // MARK: S1, S2, S5

    func testASwapGivesTheSetsThatAreLeftAndKeepsEveryLoggedSetAndThePlan() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let logged = try workout.confirm(0, reps: 10)
        let sets = try rows(watch, setTables)
        let plans = try rows(watch, planTables)
        let outbox = try watch.rawCount("SELECT COUNT(*) FROM operation_outbox")

        let token = UUID()
        let swap = try change(workout, .swap(exerciseID: bench, option: machine), shown: bench, token: token)
        let state = try watch.workoutState(workoutID: workout.workoutID)
        XCTAssertEqual(state.exercises.map(\.exerciseKey), ["db-bench-press", "machine-press", "db-row", "db-shoulder-press"])
        let new = state.exercises[1]
        XCTAssertEqual(swap.currentExerciseID, new.performedExerciseID)
        XCTAssertEqual(state.exercises[0].change.swappedFor, new.performedExerciseID)
        XCTAssertEqual(new.change.standsInFor, bench)
        XCTAssertEqual(new.slots.map(\.kind), [.working, .working], "the two that were left, no warm-up")
        XCTAssertEqual(new.exerciseName, "Machine press")
        XCTAssertEqual(new.restSeconds, 75)
        XCTAssertEqual([new.repTargetLow, new.repTargetHigh], [10, 15])
        XCTAssertEqual(new.loadStepGrams, 5_000)
        XCTAssertNil(new.suggestedWeightGrams, "never converted from another exercise")
        XCTAssertEqual(state.exercises[0].slots.map(\.occurrenceID), [working(workout, 0)[0]], "only the logged set")
        XCTAssertEqual(state.exercises[0].slots[0].live?.attemptID, logged.attemptID)

        XCTAssertEqual(try rows(watch, setTables), sets, "no set changed")
        XCTAssertEqual(try rows(watch, planTables), plans, "the plan is not changed")
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM operation_outbox"), outbox + 1, "one operation")

        // A repeated tap returns the first result and writes nothing.
        let all = try dumpAll(watch)
        XCTAssertEqual(try change(workout, .swap(exerciseID: bench, option: machine), shown: bench, token: token), swap)
        XCTAssertEqual(try dumpAll(watch), all)
        XCTAssertTrue(isConflict { try self.change(workout, .skip(exerciseID: self.exercise(workout, 1)), shown: bench, token: token) })
        XCTAssertEqual(try dumpAll(watch), all)

        // The next workout starts from the plan.
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 3_000)
        let next = try watch.startWorkout(token: UUID(), plannedSessionID: workout.plan.plannedSessionID, nowMs: 4_000)
        let nextState = try watch.workoutState(workoutID: next.workoutID)
        XCTAssertEqual(nextState.exercises.map(\.exerciseKey), ["db-bench-press", "db-row", "db-shoulder-press"])
        XCTAssertTrue(nextState.exercises.allSatisfy { item -> Bool in item.change == .none })
    }

    func testEveryChangeLeavesTheLoggedSetsWhereTheyAre() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let row = exercise(workout, 1)
        let press = exercise(workout, 2)
        try workout.confirm(0, reps: 10)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: working(workout, 1)[0], values: lift(9), nowMs: 1_001)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: working(workout, 2)[0], values: lift(8), nowMs: 1_002)
        let sets = try rows(watch, setTables)
        let owners = "SELECT COUNT(*) FROM set_occurrence"
        let slotCount = try watch.rawCount(owners)

        try change(workout, .later(exerciseID: bench), shown: bench)
        try change(workout, .skip(exerciseID: row), shown: row)
        try change(workout, .leaveOut(slots: [working(workout, 2)[2]]), shown: press)
        try change(workout, .now(exerciseID: row), shown: press)
        XCTAssertEqual(try watch.rawCount(owners), slotCount, "none of these adds or removes a slot")
        XCTAssertEqual(try rows(watch, setTables), sets)
        let summary = try watch.summary(workoutID: workout.workoutID)
        XCTAssertEqual(summary.exercises.map(\.performedExerciseID), [row, press, bench])
        XCTAssertEqual(summary.exercises.map { item -> Int in item.sets.count }, [1, 1, 1])

        // Skipping or leaving out a slot that holds a set is not possible.
        XCTAssertTrue(isConflict { try self.change(workout, .leaveOut(slots: [self.working(workout, 0)[0]]), shown: bench) })
    }

    func testAChangeThatFailsBeforeItsCommitLeavesNothing() throws {
        let fault = FaultSwitch(on: false)
        let watch = try dir.failing("watch", .watch, command: "changeWorkout", fault: fault)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let before = try dumpAll(watch)
        fault.set(true)
        let token = UUID()
        XCTAssertThrowsError(try change(workout, .swap(exerciseID: bench, option: machine), shown: bench, token: token))
        XCTAssertEqual(try dumpAll(watch), before)
        fault.set(false)
        try change(workout, .swap(exerciseID: bench, option: machine), shown: bench, token: token)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout_change"), 1)
    }

    // MARK: Undo

    func testUndoTakesBackTheLastChangeUntilASetIsLoggedAfterIt() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let row = exercise(workout, 1)
        XCTAssertNil(try watch.undoableChange(workoutID: workout.workoutID))
        let planned = try watch.summary(workoutID: workout.workoutID).exercises.map(\.performedExerciseID)

        for request in [
            WorkoutChangeRequest.swap(exerciseID: bench, option: machine), .skip(exerciseID: bench), .later(exerciseID: bench),
        ] {
            let made = try change(workout, request, shown: bench)
            let last = try XCTUnwrap(try watch.undoableChange(workoutID: workout.workoutID))
            XCTAssertEqual(last.number, made.number)
            let undo = try change(workout, .undo(number: last.number), shown: made.currentExerciseID)
            XCTAssertEqual(undo.currentExerciseID, bench)
            let summary = try watch.summary(workoutID: workout.workoutID)
            XCTAssertEqual(summary.exercises.map(\.performedExerciseID), planned)
            XCTAssertTrue(summary.exercises.allSatisfy { item -> Bool in item.change == .none })
            XCTAssertEqual(try openWorking(watch, workout, bench), working(workout, 0))
            XCTAssertNil(try watch.undoableChange(workoutID: workout.workoutID))
        }

        // A set logged after it closes the way back; removing that set opens it again.
        let skipped = try change(workout, .skip(exerciseID: bench), shown: bench)
        let set = try watch.confirmSet(token: UUID(), occurrenceID: working(workout, 1)[0], values: lift(9), nowMs: 3_000)
        XCTAssertNil(try watch.undoableChange(workoutID: workout.workoutID))
        XCTAssertTrue(isConflict { try self.change(workout, .undo(number: skipped.number), shown: row) })
        _ = try watch.voidSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, nowMs: 3_001)
        XCTAssertEqual(try watch.undoableChange(workoutID: workout.workoutID)?.number, skipped.number)
    }

    func testDoNowBringsASkippedExerciseBack() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let row = exercise(workout, 1)
        XCTAssertEqual(try change(workout, .skip(exerciseID: bench), shown: bench).currentExerciseID, row)
        XCTAssertEqual(try openWorking(watch, workout, bench), [])
        XCTAssertEqual(try change(workout, .now(exerciseID: bench), shown: row).currentExerciseID, bench)
        XCTAssertEqual(try openWorking(watch, workout, bench), working(workout, 0))
        XCTAssertFalse(try watch.summary(workoutID: workout.workoutID).exercises[0].change.isSkipped)
    }

    func testAChangeToAnotherExerciseLeavesTheOneOnScreenAlsoWithAllItsSetsDone() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let row = exercise(workout, 1)
        XCTAssertEqual(try change(workout, .later(exerciseID: row), shown: bench).currentExerciseID, bench)
        for slot in workout.started.exercises[0].slots {
            _ = try watch.confirmSet(token: UUID(), occurrenceID: slot.occurrenceID, values: lift(9), nowMs: 2_100)
        }
        let skip = try change(workout, .skip(exerciseID: row), shown: bench)
        XCTAssertEqual(skip.currentExerciseID, bench)
        XCTAssertEqual(try change(workout, .undo(number: skip.number), shown: bench).currentExerciseID, bench)
    }

    // MARK: S3. The same workout in every order

    /// A workout with every kind of change, sets on swapped-in exercises and a finish.
    private func fullWorkout(_ watch: AppDatabase) throws -> WatchWorkout {
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let row = exercise(workout, 1)
        let press = exercise(workout, 2)
        try workout.confirm(0, reps: 10)
        let swap = try change(workout, .swap(exerciseID: bench, option: machine), shown: bench)
        let new = try XCTUnwrap(swap.currentExerciseID)
        let open = try openWorking(watch, workout, new)
        let first = try watch.confirmSet(token: UUID(), occurrenceID: open[0], values: lift(12, weight: 40_000), nowMs: 2_100)
        _ = try watch.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: 1, values: lift(11, weight: 40_000), nowMs: 2_101)
        let extra = try watch.addSet(token: UUID(), performedExerciseID: new, kind: .working, nowMs: 2_102)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: extra.occurrenceID, values: lift(9, weight: 40_000), nowMs: 2_103)
        let removed = try watch.addSet(token: UUID(), performedExerciseID: new, kind: .working, nowMs: 2_103)
        let last = try watch.confirmSet(token: UUID(), occurrenceID: removed.occurrenceID, values: lift(5), nowMs: 2_103)
        _ = try watch.voidSet(token: UUID(), attemptID: last.attemptID, expectedRevision: 1, nowMs: 2_103)
        let skip = try change(workout, .skip(exerciseID: row), shown: new)
        try change(workout, .undo(number: skip.number), shown: new)
        try change(workout, .later(exerciseID: row), shown: new)
        try change(workout, .now(exerciseID: press), shown: new)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: working(workout, 2)[0], values: lift(8), nowMs: 2_104)
        try change(workout, .leaveOut(slots: [working(workout, 1)[2], working(workout, 1)[1]]), shown: press)
        try change(workout, .skip(exerciseID: press), shown: press)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: working(workout, 1)[0], values: lift(7), nowMs: 2_105)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 2_106)
        return workout
    }

    /// Delivers what the watch offers in a random order, some twice, with some receipts lost, until
    /// nothing is offered. A refusal fails the test.
    private func drain(_ watch: AppDatabase, _ phone: AppDatabase, seed: UInt64) throws {
        var random = SplitMix64(state: seed)
        for _ in 1...5_000 {
            let pending = try watch.pendingOperations()
            if pending.isEmpty { return }
            let entry = pending[Int.random(in: 0..<pending.count, using: &random)]
            let receipt = try phone.ingest(entry.operation, nowMs: 50)
            if receipt.disposition == .refused {
                XCTFail("seed \(seed): \(entry.operation.kind) was refused: \(receipt.reason)")
                return
            }
            if Int.random(in: 0..<4, using: &random) > 0 { try watch.acknowledge(receipt, nowMs: 60) }
        }
        XCTFail("seed \(seed): the phone never settled")
    }

    func testThePhoneReachesTheSameWorkoutInEveryOrderAlsoAfterLostReceipts() throws {
        for seed in UInt64(1)...12 {
            let watch = try dir.open("watch-\(seed)", .watch)
            let phone = try dir.open("phone-\(seed)", .phone)
            try supportEverything(watch, phone)
            let workout = try fullWorkout(watch)
            try drain(watch, phone, seed: seed)
            let expected = try watch.summary(workoutID: workout.workoutID)
            let shown = try XCTUnwrap(try phone.phoneStoreRead().workouts.first)
            XCTAssertEqual(shown.summary, expected, "seed \(seed)")
            XCTAssertEqual(
                shown.exercises.map(\.performedExerciseID), expected.exercises.map(\.performedExerciseID), "seed \(seed)")
            XCTAssertEqual(try phone.syncStatus().isStale, false)
            XCTAssertEqual(try phone.syncStatus().refusedCount, 0)
            XCTAssertEqual(
                expected.exercises.map(\.exerciseKey), ["db-bench-press", "machine-press", "db-shoulder-press", "db-row"])
            XCTAssertEqual(expected.exercises[1].sets.map(\.reps), [11, 9], "under the exercise really done")
            XCTAssertEqual(expected.exercises[3].change.leftOutSetCount, 2)
            XCTAssertTrue(expected.exercises[3].change.isMoved)
            XCTAssertTrue(expected.exercises[2].change.isSkipped)
        }
    }

    func testASetOnASwappedInExerciseThatComesFirstWaitsForItsSwap() throws {
        let watch = try dir.open("watch", .watch)
        let phone = try dir.open("phone", .phone)
        try supportEverything(watch, phone)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let new = try XCTUnwrap(try change(workout, .swap(exerciseID: bench, option: machine), shown: bench).currentExerciseID)
        let slot = try openWorking(watch, workout, new)[0]
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slot, values: lift(12), nowMs: 2_100)
        _ = try watch.addSet(token: UUID(), performedExerciseID: new, kind: .working, nowMs: 2_101)
        let operations = try workout.pending()
        XCTAssertEqual(operations.map(\.kind), [.startWorkout, .changeWorkout, .confirmSet, .addSet])
        XCTAssertEqual(try phone.ingest(operations[0], nowMs: 50).disposition, .applied)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 50).disposition, .deferred)
        XCTAssertEqual(try phone.ingest(operations[2], nowMs: 50).disposition, .deferred)
        for index in [1, 2, 3, 1] { XCTAssertEqual(try phone.ingest(operations[index], nowMs: 51).disposition, .applied) }
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))

        // The swap itself is held here, waiting for the start: what follows it waits too.
        let other = try dir.open("other", .phone)
        XCTAssertEqual(try other.ingest(operations[1], nowMs: 50).disposition, .deferred)
        XCTAssertEqual(try other.ingest(operations[0], nowMs: 50).disposition, .applied)
        for index in [2, 3] { XCTAssertEqual(try other.ingest(operations[index], nowMs: 50).disposition, .deferred) }
        for index in [1, 2, 3] { XCTAssertEqual(try other.ingest(operations[index], nowMs: 51).disposition, .applied) }
    }

    // MARK: S4. An older phone

    func testAPhoneThatDoesNotTakeChangesGetsEverySetOfAPlannedExerciseAndTheRestLater() throws {
        let watch = try dir.open("watch", .watch)
        let phone = try dir.open("phone", .phone)
        try watch.recordPhoneSupport(
            PhoneSupport(senderInstallationID: phone.identity.installationID, kinds: ["sessionFigures"]), nowMs: 5)
        let workout = try fullWorkout(watch)
        let offered = try workout.pending()
        XCTAssertEqual(
            offered.map(\.kind), [.startWorkout, .confirmSet, .confirmSet, .confirmSet, .finishWorkout],
            "the sets on planned exercises go at once; on the swapped-in one the sets, the extra sets, the "
                + "correction and the removal wait with the changes")
        for operation in offered {
            let receipt = try phone.ingest(operation, nowMs: 50)
            XCTAssertEqual(receipt.disposition, .applied, "\(operation.kind)")
            try watch.acknowledge(receipt, nowMs: 60)
        }
        XCTAssertEqual(try watch.blockedOperations().count, 0)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID).status, .finished)
        let held = try watch.rawCount("SELECT COUNT(*) FROM operation_outbox WHERE status = 'pending'")
        XCTAssertGreaterThan(held, 0)
        XCTAssertEqual(try watch.pendingOperations(), [], "nothing to send")
        XCTAssertEqual(Int64(try watch.pendingOperationCount()), Int64(held), "Diagnostics counts what is held back")

        // The phone is updated: everything that waited is offered.
        XCTAssertTrue(try watch.recordPhoneSupport(
            PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 70))
        try drain(watch, phone, seed: 3)
        XCTAssertEqual(try watch.blockedOperations().count, 0)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    func testOnlyThePhoneInUseSaysWhetherItTakesChanges() throws {
        let watch = try dir.open("watch", .watch)
        let old = UUID()
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let new = try XCTUnwrap(try change(workout, .swap(exerciseID: bench, option: machine), shown: bench).currentExerciseID)
        _ = try watch.addSet(token: UUID(), performedExerciseID: new, kind: .working, nowMs: 2_100)
        func kinds() throws -> [OperationKind] { try workout.pending().map(\.kind) }
        let all: [OperationKind] = [.startWorkout, .changeWorkout, .addSet]
        let phone = try dir.open("phone", .phone)
        func newPhoneSpeaks() throws {
            try self.supportEverything(watch, phone)
            XCTAssertEqual(try kinds(), all)
        }

        // The same phone's message from before its update comes late: what it takes only grows.
        try newPhoneSpeaks()
        XCTAssertTrue(try watch.recordPhoneSupport(
            PhoneSupport(senderInstallationID: phone.identity.installationID, kinds: ["sessionFigures"]), nowMs: 6))
        XCTAssertEqual(try kinds(), all)

        // An older phone says what it takes, and changes are not among it.
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: old, kinds: ["sessionFigures"]), nowMs: 6)
        XCTAssertEqual(try kinds(), [.startWorkout])

        // Another phone's plan arrives; it has said nothing about changes.
        try newPhoneSpeaks()
        try watch.hearPhone(UUID(), of: UUID(), installationID: old)
        XCTAssertEqual(try kinds(), [.startWorkout])
        try newPhoneSpeaks()
        try watch.hearPhone(UUID(), of: UUID(), installationID: phone.identity.installationID)
        XCTAssertEqual(try kinds(), all, "the same phone's plan changes nothing")

        // A receipt from another phone.
        let other = try dir.open("other", .phone)
        try watch.acknowledge(try other.ingest(try workout.pending()[0], nowMs: 50), nowMs: 60)
        XCTAssertEqual(try kinds(), [])
    }

    // MARK: Fix round 1: what a swap hands over

    /// One exercise of three sets, so that the workout is complete when its own sets are.
    func testASetLeftOutOrRemovedStaysDueAfterASwap() throws {
        for removes in [false, true] {
            let watch = try dir.open("watch-\(removes)", .watch)
            let workout = try WatchWorkout.start(watch)
            let first = exercise(workout, 0)
            var logged: SetRecord?
            if removes {
                logged = try workout.confirm(0, reps: 10)
            } else {
                try change(workout, .leaveOut(slots: [workout.slots[0]]), shown: first)
            }
            let new = try XCTUnwrap(try change(workout, .swap(exerciseID: first, option: machine), shown: first).currentExerciseID)
            let handed = try openWorking(watch, workout, new)
            XCTAssertEqual(handed.count, 2)
            for slot in handed { _ = try watch.confirmSet(token: UUID(), occurrenceID: slot, values: lift(12), nowMs: 2_100) }
            if let logged {
                XCTAssertTrue(try watch.summary(workoutID: workout.workoutID).isComplete, "one here, two there")
                _ = try watch.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, nowMs: 2_200)
            }
            let summary = try watch.summary(workoutID: workout.workoutID)
            XCTAssertEqual(summary.exercises.map(\.dueSetCount), [1, 2])
            XCTAssertEqual(summary.exercises.map(\.loggedPlannedSetCount), [0, 2])
            XCTAssertFalse(summary.isComplete, "two of three were done")
        }
    }

    func testARemovedExtraSetIsNotHandedOver() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        let first = exercise(workout, 0)
        try workout.confirm(0, reps: 10)
        let extra = try watch.addSet(token: UUID(), performedExerciseID: first, kind: .working, nowMs: 2_000)
        let record = try watch.confirmSet(token: UUID(), occurrenceID: extra.occurrenceID, values: lift(6), nowMs: 2_001)
        _ = try watch.voidSet(token: UUID(), attemptID: record.attemptID, expectedRevision: 1, nowMs: 2_002)
        let new = try XCTUnwrap(try change(workout, .swap(exerciseID: first, option: machine), shown: first).currentExerciseID)
        XCTAssertEqual(try openWorking(watch, workout, new).count, 2, "the two planned sets that were left")
        XCTAssertEqual(try openWorking(watch, workout, first), [], "the extra stays closed on its own exercise")
        XCTAssertEqual(try watch.summary(workoutID: workout.workoutID).exercises.map(\.dueSetCount), [1, 2])
    }

    func testAnUndoneSwapLeavesTheVolumeAsItWas() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        let first = exercise(workout, 0)
        try workout.confirm(0, reps: 10)
        let before = try XCTUnwrap(try watch.summary(workoutID: workout.workoutID).volumeGramReps)
        let swap = try change(workout, .swap(exerciseID: first, option: machine), shown: first)
        try change(workout, .undo(number: swap.number), shown: swap.currentExerciseID)
        XCTAssertEqual(try watch.summary(workoutID: workout.workoutID).volumeGramReps, before)
    }

    // MARK: S7, S8

    func testARestartFindsTheExerciseOfTheLastCommit() throws {
        let watch = try dir.open("watch", .watch)
        let workout = try begin(watch)
        let bench = exercise(workout, 0)
        let row = exercise(workout, 1)
        let press = exercise(workout, 2)
        func current() throws -> UUID? { try self.dir.open("watch", .watch).currentExerciseID(workoutID: workout.workoutID) }
        XCTAssertNil(try current())
        try change(workout, .now(exerciseID: press), shown: bench)
        XCTAssertEqual(try current(), press)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: working(workout, 1)[0], values: lift(9), nowMs: 2_100)
        XCTAssertEqual(try current(), row, "the set came after the change")
        let swap = try change(workout, .swap(exerciseID: row, option: machine), shown: row)
        XCTAssertNotEqual(swap.currentExerciseID, row)
        XCTAssertEqual(try current(), swap.currentExerciseID)
        let new = try XCTUnwrap(swap.currentExerciseID)
        for slot in try openWorking(watch, workout, new) {
            _ = try watch.confirmSet(token: UUID(), occurrenceID: slot, values: lift(9), nowMs: 2_200)
        }
        XCTAssertEqual(try current(), press, "its last set done: the next exercise with a set to do")
    }

    func testFinishWorksWithEverythingSkippedSwappedOrMoved() throws {
        let watch = try dir.open("watch", .watch)
        for round in 0..<4 {
            let workout = try begin(watch)
            let ids = (0..<3).map { index -> UUID in exercise(workout, index) }
            switch round {
            case 0: for id in ids { try change(workout, .skip(exerciseID: id), shown: id) }
            case 1: try change(workout, .swap(exerciseID: ids[0], option: machine), shown: ids[0])
            case 2: for id in ids { try change(workout, .later(exerciseID: id), shown: id) }
            default: try change(workout, .leaveOut(slots: working(workout, 2)), shown: ids[0])
            }
            _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 3_000)
            let summary = try watch.summary(workoutID: workout.workoutID)
            XCTAssertEqual(summary.status, .finished)
            XCTAssertFalse(summary.isComplete, "what was not done is not hidden")
            XCTAssertTrue(isConflict { try self.change(workout, .now(exerciseID: ids[1]), shown: ids[0]) })
        }
    }

    // MARK: Scope 2. The alternatives on their way to the watch

    func testTheWatchOffersTheAlternativesOfThePlanCheckedOnesFirst() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        for id in ["fly", "dip", "old"] { try phone.saveExercise(ExerciseDetails(id: id, name: id), nowMs: 12) }
        var press = PlanSample.press
        press.alternatives = ["old", "fly", "squat", "dip"]
        try phone.saveExercise(press, nowMs: 13)
        try phone.setExerciseArchived("old", true, nowMs: 14)
        try deliverPlan(phone, watch)
        let started = try startNext(watch)
        func offered() throws -> [String] {
            try watch.swapChoices(workoutID: started.workoutID, exerciseID: started.exercises[0].performedExerciseID)
                .map { choice -> String in "\(choice.option.id) \(choice.option.isChecked)" }
        }
        XCTAssertEqual(try offered(), ["fly false", "dip false"], "in order; not archived ones or ones in this workout")
        XCTAssertEqual(
            try watch.swapChoices(workoutID: started.workoutID, exerciseID: started.exercises[1].performedExerciseID), [])

        let gym = UUID()
        try phone.saveGym(id: gym, name: "Gym")
        try phone.setConfirmed(gymID: gym, exerciseID: "dip", atMs: 500)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try offered(), ["dip true", "fly false"], "confirmed at the gym in use first")
        try phone.saveGym(id: UUID(), name: "Other gym")
        try deliverPlan(phone, watch)
        XCTAssertEqual(try offered(), ["fly false", "dip false"], "with two gyms the one in use is not known")

        // The same plan again, for a watch that kept it without them.
        try watch.rawWrite("DELETE FROM received_alternatives")
        XCTAssertEqual(try offered(), [])
        try deliverPlan(phone, watch)
        XCTAssertEqual(try offered(), ["fly false", "dip false"])
    }

    // MARK: S10. The upgrade

    func testTheV12MigrationKeepsEveryRowAndTheOpenWorkoutGoesOn() throws {
        let source = try dir.open("source", .watch)
        let running = try begin(source)
        try running.confirm(0, reps: 10)
        let name = "upgraded"
        let queue = try DatabaseQueue(path: dir.path(name))
        try AppDatabase.migrator.migrate(queue, upTo: "v10-session-effort")
        let sourcePath = dir.path("source")
        let tables = try queue.writeWithoutTransaction { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [sourcePath])
            try db.inTransaction {
                for table in tables {
                    try db.execute(sql: "DELETE FROM main.\"\(table)\"")
                    try db.execute(sql: "INSERT INTO main.\"\(table)\" SELECT * FROM source.\"\(table)\" ORDER BY rowid")
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            return tables
        }
        XCTAssertFalse(tables.contains("workout_change"))
        func dump(_ queue: any StoreAccess) throws -> [[DumpRow]] {
            try queue.read { db -> [[DumpRow]] in
                try tables.map { table -> [DumpRow] in try DumpRow.fetchAll(db, "SELECT * FROM \"\(table)\" ORDER BY rowid") }
            }
        }
        let before = try dump(queue)
        try queue.close()

        let upgraded = try AppDatabase(path: dir.path(name), role: .watch, nowMs: 3)
        XCTAssertEqual(try dump(upgraded.dbQueue), before, "every row of every table")
        XCTAssertEqual(try upgraded.activeWorkoutID(), running.workoutID)
        let workout = WatchWorkout(store: upgraded, plan: running.plan, started: running.started)
        try workout.confirm(1, reps: 9)
        let bench = exercise(workout, 0)
        let new = try XCTUnwrap(try change(workout, .swap(exerciseID: bench, option: machine), shown: bench).currentExerciseID)
        XCTAssertEqual(try openWorking(upgraded, workout, new).count, 1)
        XCTAssertEqual(try upgraded.summary(workoutID: workout.workoutID).exercises[0].sets.map(\.reps), [10, 9])
    }
}
