import Foundation
import GRDB
import XCTest
@testable import TrainingStore
@testable import TrainingSync

/// Swaps the first exercise of an open workout and logs a set on the new one.
func swapInOpenWorkout(_ watch: AppDatabase, _ workoutID: UUID) throws {
    let shown = try XCTUnwrap(try watch.workoutState(workoutID: workoutID).exercises.first).performedExerciseID
    let swap = try watch.changeWorkout(
        token: UUID(), workoutID: workoutID, .swap(exerciseID: shown, option: RestoreMergeTests.machine),
        shownExerciseID: shown, nowMs: 7_500)
    let slots = try openSlots(watch, workoutID, try XCTUnwrap(swap.currentExerciseID))
    _ = try watch.confirmSet(token: UUID(), occurrenceID: try XCTUnwrap(slots.first), values: lift(11), nowMs: 7_600)
}

/// The working sets of an exercise that are still to do.
private func openSlots(_ watch: AppDatabase, _ workoutID: UUID, _ exerciseID: UUID) throws -> [UUID] {
    let exercise = try watch.workoutState(workoutID: workoutID).exercises
        .first { item -> Bool in item.performedExerciseID == exerciseID }
    return (exercise?.slots ?? []).filter { slot -> Bool in slot.kind == .working && slot.live == nil }
        .map { slot -> UUID in slot.occurrenceID }
}

/// Build 14: where a restore (F3-05) meets the alternatives and changes of F3-03, the training block of F5-01
/// and the planned runs of F4-05.
final class RestoreMergeTests: XCTestCase {
    static let machine = SwapOption(
        id: "machine-press", name: "Machine press", equipmentKey: "stack-machine", loadConvention: .machineStack,
        loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)

    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    private func makePhone(_ name: String) throws -> BackupPhone {
        try BackupPhone(dir.url.appendingPathComponent(name))
    }

    private func holdings(_ phone: BackupPhone) throws -> PhoneHoldings { try XCTUnwrap(try phone.store.phoneHoldings()) }

    // MARK: 1. The plan and its alternatives

    /// Adds the exercises of `ids` and a workout with the press, which lists them.
    private func savePress(_ phone: AppDatabase, alternatives ids: [String]) throws {
        for id in ids { try phone.saveExercise(ExerciseDetails(id: id, name: id), nowMs: 10) }
        var press = PlanSample.press
        press.alternatives = ids
        try phone.saveExercise(press, nowMs: 11)
        try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(press)]), nowMs: 12)
    }

    func testTheAlternativesSurviveARestoreAndGoWithThePlan() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let empty = try phone.backup()
        try savePress(phone.store, alternatives: ["fly", "dip"])
        try deliverPlan(phone.store, watch)
        let before = try waitingSnapshot(phone.store)
        XCTAssertEqual(before.alternatives?.first?.options.map(\.id), ["fly", "dip"])
        let started = try startNext(watch)
        func offered() throws -> [String] {
            try watch.swapChoices(workoutID: started.workoutID, exerciseID: started.exercises[0].performedExerciseID)
                .map(\.option.id)
        }
        XCTAssertEqual(try offered(), ["fly", "dip"])

        // After the backup the watch gets another list.
        let file = try phone.backup()
        var press = PlanSample.press
        press.alternatives = ["dip"]
        try phone.store.saveExercise(press, nowMs: 13)
        try deliverPlan(phone.store, watch)
        XCTAssertEqual(try offered(), ["dip"])
        try phone.restore(file)
        for _ in 0..<3 {
            let after = try waitingSnapshot(phone.store)
            XCTAssertEqual(after.alternatives, before.alternatives)
            XCTAssertEqual(after.revision, before.revision + 1, "each connection looks, and changes nothing")
            try phone.store.addAlternativesToPlan()
        }
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        XCTAssertEqual(try offered(), ["dip"], "until the plan is here")
        try deliverPlan(phone.store, watch)
        XCTAssertEqual(try offered(), ["fly", "dip"])

        // Back to a phone without a plan.
        try phone.restore(empty)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        XCTAssertNil(try watch.watchPlan())
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM received_alternatives"), 0)
    }

    /// As many alternatives as fit, and then longer names until fewer than 10 bytes are left: less than the
    /// mark of a restored phone takes.
    private func fillWithAlternatives(_ phone: AppDatabase) throws -> ExerciseDetails {
        func exercise(_ index: Int, longer: Int = 0) -> ExerciseDetails {
            let number = String(format: "%03d", index)
            return ExerciseDetails(
                id: number + String(repeating: "i", count: 61), name: number + String(repeating: "n", count: 20 + longer))
        }
        for index in 0..<160 { try phone.saveExercise(exercise(index), nowMs: 10) }
        var press = PlanSample.press
        try phone.saveExercise(press, nowMs: 11)
        try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(press)]), nowMs: 12)
        func size(_ count: Int) throws -> Int {
            press.alternatives = (0..<count).map { index -> String in exercise(index).id }
            try phone.saveExercise(press, nowMs: 13)
            XCTAssertEqual(try waitingSnapshot(phone).alternatives?.first?.options.count, count)
            return try XCTUnwrap(try phone.planState()).count
        }
        let few = try size(40)
        let each = try size(41) - few
        // With room for the digits of the revision, which every edit raises.
        let count = 40 + (PlanStateWire.maximumBytes - 5 - few) / each
        XCTAssertLessThan(count, 160)
        var left = PlanStateWire.maximumBytes - (try size(count))
        for index in 0..<count where left >= 10 {
            try phone.saveExercise(exercise(index, longer: min(37, left - 5)), nowMs: 14)
            left = PlanStateWire.maximumBytes - (try XCTUnwrap(try phone.planState()).count)
        }
        XCTAssertTrue((1..<10).contains(left), "\(left) bytes are left")
        XCTAssertNotNil(try waitingSnapshot(phone).alternatives)
        return exercise(count - 1)
    }

    /// The mark of a restored phone can take the last room. Then the alternatives stay out, and the plan goes.
    func testARestoredPhoneLeavesOutTheAlternativesBeforeThePlan() throws {
        let phone = try makePhone("phone")
        let last = try fillWithAlternatives(phone.store)
        let before = try waitingSnapshot(phone.store)
        try phone.store.addAlternativesToPlan()
        XCTAssertEqual(try waitingSnapshot(phone.store), before)

        try phone.restore(try phone.backup())
        for round in 0..<3 {
            let after = try waitingSnapshot(phone.store)
            XCTAssertEqual(after.workouts, before.workouts)
            XCTAssertNil(after.alternatives)
            XCTAssertEqual(after.revision, before.revision + 1, "round \(round)")
            // A connection, and an edit that changes nothing the watch gets.
            try phone.store.addAlternativesToPlan()
            try phone.store.saveGym(id: UUID(), name: "Gym \(round)")
        }
        let watch = try dir.open("watch", .watch)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        try deliverPlan(phone.store, watch)
        XCTAssertEqual(try watch.watchPlan()?.next?.name, "Day 1")

        // One fewer, and they go again.
        try phone.store.setExerciseArchived(last.id, true, nowMs: 20)
        let shorter = try waitingSnapshot(phone.store)
        XCTAssertEqual(shorter.revision, before.revision + 2)
        XCTAssertEqual(shorter.alternatives?.first?.options.count, (before.alternatives?.first?.options.count ?? 0) - 1)
    }

    // MARK: 2. Who is heard

    /// What a phone takes decides which sets the watch offers (F3-03), so only the phone in use says it.
    func testOnlyThePhoneTheWatchFollowsSaysWhatItTakes() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        let older = PhoneSupport(senderInstallationID: UUID(), kinds: ["sessionFigures"])
        let stranger = try makePhone("stranger")
        try stranger.restore(try stranger.backup())
        try swapInOpenWorkout(watch, history.openID)
        func offered() throws -> [OperationKind] { try watch.pendingOperations().map(\.operation.kind) }
        let all: [OperationKind] = [.changeWorkout, .confirmSet]
        XCTAssertEqual(try offered(), all)

        // It follows none: a restored phone does not count, any other does, as in build 13.
        XCTAssertTrue(isConflict { try watch.recordPhoneSupport(try stranger.store.phoneSupport(), nowMs: 20) })
        XCTAssertTrue(isConflict {
            try watch.hearPhone(
                UUID(), of: stranger.store.identity.databaseEpoch,
                installationID: stranger.store.identity.installationID, isRestored: true)
        })
        XCTAssertEqual(try offered(), all)
        try watch.recordPhoneSupport(older, nowMs: 21)
        XCTAssertEqual(try offered(), [])
        XCTAssertTrue(try watch.recordPhoneSupport(try phone.store.phoneSupport(), nowMs: 22))
        XCTAssertEqual(try offered(), all)

        // It follows the restored phone: nobody else counts.
        try phone.restore(try phone.backup())
        XCTAssertTrue(isConflict { try watch.recordPhoneSupport(try phone.store.phoneSupport(), nowMs: 23) })
        try watch.adoptPhone(try holdings(phone), nowMs: 24)
        let before = try dumpAll(watch)
        for support in [older, try stranger.store.phoneSupport()] {
            XCTAssertTrue(isConflict { try watch.recordPhoneSupport(support, nowMs: 25) })
        }
        XCTAssertTrue(isConflict { try watch.hearPhone(UUID(), of: UUID(), installationID: UUID()) })
        XCTAssertEqual(try dumpAll(watch), before)
        XCTAssertTrue(try offered().contains(.changeWorkout))
        XCTAssertNoThrow(try watch.recordPhoneSupport(try phone.store.phoneSupport(), nowMs: 26))
    }

    /// A restored phone that takes more after an update says so over the link, and is heard.
    func testARestoredPhoneIsHeardOverTheLinkWhenItSaysWhatItTakes() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try fillPhone(phone.store, watch)
        try phone.restore(try phone.backup())
        let pair = LinkedPair(watch, phone.store)
        pair.activate()
        pair.settle()
        let taken = "SELECT COUNT(*) FROM phone_support"
        XCTAssertEqual(try watch.rawCount(taken), 2)
        try watch.rawWrite("DELETE FROM phone_support")
        pair.phone.reconnected()
        pair.settle()
        XCTAssertEqual(try watch.rawCount(taken), 2)
    }

    // MARK: 4. The switch for planned runs

    /// The owner uses the switch between the preview and the confirmation. The backup is from before it was ever on.
    func testARestoreTakesTheSwitchAsItIsWhenItIsPutInUse() throws {
        for isOn in [true, false] {
            let phone = try makePhone("phone \(isOn)")
            let file = try phone.backup()
            if !isOn { try phone.store.turnPlannedRuns(on: true) }
            let prepared = try phone.prepare(file)
            try phone.store.turnPlannedRuns(on: isOn)
            try phone.files.install(prepared, closing: phone.store, nowMs: 6_000)
            try phone.relaunch()
            XCTAssertEqual(try phone.store.plannedRunsAreOn(), isOn)
            XCTAssertNoThrow(try phone.backup())
        }
    }

    /// The old store is not open, so only its file can say how the switch was. The backup is from before it was ever on.
    func testTheSwitchOfAStoreThatDidNotOpenIsReadFromItsFile() throws {
        for isOn in [true, false] {
            let phone = try makePhone("closed \(isOn)")
            let file = try phone.backup()
            try phone.store.turnPlannedRuns(on: true)
            if !isOn { try phone.store.turnPlannedRuns(on: false) }
            phone.store = try dir.open("elsewhere \(isOn)", .phone)
            let prepared = try phone.files.prepareRestore(file, code: phone.code, cipher: phone.cipher, replacing: nil)
            try phone.files.install(prepared, closing: nil, nowMs: 6_000)
            try phone.relaunch()
            XCTAssertEqual(try phone.store.plannedRunsAreOn(), isOn)
        }
    }

    /// The new value cannot be written to the prepared store: nothing is replaced.
    func testWhenTheSwitchCannotBeTakenAlongTheOldStoreStaysInUse() throws {
        let phone = try makePhone("phone")
        let epoch = phone.store.identity.databaseEpoch
        let path = try phone.files.currentPath()
        let file = try phone.backup()
        let prepared = try phone.prepare(file)
        try phone.store.turnPlannedRuns(on: true)
        try Data(repeating: 88, count: 8_192).write(to: prepared.candidate)
        XCTAssertThrowsError(try phone.files.install(prepared, closing: phone.store, nowMs: 6_000))
        XCTAssertFalse(phone.hook.steps.contains(.installFolderMade))
        XCTAssertNoThrow(try phone.store.saveExercise(PlanSample.pull, nowMs: 7_000), "still open")
        XCTAssertEqual(try phone.files.currentPath(), path)
        XCTAssertEqual(try phone.files.keptStores().count, 0)
        try phone.relaunch()
        XCTAssertEqual(phone.store.identity.databaseEpoch, epoch)
        XCTAssertEqual(try phone.store.plannedRunsAreOn(), true)
        XCTAssertNoThrow(try phone.restore(file), "another try")
        XCTAssertEqual(try phone.store.plannedRunsAreOn(), true)
    }

    /// After the installation has read the switch, a write waits and then finds the old store closed. So it is never
    /// saved only in the store that gave way.
    func testTheSwitchCannotChangeWhileARestoreIsPutInUse() throws {
        let phone = try makePhone("phone")
        let prepared = try phone.prepare(try phone.backup())
        let store: AppDatabase = phone.store
        let hook = phone.hook
        let refused = FaultSwitch(on: false)
        let finished = DispatchSemaphore(value: 0)
        hook.set { step in
            guard step == .installMoved else { return }
            hook.set(nil)
            Thread.detachNewThread {
                do {
                    try store.turnPlannedRuns(on: true)
                } catch {
                    refused.set(true)
                }
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 0.3), .timedOut, "it waits")
        }
        try phone.files.install(prepared, closing: store, nowMs: 6_000)
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(refused.isOn)
        try phone.relaunch()
        XCTAssertNil(try phone.store.plannedRunsAreOn())
        XCTAssertNoThrow(try phone.store.turnPlannedRuns(on: true))
    }

    // MARK: 5. An open workout with changes

    /// An open workout with every kind of change, a correction, an extra set and a time limit.
    private func changedWorkout(_ watch: AppDatabase) throws -> WatchWorkout {
        let workout = try WatchWorkout.start(watch, plan: .gymA)
        let ids = workout.started.exercises.map(\.performedExerciseID)
        func change(_ request: WorkoutChangeRequest, shown: UUID) throws -> WorkoutChange {
            try watch.changeWorkout(
                token: UUID(), workoutID: workout.workoutID, request, shownExerciseID: shown, nowMs: 2_000)
        }
        try workout.confirm(0, reps: 10)
        let swap = try change(.swap(exerciseID: ids[0], option: Self.machine), shown: ids[0])
        let new = try XCTUnwrap(swap.currentExerciseID)
        let slots = try openSlots(watch, workout.workoutID, new)
        let set = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(12), nowMs: 2_100)
        _ = try watch.correctSet(
            token: UUID(), attemptID: set.attemptID, expectedRevision: set.revision, values: lift(11), nowMs: 2_200)
        let extra = try watch.addSet(token: UUID(), performedExerciseID: new, kind: .working, nowMs: 2_300)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: extra.occurrenceID, values: lift(9), nowMs: 2_400)
        let skip = try change(.skip(exerciseID: ids[1]), shown: new)
        _ = try change(.undo(number: skip.number), shown: new)
        _ = try change(.later(exerciseID: ids[1]), shown: new)
        _ = try change(.now(exerciseID: ids[2]), shown: new)
        let last = try XCTUnwrap(try openSlots(watch, workout.workoutID, ids[2]).last)
        _ = try change(.leaveOut(slots: [last]), shown: ids[2])
        try watch.setTimeLimit(workoutID: workout.workoutID, minutes: 45)
        return workout
    }

    /// Some operations arrive twice, in any order, and some receipts are lost.
    private func drain(_ watch: AppDatabase, _ phone: AppDatabase, seed: UInt64) throws {
        var random = SplitMix64(state: seed)
        for _ in 0..<2_000 {
            let pending = try watch.pendingOperations()
            if pending.isEmpty { return }
            let entry = pending[Int.random(in: 0..<pending.count, using: &random)]
            let receipt = try phone.ingest(entry.operation, nowMs: 50)
            XCTAssertNotEqual(receipt.disposition, .refused, "seed \(seed), \(entry.operation.kind)")
            if Int.random(in: 0..<4, using: &random) > 0 { try watch.acknowledge(receipt, nowMs: 60) }
        }
        XCTFail("seed \(seed): the phone never settled")
    }

    /// Per exercise, in order, the sets it has, done or not.
    private func slots(_ store: AppDatabase, _ workoutID: UUID) throws -> [[UUID]] {
        try store.workoutState(workoutID: workoutID).exercises.map { exercise -> [UUID] in
            exercise.slots.map { slot -> UUID in slot.occurrenceID }
        }
    }

    private func assertSame(_ watch: AppDatabase, _ phone: AppDatabase, _ workoutID: UUID, _ name: String) throws {
        XCTAssertEqual(try watch.pendingOperations().count, 0, name)
        XCTAssertEqual(try watch.blockedOperations().count, 0, name)
        XCTAssertEqual(try phone.summary(workoutID: workoutID), try watch.summary(workoutID: workoutID), name)
        XCTAssertEqual(try slots(phone, workoutID), try slots(watch, workoutID), name)
        let status = try phone.syncStatus()
        XCTAssertEqual([status.missingCount, status.deferredCount, status.refusedCount], [0, 0, 0], name)
        // `pendingOperations` leaves out what waits for a phone that takes changes; this does not.
        XCTAssertEqual(
            try operations(watch, "sequence, operation_id, status FROM operation_outbox"),
            try watchOperations(watch).map { line -> String in line + " acknowledged" }, name)
        XCTAssertEqual(
            try operations(phone, "sequence, operation_id, disposition FROM operation_inbox"),
            try watchOperations(watch).map { line -> String in line + " applied" }, name)
    }

    /// Number, ID and state of each row.
    private func operations(_ store: AppDatabase, _ columns: String) throws -> [String] {
        try store.dbQueue.read { db -> [String] in
            try Row.fetchAll(db, sql: "SELECT \(columns) ORDER BY sequence").map { row -> String in
                let sequence: Int64 = row[0]
                let id: String = row[1]
                let state: String = row[2]
                return "\(sequence) \(id) \(state)"
            }
        }
    }

    /// Number and ID of every operation the watch made, from what it stored when it made them.
    private func watchOperations(_ watch: AppDatabase) throws -> [String] {
        let wires = try watch.dbQueue.read { db -> [Data] in
            try Data.fetchAll(db, sql: "SELECT wire FROM operation_outbox ORDER BY sequence")
        }
        return try wires.map { wire -> String in
            guard case .operation(let operation) = try LinkWire.decode(wire) else { throw StoreError.invalid("no operation") }
            return "\(operation.sequence) \(operation.operationID.uuidString)"
        }
    }

    /// The backup was made after any number of the operations, and the phone had them all since. The restored
    /// store is on the same phone or on another one, which the watch never heard.
    func testTheWatchGivesBackTheChangesOfAnOpenWorkoutInTheirOrder() throws {
        let count = 12
        for held in 0...count {
            let isOther = held % 2 == 1
            let name = "backup after \(held)"
            let phone = try makePhone("phone \(held)")
            let watch = try dir.open("watch \(held)", .watch)
            try watch.recordPhoneSupport(try phone.store.phoneSupport(), nowMs: 5)
            let workout = try changedWorkout(watch)
            let operations = try workout.pending()
            XCTAssertEqual(operations.count, count, name)
            for operation in operations.prefix(held) {
                try watch.acknowledge(try phone.store.ingest(operation, nowMs: 40), nowMs: 41)
            }
            let file = try phone.backup()
            try syncOperations(watch, phone.store)
            let state = try watch.workoutState(workoutID: workout.workoutID)
            XCTAssertEqual(state.timeLimitMinutes, 45)
            let used = isOther ? try makePhone("other \(held)") : phone
            try used.restore(file, of: phone)
            XCTAssertTrue(try watch.adoptPhone(try holdings(used)), name)
            XCTAssertEqual(try workout.pending(), Array(operations.dropFirst(held)), name)
            XCTAssertEqual(try watch.workoutState(workoutID: workout.workoutID), state, "the workout goes on, \(name)")

            // In their order each one applies at once. In any other the end is the same.
            if held % 4 < 2 {
                try syncOperations(watch, used.store)
            } else {
                try drain(watch, used.store, seed: UInt64(held))
            }
            try assertSame(watch, used.store, workout.workoutID, name)

            let undoable = try XCTUnwrap(try watch.undoableChange(workoutID: workout.workoutID), name)
            let shown = workout.started.exercises[2].performedExerciseID
            _ = try watch.changeWorkout(
                token: UUID(), workoutID: workout.workoutID, .undo(number: undoable.number), shownExerciseID: shown, nowMs: 3_000)
            _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 4_000)
            XCTAssertEqual(try workout.pending().map(\.kind), [.changeWorkout, .finishWorkout], name)
            try syncOperations(watch, used.store)
            try assertSame(watch, used.store, workout.workoutID, name)
        }
    }

    /// In the backup the swap is missing, or only waits, and operations after it are there. The phone had
    /// everything since.
    func testABackupWithAGapBeforeLaterOperationsGetsEveryChangeOnce() throws {
        // By their place: 0 the start, 1 a set, 2 the swap, 3 to 6 on the new exercise, 7 the skip of a
        // planned one, which needs no swap.
        for (name, arrived, waits) in [
            ("missing", [0, 1, 3, 7], [3]), ("waiting", [2, 0, 1, 3, 7], [2, 3]),
        ] {
            let phone = try makePhone("phone \(name)")
            let watch = try dir.open("watch \(name)", .watch)
            try watch.recordPhoneSupport(try phone.store.phoneSupport(), nowMs: 5)
            let workout = try changedWorkout(watch)
            let made = try workout.pending()
            XCTAssertEqual(made[2].kind, .changeWorkout)
            for place in arrived {
                let receipt = try phone.store.ingest(made[place], nowMs: 40)
                XCTAssertEqual(receipt.disposition, waits.contains(place) ? .deferred : .applied, "\(name), \(place)")
                try watch.acknowledge(receipt, nowMs: 41)
            }
            let file = try phone.backup()
            try drain(watch, phone.store, seed: 7)
            try assertSame(watch, phone.store, workout.workoutID, "\(name), before the restore")
            try phone.restore(file)
            XCTAssertTrue(try watch.adoptPhone(try holdings(phone)), name)
            XCTAssertEqual(try workout.pending(), Array(made.dropFirst(2)), "from the gap on, \(name)")
            try drain(watch, phone.store, seed: 8)
            try assertSame(watch, phone.store, workout.workoutID, name)
        }
    }

    // MARK: 3 and 4. A training block and its runs

    private func sample(_ id: UUID, day: Int, from bundle: String = "com.example.one") -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: bundle, sourceBundle: bundle, device: nil,
            startedAtMs: BlockSample.noon(day), endedAtMs: BlockSample.noon(day) + 1_800_000, durationSeconds: 1_800,
            distanceMeters: 5_000, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
    }

    private func add(_ phone: AppDatabase, _ samples: [HealthRunSample], day: Int) throws {
        try phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([1])), nowMs: BlockSample.noon(day))
    }

    private func planID(_ version: BlockVersion, day: Int) -> UUID {
        PlannedRun.planID(versionID: version.id, day: BlockSample.monday.adding(day), place: 0)
    }

    private func results(_ block: TrainingBlock, _ records: [BlockRecord], today: Int) -> [BlockDayResult] {
        BlockResults.days(block, records: records, today: BlockSample.monday.adding(today), timeZone: BlockSample.utc)
    }

    private func done(_ days: [BlockDayResult]) -> [Int: UUID] {
        var done: [Int: UUID] = [:]
        for day in days {
            for item in day.sessions {
                if let record = item.record { done[day.day.days(since: BlockSample.monday)] = record.id }
            }
        }
        return done
    }

    /// Two approvals, two runs with a link, one stored before and one after the second approval, a run recorded
    /// twice and an extra run. With `isChanged` the block is changed after the restore and before the runs are back.
    func testABlocksResultsAreTheSameOnceItsRunsAreBack() throws {
        for isChanged in [false, true] {
            let name = "changed \(isChanged)"
            let phone = try makePhone("phone \(isChanged)")
            let week = [1: [BlockSample.easy()], 3: [BlockSample.easy()], 5: [BlockSample.long()]]
            try phone.store.approve(BlockSample.draft(BlockSample.plan(week)))
            try phone.store.turnPlannedRuns(on: true)
            let first = try phone.store.onlyBlock()
            // Tuesday's run was started from Thursday's plan. Without that it would count for Tuesday.
            let ids = (0..<6).map { _ -> UUID in UUID() }
            var samples = [sample(ids[0], day: 1), sample(ids[1], day: 2), sample(ids[2], day: 2, from: "com.example.two")]
            try add(phone.store, samples, day: 2)
            try phone.store.settleRunPair(RunPair(ids[1], ids[2]), as: .same, nowMs: BlockSample.noon(2))
            var links = [ids[0]: planID(first.versions[0], day: 3)]
            XCTAssertTrue(try phone.store.recordRunPlans(links, while: first))
            try phone.store.approve(BlockSample.change(first, from: 5) { plan in plan.name = "Changed" }, day: 4)
            let second = try phone.store.onlyBlock()
            let later = [sample(ids[3], day: 5), sample(ids[4], day: 6), sample(ids[5], day: 8)]
            try add(phone.store, later, day: 8)
            samples += later
            let nextLink = [ids[5]: planID(second.versions[1], day: 10)]
            XCTAssertTrue(try phone.store.recordRunPlans(nextLink, while: second))
            links.merge(nextLink) { one, _ -> UUID in one }

            let before = try phone.store.readBlocks(day: 9)
            let shown = results(second, before.records, today: 9)
            let counted = try XCTUnwrap(done(shown)[1])
            XCTAssertTrue([ids[1], ids[2]].contains(counted), "one of the two recordings")
            XCTAssertEqual(done(shown), [1: counted, 3: ids[0], 5: ids[3], 10: ids[5]], name)
            XCTAssertEqual(shown.flatMap(\.extras).map(\.id), [ids[4]], name)

            // The file has the runs' IDs, the owner's answer and how many approvals came before each link.
            let file = try phone.backup()
            let database = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher).1
            for link in links.values { XCTAssertNil(database.range(of: Data(link.uuidString.utf8)), "read from Health") }
            XCTAssertNotNil(database.range(of: Data(ids[0].uuidString.utf8)))

            try phone.restore(file)
            let between = try phone.store.readBlocks(day: 9)
            XCTAssertEqual(between.block, before.block, name)
            XCTAssertEqual(between.records, [], name)
            XCTAssertEqual(done(results(second, between.records, today: 9)), [:], "nothing is known to be done")
            XCTAssertEqual(
                try phone.store.rawCount("SELECT SUM(changes_before) FROM health_run_plan WHERE plan_id = ''"), 3)
            if isChanged {
                try phone.store.approve(BlockSample.change(second, from: 12) { plan in plan.days[12] = [] }, day: 9)
            }
            let block = try phone.store.onlyBlock()
            XCTAssertEqual(block.versions.count, isChanged ? 3 : 2)

            // The runs come first. Until the links are read again, the nearest day decides.
            try add(phone.store, samples, day: 9)
            let imported = try phone.store.readBlocks(day: 9)
            XCTAssertEqual(imported.records.map(\.id), before.records.map(\.id), name)
            XCTAssertEqual(done(results(block, imported.records, today: 9))[1], ids[0], name)
            let asked = imported.runsWithoutPlan(today: BlockSample.monday.adding(9), timeZone: BlockSample.utc)
            XCTAssertTrue(Set(links.keys).isSubset(of: asked), name)
            XCTAssertTrue(try phone.store.recordRunPlans(links, while: block), name)
            XCTAssertFalse(try phone.store.recordRunPlans(links, while: block), "once")
            let after = try phone.store.readBlocks(day: 9)
            XCTAssertEqual(after.records, before.records, name)
            let again = results(block, after.records, today: 9)
            XCTAssertEqual(again, results(block, before.records, today: 9), name)
            XCTAssertEqual(Array(again.prefix(10)), Array(shown.prefix(10)), "every day that is over, \(name)")
            if !isChanged { XCTAssertEqual(again, shown) }
        }
    }

    /// Only a run since the start of the active block is asked about, unless it had a link before the restore.
    func testALinkOfAnEarlierBlockIsAskedForAgainAfterARestore() throws {
        let phone = try makePhone("phone")
        let monday = BlockSample.monday
        let week = [1: [BlockSample.easy()], 3: [BlockSample.easy()]]
        try phone.store.approve(BlockSample.draft(BlockSample.plan(week)))
        try phone.store.turnPlannedRuns(on: true)
        let earlier = try phone.store.onlyBlock()
        let ids = [UUID(), UUID()]
        let samples = [sample(ids[0], day: 1), sample(ids[1], day: 4)]
        try add(phone.store, samples, day: 4)
        let links = [ids[0]: planID(earlier.versions[0], day: 3)]
        XCTAssertTrue(try phone.store.recordRunPlans(links, while: earlier))
        XCTAssertTrue(try phone.store.endBlock(earlier.id, timeZone: BlockSample.utc, nowMs: BlockSample.noon(5)))
        try phone.store.approve(BlockSample.draft(BlockSample.plan(week, start: monday.adding(7))), day: 6)
        let before = try phone.store.readBlocks(day: 8)
        XCTAssertEqual(before.runsWithoutPlan(today: monday.adding(8), timeZone: BlockSample.utc), [])

        try phone.restore(try phone.backup())
        try add(phone.store, samples, day: 8)
        let imported = try phone.store.readBlocks(day: 8)
        XCTAssertEqual(imported.runsWithoutPlan(today: monday.adding(8), timeZone: BlockSample.utc), [ids[0]])
        XCTAssertTrue(try phone.store.recordRunPlans(links, while: try XCTUnwrap(imported.block)))
        XCTAssertEqual(try phone.store.readBlocks(day: 8), before)
    }
}
