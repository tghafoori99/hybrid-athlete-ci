import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// Host tests for the watch-side workout store (F2 slice 1). They run on Linux and macOS; they do
/// not exercise a physical device. Reference cases are named after the F0 test they port.
final class WorkoutStoreTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-workout-\(UUID().uuidString)")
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

    private func firstExercise(_ store: AppDatabase, _ workoutID: UUID) throws -> ExerciseSummary {
        try store.summary(workoutID: workoutID).exercises[0]
    }

    // MARK: G6. Migration

    func testV1DatabaseKeepsItsIdentityLaunchLogAndPingsAfterV2() throws {
        let installation = UUID()
        let epoch = UUID()
        let pingID = UUID()
        let acknowledgedPingID = UUID()
        let inboundPingID = UUID()
        let peerInstallation = UUID()
        let peerEpoch = UUID()
        do {
            let queue = try DatabaseQueue(path: path("watch"))
            try AppDatabase.migrator.migrate(queue, upTo: "v1-installation-launch-probe")
            try queue.write { db -> Void in
                try db.execute(
                    sql: """
                        INSERT INTO installation (id, installation_id, database_epoch, role, created_at_ms)
                        VALUES (1, ?, ?, 'watch', 5)
                        """,
                    arguments: [installation.uuidString, epoch.uuidString])
                try db.execute(sql: "INSERT INTO launch (build, launched_at_ms) VALUES ('0.1.0 (1)', 10)")
                try db.execute(
                    sql: "INSERT INTO probe_outbound (ping_id, sequence, sent_at_ms) VALUES (?, 1, 20)",
                    arguments: [pingID.uuidString])
                try db.execute(
                    sql: """
                        INSERT INTO probe_outbound (ping_id, sequence, sent_at_ms, acked_at_ms,
                            receiver_installation_id, receiver_epoch, receiver_sequence)
                        VALUES (?, 2, 30, 45, ?, ?, 7)
                        """,
                    arguments: [acknowledgedPingID.uuidString, peerInstallation.uuidString, peerEpoch.uuidString])
                try db.execute(
                    sql: """
                        INSERT INTO probe_inbound (ping_id, sender_installation_id, sender_epoch, sender_sequence,
                            sent_at_ms, receiver_sequence, committed_at_ms)
                        VALUES (?, ?, ?, 3, 50, 1, 60)
                        """,
                    arguments: [inboundPingID.uuidString, peerInstallation.uuidString, peerEpoch.uuidString])
            }
            let applied = try queue.read { db -> [String] in try AppDatabase.migrator.appliedMigrations(db) }
            XCTAssertEqual(applied, ["v1-installation-launch-probe"])
        }

        let store = try open("watch", .watch)
        XCTAssertEqual(
            store.identity,
            InstallationIdentity(installationID: installation, databaseEpoch: epoch, role: .watch, createdAtMs: 5))
        let launches = try store.launchSummary()
        XCTAssertEqual(launches.launchCount, 1)
        XCTAssertEqual(launches.builds, ["0.1.0 (1)"])
        XCTAssertEqual(
            launches.appliedMigrations,
            ["v1-installation-launch-probe", "v2-workout-sets-operations", "v3-sessions-extra-sets-rest",
             "v4-watch-settings-warmup-rest", "v5-watch-health-workout", "v6-session-figures", "v7-plan-library",
             "v8-health-runs", "v9-bjj-sessions", "v10-session-effort", "v11-training-block", "v12-workout-changes", "v13-recovery", "v14-planned-runs", "v15-adapting-plan", "v16-block-review", "v17-typical-effort"])
        let pings = try store.pendingPings()
        XCTAssertEqual(pings.map(\.pingID), [pingID])
        XCTAssertEqual(pings.map(\.senderEpoch), [epoch])
        XCTAssertEqual(pings.map(\.sentAtMs), [20])
        let probe = try store.probeSnapshot()
        XCTAssertEqual(probe.sent, 2, "the pending and the acknowledged outbound ping both survive")
        XCTAssertEqual(probe.acknowledged, 1)
        XCTAssertEqual(probe.received, 1, "the inbound ping survives")
        XCTAssertEqual(probe.lastRoundTripMs, 15)
        XCTAssertEqual(probe.peerInstallationID, peerInstallation)
        XCTAssertEqual(probe.peerEpoch, peerEpoch)
        // The inbound ping is still recognised: a repeat returns its original receipt.
        let repeated = try store.receive(
            ProbePing(pingID: inboundPingID, senderInstallationID: peerInstallation, senderEpoch: peerEpoch,
                      senderSequence: 3, sentAtMs: 50),
            nowMs: 999)
        XCTAssertEqual(repeated.receiverSequence, 1)
        XCTAssertEqual(repeated.committedAtMs, 60)
        XCTAssertEqual(try store.probeSnapshot().received, 1)

        let workout = try WatchWorkout.start(store)
        try workout.confirm(0, reps: 8)
        XCTAssertEqual(try firstExercise(store, workout.workoutID).volumeGramReps, 448_000)
        XCTAssertEqual(try open("watch", .watch).identity.databaseEpoch, epoch)
    }

    // MARK: Plan, start and suggestions

    /// Reference: testSuggestionsDoNotBecomeSets.
    func testPlanRowsAndSuggestionsAreNeverSets() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        let summary = try watch.summary(workoutID: workout.workoutID)
        XCTAssertEqual(summary.status, .active)
        XCTAssertEqual(summary.dataRevision, 1)
        XCTAssertEqual(summary.exercises.count, 1)
        let exercise = summary.exercises[0]
        XCTAssertEqual(exercise.exerciseKey, "db-bench-press")
        XCTAssertEqual(exercise.loadConvention, .perDumbbell)
        XCTAssertEqual(exercise.implementCount, 2)
        XCTAssertEqual(exercise.plannedSetCount, 3)
        XCTAssertEqual(exercise.sets, [])
        XCTAssertEqual(exercise.totalReps, 0)
        XCTAssertEqual(exercise.volumeGramReps, 0)
        XCTAssertEqual(exercise.progression, "INCOMPLETE_SESSION")
        XCTAssertEqual(exercise.methodID, "strength.volume_load.v1")
        XCTAssertNil(try watch.restTimer(workoutID: workout.workoutID))
        XCTAssertEqual(try workout.pending().map(\.kind), [.startWorkout])

        XCTAssertEqual(try watch.rawCount("SELECT suggested_weight_grams FROM planned_exercise"), 28_000)
        XCTAssertEqual(try watch.rawCount("SELECT suggested_reps FROM planned_exercise"), 8)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_attempt"), 0)

        let started = workout.started.exercises[0]
        XCTAssertEqual(started.plannedExerciseID, workout.plan.plannedExerciseIDs[0])
        XCTAssertNotEqual(started.performedExerciseID, started.plannedExerciseID)
        XCTAssertEqual(started.slots.map(\.ordinal), [1, 2, 3])
        XCTAssertEqual(started.slots.map(\.kind), [.working, .working, .working])

        XCTAssertThrowsError(try watch.rawWrite("UPDATE planned_exercise SET suggested_reps = 9"))
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM planned_exercise"))
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM planned_session"))
    }

    func testSeedAndStartRetriesReturnTheFirstResultAndOnlyOneWorkoutIsActive() throws {
        let watch = try open("watch", .watch)
        let seedToken = UUID()
        let plan = try watch.seedSyntheticPlan(token: seedToken)
        XCTAssertEqual(try watch.seedSyntheticPlan(token: seedToken), plan)
        var other = SyntheticPlan.benchPress
        other.workingSets = 4
        XCTAssertThrowsError(try watch.seedSyntheticPlan(token: seedToken, plan: other)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM planned_session"), 1)

        let token = UUID()
        let first = try watch.startWorkout(token: token, plannedSessionID: plan.plannedSessionID, nowMs: 100)
        let retry = try watch.startWorkout(token: token, plannedSessionID: plan.plannedSessionID, nowMs: 999)
        XCTAssertEqual(first, retry)
        XCTAssertEqual(first.sequence, 1)
        XCTAssertEqual(first.operationID, token)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 1)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_occurrence"), 3)
        XCTAssertEqual(try watch.pendingOperations().count, 1)
        XCTAssertThrowsError(try watch.startWorkout(token: token, plannedSessionID: UUID(), nowMs: 100)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("token reused for a different command"))
        }
        XCTAssertThrowsError(try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 200)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("a workout is already active"))
        }
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 1)

        _ = try watch.finishWorkout(token: UUID(), workoutID: first.workoutID, nowMs: 300)
        XCTAssertThrowsError(try watch.startWorkout(token: UUID(), plannedSessionID: UUID(), nowMs: 350)) { error in
            XCTAssertEqual(error as? StoreError, .invalid("unknown plan"))
        }
        let second = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 400)
        XCTAssertNotEqual(second.workoutID, first.workoutID)
        XCTAssertEqual(second.sequence, 3)
        XCTAssertTrue(Set(second.exercises[0].slots.map(\.occurrenceID)).isDisjoint(with: first.exercises[0].slots.map(\.occurrenceID)))
    }

    func testPhoneStoreRefusesEveryWatchCommand() throws {
        let phone = try open("phone", .phone)
        let refusal = StoreError.invalid("only the watch writes workouts")
        XCTAssertThrowsError(try phone.seedSyntheticPlan(token: UUID())) { XCTAssertEqual($0 as? StoreError, refusal) }
        XCTAssertThrowsError(try phone.startWorkout(token: UUID(), plannedSessionID: UUID())) { XCTAssertEqual($0 as? StoreError, refusal) }
        XCTAssertThrowsError(try phone.confirmSet(token: UUID(), occurrenceID: UUID(), values: lift(8))) {
            XCTAssertEqual($0 as? StoreError, refusal)
        }
        XCTAssertThrowsError(try phone.correctSet(token: UUID(), attemptID: UUID(), expectedRevision: 1, values: lift(8))) {
            XCTAssertEqual($0 as? StoreError, refusal)
        }
        XCTAssertThrowsError(try phone.voidSet(token: UUID(), attemptID: UUID(), expectedRevision: 1)) {
            XCTAssertEqual($0 as? StoreError, refusal)
        }
        XCTAssertThrowsError(try phone.finishWorkout(token: UUID(), workoutID: UUID())) { XCTAssertEqual($0 as? StoreError, refusal) }
        XCTAssertTrue(try phone.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM planned_session"), 0)
    }

    // MARK: G1. A set is saved with its operation and rest deadline, or not at all

    /// Reference: testOfflineReopenAndTimerPersistence.
    func testConfirmedSetSurvivesReopenWithItsOperationAndRestDeadline() throws {
        let workoutID: UUID
        let record: SetRecord
        do {
            let watch = try open("watch", .watch)
            let workout = try WatchWorkout.start(watch)
            workoutID = workout.workoutID
            record = try workout.confirm(0, reps: 8, nowMs: 1_000_000)
            XCTAssertEqual(record.restDeadlineMs, 1_120_000)
            XCTAssertEqual(record.revision, 1)
            XCTAssertEqual(record.status, .live)
            XCTAssertEqual(record.sequence, 2)
            XCTAssertEqual(record.values, lift(8))
        }
        let reopened = try open("watch", .watch)
        let pending = try reopened.pendingOperations()
        XCTAssertEqual(pending.map(\.operation.kind), [.startWorkout, .confirmSet])
        XCTAssertEqual(pending.map(\.operation.sequence), [1, 2])
        XCTAssertEqual(pending.map(\.status), [.pending, .pending])
        let exercise = try firstExercise(reopened, workoutID)
        XCTAssertEqual(exercise.volumeGramReps, 448_000)
        XCTAssertEqual(exercise.sets.map(\.attemptID), [record.attemptID])
        XCTAssertEqual(try reopened.restTimer(workoutID: workoutID), RestTimer(occurrenceID: record.occurrenceID, deadlineMs: 1_120_000))
    }

    /// Reference: testLocalTransactionRollbackIncludingRestAndOutbox.
    func testFailureBeforeCommitKeepsNothingAndTheRetrySavesOnce() throws {
        let failing = FaultSwitch(on: false)
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1) { _, operation in
            if operation == "confirmSet", failing.isOn {
                throw StoreError.storage("injected failure")
            }
        }
        let workout = try WatchWorkout.start(watch)
        failing.set(true)
        let token = UUID()
        XCTAssertThrowsError(try watch.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 1_000)) { error in
            XCTAssertEqual(error as? StoreError, .storage("injected failure"))
        }
        XCTAssertEqual(try workout.pending().map(\.kind), [.startWorkout])
        XCTAssertEqual(try firstExercise(watch, workout.workoutID).sets, [])
        XCTAssertEqual(try watch.summary(workoutID: workout.workoutID).dataRevision, 1)
        XCTAssertNil(try watch.restTimer(workoutID: workout.workoutID))
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_attempt"), 0)

        failing.set(false)
        let saved = try watch.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 2_000)
        XCTAssertEqual(saved.sequence, 2)
        XCTAssertEqual(saved.restDeadlineMs, 122_000)
        let again = try watch.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 3_000)
        XCTAssertEqual(again, saved)
        XCTAssertEqual(try workout.pending().map(\.kind), [.startWorkout, .confirmSet])
        XCTAssertEqual(try watch.summary(workoutID: workout.workoutID).dataRevision, 2)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_attempt"), 1)
    }

    func testFailedCommitOnConfirmKeepsNothingAndTheRetrySavesOnce() throws {
        let failing = FaultSwitch(on: false)
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1) { db, operation in
            guard operation == "confirmSet", failing.isOn else { return }
            // A deferred foreign key is checked only at COMMIT, so the body succeeds and COMMIT fails.
            try db.execute(sql: """
                CREATE TABLE fault_parent (id INTEGER PRIMARY KEY);
                CREATE TABLE fault_child (
                    parent_id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
                INSERT INTO fault_child (parent_id) VALUES (42);
                """)
        }
        let workout = try WatchWorkout.start(watch)
        failing.set(true)
        let token = UUID()
        XCTAssertThrowsError(try watch.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 1_000),
                             "a failed COMMIT must not report the set as saved")
        XCTAssertEqual(try workout.pending().map(\.kind), [.startWorkout])
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_attempt"), 0)
        XCTAssertNil(try watch.restTimer(workoutID: workout.workoutID))
        XCTAssertEqual(try watch.summary(workoutID: workout.workoutID).dataRevision, 1)

        failing.set(false)
        let saved = try watch.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 2_000)
        XCTAssertEqual(saved.sequence, 2, "the failed attempt left no gap in the sequence")
        XCTAssertEqual(try watch.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 3_000), saved)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM set_attempt"), 1)
        XCTAssertEqual(try workout.pending().count, 2)
    }

    // MARK: G2. The same token never makes a second set

    /// Reference: testLocalIdempotentRetryAndCompetingConfirmation.
    func testSameTokenReturnsTheFirstSetAndASecondConfirmOnTheSlotIsRefused() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        let token = UUID()
        let first = try store.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 1_000)
        let retry = try store.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(8), nowMs: 5_000)
        XCTAssertEqual(first, retry)
        XCTAssertEqual(first.operationID, token)
        XCTAssertEqual(try workout.pending().count, 2)

        XCTAssertThrowsError(try workout.confirm(0, reps: 8)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("the slot already has a live set"))
        }
        let reused = StoreError.conflict("token reused for a different command")
        XCTAssertThrowsError(try store.confirmSet(token: token, occurrenceID: workout.slots[0], values: lift(9), nowMs: 1_000)) {
            XCTAssertEqual($0 as? StoreError, reused)
        }
        XCTAssertThrowsError(try store.confirmSet(token: token, occurrenceID: workout.slots[1], values: lift(8), nowMs: 1_000)) {
            XCTAssertEqual($0 as? StoreError, reused)
        }
        XCTAssertThrowsError(try store.correctSet(token: token, attemptID: first.attemptID, expectedRevision: 1, values: lift(9))) {
            XCTAssertEqual($0 as? StoreError, reused)
        }
        XCTAssertThrowsError(try store.finishWorkout(token: token, workoutID: workout.workoutID)) {
            XCTAssertEqual($0 as? StoreError, reused)
        }
        XCTAssertEqual(try workout.pending().count, 2)
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM set_attempt"), 1)

        // The schema also refuses a second live attempt on the slot.
        XCTAssertThrowsError(try store.rawWrite(
            """
            INSERT INTO set_attempt (id, occurrence_id, revision, status, weight_grams, reps, confirmed_at_ms)
            VALUES (?, ?, 1, 'live', 28000, 8, 1)
            """,
            [UUID().uuidString, workout.slots[0].uuidString]))
    }

    // MARK: G3 and G4 on the watch

    /// Reference: testVolumeCorrectionAndVoidNoStaleMetrics, on the watch alone.
    func testCorrectionAndVoidOraclesOnTheWatch() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        var records: [SetRecord] = []
        for (slot, reps) in [Int64(10), 9, 8].enumerated() {
            records.append(try workout.confirm(slot, reps: reps))
        }
        let before = try firstExercise(store, workout.workoutID)
        XCTAssertEqual(before.volumeGramReps, 1_512_000)
        XCTAssertEqual(before.totalReps, 27)
        XCTAssertEqual(before.progression, "REP_RANGE_TOP_NOT_MET")
        XCTAssertEqual(before.dataRevision, 4)

        let corrected = try store.correctSet(token: UUID(), attemptID: records[2].attemptID, expectedRevision: 1, values: lift(7))
        XCTAssertEqual(corrected.revision, 2)
        let after = try firstExercise(store, workout.workoutID)
        XCTAssertEqual(after.volumeGramReps, 1_456_000)
        XCTAssertEqual(after.totalReps, 26)
        XCTAssertEqual(after.dataRevision, 5)
        XCTAssertEqual(after.sets.map(\.revision), [1, 1, 2])

        let voided = try store.voidSet(token: UUID(), attemptID: records[2].attemptID, expectedRevision: 2)
        XCTAssertEqual(voided.revision, 3)
        XCTAssertEqual(voided.status, .voided)
        let final = try firstExercise(store, workout.workoutID)
        XCTAssertEqual(final.volumeGramReps, 1_064_000)
        XCTAssertEqual(final.totalReps, 19)
        XCTAssertEqual(final.progression, "INCOMPLETE_SESSION")
        XCTAssertEqual(final.dataRevision, 6)
        XCTAssertEqual(final.sets.map(\.attemptID), [records[0].attemptID, records[1].attemptID])
        XCTAssertNil(try store.restTimer(workoutID: workout.workoutID), "the voided set's rest period ends with it")
    }

    func testStaleRevisionsAndChangesToAVoidedSetAreRefused() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        let logged = try workout.confirm(0, reps: 8)
        _ = try store.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(9))
        let stale = StoreError.conflict("the set has changed since that revision")
        XCTAssertThrowsError(try store.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(10))) {
            XCTAssertEqual($0 as? StoreError, stale)
        }
        XCTAssertThrowsError(try store.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1)) {
            XCTAssertEqual($0 as? StoreError, stale)
        }
        _ = try store.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 2)
        let voided = StoreError.conflict("a voided set cannot change")
        XCTAssertThrowsError(try store.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 3, values: lift(10))) {
            XCTAssertEqual($0 as? StoreError, voided)
        }
        XCTAssertThrowsError(try store.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 3)) {
            XCTAssertEqual($0 as? StoreError, voided)
        }
        XCTAssertThrowsError(try store.correctSet(token: UUID(), attemptID: UUID(), expectedRevision: 1, values: lift(8))) {
            XCTAssertEqual($0 as? StoreError, .invalid("unknown set"))
        }
        XCTAssertThrowsError(try store.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 0, values: lift(8))) {
            XCTAssertEqual($0 as? StoreError, .invalid("expected revision must be positive"))
        }

        // The schema keeps a voided attempt exactly as it is.
        XCTAssertThrowsError(try store.rawWrite("UPDATE set_attempt SET status = 'live', revision = revision + 1"))
        XCTAssertThrowsError(try store.rawWrite("DELETE FROM set_attempt"))
        XCTAssertEqual(try store.rawCount(
            "SELECT COUNT(*) FROM set_attempt WHERE status = 'voided' AND revision = 3 AND reps = 9"), 1)
        XCTAssertEqual(try firstExercise(store, workout.workoutID).sets, [])
        XCTAssertEqual(try workout.pending().map(\.kind), [.startWorkout, .confirmSet, .correctSet, .voidSet])
    }

    func testRelogAfterVoidIsANewAttemptAndTheVoidedOneNeverChanges() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        let first = try workout.confirm(0, reps: 8)
        _ = try store.voidSet(token: UUID(), attemptID: first.attemptID, expectedRevision: 1)
        let second = try workout.confirm(0, reps: 9)
        XCTAssertNotEqual(second.attemptID, first.attemptID)
        XCTAssertEqual(second.occurrenceID, first.occurrenceID)
        XCTAssertEqual(second.revision, 1)
        let exercise = try firstExercise(store, workout.workoutID)
        XCTAssertEqual(exercise.sets.map(\.attemptID), [second.attemptID])
        XCTAssertEqual(exercise.totalReps, 9)
        XCTAssertEqual(try store.rawCount(
            "SELECT COUNT(*) FROM set_attempt WHERE status = 'voided' AND revision = 2 AND reps = 8"), 1)

        let relog = try XCTUnwrap(try workout.pending().last)
        XCTAssertEqual(BodyCoding.decode(ConfirmSetBody.self, relog)?.priorAttemptID, first.attemptID)

        _ = try store.voidSet(token: UUID(), attemptID: second.attemptID, expectedRevision: 1)
        _ = try workout.confirm(0, reps: 10)
        let third = try XCTUnwrap(try workout.pending().last)
        XCTAssertEqual(BodyCoding.decode(ConfirmSetBody.self, third)?.priorAttemptID, second.attemptID,
                       "a new attempt follows the latest one on the slot")
        XCTAssertEqual(try firstExercise(store, workout.workoutID).totalReps, 10)
    }

    func testVoidClearsTheRestDeadlineOnlyForItsOwnSlot() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        let first = try workout.confirm(0, reps: 8, nowMs: 1_000)
        let second = try workout.confirm(1, reps: 8, nowMs: 2_000)
        let timer = RestTimer(occurrenceID: workout.slots[1], deadlineMs: 122_000)
        XCTAssertEqual(try store.restTimer(workoutID: workout.workoutID), timer)
        _ = try store.voidSet(token: UUID(), attemptID: first.attemptID, expectedRevision: 1)
        XCTAssertEqual(try store.restTimer(workoutID: workout.workoutID), timer, "voiding another slot leaves the timer")
        _ = try store.correctSet(token: UUID(), attemptID: second.attemptID, expectedRevision: 1, values: lift(9))
        XCTAssertEqual(try store.restTimer(workoutID: workout.workoutID), timer)
        _ = try store.voidSet(token: UUID(), attemptID: second.attemptID, expectedRevision: 2)
        XCTAssertNil(try store.restTimer(workoutID: workout.workoutID))
    }

    /// F3-01a changed the F2 rule "no new set on a finished workout": a forgotten set may be logged
    /// after finishing. It starts no rest and the workout stays finished.
    func testFinishedWorkoutStillAcceptsCorrectionsAndAForgottenSetWithoutARest() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        let logged = try workout.confirm(0, reps: 10)
        XCTAssertNotNil(try store.restTimer(workoutID: workout.workoutID))
        let token = UUID()
        let finished = try store.finishWorkout(token: token, workoutID: workout.workoutID, nowMs: 9_000)
        XCTAssertNil(try store.restTimer(workoutID: workout.workoutID), "finishing ends the rest period")
        XCTAssertEqual(try store.finishWorkout(token: token, workoutID: workout.workoutID, nowMs: 9_999), finished)
        XCTAssertEqual(finished.finishedAtMs, 9_000)
        XCTAssertEqual(try store.summary(workoutID: workout.workoutID).status, .finished)
        XCTAssertThrowsError(try store.finishWorkout(token: UUID(), workoutID: workout.workoutID)) {
            XCTAssertEqual($0 as? StoreError, .conflict("the workout is finished"))
        }
        let forgottenToken = UUID()
        let forgotten = try store.confirmSet(
            token: forgottenToken, occurrenceID: workout.slots[1], values: lift(8), nowMs: 9_500)
        XCTAssertNil(forgotten.restDeadlineMs, "a set logged after finishing starts no rest")
        XCTAssertNil(try store.restTimer(workoutID: workout.workoutID))
        XCTAssertEqual(
            try store.confirmSet(token: forgottenToken, occurrenceID: workout.slots[1], values: lift(8), nowMs: 9_600),
            forgotten, "the retry returns the first result, still without a rest")
        XCTAssertEqual(try store.summary(workoutID: workout.workoutID).status, .finished)
        XCTAssertEqual(try store.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(9)).revision, 2)
        XCTAssertEqual(try firstExercise(store, workout.workoutID).totalReps, 17)
        XCTAssertEqual(try store.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 2).status, .voided)
        XCTAssertEqual(try firstExercise(store, workout.workoutID).sets.map(\.attemptID), [forgotten.attemptID])
        XCTAssertEqual(
            try workout.pending().map(\.kind),
            [.startWorkout, .confirmSet, .finishWorkout, .confirmSet, .correctSet, .voidSet])
        XCTAssertNil(try store.restTimer(workoutID: workout.workoutID))
        XCTAssertEqual(try store.summary(workoutID: workout.workoutID).status, .finished)
    }

    func testOutOfRangeValuesAreRefusedInSwiftAndByTheSchema() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        for bad in [lift(0), lift(101), lift(8, weight: 0), lift(8, weight: 500_001), lift(8, rir: 11), lift(8, rir: -1)] {
            XCTAssertThrowsError(try store.confirmSet(token: UUID(), occurrenceID: workout.slots[0], values: bad)) {
                XCTAssertEqual($0 as? StoreError, .invalid("weight, reps or RIR is out of range"))
            }
        }
        let low = try store.confirmSet(token: UUID(), occurrenceID: workout.slots[0], values: SetValues(weightGrams: 1, reps: 1, rir: 0))
        _ = try store.confirmSet(token: UUID(), occurrenceID: workout.slots[1], values: SetValues(weightGrams: 500_000, reps: 100, rir: 10))
        XCTAssertThrowsError(try store.correctSet(token: UUID(), attemptID: low.attemptID, expectedRevision: 1, values: lift(0))) {
            XCTAssertEqual($0 as? StoreError, .invalid("weight, reps or RIR is out of range"))
        }
        XCTAssertThrowsError(try store.confirmSet(token: UUID(), occurrenceID: UUID(), values: lift(8))) {
            XCTAssertEqual($0 as? StoreError, .invalid("unknown set slot"))
        }
        XCTAssertEqual(try workout.pending().count, 3)

        let rows: [(Int64, Int64, Int64)] = [(0, 8, 2), (500_001, 8, 2), (28_000, 0, 2), (28_000, 101, 2), (28_000, 8, 11), (28_000, 8, -1)]
        for (weight, reps, rir) in rows {
            XCTAssertThrowsError(try store.rawWrite(
                """
                INSERT INTO set_attempt (id, occurrence_id, revision, status, weight_grams, reps, rir, confirmed_at_ms)
                VALUES (?, ?, 1, 'voided', ?, ?, ?, 1)
                """,
                [UUID().uuidString, workout.slots[2].uuidString, weight, reps, rir]))
        }
        XCTAssertEqual(try store.rawCount("SELECT COUNT(*) FROM set_attempt"), 2)
    }

    // MARK: Summary rules

    /// Reference: testProgressionRequiresEffortAndNoAutomaticLoadIncrease.
    func testProgressionUsesThePlanUpperTargetAndNeedsEffort() throws {
        var higher = SyntheticPlan.benchPress
        higher.repTargetHigh = 12
        let twelve = try WatchWorkout.start(try open("watch-12", .watch), plan: higher)
        for slot in 0..<3 { try twelve.confirm(slot, reps: 10) }
        XCTAssertEqual(try firstExercise(twelve.store, twelve.workoutID).progression, "REP_RANGE_TOP_NOT_MET",
                       "10 reps meet the fixture's target of 10 but not this plan's 12")

        let workout = try WatchWorkout.start(try open("watch", .watch))
        let store = workout.store
        try workout.confirm(0, reps: 10)
        try workout.confirm(1, reps: 10)
        let last = try workout.confirm(2, reps: 10, rir: nil)
        XCTAssertEqual(try firstExercise(store, workout.workoutID).progression, "CHECK_EFFORT_BEFORE_PROGRESSION")
        _ = try store.correctSet(token: UUID(), attemptID: last.attemptID, expectedRevision: 1, values: lift(10, rir: 2))
        XCTAssertEqual(try firstExercise(store, workout.workoutID).progression, "REVIEW_CANDIDATE_INCREASE")
        _ = try store.correctSet(token: UUID(), attemptID: last.attemptID, expectedRevision: 2, values: lift(10, rir: 0))
        XCTAssertEqual(try firstExercise(store, workout.workoutID).progression, "HOLD_REVIEW_EFFORT")
        _ = try store.correctSet(token: UUID(), attemptID: last.attemptID, expectedRevision: 3, values: lift(10, weight: 30_000))
        XCTAssertEqual(try firstExercise(store, workout.workoutID).progression, "REVIEW_MIXED_LOAD")
    }

    func testWarmupsAndUnsupportedLoadConventionsAreNotCounted() throws {
        var warmup = SyntheticPlan.benchPress
        warmup.warmupSets = 1
        let dumbbells = try WatchWorkout.start(try open("watch-db", .watch), plan: warmup)
        let slots = dumbbells.started.exercises[0].slots
        XCTAssertEqual(slots.map(\.kind), [.warmup, .working, .working, .working])
        XCTAssertEqual(slots.map(\.ordinal), [1, 2, 3, 4])
        _ = try dumbbells.store.confirmSet(token: UUID(), occurrenceID: slots[0].occurrenceID, values: lift(12, weight: 10_000))
        try dumbbells.confirm(0, reps: 10)
        let counted = try firstExercise(dumbbells.store, dumbbells.workoutID)
        XCTAssertEqual(counted.plannedSetCount, 3)
        XCTAssertEqual(counted.sets.map(\.ordinal), [2])
        XCTAssertEqual(counted.totalReps, 10)
        XCTAssertEqual(counted.volumeGramReps, 560_000)

        var total = SyntheticPlan.benchPress
        total.loadConvention = .total
        total.implementCount = 1
        let barbell = try WatchWorkout.start(try open("watch-total", .watch), plan: total)
        try barbell.confirm(0, reps: 10, weight: 60_000)
        let uncounted = try firstExercise(barbell.store, barbell.workoutID)
        XCTAssertEqual(uncounted.loadConvention, .total)
        XCTAssertEqual(uncounted.totalReps, 10)
        XCTAssertNil(uncounted.volumeGramReps, "volume is unavailable for this convention, not zero")
    }

    // MARK: Wire format

    func testOperationWireRoundTripsAndRefusesBadInput() throws {
        let workout = try WatchWorkout.start(try open("watch", .watch))
        let logged = try workout.confirm(0, reps: 8)
        let entry = try workout.store.pendingOperations()[1]
        XCTAssertEqual(try LinkWire.decode(entry.wire), .operation(entry.operation))
        let operation = entry.operation
        XCTAssertEqual(operation.operationID, logged.operationID)
        XCTAssertEqual(operation.senderInstallationID, workout.store.identity.installationID)
        XCTAssertEqual(operation.senderEpoch, workout.store.identity.databaseEpoch)
        XCTAssertEqual(operation.writerGeneration, 1)
        XCTAssertEqual(operation.workoutID, workout.workoutID)
        XCTAssertEqual(operation.kind, .confirmSet)
        let body = try XCTUnwrap(BodyCoding.decode(ConfirmSetBody.self, operation))
        XCTAssertEqual(body.attemptID, logged.attemptID)
        XCTAssertEqual(body.occurrenceID, workout.slots[0])
        XCTAssertNil(body.priorAttemptID)
        XCTAssertEqual(body.values, lift(8))

        let receipt = OperationReceipt(
            operation: operation, disposition: .applied, reason: .committed,
            receiverInstallationID: UUID(), receiverEpoch: UUID())
        XCTAssertEqual(try LinkWire.decode(try LinkWire.encode(.operationReceipt(receipt))), .operationReceipt(receipt))

        let ping = try workout.store.createPing(nowMs: 1)
        XCTAssertEqual(try LinkWire.encode(.ping(ping)), try ProbeWire.encode(.ping(ping)), "pings keep the probe's bytes")
        XCTAssertEqual(try LinkWire.decode(try ProbeWire.encode(.ping(ping))), .ping(ping))

        XCTAssertThrowsError(try LinkWire.decode(Data("junk".utf8)))
        XCTAssertThrowsError(try LinkWire.decode(Data(repeating: 0x20, count: LinkWire.maximumBytes + 1)))
        XCTAssertThrowsError(try LinkWire.decode(Data(#"{"version":1}"#.utf8))) {
            XCTAssertEqual($0 as? StoreError, .invalid("message must carry exactly one item"))
        }
        // F3-01a: this build writes operations as version 2 and still reads version 1.
        let text = String(decoding: entry.wire, as: UTF8.self)
        XCTAssertTrue(text.contains(#""version":2"#))
        let older = text.replacingOccurrences(of: #""version":2"#, with: #""version":1"#)
        XCTAssertEqual(try LinkWire.decode(Data(older.utf8)), .operation(entry.operation))
        let newer = text.replacingOccurrences(of: #""version":2"#, with: #""version":3"#)
        XCTAssertThrowsError(try LinkWire.decode(Data(newer.utf8))) {
            XCTAssertEqual($0 as? StoreError, .invalid("message version 3 is not supported"))
        }
        let pingObject = String(decoding: try JSONEncoder().encode(ping), as: UTF8.self)
        let both = text.replacingOccurrences(of: #""version":2"#, with: #""ping":\#(pingObject),"version":2"#)
        XCTAssertThrowsError(try LinkWire.decode(Data(both.utf8))) {
            XCTAssertEqual($0 as? StoreError, .invalid("message must carry exactly one item"))
        }

        var hundred = SyntheticPlan.benchPress
        hundred.workingSets = 100
        let large = try WatchWorkout.start(try open("watch-100", .watch), plan: hundred)
        XCTAssertEqual(large.slots.count, 100)
        XCTAssertLessThan(try large.store.pendingOperations()[0].wire.count, LinkWire.maximumBytes)
    }
}
