import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// Host tests for the phone's ingest and the watch's acknowledgement (F2 slice 2). Linux and
/// macOS; no device and no WatchConnectivity. Reference cases are named after the F0 test they port.
final class IngestTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-ingest-\(UUID().uuidString)")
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

    /// Delivers every pending operation once, in sequence order, and records each receipt.
    private func sync(_ watch: AppDatabase, _ phone: AppDatabase) throws {
        for entry in try watch.pendingOperations() {
            try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
        }
    }

    private func firstExercise(_ store: AppDatabase, _ workoutID: UUID) throws -> ExerciseSummary {
        try store.summary(workoutID: workoutID).exercises[0]
    }

    // MARK: G2 and G5. Receipts, replays and failures

    /// Reference: testPhoneCommitLostAckAndReplayAfterReopen.
    func testReplayAfterALostReceiptReturnsTheOriginalReceiptAcrossReopen() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        let operations = try workout.pending()
        let first: [OperationReceipt]
        do {
            let phone = try open("phone", .phone)
            first = try operations.map { operation -> OperationReceipt in try phone.ingest(operation, nowMs: 100) }
        }
        XCTAssertEqual(try workout.pending().count, 2, "the receipts were lost, so nothing is acknowledged")

        let phone = try open("phone", .phone)
        let second = try operations.map { operation -> OperationReceipt in try phone.ingest(operation, nowMs: 900) }
        XCTAssertEqual(first, second)
        XCTAssertEqual(second.map(\.disposition), [.applied, .applied])
        XCTAssertEqual(second.map(\.reason), [.committed, .committed])
        XCTAssertEqual(second[1].operation, operations[1])
        XCTAssertEqual(second[1].senderInstallationID, watch.identity.installationID)
        XCTAssertEqual(second[1].senderEpoch, watch.identity.databaseEpoch)
        XCTAssertEqual(second[1].sequence, 2)
        XCTAssertEqual(second[1].receiverInstallationID, phone.identity.installationID)
        XCTAssertEqual(second[1].receiverEpoch, phone.identity.databaseEpoch)

        XCTAssertTrue(try watch.acknowledge(second[0], nowMs: 1_000))
        XCTAssertTrue(try watch.acknowledge(second[1], nowMs: 1_000))
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID).dataRevision, 2)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    /// Reference: testReceiverFailureRollsBackRecordAndReceipt.
    func testFailureInsideIngestKeepsNothingAndTheRetryAppliesOnce() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        let failing = FaultSwitch(on: true)
        let phone = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1) { _, operation in
            if operation == "ingest", failing.isOn {
                throw StoreError.storage("injected failure")
            }
        }
        let operations = try workout.pending()
        XCTAssertThrowsError(try phone.ingest(operations[0], nowMs: 10)) {
            XCTAssertEqual($0 as? StoreError, .storage("injected failure"))
        }
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM workout"), 0)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM operation_inbox"), 0)
        XCTAssertEqual(try phone.rawCount("SELECT data_revision FROM store_state"), 0)
        XCTAssertEqual(try phone.syncStatus().senders, [])

        failing.set(false)
        try sync(watch, phone)
        for operation in operations {
            XCTAssertEqual(try phone.ingest(operation, nowMs: 70).disposition, .applied)
        }
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_attempt"), 1)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    func testFailedCommitOnIngestGivesNoReceiptAndKeepsNothing() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        let failing = FaultSwitch(on: true)
        let phone = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1) { db, operation in
            guard operation == "ingest", failing.isOn else { return }
            try db.execute(sql: """
                CREATE TABLE fault_parent (id INTEGER PRIMARY KEY);
                CREATE TABLE fault_child (
                    parent_id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
                INSERT INTO fault_child (parent_id) VALUES (42);
                """)
        }
        let start = try workout.pending()[0]
        XCTAssertThrowsError(try phone.ingest(start, nowMs: 10), "a failed COMMIT must not produce a receipt")
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM workout"), 0)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM operation_inbox"), 0)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM sender_progress"), 0)
        XCTAssertEqual(try watch.pendingOperations().count, 1)

        failing.set(false)
        let receipt = try phone.ingest(start, nowMs: 20)
        XCTAssertEqual(receipt.disposition, .applied)
        XCTAssertTrue(try watch.acknowledge(receipt, nowMs: 30))
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID).dataRevision, 1)
    }

    // MARK: G4. The phone's summary equals the watch's

    /// Reference: testVolumeCorrectionAndVoidNoStaleMetrics.
    func testPhoneSummaryFollowsTheOraclesAndEqualsTheWatch() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        var records: [SetRecord] = []
        for (slot, reps) in [Int64(10), 9, 8].enumerated() {
            records.append(try workout.confirm(slot, reps: reps))
        }
        try sync(watch, phone)
        let before = try firstExercise(phone, workout.workoutID)
        XCTAssertEqual(before.volumeGramReps, 1_512_000)
        XCTAssertEqual(before.totalReps, 27)
        XCTAssertEqual(before.progression, "REP_RANGE_TOP_NOT_MET")

        _ = try watch.correctSet(token: UUID(), attemptID: records[2].attemptID, expectedRevision: 1, values: lift(7))
        try sync(watch, phone)
        let after = try firstExercise(phone, workout.workoutID)
        XCTAssertEqual(after.volumeGramReps, 1_456_000)
        XCTAssertEqual(after.totalReps, 26)
        XCTAssertEqual(after.dataRevision, 5)

        _ = try watch.voidSet(token: UUID(), attemptID: records[2].attemptID, expectedRevision: 2)
        try sync(watch, phone)
        let final = try firstExercise(phone, workout.workoutID)
        XCTAssertEqual(final.volumeGramReps, 1_064_000)
        XCTAssertEqual(final.progression, "INCOMPLETE_SESSION")
        XCTAssertEqual(final.dataRevision, 6)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
        XCTAssertNil(try phone.restTimer(workoutID: workout.workoutID), "the phone holds no rest state")
    }

    /// Reference: testHundredOfflineSetsAndReverseDeliveryPlusDuplicates.
    func testHundredOfflineSetsDeliveredInReverseWithRepeatsConverge() throws {
        var plan = SyntheticPlan.benchPress
        plan.workingSets = 100
        let workoutID: UUID
        do {
            let watch = try open("watch", .watch)
            let workout = try WatchWorkout.start(watch, plan: plan)
            for slot in 0..<100 { try workout.confirm(slot, reps: 8) }
            workoutID = workout.workoutID
        }
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let queued = try watch.pendingOperations().map(\.operation)
        XCTAssertEqual(queued.count, 101)
        XCTAssertEqual(queued.map(\.sequence), Array(Int64(1)...101))

        for operation in queued.reversed() {
            _ = try phone.ingest(operation, nowMs: 10)          // this receipt is lost
            let receipt = try phone.ingest(operation, nowMs: 20)
            try watch.acknowledge(receipt, nowMs: 30)
            try watch.acknowledge(receipt, nowMs: 40)           // and this one arrives twice
        }
        // Every set arrived before its workout: deferred, not applied, not invented.
        XCTAssertEqual(try watch.pendingOperations().count, 100)
        let midway = try phone.syncStatus()
        XCTAssertEqual(midway.deferredCount, 100)
        XCTAssertEqual(midway.missingCount, 0)
        XCTAssertTrue(midway.isStale)
        XCTAssertEqual(try firstExercise(phone, workoutID).sets.count, 0)

        for entry in try watch.pendingOperations() {
            try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
            try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 70), nowMs: 80)
        }
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        let summary = try phone.summary(workoutID: workoutID)
        XCTAssertEqual(summary.exercises[0].sets.count, 100)
        XCTAssertEqual(summary.exercises[0].volumeGramReps, 44_800_000)
        XCTAssertEqual(summary, try watch.summary(workoutID: workoutID))
        let settled = try phone.syncStatus()
        XCTAssertEqual(settled.deferredCount, 0)
        XCTAssertEqual(settled.senders.map(\.contiguousThrough), [101])
        XCTAssertFalse(settled.isStale)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_attempt"), 100)
    }

    func testAnyDeliveryOrderWithRepeatsConvergesToTheWatchSummary() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        let first = try workout.confirm(0, reps: 10)
        try workout.confirm(1, reps: 9)
        let third = try workout.confirm(2, reps: 8)
        _ = try watch.correctSet(token: UUID(), attemptID: third.attemptID, expectedRevision: 1, values: lift(7))
        _ = try watch.voidSet(token: UUID(), attemptID: third.attemptID, expectedRevision: 2)
        try workout.confirm(2, reps: 8)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 5_000)
        _ = try watch.correctSet(token: UUID(), attemptID: first.attemptID, expectedRevision: 1, values: lift(10, rir: 3))
        let operations = try workout.pending()
        XCTAssertEqual(operations.count, 9)
        let expected = try watch.summary(workoutID: workout.workoutID)
        XCTAssertEqual(expected.exercises[0].volumeGramReps, 1_512_000)
        XCTAssertEqual(expected.status, .finished)

        for seed in UInt64(1)...25 {
            var random = SplitMix64(state: seed)
            let phone = try open("phone-\(seed)", .phone)
            var outstanding = operations
            var rounds = 0
            while !outstanding.isEmpty && rounds < 20 {
                rounds += 1
                var batch = outstanding + outstanding.prefix(3)
                batch.shuffle(using: &random)
                var latest: [UUID: OperationReceipt] = [:]
                for operation in batch {
                    let receipt = try phone.ingest(operation, nowMs: Int64(rounds))
                    XCTAssertNotEqual(receipt.disposition, .refused, "seed \(seed): \(receipt.reason)")
                    latest[operation.operationID] = receipt
                    if seed == 1 { try watch.acknowledge(receipt, nowMs: 100) }
                }
                outstanding = outstanding.filter { operation -> Bool in
                    latest[operation.operationID]?.disposition != .applied
                }
            }
            XCTAssertTrue(outstanding.isEmpty, "seed \(seed) did not converge in 20 rounds")
            XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), expected, "seed \(seed)")
            XCTAssertFalse(try phone.syncStatus().isStale, "seed \(seed)")
        }
        XCTAssertTrue(try watch.pendingOperations().isEmpty, "every operation is acknowledged once applied")
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
    }

    // MARK: G5. Deferred, never invented

    func testSetThatArrivesBeforeItsWorkoutIsDeferredThenApplied() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        let operations = try workout.pending()

        let early = try phone.ingest(operations[1], nowMs: 10)
        XCTAssertEqual(early.disposition, .deferred)
        XCTAssertEqual(early.reason, .missingWorkout)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM workout"), 0, "no parent is invented")
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_occurrence"), 0)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_attempt"), 0)
        XCTAssertThrowsError(try phone.summary(workoutID: workout.workoutID))
        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 20), early, "decided again, still deferred")
        XCTAssertFalse(try watch.acknowledge(early, nowMs: 30))
        XCTAssertEqual(try watch.pendingOperations().count, 2)
        let waiting = try phone.syncStatus()
        XCTAssertEqual(waiting.deferredCount, 1)
        XCTAssertEqual(waiting.missingCount, 1)
        XCTAssertTrue(waiting.isStale)

        XCTAssertTrue(try watch.acknowledge(try phone.ingest(operations[0], nowMs: 40), nowMs: 50))
        let late = try phone.ingest(operations[1], nowMs: 60)
        XCTAssertEqual(late.disposition, .applied)
        XCTAssertTrue(try watch.acknowledge(late, nowMs: 70))
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 80), late)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_attempt"), 1)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID).dataRevision, 2)
        let settled = try phone.syncStatus()
        XCTAssertEqual(settled.deferredCount, 0)
        XCTAssertEqual(settled.missingCount, 0)
        XCTAssertFalse(settled.isStale)
    }

    /// Reference: testOutOfOrderCorrectionDeferredAndRetried.
    func testOutOfOrderCorrectionsAreDeferredThenApplied() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        _ = try watch.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(7))
        _ = try watch.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 2, values: lift(6))
        let operations = try workout.pending()   // start, confirm, correct to 7, correct to 6

        var phone: AppDatabase? = try open("phone", .phone)
        XCTAssertTrue(try watch.acknowledge(try phone!.ingest(operations[0], nowMs: 10), nowMs: 11))
        let noAttempt = try phone!.ingest(operations[2], nowMs: 12)
        XCTAssertEqual(noAttempt.reason, .missingAttempt)
        XCTAssertFalse(try watch.acknowledge(noAttempt, nowMs: 13))
        XCTAssertTrue(try watch.acknowledge(try phone!.ingest(operations[1], nowMs: 14), nowMs: 15))
        let noPriorRevision = try phone!.ingest(operations[3], nowMs: 16)
        XCTAssertEqual(noPriorRevision.reason, .missingPriorRevision)
        XCTAssertEqual(try firstExercise(phone!, workout.workoutID).totalReps, 8)
        XCTAssertEqual(try watch.pendingOperations().count, 2)

        phone = nil
        let reopened = try open("phone", .phone)
        try sync(watch, reopened)
        XCTAssertEqual(try firstExercise(reopened, workout.workoutID).totalReps, 6)
        XCTAssertEqual(try firstExercise(reopened, workout.workoutID).sets.map(\.revision), [3])
        XCTAssertEqual(try reopened.summary(workoutID: workout.workoutID).dataRevision, 4)
        XCTAssertFalse(try watch.acknowledge(noAttempt, nowMs: 90), "a late deferred receipt must not reopen a settled operation")
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try reopened.syncStatus().deferredCount, 0)
    }

    func testRelogThatArrivesBeforeTheVoidIsDeferredThenApplied() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let first = try workout.confirm(0, reps: 8)
        _ = try watch.voidSet(token: UUID(), attemptID: first.attemptID, expectedRevision: 1)
        let second = try workout.confirm(0, reps: 9)
        let operations = try workout.pending()   // start, confirm, void, re-log

        XCTAssertEqual(try phone.ingest(operations[0], nowMs: 10).disposition, .applied)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 11).reason, .missingAttempt, "the attempt it follows is not here")
        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 12).disposition, .applied)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 13).reason, .missingPriorRevision, "the attempt it follows is not voided yet")
        XCTAssertEqual(try phone.ingest(operations[2], nowMs: 14).disposition, .applied)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 15).disposition, .applied)
        XCTAssertEqual(try firstExercise(phone, workout.workoutID).sets.map(\.attemptID), [second.attemptID])
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    // MARK: Refusals are durable and visible

    /// Reference: testDifferentOperationSameOccurrenceConflicts.
    func testCompetingConfirmOnAFilledSlotIsRefusedDurably() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        try sync(watch, phone)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)

        let competing = forge(
            try XCTUnwrap(try lastOperation(phone)), operationID: UUID(), sequence: 3,
            body: try encoded(ConfirmSetBody(
                attemptID: UUID(), occurrenceID: workout.slots[0], priorAttemptID: nil, values: lift(9), confirmedAtMs: 5)))
        let receipt = try phone.ingest(competing, nowMs: 10)
        XCTAssertEqual(receipt.disposition, .refused)
        XCTAssertEqual(receipt.reason, .staleOrCompeting)
        XCTAssertEqual(try phone.ingest(competing, nowMs: 20), receipt, "a refusal is stored and replayed unchanged")
        XCTAssertEqual(try firstExercise(phone, workout.workoutID).totalReps, 8)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID).dataRevision, 2)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM operation_inbox WHERE disposition = 'refused'"), 1)
        XCTAssertEqual(try phone.syncStatus().refusedCount, 1)
    }

    /// Reference: testConflictingReceiptBlocksInsteadOfDisappearing.
    func testRefusedOperationStaysVisibleAsBlocked() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        let operations = try workout.pending()
        try watch.acknowledge(try phone.ingest(operations[0], nowMs: 10), nowMs: 11)

        // A competing confirmation for the same slot reaches the phone first.
        let competing = forge(
            operations[1], operationID: UUID(), sequence: 100,
            body: try encoded(ConfirmSetBody(
                attemptID: UUID(), occurrenceID: workout.slots[0], priorAttemptID: nil, values: lift(9), confirmedAtMs: 5)))
        XCTAssertEqual(try phone.ingest(competing, nowMs: 12).disposition, .applied)

        let refused = try phone.ingest(operations[1], nowMs: 13)
        XCTAssertEqual(refused.reason, .staleOrCompeting)
        XCTAssertTrue(try watch.acknowledge(refused, nowMs: 14))
        XCTAssertFalse(try watch.acknowledge(refused, nowMs: 15))
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        let blocked = try watch.blockedOperations()
        XCTAssertEqual(blocked.map(\.operation.operationID), [logged.operationID])
        XCTAssertEqual(blocked.map(\.reason), [.staleOrCompeting])
        XCTAssertEqual(blocked.map(\.status), [.blocked])

        let contradicting = OperationReceipt(
            operation: operations[1], disposition: .applied, reason: .committed,
            receiverInstallationID: phone.identity.installationID, receiverEpoch: phone.identity.databaseEpoch)
        XCTAssertThrowsError(try watch.acknowledge(contradicting, nowMs: 16)) {
            XCTAssertEqual($0 as? StoreError, .conflict("a different outcome is already recorded for this operation"))
        }
        XCTAssertEqual(try watch.blockedOperations().count, 1)
        XCTAssertThrowsError(try watch.rawWrite("UPDATE operation_outbox SET status = 'pending', receiver_installation_id = NULL, receiver_epoch = NULL, receipt_reason = NULL, settled_at_ms = NULL"))
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM operation_outbox"))
    }

    /// Reference: testSameOperationIDAlteredPayloadRejected.
    func testSameOperationIDWithAlteredContentIsRefusedAndTheOriginalStands() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        let operations = try workout.pending()
        let original = try phone.ingest(operations[0], nowMs: 5)
        let applied = try phone.ingest(operations[1], nowMs: 10)

        let altered = forge(operations[1], body: try encoded(ConfirmSetBody(
            attemptID: logged.attemptID, occurrenceID: workout.slots[0], priorAttemptID: nil, values: lift(9), confirmedAtMs: 1_000)))
        let refused = try phone.ingest(altered, nowMs: 20)
        XCTAssertEqual(refused.disposition, .refused)
        XCTAssertEqual(refused.reason, .idReusedWithDifferentContent)
        XCTAssertEqual(refused.operation, altered)
        XCTAssertEqual(try phone.ingest(altered, nowMs: 30), refused)
        XCTAssertEqual(try firstExercise(phone, workout.workoutID).totalReps, 8)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM operation_inbox"), 2)
        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 40), applied)
        XCTAssertEqual(try phone.ingest(operations[0], nowMs: 41), original)

        // A different workout under an ID the phone already holds is refused too.
        let reusedWorkout = forge(operations[0], operationID: UUID(), sequence: 7)
        XCTAssertEqual(try phone.ingest(reusedWorkout, nowMs: 50).reason, .idReusedWithDifferentContent)
    }

    /// Reference: testDeviceSequenceCollisionRejected.
    func testSequenceReusedByAnotherOperationIsRefusedDurably() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        try sync(watch, phone)
        let confirm = try XCTUnwrap(try lastOperation(phone))
        let clash = forge(confirm, operationID: UUID(), body: try encoded(ConfirmSetBody(
            attemptID: UUID(), occurrenceID: workout.slots[1], priorAttemptID: nil, values: lift(8), confirmedAtMs: 5)))
        let receipt = try phone.ingest(clash, nowMs: 10)
        XCTAssertEqual(receipt.disposition, .refused)
        XCTAssertEqual(receipt.reason, .sequenceReused)
        XCTAssertEqual(try phone.ingest(clash, nowMs: 20), receipt)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM operation_inbox WHERE reason = 'sequenceReused'"), 1)
        XCTAssertEqual(try firstExercise(phone, workout.workoutID).sets.count, 1)
        let status = try phone.syncStatus()
        XCTAssertEqual(status.missingCount, 0)
        XCTAssertEqual(status.refusedCount, 1)
        XCTAssertEqual(status.senders.map(\.contiguousThrough), [2])
    }

    /// Reference: testVoidPreventsSilentResurrection.
    func testVoidedSetIsNeverRevivedAndStaleEditsAreRefused() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        _ = try watch.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(9))
        try sync(watch, phone)
        let base = try XCTUnwrap(try lastOperation(phone))

        let stale = forge(base, operationID: UUID(), sequence: 10, body: try encoded(CorrectSetBody(
            attemptID: logged.attemptID, occurrenceID: workout.slots[0], expectedRevision: 1, values: lift(10))))
        XCTAssertEqual(try phone.ingest(stale, nowMs: 10).reason, .staleOrCompeting)

        _ = try watch.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 2)
        try sync(watch, phone)
        let revive = forge(base, operationID: UUID(), sequence: 11, body: try encoded(CorrectSetBody(
            attemptID: logged.attemptID, occurrenceID: workout.slots[0], expectedRevision: 3, values: lift(9))))
        XCTAssertEqual(try phone.ingest(revive, nowMs: 20).reason, .voidedSet)
        let unlinked = forge(base, operationID: UUID(), sequence: 12, kind: .confirmSet, body: try encoded(ConfirmSetBody(
            attemptID: UUID(), occurrenceID: workout.slots[0], priorAttemptID: nil, values: lift(9), confirmedAtMs: 30)))
        XCTAssertEqual(try phone.ingest(unlinked, nowMs: 30).reason, .staleOrCompeting,
                       "a new attempt on a logged slot must follow the voided one")
        XCTAssertEqual(try firstExercise(phone, workout.workoutID).sets, [])
        XCTAssertEqual(try phone.rawCount(
            "SELECT COUNT(*) FROM set_attempt WHERE status = 'voided' AND revision = 3 AND reps = 9"), 1)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    /// Reference: testInvalidInputAndUnknownOccurrenceAndPhoneWritesRejected.
    func testWrongWriterAndInvalidOperationsAreRefusedAndMalformedOnesNeverReachTheStore() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        let operations = try workout.pending()
        _ = try phone.ingest(operations[0], nowMs: 5)
        let confirm = operations[1]
        func body(slot: UUID, values: SetValues) throws -> Data {
            try encoded(ConfirmSetBody(attemptID: UUID(), occurrenceID: slot, priorAttemptID: nil, values: values, confirmedAtMs: 1))
        }

        let intruder = forge(confirm, operationID: UUID(), sender: UUID(), body: try body(slot: workout.slots[1], values: lift(8)))
        XCTAssertEqual(try phone.ingest(intruder, nowMs: 10).reason, .wrongWriter)
        let restored = forge(confirm, operationID: UUID(), epoch: UUID(), body: try body(slot: workout.slots[1], values: lift(8)))
        XCTAssertEqual(try phone.ingest(restored, nowMs: 11).reason, .wrongWriter)
        let laterGeneration = forge(confirm, operationID: UUID(), sequence: 20, generation: 2,
                                    body: try body(slot: workout.slots[1], values: lift(8)))
        XCTAssertEqual(try phone.ingest(laterGeneration, nowMs: 12).reason, .wrongWriter)
        let garbage = forge(confirm, operationID: UUID(), sequence: 21, body: Data("{}".utf8))
        let garbageReceipt = try phone.ingest(garbage, nowMs: 13)
        XCTAssertEqual(garbageReceipt.reason, .invalid)
        XCTAssertEqual(try phone.ingest(garbage, nowMs: 14), garbageReceipt)
        let zeroReps = forge(confirm, operationID: UUID(), sequence: 22, body: try body(slot: workout.slots[1], values: lift(0)))
        XCTAssertEqual(try phone.ingest(zeroReps, nowMs: 15).reason, .invalid)
        // F3-01a: an unknown slot may be an added one whose `addSet` has not arrived; sequence 2
        // is still missing, so it waits instead of being refused.
        let elsewhere = forge(confirm, operationID: UUID(), sequence: 23, body: try body(slot: UUID(), values: lift(8)))
        XCTAssertEqual(try phone.ingest(elsewhere, nowMs: 16).reason, .missingSlot)
        let wrongKind = forge(confirm, operationID: UUID(), sequence: 24, kind: .finishWorkout)
        XCTAssertEqual(try phone.ingest(wrongKind, nowMs: 17).reason, .invalid)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_attempt"), 0)
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID).dataRevision, 1)

        XCTAssertThrowsError(try watch.ingest(confirm, nowMs: 30)) {
            XCTAssertEqual($0 as? StoreError, .invalid("only the phone ingests operations"))
        }
        XCTAssertThrowsError(try phone.ingest(forge(confirm, operationID: UUID(), sequence: 0), nowMs: 31)) {
            XCTAssertEqual($0 as? StoreError, .invalid("sequence and writer generation must be positive"))
        }
        XCTAssertThrowsError(try phone.ingest(forge(confirm, operationID: UUID(), sender: phone.identity.installationID), nowMs: 32)) {
            XCTAssertEqual($0 as? StoreError, .invalid("operation came from this installation"))
        }
        XCTAssertEqual(try phone.ingest(confirm, nowMs: 40).disposition, .applied)
        XCTAssertEqual(try firstExercise(phone, workout.workoutID).sets.map(\.attemptID), [logged.attemptID])
    }

    // MARK: G5. Acknowledgement

    /// Reference: testReceiptMustMatchPayload.
    func testReceiptMustMatchTheDurableOperation() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        let operations = try workout.pending()
        try watch.acknowledge(try phone.ingest(operations[0], nowMs: 5), nowMs: 6)

        // The phone holds an altered copy under the watch's operation ID.
        let altered = forge(operations[1], body: try encoded(ConfirmSetBody(
            attemptID: logged.attemptID, occurrenceID: workout.slots[0], priorAttemptID: nil, values: lift(9), confirmedAtMs: 1)))
        let wrong = try phone.ingest(altered, nowMs: 10)
        XCTAssertEqual(wrong.disposition, .applied)
        XCTAssertThrowsError(try watch.acknowledge(wrong, nowMs: 11)) {
            XCTAssertEqual($0 as? StoreError, .conflict("receipt does not match the durable operation"))
        }
        XCTAssertEqual(try watch.pendingOperations().map(\.operation.operationID), [logged.operationID])
        // The genuine operation is refused against the altered one, and shows on the watch as blocked.
        let genuine = try phone.ingest(operations[1], nowMs: 12)
        XCTAssertEqual(genuine.reason, .idReusedWithDifferentContent)
        XCTAssertTrue(try watch.acknowledge(genuine, nowMs: 13))
        XCTAssertEqual(try watch.blockedOperations().map(\.operation.operationID), [logged.operationID])

        let stranger = try WatchWorkout.start(try open("other-watch", .watch))
        let foreign = try phone.ingest(try stranger.pending()[0], nowMs: 20)
        XCTAssertThrowsError(try watch.acknowledge(foreign, nowMs: 21)) {
            XCTAssertEqual($0 as? StoreError, .conflict("receipt is for an operation this database never wrote"))
        }
        let selfIssued = OperationReceipt(
            operation: operations[0], disposition: .applied, reason: .committed,
            receiverInstallationID: watch.identity.installationID, receiverEpoch: watch.identity.databaseEpoch)
        XCTAssertThrowsError(try watch.acknowledge(selfIssued, nowMs: 22)) {
            XCTAssertEqual($0 as? StoreError, .invalid("receipt was issued by this installation"))
        }
        let inconsistent = OperationReceipt(
            operation: operations[0], disposition: .applied, reason: .voidedSet,
            receiverInstallationID: phone.identity.installationID, receiverEpoch: phone.identity.databaseEpoch)
        XCTAssertThrowsError(try watch.acknowledge(inconsistent, nowMs: 23)) {
            XCTAssertEqual($0 as? StoreError, .invalid("receipt reason does not match its disposition"))
        }
        XCTAssertThrowsError(try phone.acknowledge(genuine, nowMs: 24)) {
            XCTAssertEqual($0 as? StoreError, .invalid("only the watch acknowledges operations"))
        }
    }

    func testReceiptForAnEarlierWatchDatabaseIsRefusedByItsReplacement() throws {
        let phone = try open("phone", .phone)
        let token = UUID()
        let oldReceipt: OperationReceipt
        do {
            let old = try open("watch-old", .watch)
            let plan = try old.seedSyntheticPlan(token: UUID())
            _ = try old.startWorkout(token: token, plannedSessionID: plan.plannedSessionID, nowMs: 100)
            oldReceipt = try phone.ingest(try old.pendingOperations()[0].operation, nowMs: 150)
        }
        let replacement = try open("watch-new", .watch)
        let plan = try replacement.seedSyntheticPlan(token: UUID())
        _ = try replacement.startWorkout(token: token, plannedSessionID: plan.plannedSessionID, nowMs: 100)
        XCTAssertThrowsError(try replacement.acknowledge(oldReceipt, nowMs: 200)) {
            XCTAssertEqual($0 as? StoreError, .conflict("receipt does not match the durable operation"))
        }
        XCTAssertEqual(try replacement.pendingOperations().count, 1)
    }

    func testDeferredLeavesPendingTerminalNeverChangesAndASecondReceiverIsRefused() throws {
        let watch = try open("watch", .watch)
        let phoneA = try open("phone-a", .phone)
        let phoneB = try open("phone-b", .phone)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        let operations = try workout.pending()

        let deferred = try phoneA.ingest(operations[1], nowMs: 10)
        XCTAssertFalse(try watch.acknowledge(deferred, nowMs: 11))
        XCTAssertEqual(try watch.pendingOperations().count, 2)

        let applied = try phoneA.ingest(operations[0], nowMs: 12)
        XCTAssertTrue(try watch.acknowledge(applied, nowMs: 13))
        XCTAssertFalse(try watch.acknowledge(applied, nowMs: 14), "a repeated receipt changes nothing")
        XCTAssertEqual(try watch.pendingOperations().map(\.operation.kind), [.confirmSet])

        let lateDeferred = OperationReceipt(
            operation: operations[0], disposition: .deferred, reason: .missingWorkout,
            receiverInstallationID: phoneA.identity.installationID, receiverEpoch: phoneA.identity.databaseEpoch)
        XCTAssertFalse(try watch.acknowledge(lateDeferred, nowMs: 15))
        let contradicting = OperationReceipt(
            operation: operations[0], disposition: .refused, reason: .invalid,
            receiverInstallationID: phoneA.identity.installationID, receiverEpoch: phoneA.identity.databaseEpoch)
        XCTAssertThrowsError(try watch.acknowledge(contradicting, nowMs: 16)) {
            XCTAssertEqual($0 as? StoreError, .conflict("a different outcome is already recorded for this operation"))
        }
        let fromB = try phoneB.ingest(operations[0], nowMs: 17)
        XCTAssertEqual(fromB.disposition, .applied)
        XCTAssertThrowsError(try watch.acknowledge(fromB, nowMs: 18)) {
            XCTAssertEqual($0 as? StoreError, .conflict("a different receiver is already recorded for this operation"))
        }
        XCTAssertEqual(try watch.pendingOperations().map(\.operation.kind), [.confirmSet])
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
    }

    // MARK: Gap tracking (finding R4)

    func testGapTrackingReportsMissingSequencesPerSender() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        for slot in 0..<3 { try workout.confirm(slot, reps: 8) }
        let operations = try workout.pending()   // sequences 1 to 4

        _ = try phone.ingest(operations[0], nowMs: 10)
        XCTAssertFalse(try phone.syncStatus().isStale)
        _ = try phone.ingest(operations[2], nowMs: 11)
        var status = try phone.syncStatus()
        XCTAssertEqual(status.missingCount, 1)
        XCTAssertEqual(status.deferredCount, 0)
        XCTAssertTrue(status.isStale)
        XCTAssertEqual(status.senders.map(\.contiguousThrough), [1])
        XCTAssertEqual(status.senders.map(\.highestSeen), [3])
        _ = try phone.ingest(operations[3], nowMs: 12)
        status = try phone.syncStatus()
        XCTAssertEqual(status.senders.map(\.contiguousThrough), [1])
        XCTAssertEqual(status.missingCount, 1)

        _ = try phone.ingest(operations[1], nowMs: 13)
        status = try phone.syncStatus()
        XCTAssertEqual(status.senders, [SenderProgress(
            installationID: watch.identity.installationID, epoch: watch.identity.databaseEpoch,
            contiguousThrough: 4, highestSeen: 4, missingCount: 0)])
        XCTAssertEqual(status.missingCount, 0)
        XCTAssertFalse(status.isStale)

        // Another epoch of the same installation is tracked on its own.
        let afterRestore = forge(operations[0], operationID: UUID(), epoch: UUID(), sequence: 2)
        _ = try phone.ingest(afterRestore, nowMs: 14)
        status = try phone.syncStatus()
        XCTAssertEqual(status.senders.count, 2)
        XCTAssertEqual(status.missingCount, 1)
    }

    // MARK: Fix round: receiver on a deferred receipt, per-workout revision, refused parents

    /// The phone app was reinstalled: the new database defers a set whose workout has not reached
    /// it, then a delayed applied receipt from the old database arrives. The old receipt must not
    /// settle a set the current phone does not hold.
    func testStaleReceiptFromAnotherReceiverCannotSettleAnOperationAlreadyDeferredByTheCurrentOne() throws {
        let watch = try open("watch", .watch)
        let oldPhone = try open("phone-old", .phone)
        let newPhone = try open("phone-new", .phone)
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 8)
        let operations = try workout.pending()
        _ = try oldPhone.ingest(operations[0], nowMs: 5)
        let stale = try oldPhone.ingest(operations[1], nowMs: 6)   // its delivery is delayed
        XCTAssertEqual(stale.disposition, .applied)

        let deferred = try newPhone.ingest(operations[1], nowMs: 10)
        XCTAssertEqual(deferred.reason, .missingWorkout)
        XCTAssertFalse(try watch.acknowledge(deferred, nowMs: 11))
        XCTAssertFalse(try watch.acknowledge(deferred, nowMs: 12), "deferred again from the same receiver")
        XCTAssertThrowsError(try watch.acknowledge(stale, nowMs: 13)) {
            XCTAssertEqual($0 as? StoreError, .conflict("a different receiver is already recorded for this operation"))
        }
        XCTAssertEqual(try watch.pendingOperations().count, 2, "the set is still offered to the current phone")

        try sync(watch, newPhone)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
        XCTAssertEqual(try newPhone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    func testSummaryRevisionIsPerWorkoutSoAPhoneWithEarlierWorkoutsStillAgrees() throws {
        let phone = try open("phone", .phone)
        let firstWatch = try open("watch-1", .watch)
        let first = try WatchWorkout.start(firstWatch)
        for slot in 0..<3 { try first.confirm(slot, reps: 8) }
        try sync(firstWatch, phone)

        let secondWatch = try open("watch-2", .watch)   // a fresh database: its store revision starts again
        let second = try WatchWorkout.start(secondWatch)
        try second.confirm(0, reps: 10)
        try sync(secondWatch, phone)

        let onPhone = try phone.summary(workoutID: second.workoutID)
        XCTAssertEqual(onPhone, try secondWatch.summary(workoutID: second.workoutID))
        XCTAssertEqual(onPhone.dataRevision, 2)
        XCTAssertEqual(onPhone.exercises[0].dataRevision, 2)
        XCTAssertEqual(try phone.summary(workoutID: first.workoutID).dataRevision, 4)
        XCTAssertEqual(try phone.rawCount("SELECT data_revision FROM store_state"), 6, "the store-wide counter counts everything")
        XCTAssertEqual(try secondWatch.rawCount("SELECT data_revision FROM store_state"), 2)
    }

    func testSetDeferredForAWorkoutWhoseStartIsLaterRefusedBecomesRefused() throws {
        let phone = try open("phone", .phone)
        let token = UUID()
        do {
            // An earlier watch database used the same token, and the phone holds its start.
            let old = try open("watch-old", .watch)
            let oldPlan = try old.seedSyntheticPlan(token: UUID())
            _ = try old.startWorkout(token: token, plannedSessionID: oldPlan.plannedSessionID, nowMs: 1)
            _ = try phone.ingest(try old.pendingOperations()[0].operation, nowMs: 1)
        }
        let watch = try open("watch", .watch)
        let plan = try watch.seedSyntheticPlan(token: UUID())
        let started = try watch.startWorkout(token: token, plannedSessionID: plan.plannedSessionID, nowMs: 2)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(8), nowMs: 3)
        let operations = try watch.pendingOperations().map(\.operation)

        let early = try phone.ingest(operations[1], nowMs: 10)
        XCTAssertEqual(early.reason, .missingWorkout)
        XCTAssertFalse(try watch.acknowledge(early, nowMs: 11))
        let start = try phone.ingest(operations[0], nowMs: 12)
        XCTAssertEqual(start.reason, .idReusedWithDifferentContent)
        XCTAssertTrue(try watch.acknowledge(start, nowMs: 13))

        let child = try phone.ingest(operations[1], nowMs: 14)
        XCTAssertEqual(child.disposition, .refused)
        XCTAssertEqual(child.reason, .parentRefused)
        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 15), child, "the refusal is stored")
        XCTAssertTrue(try watch.acknowledge(child, nowMs: 16))
        XCTAssertTrue(try watch.pendingOperations().isEmpty, "nothing stays pending for ever")
        XCTAssertEqual(try watch.blockedOperations().map(\.reason), [.idReusedWithDifferentContent, .parentRefused])
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM set_attempt"), 0)
    }

    // MARK: Helpers

    /// The most recent operation the phone holds, as it arrived.
    private func lastOperation(_ phone: AppDatabase) throws -> WorkoutOperation? {
        try phone.dbQueue.read { db -> WorkoutOperation? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT operation_id, sender_installation_id, sender_epoch, sequence, writer_generation, workout_id,
                       kind, body
                FROM operation_inbox ORDER BY sequence DESC LIMIT 1
                """)
            else { return nil }
            let sequence: Int64 = row["sequence"]
            let generation: Int64 = row["writer_generation"]
            let kindText: String = row["kind"]
            let body: Data = row["body"]
            return WorkoutOperation(
                operationID: try uuid(row, "operation_id"), senderInstallationID: try uuid(row, "sender_installation_id"),
                senderEpoch: try uuid(row, "sender_epoch"), sequence: sequence, writerGeneration: generation,
                workoutID: try uuid(row, "workout_id"), kind: OperationKind(rawValue: kindText) ?? .confirmSet, body: body)
        }
    }
}
