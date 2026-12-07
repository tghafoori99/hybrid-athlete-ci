import Foundation
import XCTest
@testable import TrainingStore

/// F3-02 host tests for the plan on its way from the phone to the watch (guarantees L1 to L3).
/// Synthetic data; no device.
final class PlanSnapshotTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    // MARK: L1. A workout keeps its plan

    func testAPlanChangeNeverAltersAWorkoutInProgressOrAFinishedOne() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try deliverPlan(phone, watch)
        let started = try startNext(watch)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(10, weight: 20_000), nowMs: 200)
        try syncOperations(watch, phone)
        let running = try watch.workoutState(workoutID: started.workoutID)
        let phoneRunning = try phone.phoneStoreRead().workouts
        XCTAssertEqual(running.exercises.map(\.exerciseName), ["Press", "Squat"])
        XCTAssertEqual(running.exercises.map(\.loadStepGrams), [2_000, 2_500])

        // Every kind of edit: names, step, sets, rest, order, an exercise added and one removed.
        func edit(_ name: String, step: Int64) throws {
            var press = PlanSample.press
            press.name = name
            press.loadStepGrams = step
            try phone.saveExercise(press)
            var changed = workout
            changed.name = name
            changed.lines = [WorkoutLine(PlanSample.pull), WorkoutLine(press)]
            changed.lines[1].workingSets = 6
            changed.lines[1].restSeconds = 30
            try phone.saveWorkout(changed)
            try deliverPlan(phone, watch)
        }
        try edit("Other press", step: 1_000)
        XCTAssertEqual(try watch.workoutState(workoutID: started.workoutID), running)
        XCTAssertEqual(try phone.phoneStoreRead().workouts, phoneRunning)

        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[1].slots[0].occurrenceID, values: lift(8, weight: 60_000), nowMs: 300)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 400)
        try syncOperations(watch, phone)
        let finished = try watch.summary(workoutID: started.workoutID)
        let phoneFinished = try phone.phoneStoreRead().workouts
        XCTAssertEqual(phoneFinished.first?.summary, finished)
        XCTAssertEqual(phoneFinished.first?.planName, "Day 1")
        XCTAssertEqual(finished.exercises.map(\.exerciseName), ["Press", "Squat"])
        try edit("Third press", step: 500)
        try phone.setWorkoutArchived(workout.id, true)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.summary(workoutID: started.workoutID), finished)
        XCTAssertEqual(try phone.phoneStoreRead().workouts, phoneFinished)
    }

    // MARK: L2. Never half a plan

    func testAPlanThatFailsPartWayLeavesThePlanHeldWhole() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let fault = FaultSwitch(on: true)
        let watch = try dir.failing("watch", .watch, command: "receivePlan", fault: fault)
        XCTAssertThrowsError(try deliverPlan(phone, watch))
        XCTAssertNil(try watch.watchPlan(), "no plan rather than part of one")
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM planned_exercise"), 0)
        fault.set(false)
        try deliverPlan(phone, watch)
        let held = try dumpAll(watch)

        try phone.saveWorkout(WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.pull)]))
        fault.set(true)
        XCTAssertThrowsError(try deliverPlan(phone, watch))
        XCTAssertEqual(try dumpAll(watch), held)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 1, "still waiting, so it is sent again")
        fault.set(false)

        // The second workout contradicts rows the watch has: the first is not stored either.
        let good = try waitingSnapshot(phone)
        let reused = PlanRows(
            session: PlannedSessionRow(id: good.workouts[0].plan.session.id, programmeVersion: 1, name: "Other"),
            exercises: good.workouts[0].plan.exercises)
        let mixed = PlanSnapshot(
            phoneInstallationID: good.phoneInstallationID, phoneEpoch: good.phoneEpoch, revision: 9,
            workouts: [good.workouts[1], SnapshotWorkout(workoutID: workout.id, plan: reused)])
        XCTAssertTrue(mixed.isValid)
        XCTAssertTrue(isConflict { _ = try watch.receivePlan(mixed) })
        XCTAssertEqual(try dumpAll(watch), held)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.watchPlan()?.choices.map(\.name), ["Day 1", "Day 2"])
    }

    // MARK: L3. Stale, repeated, foreign

    func testAStaleRepeatedOrForeignSnapshotChangesNothing() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        let first = try waitingSnapshot(phone)
        try deliverPlan(phone, watch)
        var edited = workout
        edited.name = "Day one"
        try phone.saveWorkout(edited)
        let second = try waitingSnapshot(phone)
        try deliverPlan(phone, watch)
        let held = try dumpAll(watch)

        for old in [first, second] {
            XCTAssertFalse(try watch.receivePlan(old, nowMs: 900))
        }
        XCTAssertEqual(try watchState(watch).held?.revision, 2, "the watch names what it holds")
        XCTAssertEqual(try dumpAll(watch), held)

        func forged(
            installation: UUID? = nil, epoch: UUID? = nil, revision: Int64, workouts: [SnapshotWorkout] = []
        ) -> PlanSnapshot {
            PlanSnapshot(
                phoneInstallationID: installation ?? second.phoneInstallationID, phoneEpoch: epoch ?? second.phoneEpoch,
                revision: revision, workouts: workouts)
        }
        XCTAssertTrue(isConflict { _ = try watch.receivePlan(forged(epoch: UUID(), revision: 3)) })
        XCTAssertTrue(isConflict { _ = try watch.receivePlan(forged(installation: UUID(), revision: 3)) })
        XCTAssertTrue(isConflict { _ = try watch.receivePlan(forged(revision: 2)) }, "same revision, other content")
        XCTAssertNotNil(refusal { _ = try watch.receivePlan(forged(revision: 0)) })
        let twice = [second.workouts[0], second.workouts[0]]
        XCTAssertNotNil(refusal { _ = try watch.receivePlan(forged(revision: 3, workouts: twice)) })
        XCTAssertEqual(try dumpAll(watch), held)
    }

    func testAWatchsStateCountsOnlyForThisPhonesPlanAndNeverGoesBack() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try tell(watch, of: phone)
        let first = try watchState(watch)
        var edited = workout
        edited.name = "Day one"
        try phone.saveWorkout(edited)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 2)
        XCTAssertEqual(try phone.noteWatchState(first), .current(acknowledged: 1))
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 1, "the older plan is held, the newer still waits")
        try tell(watch, of: phone)
        let second = try watchState(watch)
        XCTAssertEqual(try phone.noteWatchState(second), .current(acknowledged: 2))
        XCTAssertEqual(try phone.noteWatchState(first), .current(acknowledged: nil), "a late state")
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 0)

        // The right watch with a plan that is not this phone's, or a revision it never made.
        try phone.renewPairing()
        let held = try XCTUnwrap(second.held)
        let pairingID = try phoneState(phone).pairingID
        let others = [
            WatchPlanState.Held(phoneInstallationID: UUID(), phoneEpoch: held.phoneEpoch, revision: 2),
            WatchPlanState.Held(phoneInstallationID: held.phoneInstallationID, phoneEpoch: UUID(), revision: 2),
            WatchPlanState.Held(phoneInstallationID: held.phoneInstallationID, phoneEpoch: held.phoneEpoch, revision: 3),
            WatchPlanState.Held(phoneInstallationID: held.phoneInstallationID, phoneEpoch: held.phoneEpoch, revision: -1),
        ]
        for other in others {
            let state = WatchPlanState(
                watchInstallationID: second.watchInstallationID, watchEpoch: second.watchEpoch, heardPairingID: pairingID,
                held: other)
            XCTAssertEqual(try phone.noteWatchState(state), .current(acknowledged: nil))
            XCTAssertEqual(try phone.planLibrary().waitingChanges, 2)
        }
        try deliverPlan(phone, watch)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 0)
    }

    func testOnlyTheWatchOnTheWristCountsAfterAChangeOfWatch() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let old = try dir.open("old", .watch)
        try deliverPlan(phone, old)
        let late = try watchState(old)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 0)

        // The system said the watch changed: a late state of the old one counts for nothing.
        try phone.renewPairing()
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 1)
        XCTAssertEqual(try phone.noteWatchState(late), .unconfirmed)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 1)
        let new = try dir.open("new", .watch)
        XCTAssertEqual(try phone.noteWatchState(try watchState(new)), .unconfirmed, "it has not read this phone yet")
        try deliverPlan(phone, new)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 0)

        // A watch the phone was not told about (its app was not running, or the watch app was
        // reinstalled): what the known one held stops counting at once.
        let third = try dir.open("third", .watch)
        XCTAssertEqual(try phone.noteWatchState(try watchState(third)), .unconfirmed)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 1)
        XCTAssertEqual(try phone.noteWatchState(try watchState(new)), .unconfirmed, "an answer to the ID before")
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 1)
        try deliverPlan(phone, third)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 0)
    }

    // MARK: Fix round 1. What the watch takes

    /// The rows of a started built-in workout, sent back with a name and a step added: an insert
    /// would leave the rows and add the two, and the workout would change.
    func testAPlanThatAddsToAStartedBuiltInWorkoutIsRefusedWhole() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        let builtIn = SyntheticPlan(sessionName: "Built in", suggestedWeightGrams: nil, suggestedReps: nil)
        let seeded = try watch.seedSyntheticPlan(token: UUID(), plan: builtIn)
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 100)
        let good = try waitingSnapshot(phone)
        let running = try watch.workoutState(workoutID: started.workoutID)
        let before = try dumpAll(watch)

        func named(_ row: PlannedExerciseRow, id: UUID) -> PlannedExerciseRow {
            PlannedExerciseRow(
                id: id, position: row.position, exerciseKey: row.exerciseKey, equipmentKey: row.equipmentKey,
                loadConvention: row.loadConvention, implementCount: row.implementCount, warmupSets: row.warmupSets,
                workingSets: row.workingSets, repTargetLow: row.repTargetLow, repTargetHigh: row.repTargetHigh,
                restSeconds: row.restSeconds, suggestedWeightGrams: nil, suggestedReps: nil,
                exerciseName: "Added name", loadStepGrams: 5_000)
        }
        let rows = builtIn.rows(sessionID: seeded.plannedSessionID, exerciseIDs: seeded.plannedExerciseIDs)
        let added = PlanRows(session: rows.session, exercises: rows.exercises.map { named($0, id: $0.id) })
        let reusedExercise = PlanRows(
            session: PlannedSessionRow(id: UUID(), programmeVersion: 1, name: "New"), exercises: added.exercises)
        for collision in [added, reusedExercise] {
            let snapshot = PlanSnapshot(
                phoneInstallationID: good.phoneInstallationID, phoneEpoch: good.phoneEpoch, revision: 1,
                workouts: good.workouts + [SnapshotWorkout(workoutID: UUID(), plan: collision)])
            XCTAssertTrue(snapshot.isValid)
            XCTAssertTrue(isConflict { try watch.receivePlan(snapshot) })
            XCTAssertEqual(try dumpAll(watch), before)
        }
        XCTAssertEqual(try watch.workoutState(workoutID: started.workoutID), running)

        // A version already here, now said to be of another workout.
        try deliverPlan(phone, watch)
        let held = try dumpAll(watch)
        let moved = PlanSnapshot(
            phoneInstallationID: good.phoneInstallationID, phoneEpoch: good.phoneEpoch, revision: 2,
            workouts: [SnapshotWorkout(workoutID: UUID(), plan: good.workouts[0].plan)])
        XCTAssertTrue(isConflict { try watch.receivePlan(moved) })
        XCTAssertEqual(try dumpAll(watch), held)
    }

    func testTheWatchRefusesWhatThePhonesEditorCouldNotHaveMade() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try deliverPlan(phone, watch)
        var edited = workout
        edited.name = "Next"
        try phone.saveWorkout(edited)
        let good = try waitingSnapshot(phone)
        let text = String(decoding: try encoded(good), as: UTF8.self)
        let held = try dumpAll(watch)
        let damage: [(String, String)] = [
            ("\"loadStepGrams\":2000", "\"loadStepGrams\":99"),
            ("\"exerciseName\":\"Press\"", "\"exerciseName\":\" Press\""),
            ("\"exerciseName\":\"Press\"", "\"exerciseName\":\"\(String(repeating: "x", count: 61))\""),
            ("\"name\":\"Next\"", "\"name\":\" \""),
            ("\"equipmentKey\":\"two-dumbbells\"", "\"equipmentKey\":\"rocks\""),
            ("\"implementCount\":2", "\"implementCount\":1"),
            ("\"loadConvention\":\"barTotal\"", "\"loadConvention\":\"total\""),
            ("\"exerciseKey\":\"press\"", "\"exerciseKey\":\"squat\""),
            ("\"exerciseKey\":\"press\"", "\"exerciseKey\":\"\(String(repeating: "\u{E9}", count: 33))\""),
            ("\"exerciseName\":\"Press\"", "\"suggestedWeightGrams\":20000,\"exerciseName\":\"Press\""),
        ]
        for (from, to) in damage {
            let changed = text.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, text, from)
            let snapshot = try JSONDecoder().decode(PlanSnapshot.self, from: Data(changed.utf8))
            XCTAssertNotNil(refusal { try watch.receivePlan(snapshot) }, to)
        }
        XCTAssertEqual(try dumpAll(watch), held)
        XCTAssertEqual(try watchState(watch).held?.revision, 1)
        XCTAssertTrue(try watch.receivePlan(good))
    }

    // MARK: What is sent

    func testADraftIsNotSentAndArchivingEveryWorkoutSendsAnEmptyPlan() throws {
        let phone = try dir.open("phone", .phone)
        let watch = try dir.open("watch", .watch)
        try phone.saveExercise(PlanSample.press)
        var workout = WorkoutDetails(name: "Day 1")
        try phone.saveWorkout(workout)
        XCTAssertNil(try phone.planState(), "no exercises yet: nothing to send")
        XCTAssertNil(try watch.watchPlan())
        workout.lines = [WorkoutLine(PlanSample.press)]
        try phone.saveWorkout(workout)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.watchPlan()?.choices.map(\.name), ["Day 1"])
        try phone.setWorkoutArchived(workout.id, true)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.watchPlan()?.choices, [])
        XCTAssertNil(try watch.watchPlan()?.next)
        try phone.setWorkoutArchived(workout.id, false)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.watchPlan()?.choices.count, 1)
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 0)
    }

    func testTheBuiltInWorkoutStaysUntilAPlanArrivesAndIsNeverMixedWithIt() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        let seeded = try watch.seedSyntheticPlan(token: UUID(), plan: .benchPress)
        XCTAssertNil(try watch.watchPlan())
        XCTAssertEqual(try watch.newestPlannedSessionID(), seeded.plannedSessionID)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.newestPlannedSessionID(), seeded.plannedSessionID)
        XCTAssertEqual(try watch.watchPlan()?.choices.map(\.name), ["Day 1"])
    }

    func testNextUpFollowsTheLastWorkoutDoneOnBothDevices() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try phone.saveWorkout(WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.pull)]))
        try deliverPlan(phone, watch)
        for (index, name) in ["Day 1", "Day 2", "Day 1"].enumerated() {
            let at = Int64(1_000 * (index + 1))
            XCTAssertEqual(try watch.watchPlan()?.next?.name, name)
            XCTAssertEqual(try phone.phoneStoreRead().plans.first?.name, name)
            XCTAssertEqual(try phone.phoneStoreRead().plans.count, 2)
            let started = try startNext(watch, nowMs: at)
            _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: at + 500)
            try syncOperations(watch, phone)
        }
    }

    func testNextUpFollowsTheOrderOfFinishingWithTheClockMovedBackAndLateArrivals() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try phone.saveWorkout(WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.pull)]))
        try phone.saveWorkout(WorkoutDetails(name: "Day 3", lines: [WorkoutLine(PlanSample.squat)]))
        try deliverPlan(phone, watch)
        func train(at nowMs: Int64) throws -> UUID {
            let started = try startNext(watch, nowMs: nowMs)
            _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: nowMs + 500)
            return started.workoutID
        }
        _ = try train(at: 10_000)
        _ = try train(at: 5_000)
        try syncOperations(watch, phone)
        XCTAssertEqual(try watch.watchPlan()?.next?.name, "Day 3", "the second was finished last, at an earlier time")
        XCTAssertEqual(try phone.phoneStoreRead().plans.map(\.name), ["Day 3", "Day 1", "Day 2"])

        // Day 3 and Day 1 reach the phone the other way round.
        let third = try train(at: 4_000)
        _ = try train(at: 3_000)
        let pending = try watch.pendingOperations()
        let late = pending.filter { entry -> Bool in entry.operation.workoutID == third }
        let early = pending.filter { entry -> Bool in entry.operation.workoutID != third }
        for entry in early + late {
            XCTAssertEqual(try phone.ingest(entry.operation, nowMs: 50).disposition, .applied)
        }
        XCTAssertEqual(try watch.watchPlan()?.next?.name, "Day 2")
        XCTAssertEqual(try phone.phoneStoreRead().plans.first?.name, "Day 2")
    }

    func testTheLargestWorkoutAllowedReachesTheWatchAndItsStartReachesThePhone() throws {
        let phone = try dir.open("phone", .phone)
        let watch = try dir.open("watch", .watch)
        var lines: [WorkoutLine] = []
        for index in 0..<WorkoutDetails.maximumExercises {
            // 60 characters of four bytes each, the last one different.
            let last = String(UnicodeScalar(UInt32(0x1F400 + index))!)
            let exercise = ExerciseDetails(
                id: String(repeating: "k", count: 61) + "\(100 + index)", name: String(repeating: "\u{1F3CB}", count: 59) + last)
            try phone.saveExercise(exercise)
            var line = WorkoutLine(exercise)
            line.workingSets = 5
            lines.append(line)
        }
        lines[0].warmupSets = 5
        try phone.saveWorkout(WorkoutDetails(name: "Long", lines: lines))
        lines[1].workingSets = 6
        let moreSets = WorkoutDetails(name: "Longer", lines: lines)
        XCTAssertEqual(refusal { try phone.saveWorkout(moreSets) }, "At most 80 sets in a workout.")
        let moreExercises = WorkoutDetails(name: "Longer", lines: lines + [WorkoutLine(ExerciseDetails())])
        XCTAssertEqual(refusal { try phone.saveWorkout(moreExercises) }, "At most 15 exercises.")
        try deliverPlan(phone, watch)
        let started = try startNext(watch)
        XCTAssertEqual(started.exercises.count, 15)
        let budget = try StartBudget.encodedBytes(try waitingSnapshot(phone).workouts[0].plan)
        for entry in try watch.pendingOperations() {
            XCTAssertLessThanOrEqual(entry.wire.count, budget, "the budget is never less than the message")
            XCTAssertLessThanOrEqual(budget, LinkWire.maximumOperationBytes)
        }
        try syncOperations(watch, phone)
        XCTAssertEqual(try phone.phoneStoreRead().workouts.first?.exercises.count, 15)
    }

    func testAWorkoutWhoseStartWouldNotFitIsRefusedBeforeItIsPublished() throws {
        let phone = try dir.open("phone", .phone)
        let tooLong = ExerciseDetails(id: String(repeating: "\u{E9}", count: 33), name: "Press")
        XCTAssertEqual(refusal { try phone.saveExercise(tooLong) }, "Unknown exercise.", "66 bytes in 33 characters")
        try phone.saveExercise(ExerciseDetails(id: String(repeating: "\u{E9}", count: 32), name: "Press"))

        // Within every count, but each of these characters takes six bytes in the message.
        var lines: [WorkoutLine] = []
        for index in 0..<WorkoutDetails.maximumExercises {
            let exercise = ExerciseDetails(
                id: String(repeating: "\u{1}", count: 61) + "\(100 + index)",
                name: String(repeating: "\u{1}", count: 57) + "\(100 + index)")
            try phone.saveExercise(exercise)
            var line = WorkoutLine(exercise)
            line.workingSets = 5
            lines.append(line)
        }
        let before = try dumpAll(phone)
        let workout = WorkoutDetails(name: "Long", lines: lines)
        XCTAssertEqual(
            refusal { try phone.saveWorkout(workout) }, "Too long for the watch. Use shorter names or fewer sets.")
        XCTAssertEqual(try dumpAll(phone), before)
        XCTAssertNil(try phone.planState())
    }

    func testAStateIsOneDevicesInAVersionThisBuildReads() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        let phoneBytes = try XCTUnwrap(try phone.planState())
        let watchBytes = try XCTUnwrap(try watch.planState())
        XCTAssertEqual(try phone.planState(), phoneBytes, "the same state is the same bytes")
        let text = String(decoding: phoneBytes, as: UTF8.self)
        let newer = text.replacingOccurrences(of: "\"version\":1}", with: "\"version\":2}")
        XCTAssertNotEqual(newer, text)
        XCTAssertThrowsError(try PlanStateWire.decode(Data(newer.utf8)))
        let both = String(text.dropLast()) + "," + String(String(decoding: watchBytes, as: UTF8.self).dropFirst())
        XCTAssertThrowsError(try PlanStateWire.decode(Data(both.utf8)), "two states in one")
        XCTAssertThrowsError(try PlanStateWire.decode(Data("{\"version\":1}".utf8)))
        XCTAssertThrowsError(try PlanStateWire.decode(Data(repeating: 32, count: PlanStateWire.maximumBytes + 1)))
        XCTAssertThrowsError(try LinkWire.decode(phoneBytes), "never a message of the queue")
    }

    // MARK: Fix round 1. No added weight

    func testNoAddedWeightIsASetOnlyForBodyweightPlusLoad() throws {
        let phone = try dir.open("phone", .phone)
        let watch = try dir.open("watch", .watch)
        for exercise in [PlanSample.pull, PlanSample.press] { try phone.saveExercise(exercise) }
        try phone.saveWorkout(WorkoutDetails(name: "Day", lines: [WorkoutLine(PlanSample.pull), WorkoutLine(PlanSample.press)]))
        try deliverPlan(phone, watch)
        let started = try startNext(watch)
        let pull = started.exercises[0].slots.map(\.occurrenceID)
        let press = started.exercises[1].slots.map(\.occurrenceID)
        let outOfRange = "weight, reps or RIR is out of range"

        let plain = try watch.confirmSet(token: UUID(), occurrenceID: pull[0], values: lift(8, weight: 0), nowMs: 200)
        let loaded = try watch.confirmSet(token: UUID(), occurrenceID: pull[1], values: lift(6, weight: 5_000), nowMs: 300)
        _ = try watch.correctSet(
            token: UUID(), attemptID: loaded.attemptID, expectedRevision: loaded.revision, values: lift(6, weight: 0), nowMs: 310)
        _ = try watch.correctSet(
            token: UUID(), attemptID: plain.attemptID, expectedRevision: plain.revision, values: lift(8, weight: 2_500), nowMs: 320)
        XCTAssertEqual(refusal { _ = try watch.confirmSet(
            token: UUID(), occurrenceID: press[0], values: lift(8, weight: 0), nowMs: 400) }, outOfRange)
        XCTAssertEqual(refusal { _ = try watch.confirmSet(
            token: UUID(), occurrenceID: pull[2], values: lift(8, weight: -1), nowMs: 400) }, outOfRange)
        let pressed = try watch.confirmSet(token: UUID(), occurrenceID: press[0], values: lift(8, weight: 20_000), nowMs: 500)
        XCTAssertEqual(refusal { _ = try watch.correctSet(
            token: UUID(), attemptID: pressed.attemptID, expectedRevision: pressed.revision, values: lift(8, weight: 0),
            nowMs: 510) }, outOfRange)
        XCTAssertThrowsError(try watch.rawWrite("UPDATE set_attempt SET weight_grams = 0, revision = revision + 1 WHERE id = ?",
            [pressed.attemptID.uuidString]), "the schema refuses it too")

        // The phone takes the plain sets, and refuses the same of an exercise with a load.
        let sent = try watch.pendingOperations().map(\.operation)
        let confirm = try XCTUnwrap(sent.last { item -> Bool in item.kind == .confirmSet })
        let weightless = Data(String(decoding: confirm.body, as: UTF8.self)
            .replacingOccurrences(of: "\"weightGrams\":20000", with: "\"weightGrams\":0")
            .replacingOccurrences(of: pressed.attemptID.uuidString, with: UUID().uuidString).utf8)
        XCTAssertNotEqual(weightless, confirm.body)
        for operation in sent where operation.operationID != confirm.operationID {
            XCTAssertEqual(try phone.ingest(operation, nowMs: 50).disposition, .applied)
        }
        let forged = forge(confirm, operationID: UUID(), sequence: confirm.sequence + 100, body: weightless)
        XCTAssertEqual(try phone.ingest(forged, nowMs: 50).reason, .invalid)
        XCTAssertEqual(try phone.ingest(confirm, nowMs: 50).disposition, .applied)
        let correction = CorrectSetBody(
            attemptID: pressed.attemptID, occurrenceID: press[0], expectedRevision: 1, values: lift(8, weight: 0))
        let forgedCorrection = forge(
            confirm, operationID: UUID(), sequence: confirm.sequence + 101, kind: .correctSet, body: try encoded(correction))
        XCTAssertEqual(try phone.ingest(forgedCorrection, nowMs: 50).reason, .invalid)

        let summary = try phone.summary(workoutID: started.workoutID)
        XCTAssertEqual(summary, try watch.summary(workoutID: started.workoutID))
        XCTAssertEqual(summary.exercises[0].sets.map(\.weightGrams), [2_500, 0])
        XCTAssertEqual(summary.exercises[0].totalReps, 14)
        XCTAssertNil(summary.exercises[0].volumeGramReps, "still no volume, not zero")
    }
}
