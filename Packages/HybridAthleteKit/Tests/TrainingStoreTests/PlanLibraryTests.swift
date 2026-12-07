import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-02 host tests for the phone's library: what it stores and refuses, its plan versions, the
/// starter list and the v5-to-v7 migration (guarantees L4 to L7). Synthetic data; no device.
final class PlanLibraryTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    // MARK: L7. Invalid input

    func testInvalidInputIsRefusedWithAShortReasonAndNothingIsStored() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let gym = UUID()
        try phone.saveGym(id: gym, name: "Gym")
        let before = try dumpAll(phone)

        func exercise(_ change: (inout ExerciseDetails) -> Void) -> String? {
            var details = PlanSample.press
            change(&details)
            let next = details
            return refusal { try phone.saveExercise(next) }
        }
        XCTAssertEqual(exercise { $0.name = "  \n" }, "Give it a name.")
        XCTAssertEqual(exercise { $0.name = String(repeating: "a", count: 61) }, "Use a shorter name.")
        XCTAssertEqual(exercise { $0.loadStepGrams = 0 }, "Step must be 0.1 to 50 kg.")
        XCTAssertEqual(exercise { $0.loadStepGrams = -500 }, "Step must be 0.1 to 50 kg.")
        XCTAssertEqual(exercise { $0.repTargetLow = 13 }, "Put the lower reps first.")
        XCTAssertEqual(exercise { $0.repTargetLow = 0 }, "Reps must be 1 to 100.")
        XCTAssertEqual(exercise { $0.restSeconds = 0 }, "Rest must be 0:15 to 10:00.")
        XCTAssertEqual(exercise { $0.loadConvention = .total }, "Choose how the load is counted.")
        XCTAssertEqual(exercise { $0.alternatives = ["press"] }, "List each alternative once.")
        XCTAssertEqual(exercise { $0.alternatives = ["squat", "squat"] }, "List each alternative once.")
        XCTAssertEqual(exercise { $0.alternatives = ["squat", "nothing"] }, "Pick alternatives from your list.")

        func changed(_ change: (inout WorkoutDetails) -> Void) -> String? {
            var details = workout
            change(&details)
            let next = details
            return refusal { try phone.saveWorkout(next) }
        }
        XCTAssertEqual(changed { $0.name = "" }, "Give it a name.")
        XCTAssertEqual(changed { $0.lines[0].workingSets = 0 }, "Sets must be 1 to 20.")
        XCTAssertEqual(changed { $0.lines[0].warmupSets = -1 }, "Warm-ups must be 0 to 5.")
        XCTAssertEqual(changed { $0.lines[1].repTargetLow = 13 }, "Put the lower reps first.")
        XCTAssertEqual(changed { $0.lines[1].restSeconds = 601 }, "Rest must be 0:15 to 10:00.")
        XCTAssertEqual(changed { $0.lines += [WorkoutLine(PlanSample.press)] }, "Each exercise once per workout.")
        XCTAssertEqual(
            changed { $0.lines += [WorkoutLine(ExerciseDetails(id: "nothing"))] }, "Pick an exercise from your list.")
        XCTAssertEqual(refusal { try phone.saveGym(id: gym, name: " ") }, "Give it a name.")
        XCTAssertEqual(
            refusal { try phone.setConfirmed(gymID: UUID(), exerciseID: "press", atMs: 5) }, "Unknown gym or exercise.")
        XCTAssertEqual(refusal { try phone.setWorkoutArchived(UUID(), true) }, "Unknown workout.")
        XCTAssertEqual(try dumpAll(phone), before, "nothing was stored")
    }

    func testTheSchemaAlsoRefusesABadStepAReversedRangeAndAnEmptyName() throws {
        let (phone, _) = try dir.phoneWithPlan()
        XCTAssertThrowsError(try phone.rawWrite("UPDATE library_exercise SET load_step_grams = 0"))
        XCTAssertThrowsError(try phone.rawWrite("UPDATE library_exercise SET rep_target_low = 50"))
        XCTAssertThrowsError(try phone.rawWrite("UPDATE library_exercise SET name = ''"))
    }

    func testOnlyThePhoneEditsAndOnlyTheWatchReceives() throws {
        let watch = try dir.open("watch", .watch)
        XCTAssertNotNil(refusal { try watch.saveExercise(PlanSample.press) })
        XCTAssertNotNil(refusal { try watch.saveGym(id: UUID(), name: "Gym") })
        XCTAssertNil(try watchState(watch).held)
        let (phone, _) = try dir.phoneWithPlan()
        let plan = try waitingSnapshot(phone)
        XCTAssertThrowsError(try phone.receivePlan(plan))
    }

    // MARK: The library

    func testTheSameNameOnTheSameEquipmentIsOneExercise() throws {
        let (phone, _) = try dir.phoneWithPlan()
        XCTAssertEqual(refusal { try phone.saveExercise(ExerciseDetails(name: "PRESS ")) }, "Already in your list.")
        try phone.saveExercise(
            ExerciseDetails(id: "press-bar", name: "Press", equipment: .barbell, loadConvention: .barTotal))
        XCTAssertEqual(try phone.planLibrary().exercises.count, 4, "on other equipment it is another history")
    }

    func testAlternativesKeepTheirOrderAndAGymHoldsOnlyWhatWasConfirmed() throws {
        let (phone, _) = try dir.phoneWithPlan()
        for order in [["squat", "pull"], ["pull", "squat"]] {
            var press = PlanSample.press
            press.alternatives = order
            try phone.saveExercise(press)
            XCTAssertEqual(try phone.planLibrary().exercise("press")?.details.alternatives, order)
        }

        let gym = UUID()
        try phone.saveGym(id: gym, name: "Gym")
        XCTAssertEqual(try phone.planLibrary().exercise("press")?.confirmations, [], "not checked")
        let revision = try phone.planLibrary().revision
        try phone.setConfirmed(gymID: gym, exerciseID: "press", atMs: 500)
        XCTAssertEqual(
            try phone.planLibrary().exercise("press")?.confirmations, [GymConfirmation(gymID: gym, confirmedAtMs: 500)])
        XCTAssertEqual(try phone.planLibrary().exercise("squat")?.confirmations, [])
        XCTAssertEqual(try phone.planLibrary().revision, revision, "a gym is no part of the watch's plan")
        try phone.setConfirmed(gymID: gym, exerciseID: "press", atMs: nil)
        XCTAssertEqual(try phone.planLibrary().exercise("press")?.confirmations, [])
        try phone.setConfirmed(gymID: gym, exerciseID: "press", atMs: 600)
        try phone.deleteGym(id: gym)
        XCTAssertEqual(try phone.planLibrary().gyms, [])
        XCTAssertEqual(try phone.planLibrary().exercise("press")?.confirmations, [])
    }

    func testEquipmentAndCountingStayOnceThereIsHistory() throws {
        let (phone, _) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        var other = PlanSample.press
        other.equipment = .stackMachine
        other.loadConvention = .machineStack
        let changed = other
        try phone.saveExercise(changed)
        try phone.saveExercise(PlanSample.press)
        try deliverPlan(phone, watch)
        _ = try startNext(watch)
        try syncOperations(watch, phone)
        XCTAssertEqual(
            refusal { try phone.saveExercise(changed) }, "It has history. Add a new exercise for other equipment.")
        var renamed = PlanSample.press
        renamed.name = "Flat press"
        renamed.loadStepGrams = 1_000
        try phone.saveExercise(renamed)
        XCTAssertEqual(try phone.planLibrary().exercise("press")?.details, renamed)
    }

    // MARK: L6. Archived, never deleted

    func testAnExerciseUsedByAnyWorkoutIsArchivedNeverDeleted() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let reason = "Used by a workout. Archive it instead."
        XCTAssertEqual(refusal { try phone.deleteExercise("press") }, reason)
        var without = workout
        without.lines.removeFirst()
        try phone.saveWorkout(without)
        XCTAssertEqual(refusal { try phone.deleteExercise("press") }, reason, "an earlier version had it")
        XCTAssertThrowsError(try phone.rawWrite("DELETE FROM library_exercise WHERE id = 'press'"), "the schema refuses it too")
        XCTAssertEqual(try phone.planLibrary().exercise("press")?.isUsed, true)

        try phone.setExerciseArchived("press", true)
        XCTAssertEqual(try phone.planLibrary().exercise("press")?.isArchived, true)
        XCTAssertEqual(refusal { try phone.saveWorkout(workout) }, "Pick an exercise from your list.")
        try phone.setExerciseArchived("press", false)
        try phone.saveWorkout(workout)

        // Archived while a workout has it: the workout keeps it and can still be edited.
        try phone.setExerciseArchived("press", true)
        var edited = workout
        edited.lines[0].workingSets = 5
        try phone.saveWorkout(edited)
        XCTAssertEqual(try waitingSnapshot(phone).workouts[0].plan.exercises.map(\.exerciseKey), ["press", "squat"])

        var squat = PlanSample.squat
        squat.alternatives = ["pull"]
        try phone.saveExercise(squat)
        try phone.deleteExercise("pull")
        XCTAssertNil(try phone.planLibrary().exercise("pull"), "never used, so it can go")
        XCTAssertEqual(try phone.planLibrary().exercise("squat")?.details.alternatives, [])
    }

    /// The watch can start a built-in workout before it ever met this phone, so the phone cannot
    /// know that such an exercise was used.
    func testABuiltInExerciseIsNeverDeletedAlsoBeforeItsOfflineStartArrives() throws {
        let phone = try dir.open("phone", .phone)
        let watch = try dir.open("watch", .watch)
        try phone.addStarterExercises()
        let seeded = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 100)

        XCTAssertEqual(StarterLibrary.builtInExerciseIDs, ["db-bench-press", "db-row", "db-shoulder-press"])
        for id in StarterLibrary.builtInExerciseIDs {
            XCTAssertEqual(refusal { try phone.deleteExercise(id) }, "Used by a workout. Archive it instead.", id)
            // By its own rule: the alternatives that name it would also stop the delete.
            XCTAssertThrowsError(try phone.rawWrite("DELETE FROM library_exercise WHERE id = ?", [id]), id) { error in
                XCTAssertTrue("\(error)".contains("archived, never deleted"), "\(id): \(error)")
            }
            XCTAssertEqual(try phone.planLibrary().exercise(id)?.isUsed, true)
        }
        try phone.deleteExercise("face-pull")
        try phone.setExerciseArchived("db-row", true)

        try syncOperations(watch, phone)
        XCTAssertEqual(try phone.phoneStoreRead().workouts.first?.workoutID, started.workoutID)
        for id in StarterLibrary.builtInExerciseIDs {
            XCTAssertEqual(try phone.planLibrary().exercise(id)?.hasHistory, true, id)
        }
    }

    // MARK: Versions and revisions

    func testAnEditIsANewVersionAndTheSameContentIsNone() throws {
        let (phone, workout) = try dir.phoneWithPlan()
        let first = try waitingSnapshot(phone)
        XCTAssertEqual(first.revision, 1)
        XCTAssertEqual(first.workouts.map(\.plan.session.programmeVersion), [1])
        try phone.saveWorkout(workout)
        try phone.saveExercise(PlanSample.press)
        XCTAssertEqual(try waitingSnapshot(phone), first, "saving the same again changes nothing")

        var edited = workout
        edited.lines.swapAt(0, 1)
        try phone.saveWorkout(edited)
        let second = try waitingSnapshot(phone)
        XCTAssertEqual(second.revision, 2)
        XCTAssertEqual(second.workouts.map(\.workoutID), first.workouts.map(\.workoutID), "the same workout")
        XCTAssertEqual(second.workouts[0].plan.session.programmeVersion, 2)
        XCTAssertEqual(second.workouts[0].plan.exercises.map(\.exerciseKey), ["squat", "press"])
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM plan_version"), 2, "the old version stays")
        XCTAssertEqual(try phone.planLibrary().waitingChanges, 2)
        XCTAssertThrowsError(try phone.rawWrite("DELETE FROM plan_version"))
    }

    func testAFailedEditStoresNeitherTheEditNorAPlan() throws {
        let fault = FaultSwitch(on: false)
        let phone = try dir.failing("phone", .phone, command: "saveWorkout", fault: fault)
        try phone.saveExercise(PlanSample.press)
        var workout = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)])
        try phone.saveWorkout(workout)
        let before = try dumpAll(phone)
        fault.set(true)
        workout.name = "Day 2"
        let renamed = workout
        XCTAssertThrowsError(try phone.saveWorkout(renamed))
        XCTAssertEqual(try dumpAll(phone), before)
    }

    // MARK: L4. Loads within one exercise

    func testLoadsAreSummedOnlyWithinOneExerciseAndNeverForBodyweight() throws {
        let sets = [SummarySet(
            attemptID: UUID(), occurrenceID: UUID(), ordinal: 1, number: 1, isExtra: false, revision: 1,
            weightGrams: 20_000, reps: 10, rir: nil)]
        XCTAssertEqual(StrengthVolume.volumeGramReps(sets, convention: .perDumbbell, implementCount: 2), 400_000)
        for convention in [LoadConvention.barTotal, .machinePlates, .machineStack] {
            XCTAssertEqual(StrengthVolume.volumeGramReps(sets, convention: convention, implementCount: 1), 200_000)
        }
        XCTAssertNil(StrengthVolume.volumeGramReps(sets, convention: .bodyweightPlus, implementCount: 1))
        XCTAssertNil(StrengthVolume.volumeGramReps(sets, convention: .total, implementCount: 1))

        let (phone, workout) = try dir.phoneWithPlan()
        let watch = try dir.open("watch", .watch)
        try deliverPlan(phone, watch)
        let two = try startNext(watch)
        for exercise in two.exercises {
            _ = try watch.confirmSet(
                token: UUID(), occurrenceID: exercise.slots[0].occurrenceID, values: lift(10, weight: 20_000), nowMs: 200)
        }
        let summary = try watch.summary(workoutID: two.workoutID)
        XCTAssertEqual(summary.exercises.map(\.volumeGramReps), [400_000, 200_000])
        XCTAssertNil(summary.volumeGramReps, "two exercises are never added up")
        _ = try watch.finishWorkout(token: UUID(), workoutID: two.workoutID, nowMs: 300)

        var one = workout
        one.lines.removeLast()
        try phone.saveWorkout(one)
        try deliverPlan(phone, watch)
        let single = try startNext(watch, nowMs: 400)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: single.exercises[0].slots[0].occurrenceID, values: lift(10, weight: 20_000), nowMs: 500)
        XCTAssertEqual(try watch.summary(workoutID: single.workoutID).volumeGramReps, 400_000)
    }

    // MARK: The starter list

    func testTheStarterListIsValidAndItsWorkoutsCanBeAddedOnce() throws {
        let ids = Set(StarterLibrary.exercises.map(\.id))
        XCTAssertEqual(ids.count, StarterLibrary.exercises.count)
        for exercise in StarterLibrary.exercises {
            XCTAssertNoThrow(try exercise.validated(), exercise.id)
            XCTAssertTrue(exercise.alternatives.allSatisfy { ids.contains($0) }, exercise.id)
        }
        XCTAssertEqual(Set(StarterLibrary.exercises.map(\.loadConvention)), Set(LoadConvention.libraryChoices))

        let phone = try dir.open("phone", .phone)
        try phone.saveExercise(ExerciseDetails(id: "mine", name: "dumbbell row", bodyArea: .back))
        try phone.addStarterExercises()
        let library = try phone.planLibrary()
        XCTAssertEqual(library.exercises.count, StarterLibrary.exercises.count, "the owner's own row stands for the starter")
        XCTAssertNil(library.exercise("db-row"))
        XCTAssertEqual(library.revision, 0, "exercises alone are no plan")
        let gymA = StarterLibrary.workouts[0]
        try phone.addStarterWorkout(gymA.id)
        let sent = try waitingSnapshot(phone)
        XCTAssertEqual(sent.workouts[0].plan.exercises.map(\.exerciseKey), ["db-bench-press", "mine", "db-shoulder-press"])
        XCTAssertTrue(sent.workouts[0].plan.exercises.allSatisfy { $0.suggestedWeightGrams == nil }, "no sample weights")
        try phone.addStarterWorkout(gymA.id)
        try phone.addStarterExercises()
        XCTAssertEqual(try waitingSnapshot(phone), sent)
        try phone.setWorkoutArchived(gymA.id, true)
        try phone.addStarterWorkout(gymA.id)
        XCTAssertEqual(try phone.planLibrary().workouts.map(\.isArchived), [false])
    }

    // MARK: L5. The upgrade

    func testTheV7MigrationOfAV5StoreKeepsEveryWorkoutSetAndCorrection() throws {
        let (_, done, running) = try seedBuild10Watch()
        let (phone, _) = try dir.phoneWithPlan()

        // Without `v6`, and on either side of a stand-in for it.
        for order in ["alone", "others first", "others after"] {
            let (path, tables) = try makeV5Fixture(order, from: "source")
            let queue = try DatabaseQueue(path: path)
            let before = try rows(queue, tables)
            try assertBuild10Values(queue, order)
            if order == "others first" { try applyStandInForV6(queue) }
            try queue.close()

            let migrated = try AppDatabase(path: path, role: .watch, nowMs: 3)
            if order == "others after" { try applyStandInForV6(migrated.dbQueue) }
            XCTAssertEqual(try rows(migrated.dbQueue, tables), before, "every v5 row and rowid, unchanged: \(order)")
            try assertBuild10Values(migrated.dbQueue, order)
            XCTAssertTrue(try migrated.launchSummary().appliedMigrations.contains("v7-plan-library"))
            XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0)

            try assertBuild10Summaries(migrated, done: done.workoutID, running: running.workoutID, order)
            XCTAssertEqual(try migrated.restTimer(workoutID: running.workoutID)?.deadlineMs, 94_000)
            XCTAssertEqual(try migrated.pendingOperations().map(\.operation.sequence), [1, 2, 3, 4, 5, 6])

            for table in ["planned_exercise", "performed_exercise", "set_attempt"] {
                XCTAssertThrowsError(try migrated.rawWrite("DELETE FROM \(table)"), table)
            }
            XCTAssertThrowsError(try migrated.rawWrite("UPDATE planned_exercise SET rest_seconds = 1"), "still immutable")
            XCTAssertThrowsError(
                try migrated.rawWrite("UPDATE set_attempt SET reps = 1"), "still one revision at a time")

            // The open workout goes on, and a plan from the phone can arrive beside it.
            _ = try migrated.confirmSet(
                token: UUID(), occurrenceID: running.exercises[1].slots[1].occurrenceID, values: lift(8), nowMs: 5_000)
            try tell(migrated, of: phone)
            _ = try migrated.finishWorkout(token: UUID(), workoutID: running.workoutID, nowMs: 6_000)
            XCTAssertEqual(try startNext(migrated, nowMs: 7_000).exercises.count, 2)
        }
    }

    /// The upgrade from build 10 runs `v7` to `v10`, on the watch and on the phone.
    func testAV5StoreGoesThroughV7V8AndV9TogetherAndReadsTheSame() throws {
        let (watch, done, running) = try seedBuild10Watch()
        try seedBuild10Phone(from: watch)
        for (source, role) in [("source", DeviceRole.watch), ("received", DeviceRole.phone)] {
            let (path, tables) = try makeV5Fixture("together \(source)", from: source)
            let queue = try DatabaseQueue(path: path)
            let before = try rows(queue, tables)
            try assertBuild10Values(queue, source, role: role)
            try queue.close()

            let migrated = try AppDatabase(path: path, role: role, nowMs: 3)
            XCTAssertEqual(
                try lastFourMigrations(migrated.dbQueue),
                ["v7-plan-library", "v8-health-runs", "v9-bjj-sessions", "v10-session-effort"], source)
            XCTAssertEqual(try rows(migrated.dbQueue, tables), before, "every v5 row and rowid, unchanged: \(source)")
            try assertBuild10Values(migrated.dbQueue, source, role: role)
            try assertBuild10Summaries(migrated, done: done.workoutID, running: running.workoutID, source)
            XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0, source)
            XCTAssertEqual(try migrated.healthRunsRead().runs, [], source)
            XCTAssertEqual(try migrated.bjjSessions(), [], source)

            // All three features write to the upgraded phone, and the workouts still read the same.
            guard role == .phone else { continue }
            try assertBuild10History(migrated)
            try migrated.saveExercise(PlanSample.squat, nowMs: 10)
            try migrated.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.squat)]), nowMs: 11)
            let run = HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: "Runner", sourceBundle: "com.example.runner",
                device: nil, startedAtMs: 1_000_000, endedAtMs: 2_800_000, durationSeconds: 1_800, distanceMeters: 5_000,
                averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
            try migrated.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data("a1".utf8)), nowMs: 12)
            let bjj = BJJEntry(startedAtMs: 3_000_000, style: .noGi, classMinutes: 45, sparringMinutes: 30, effort: 7)
            try migrated.logBJJSession(UUID(), bjj, nowMs: 8_000_000)
            XCTAssertEqual(try migrated.planLibrary().workouts.map(\.details.name), ["Day 1"])
            XCTAssertEqual(try migrated.healthRunsRead().runs.map(\.distanceMeters), [5_000])
            XCTAssertEqual(try migrated.bjjSessions().map(\.entry), [bjj])
            try assertBuild10Values(migrated.dbQueue, source, role: role)
            try assertBuild10Summaries(migrated, done: done.workoutID, running: running.workoutID, source)
            try assertBuild10History(migrated)
        }
    }

    /// A store that a build with the runs but without the library upgraded first: `v7` runs after `v8`,
    /// then `v9` and `v10`.
    func testAStoreThatAlreadyHasV8GetsV7AndV9AndReadsTheSame() throws {
        let (watch, done, running) = try seedBuild10Watch()
        try seedBuild10Phone(from: watch)
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-0000000000A1"))
        let second = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-0000000000B2"))
        for (source, role) in [("source", DeviceRole.watch), ("received", DeviceRole.phone)] {
            let (path, v5Tables) = try makeV5Fixture("v8 first \(source)", from: source)
            let queue = try DatabaseQueue(path: path)
            var runsOnly = DatabaseMigrator()
            runsOnly.registerMigration("v8-health-runs") { db in try AppDatabase.createHealthRunsSchema(db) }
            try runsOnly.migrate(queue)
            if role == .phone {
                try queue.write { db -> Void in
                    try db.execute(sql: """
                        INSERT INTO health_run (health_uuid, source_name, source_bundle, device, started_at_ms, ended_at_ms,
                            duration_ms, distance_m, average_heart_rate_bpm, active_energy_kcal, is_indoor, first_imported_at_ms)
                        VALUES
                            ('00000000-0000-0000-0000-0000000000A1', 'Apple Watch', 'com.apple.health.SYNTHETIC', 'Watch',
                                1000000, 2800000, 1790000, 5012, 152, 402, 0, 7),
                            ('00000000-0000-0000-0000-0000000000B2', 'Runner', 'com.example.runner', NULL,
                                1000500, 2800500, NULL, NULL, NULL, NULL, NULL, 8);
                        INSERT INTO health_run_decision (first_uuid, second_uuid, decision, decided_at_ms) VALUES
                            ('00000000-0000-0000-0000-0000000000A1', '00000000-0000-0000-0000-0000000000B2', 'same', 9);
                        UPDATE health_run_import SET connected_at_ms = 5, anchor = X'6131', last_import_at_ms = 6;
                        """)
                }
            }
            let tables = v5Tables + ["health_run", "health_run_decision", "health_run_import"]
            let before = try rows(queue, tables)
            try assertBuild10Values(queue, source, role: role)
            try queue.close()

            let migrated = try AppDatabase(path: path, role: role, nowMs: 3)
            XCTAssertEqual(
                try lastFourMigrations(migrated.dbQueue),
                ["v8-health-runs", "v7-plan-library", "v9-bjj-sessions", "v10-session-effort"], source)
            XCTAssertEqual(try migrated.bjjSessions(), [], source)
            XCTAssertEqual(try rows(migrated.dbQueue, tables), before, "every v5 and v8 row and rowid, unchanged: \(source)")
            try assertBuild10Values(migrated.dbQueue, source, role: role)
            try assertBuild10Summaries(migrated, done: done.workoutID, running: running.workoutID, source)
            XCTAssertEqual(try migrated.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0, source)

            guard role == .phone else { continue }
            try assertBuild10History(migrated)
            XCTAssertEqual(try migrated.healthRunsRead(), HealthRunsRead(
                runs: [
                    HealthRun(
                        healthUUID: second, sourceName: "Runner", sourceBundle: "com.example.runner", device: nil,
                        startedAtMs: 1_000_500, endedAtMs: 2_800_500, durationMs: nil, distanceMeters: nil,
                        averageHeartRateBpm: nil, activeEnergyKcal: nil, isIndoor: nil),
                    HealthRun(
                        healthUUID: first, sourceName: "Apple Watch", sourceBundle: "com.apple.health.SYNTHETIC",
                        device: "Watch", startedAtMs: 1_000_000, endedAtMs: 2_800_000, durationMs: 1_790_000,
                        distanceMeters: 5_012, averageHeartRateBpm: 152, activeEnergyKcal: 402, isIndoor: false),
                ],
                decisions: [RunPair(first, second): .same],
                status: HealthRunImportStatus(connectedAtMs: 5, anchor: Data("a1".utf8), lastImportAtMs: 6)))
        }
    }

    /// What a build 10 watch can hold, in the store "source": a finished workout with a corrected set,
    /// and an open one.
    private func seedBuild10Watch() throws -> (store: AppDatabase, done: StartedWorkout, running: StartedWorkout) {
        let source = try dir.open("source", .watch)
        let seeded = try source.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let done = try source.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 500)
        let logged = try source.confirmSet(
            token: UUID(), occurrenceID: done.exercises[0].slots[1].occurrenceID, values: lift(10), nowMs: 1_000)
        _ = try source.correctSet(
            token: UUID(), attemptID: logged.attemptID, expectedRevision: logged.revision,
            values: lift(9, weight: 26_300), nowMs: 1_100)
        _ = try source.finishWorkout(token: UUID(), workoutID: done.workoutID, nowMs: 2_000)
        let running = try source.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 3_000)
        _ = try source.confirmSet(
            token: UUID(), occurrenceID: running.exercises[1].slots[0].occurrenceID, values: lift(8), nowMs: 4_000)
        return (store: source, done: done, running: running)
    }

    /// The phone beside it, in the store "received": it has every operation. The watch has no
    /// acknowledgement yet, so its operations are still pending.
    private func seedBuild10Phone(from watch: AppDatabase) throws {
        let phone = try dir.open("received", .phone)
        for entry in try watch.pendingOperations() {
            XCTAssertEqual(try phone.ingest(entry.operation, nowMs: 5_000).disposition, .applied)
        }
    }

    /// The last four migrations in the order in which they ran, which is not always the order of
    /// registration.
    private func lastFourMigrations(_ queue: DatabaseQueue) throws -> [String] {
        let all = try queue.read { db -> [String] in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        return Array(all.suffix(4))
    }

    /// Both workouts as the app reads them, as values written down here.
    private func assertBuild10Summaries(_ store: AppDatabase, done: UUID, running: UUID, _ name: String) throws {
        let finished = try store.summary(workoutID: done)
        XCTAssertEqual(finished.status, .finished, name)
        XCTAssertEqual(finished.exercises.map(\.exerciseKey), ["db-bench-press", "db-row", "db-shoulder-press"], name)
        XCTAssertEqual(finished.exercises.map(\.totalReps), [9, 0, 0], name)
        XCTAssertEqual(finished.exercises[0].volumeGramReps, 473_400, name)
        XCTAssertEqual(finished.exercises[0].sets.map(\.revision), [2], "the corrected set: \(name)")
        let open = try store.summary(workoutID: running)
        XCTAssertEqual(open.status, .active, name)
        XCTAssertEqual(open.exercises.map(\.totalReps), [0, 8, 0], name)
        XCTAssertEqual(open.exercises[1].volumeGramReps, 448_000, name)
    }

    /// What the phone's History and workout screens read: both workouts, and the one corrected set.
    private func assertBuild10History(_ phone: AppDatabase) throws {
        let workouts = try phone.phoneStoreRead().workouts
        XCTAssertEqual(workouts.map(\.startedAtMs), [3_000, 500])
        XCTAssertEqual(workouts.map(\.finishedAtMs), [nil, 2_000])
        XCTAssertEqual(workouts.map(\.planName), ["Gym A (synthetic)", "Gym A (synthetic)"])
        let corrected = workouts.flatMap(\.exercises).flatMap(\.slots).filter(\.valuesCorrected)
        XCTAssertEqual(corrected.map { slot -> Int64? in slot.live?.weightGrams }, [26_300])
        XCTAssertEqual(corrected.map { slot -> Int64? in slot.live?.reps }, [9])
    }

    /// A store with the v1 to v5 migrations only, holding every v1 to v5 row of the store `source`.
    private func makeV5Fixture(_ name: String, from source: String) throws -> (path: String, tables: [String]) {
        let path = dir.path("fixture \(name)")
        let sourcePath = dir.path(source)
        let queue = try DatabaseQueue(path: path)
        try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
        let tables = try queue.writeWithoutTransaction { db -> [String] in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
                """)
            XCTAssertFalse(tables.contains("library_exercise"))
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [sourcePath])
            try db.inTransaction {
                for table in tables {
                    try db.execute(sql: "DELETE FROM main.\"\(table)\"")
                    let names = try Row.fetchAll(db, sql: "PRAGMA main.table_info(\"\(table)\")")
                        .map { column -> String in
                            let name: String = column["name"]
                            return "\"\(name)\""
                        }
                        .joined(separator: ", ")
                    // A gap in the rowids, so a copy that numbers the rows again shows.
                    let gap = ["performed_exercise", "set_attempt"].contains(table)
                    try db.execute(sql: """
                        INSERT INTO main."\(table)" (\(gap ? "rowid, " : "")\(names))
                        SELECT \(gap ? "rowid + 100, " : "")\(names) FROM source."\(table)" ORDER BY rowid
                        """)
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            return tables
        }
        try queue.close()
        return (path: path, tables: tables)
    }

    private func rows(_ queue: DatabaseQueue, _ tables: [String]) throws -> [String: [DumpRow]] {
        try queue.read { db -> [String: [DumpRow]] in
            var rows: [String: [DumpRow]] = [:]
            for table in tables {
                rows[table] = try DumpRow.fetchAll(db, "SELECT rowid AS _rowid, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }

    /// The open workout, the finished one and the correction, as values written down here: what a
    /// build 10 store holds must not depend on what this build reads.
    private func assertBuild10Values(_ queue: DatabaseQueue, _ order: String, role: DeviceRole = .watch) throws {
        func texts(_ sql: String) throws -> [String] {
            try queue.read { db -> [String] in try String.fetchAll(db, sql: sql) }
        }
        XCTAssertEqual(try texts("""
            SELECT status || ' ' || started_at_ms || ' ' || COALESCE(finished_at_ms, 'open') FROM workout ORDER BY rowid
            """), ["finished 500 2000", "active 3000 open"], order)
        XCTAssertEqual(try texts("""
            SELECT rowid || ': ' || weight_grams || ' x ' || reps || ' rir ' || rir || ' r' || revision || ' ' || status
                || ' ' || confirmed_at_ms
            FROM set_attempt ORDER BY rowid
            """), ["101: 26300 x 9 rir 2 r2 live 1000", "102: 28000 x 8 rir 2 r1 live 4000"], order)
        XCTAssertEqual(try texts("""
            SELECT exercise_key || ' ' || equipment_key || ' ' || load_convention || ' ' || implement_count || ' '
                || rest_seconds
            FROM performed_exercise ORDER BY rowid LIMIT 3
            """), [
                "db-bench-press two-dumbbells perDumbbell 2 120", "db-row two-dumbbells perDumbbell 2 90",
                "db-shoulder-press two-dumbbells perDumbbell 2 90",
            ], order)
        // The watch's operations wait in its outbox; the phone's copy is in its inbox.
        let operations = role == .watch
            ? "SELECT kind || ' ' || status FROM operation_outbox ORDER BY sequence"
            : "SELECT kind || ' ' || disposition FROM operation_inbox ORDER BY sequence"
        let state = role == .watch ? "pending" : "applied"
        XCTAssertEqual(
            try texts(operations),
            ["startWorkout \(state)", "confirmSet \(state)", "correctSet \(state)", "finishWorkout \(state)",
             "startWorkout \(state)", "confirmSet \(state)"], order)
    }
}
