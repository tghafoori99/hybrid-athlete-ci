import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-05, R6: the watch and a phone whose store was restored. Operations and receipts are handed over by
/// the tests; nothing here is a radio link.
final class PhoneReplacementTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    private func makePhone(_ name: String) throws -> BackupPhone {
        try BackupPhone(dir.url.appendingPathComponent(name))
    }

    /// Over the wire, as the link sends it.
    private func holdings(_ phone: BackupPhone) throws -> PhoneHoldings {
        let sent = try XCTUnwrap(try phone.store.phoneHoldings())
        guard case .phoneHoldings(let read) = try LinkWire.decode(try LinkWire.encode(.phoneHoldings(sent))) else {
            throw StoreError.invalid("another message")
        }
        XCTAssertEqual(read, sent)
        return read
    }

    private func savePlan(_ phone: AppDatabase) throws -> UUID {
        try phone.saveExercise(PlanSample.press, nowMs: 10)
        let workout = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)])
        try phone.saveWorkout(workout, nowMs: 11)
        return workout.id
    }

    /// A finished workout and an open one: every kind of operation, the figures last.
    private func train(_ watch: AppDatabase) throws -> (done: UUID, open: UUID) {
        let done = try startNext(watch, nowMs: 1_000)
        let slots = done.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
        let first = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
        _ = try watch.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: first.revision, values: lift(9), nowMs: 2_100)
        let second = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(8), nowMs: 3_000)
        _ = try watch.voidSet(token: UUID(), attemptID: second.attemptID, expectedRevision: second.revision, nowMs: 3_100)
        let added = try watch.addSet(
            token: UUID(), performedExerciseID: done.exercises[0].performedExerciseID, kind: .working, nowMs: 3_300)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: added.occurrenceID, values: lift(7), nowMs: 3_400)
        _ = try watch.finishWorkout(token: UUID(), workoutID: done.workoutID, nowMs: 5_000)
        let open = try startNext(watch, nowMs: 6_000)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: open.exercises[0].slots[0].occurrenceID, values: lift(6), nowMs: 7_000)
        try watch.recordSessionFigures(workoutID: done.workoutID, HealthMarks.figures, nowMs: 7_100)
        return (done: done.workoutID, open: open.workoutID)
    }

    /// Delivers until nothing is pending. Every operation arrives twice and the first receipt is lost.
    private func deliverAll(_ watch: AppDatabase, _ phone: AppDatabase) throws {
        for _ in 0..<3 {
            for entry in try watch.pendingOperations() {
                let lost = try phone.ingest(entry.operation, nowMs: 50)
                let receipt = try phone.ingest(entry.operation, nowMs: 51)
                XCTAssertEqual(receipt, lost)
                try watch.acknowledge(receipt, nowMs: 60)
            }
        }
    }

    private func assertSame(_ watch: AppDatabase, _ phone: AppDatabase, _ workouts: [UUID], _ name: String) throws {
        XCTAssertEqual(try watch.pendingOperations().count, 0, name)
        XCTAssertEqual(try watch.blockedOperations().count, 0, name)
        for id in workouts {
            XCTAssertEqual(try phone.summary(workoutID: id), try watch.summary(workoutID: id), name)
            XCTAssertEqual(try phone.sessionFigures(workoutID: id), try watch.sessionFigures(workoutID: id), name)
        }
        let status = try phone.syncStatus()
        XCTAssertEqual([status.missingCount, status.deferredCount, status.refusedCount], [0, 0, 0], name)
        XCTAssertEqual(
            try phone.rawCount("SELECT COUNT(*) FROM operation_inbox"),
            try watch.rawCount("SELECT COUNT(*) FROM operation_outbox"), name)
    }

    // MARK: R6

    /// The backup was made after any number of operations; the phone had them all since, or had not
    /// answered the last ones. After the restore both hold the same, each set once.
    func testAfterARestoreTheWatchGivesBackEverythingThePhoneLacksWhateverTheBackupHeld() throws {
        for held in [0, 3, 5, 8, 10, 11] {
            let name = "backup after \(held)"
            let phone = try makePhone("phone \(held)")
            let watch = try dir.open("watch \(held)", .watch)
            _ = try savePlan(phone.store)
            try deliverPlan(phone.store, watch)
            try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
            let (done, open) = try train(watch)
            let operations = try watch.pendingOperations().map(\.operation)
            XCTAssertEqual(operations.count, 11, name)

            for operation in operations.prefix(held) { try watch.acknowledge(try phone.store.ingest(operation), nowMs: 40) }
            let file = try phone.backup()
            // Since the backup: all but the last two arrived and were answered, the last but one was not answered.
            var late: [OperationReceipt] = []
            for operation in operations.dropFirst(held).dropLast() {
                let receipt = try phone.store.ingest(operation)
                late.append(receipt)
                if operation.sequence < 10 { try watch.acknowledge(receipt, nowMs: 41) }
            }
            let rest = try watch.restTimer(workoutID: open)
            try phone.restore(file)

            // A receipt from before the restore that arrives only now still counts as one of the old store.
            if let receipt = late.last, receipt.operation.sequence == 10 { try watch.acknowledge(receipt, nowMs: 42) }
            try watch.adoptPhone(try holdings(phone))
            let offered = try watch.pendingOperations().map(\.operation.sequence)
            let figures = operations.filter { operation -> Bool in operation.kind == .sessionFigures }.map(\.sequence)
            let lacking = operations.map(\.sequence).filter { sequence -> Bool in sequence > held }
            XCTAssertEqual(Set(offered), Set(lacking + figures), name)
            for receipt in late {
                XCTAssertTrue(isConflict { try watch.acknowledge(receipt, nowMs: 43) }, "a late receipt, \(name)")
            }
            XCTAssertEqual(try watch.pendingOperations().map(\.operation.sequence), offered, name)
            XCTAssertEqual(try watch.activeWorkoutID(), open, name)
            XCTAssertEqual(try watch.restTimer(workoutID: open), rest, name)

            try deliverAll(watch, phone.store)
            try assertSame(watch, phone.store, [done, open], name)
            // The open workout goes on.
            _ = try watch.finishWorkout(token: UUID(), workoutID: open, nowMs: 9_000)
            try deliverAll(watch, phone.store)
            try assertSame(watch, phone.store, [done, open], name)
        }
    }

    /// The new store's answers may arrive before the watch knows of the restore. They do not count yet, so
    /// what comes first changes nothing at the end.
    func testOperationsThatReachTheRestoredPhoneFirstWaitAndAreAppliedOnce() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
        let file = try phone.backup()
        let (done, open) = try train(watch)
        let operations = try watch.pendingOperations().map(\.operation)
        for operation in operations.prefix(5) { try watch.acknowledge(try phone.store.ingest(operation), nowMs: 40) }
        try phone.restore(file)
        let before = try dumpAll(watch)
        for entry in try watch.pendingOperations() {
            let receipt = try phone.store.ingest(entry.operation)
            XCTAssertTrue(isConflict { try watch.acknowledge(receipt, nowMs: 41) })
        }
        XCTAssertEqual(try dumpAll(watch), before)
        XCTAssertGreaterThan(try phone.store.syncStatus().deferredCount, 0)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [done, open], "answers first")
    }

    /// In the backup an operation waited although everything before it had arrived. The old store applied
    /// it later; the restored one needs it again.
    func testAnOperationThatOnlyWaitedInTheBackupIsOfferedAgain() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        let started = try startNext(watch)
        let slot = started.exercises[0].slots[0].occurrenceID
        let set = try watch.confirmSet(token: UUID(), occurrenceID: slot, values: lift(10), nowMs: 2_000)
        _ = try watch.correctSet(
            token: UUID(), attemptID: set.attemptID, expectedRevision: set.revision, values: lift(9), nowMs: 2_100)
        let operations = try watch.pendingOperations().map(\.operation)
        XCTAssertEqual(try phone.store.ingest(operations[0]).disposition, .applied)
        XCTAssertEqual(try phone.store.ingest(operations[2]).disposition, .deferred)
        XCTAssertEqual(try phone.store.ingest(operations[1]).disposition, .applied)
        XCTAssertEqual(try phone.store.syncStatus().senders.map(\.contiguousThrough), [3])
        let file = try phone.backup()
        try syncOperations(watch, phone.store)
        try phone.restore(file)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        XCTAssertEqual(try watch.pendingOperations().map(\.operation.sequence), [3])
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [started.workoutID], "a waiting operation")
    }

    /// The same message again, however often, changes no row.
    func testHearingOfTheSameRestoreAgainChangesNothing() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        try phone.restore(try phone.backup())
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        try deliverPlan(phone.store, watch)
        try deliverAll(watch, phone.store)
        let before = try dumpAll(watch)
        XCTAssertFalse(try watch.adoptPhone(try holdings(phone)))
        XCTAssertEqual(try dumpAll(watch), before)
        XCTAssertEqual(try phone.store.sessionFigures(workoutID: history.finishedID), HealthMarks.figures, "they came back")
        try assertSame(watch, phone.store, [history.finishedID, history.openID], "after both")
    }

    /// The phone holds another operation under a number of this watch. The watch cannot tell
    /// which of the two a replaced store had, so it offers all; the outcome is the one from before.
    func testAReusedNumberStaysBlockedAfterARestoreAndCostsNothingElse() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        let started = try startNext(watch)
        let slots = started.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
        let first = try XCTUnwrap(try watch.pendingOperations().last).operation
        try syncOperations(watch, phone.store)
        let lost = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: slots[1], priorAttemptID: nil, values: lift(8), confirmedAtMs: 3_000)
        let lostSet = forge(first, operationID: UUID(), sequence: 3, body: try encoded(lost))
        XCTAssertEqual(try phone.store.ingest(lostSet).disposition, .applied)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[2], values: lift(7), nowMs: 4_000)
        let reused = try XCTUnwrap(try watch.pendingOperations().first).operation
        try watch.acknowledge(try phone.store.ingest(reused), nowMs: 41)
        XCTAssertEqual(try watch.blockedOperations().map(\.reason), [.sequenceReused])
        let before = try phone.store.summary(workoutID: started.workoutID)

        try phone.restore(try phone.backup())
        try watch.adoptPhone(try holdings(phone))
        XCTAssertEqual(try watch.pendingOperations().map(\.operation.sequence), [1, 2, 3])
        try deliverAll(watch, phone.store)
        XCTAssertEqual(try watch.blockedOperations().map(\.reason), [.sequenceReused])
        XCTAssertEqual(try watch.pendingOperations().count, 0)
        XCTAssertEqual(try phone.store.summary(workoutID: started.workoutID), before)
    }

    // MARK: Figures a backup left out

    /// Only the operation the phone had applied fills the empty place, once. What it had refused stays
    /// refused, and no other operation takes the place.
    func testOnlyTheSameFiguresFillWhatTheBackupLeftOutAndNoRefusalIsReopened() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
        let done = try train(watch).done
        let operations = try watch.pendingOperations().map(\.operation)
        for operation in operations { XCTAssertEqual(try phone.store.ingest(operation).disposition, .applied) }
        let figures = try XCTUnwrap(operations.last)
        XCTAssertEqual(figures.kind, .sessionFigures)
        let short = try encoded(SessionFigures(durationSeconds: 60, averageHeartRate: nil, activeKilocalories: nil))
        let competing = forge(figures, operationID: UUID(), sequence: 12, body: short)
        XCTAssertEqual(try phone.store.ingest(competing).reason, .staleOrCompeting)
        let empty = forge(figures, operationID: UUID(), sequence: 13, body: Data())
        XCTAssertEqual(try phone.store.ingest(empty).reason, .invalid)
        let decided = try decisions(phone.store)

        try phone.restore(try phone.backup())
        XCTAssertEqual(try decisions(phone.store), decided)
        XCTAssertEqual(try phone.store.rawCount("SELECT COUNT(*) FROM withheld_figures"), 2, "not the one that was empty")
        let another = forge(figures, operationID: UUID(), sequence: 14, body: short)
        let refusals: [(name: String, operation: WorkoutOperation, reason: ReceiptReason)] = [
            (name: "refused before", operation: competing, reason: .staleOrCompeting),
            (name: "another one", operation: another, reason: .staleOrCompeting),
            (name: "never withheld", operation: forge(empty, body: figures.body), reason: .idReusedWithDifferentContent),
            (name: "another number", operation: forge(figures, sequence: 99), reason: .idReusedWithDifferentContent),
        ]
        for item in refusals {
            XCTAssertEqual(try phone.store.ingest(item.operation).reason, item.reason, item.name)
            XCTAssertNil(try phone.store.sessionFigures(workoutID: done), item.name)
        }
        // A bad copy under the right ID and number: the empty place and its decision stay for the good one.
        for body in ["{", "{}", "{\"durationSeconds\":-1}"] {
            let bad = forge(figures, body: Data(body.utf8))
            XCTAssertEqual(try phone.store.ingest(bad, nowMs: 80).reason, .invalid, body)
            XCTAssertNil(try phone.store.sessionFigures(workoutID: done))
            XCTAssertEqual(try phone.store.rawCount("SELECT COUNT(*) FROM withheld_figures"), 2)
        }
        let stillDecided = try decisions(phone.store).filter { decision -> Bool in !decision.hasPrefix("14 ") }
        XCTAssertEqual(stillDecided, decided)
        for _ in 0..<2 {
            XCTAssertEqual(try phone.store.ingest(figures, nowMs: 90).reason, .committed)
            XCTAssertEqual(try phone.store.sessionFigures(workoutID: done), HealthMarks.figures)
        }
        XCTAssertEqual(try phone.store.ingest(forge(figures, body: short)).reason, .idReusedWithDifferentContent)
        XCTAssertEqual(try phone.store.sessionFigures(workoutID: done), HealthMarks.figures)
        XCTAssertEqual(try phone.store.rawCount("SELECT COUNT(*) FROM withheld_figures"), 1, "the refused one stays empty")
        // The next backup leaves them out again.
        try phone.restore(try phone.backup())
        XCTAssertNil(try phone.store.sessionFigures(workoutID: done))
        XCTAssertEqual(try phone.store.ingest(figures).reason, .committed)
        XCTAssertEqual(try phone.store.sessionFigures(workoutID: done), HealthMarks.figures)
    }

    private func decisions(_ phone: AppDatabase) throws -> [String] {
        try phone.dbQueue.read { db -> [String] in
            try String.fetchAll(db, sql: """
                SELECT sequence || ' ' || reason || ' ' || received_at_ms || ' ' || decided_at_ms
                FROM operation_inbox ORDER BY sequence
                """)
        }
    }

    func testFiguresThatOnlyWaitedInTheBackupAreDecidedLikeAnyWaitingOperation() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
        let (done, open) = try train(watch)
        let figures = try XCTUnwrap(try watch.pendingOperations().last).operation
        XCTAssertEqual(try phone.store.ingest(figures).reason, .missingWorkout)
        try phone.restore(try phone.backup())
        XCTAssertEqual(try phone.store.ingest(figures).reason, .missingWorkout)
        try watch.adoptPhone(try holdings(phone))
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [done, open], "figures that waited")
        XCTAssertEqual(try phone.store.sessionFigures(workoutID: done), HealthMarks.figures)
    }

    // MARK: The plan

    /// The restored phone is the source of plans: its older content replaces the newer plan the watch
    /// holds, and a late plan of the old store is refused.
    func testTheWatchTakesTheRestoredPhonesPlanAndNoneOfTheOldStore() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let workoutID = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        let original = try XCTUnwrap(try watch.watchPlan()?.next).plannedSessionID
        let file = try phone.backup()
        for sets in [Int64(4), Int64(5), Int64(6)] {
            var line = WorkoutLine(PlanSample.press)
            line.workingSets = sets
            try phone.store.saveWorkout(WorkoutDetails(id: workoutID, name: "Day 1", lines: [line]), nowMs: 20 + sets)
        }
        try deliverPlan(phone.store, watch)
        XCTAssertNotEqual(try watch.watchPlan()?.next?.plannedSessionID, original)
        let old = try phoneState(phone.store).plan
        try phone.restore(file)
        XCTAssertTrue(isConflict { try tell(watch, of: phone.store) }, "not before the watch knows why")
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        XCTAssertTrue(isConflict { try watch.receivePlan(old) }, "also while the new one is on its way")
        XCTAssertNotNil(try watch.watchPlan(), "until the new one is here")
        try deliverPlan(phone.store, watch)
        XCTAssertEqual(try watch.watchPlan()?.next?.plannedSessionID, original)
        XCTAssertEqual(try phone.store.planLibrary().waitingChanges, 0)
        XCTAssertTrue(isConflict { try watch.receivePlan(old) })
        XCTAssertEqual(try watch.watchPlan()?.next?.plannedSessionID, original)
        // And the next edit on the restored phone arrives.
        try phone.store.saveWorkout(WorkoutDetails(id: workoutID, name: "Day 2", lines: [WorkoutLine(PlanSample.press)]), nowMs: 50)
        try deliverPlan(phone.store, watch)
        XCTAssertEqual(try watch.watchPlan()?.next?.name, "Day 2")
    }

    func testAPlanTheRestoredPhoneDoesNotHaveIsLetGo() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let file = try phone.backup()
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        let (done, open) = try train(watch)
        try phone.restore(file)
        XCTAssertFalse(try holdings(phone).hasPlan)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        XCTAssertNil(try watch.watchPlan())
        XCTAssertEqual(try watch.activeWorkoutID(), open)
        try deliverAll(watch, phone.store)
        for id in [done, open] {
            XCTAssertEqual(try phone.store.summary(workoutID: id), try watch.summary(workoutID: id))
        }
        // A plan made later is taken, also with the same exercise.
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        XCTAssertNotNil(try watch.watchPlan()?.next)
    }

    // MARK: Who is heard

    func testOnlyAStoreThatReplacesTheKnownOneIsHeardAndNeverOneThatWasReplaced() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try fillPhone(phone.store, watch)
        let stranger = try makePhone("stranger")
        _ = try savePlan(stranger.store)
        try stranger.restore(try stranger.backup())
        let before = try dumpAll(watch)
        for _ in 0..<2 {
            XCTAssertTrue(isConflict { try watch.adoptPhone(try holdings(stranger)) }, "it replaces nothing this watch knows")
        }
        XCTAssertEqual(try dumpAll(watch), before)

        let file = try phone.backup()
        try phone.restore(file)
        let first = try holdings(phone)
        try phone.restore(file)
        let second = try holdings(phone)
        XCTAssertTrue(second.replacedEpochs.contains(first.phoneEpoch))
        try watch.adoptPhone(second)
        try deliverPlan(phone.store, watch)
        try deliverAll(watch, phone.store)
        let settled = try dumpAll(watch)
        XCTAssertTrue(isConflict { try watch.adoptPhone(first) }, "late news of the restore before")
        XCTAssertEqual(try dumpAll(watch), settled)
        XCTAssertThrowsError(try phone.store.adoptPhone(second), "only the watch adopts")
    }

    private func phoneInUse(_ watch: AppDatabase) throws -> String? {
        try watch.dbQueue.read { db -> String? in try String.fetchOne(db, sql: "SELECT epoch FROM phone_in_use") }
    }

    /// What the phone says counts for nothing: a receipt, its plan, its pairing, what it takes.
    private func assertNotHeard(_ phone: AppDatabase, _ watch: AppDatabase, _ name: String) throws {
        let before = try dumpAll(watch)
        let pending = try XCTUnwrap(try watch.pendingOperations().first, name).operation
        let receipt = try phone.ingest(pending)
        XCTAssertTrue(isConflict { try watch.acknowledge(receipt, nowMs: 70) }, name)
        let state = try phoneState(phone)
        XCTAssertTrue(isConflict { try watch.receivePlan(state.plan, isRestored: state.isRestored) }, name)
        XCTAssertTrue(
            isConflict {
                try watch.hearPhone(
                    state.pairingID, of: state.plan.phoneEpoch, installationID: state.plan.phoneInstallationID,
                    isRestored: state.isRestored)
            }, name)
        XCTAssertTrue(isConflict { try watch.recordPhoneSupport(try phone.phoneSupport(), nowMs: 71) }, name)
        XCTAssertEqual(try dumpAll(watch), before, name)
    }

    /// Two phones were restored from one backup. The watch stays with the one it follows, whether the other
    /// one's receipt or its holdings arrive first.
    func testOfTwoPhonesFromOneBackupTheWatchKeepsTheOneItFollows() throws {
        for isReceiptFirst in [true, false] {
            let name = "receipt first \(isReceiptFirst)"
            let phone = try makePhone("phone \(isReceiptFirst)")
            let other = try makePhone("other \(isReceiptFirst)")
            let watch = try dir.open("watch \(isReceiptFirst)", .watch)
            _ = try savePlan(phone.store)
            try deliverPlan(phone.store, watch)
            try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
            let (done, open) = try train(watch)
            for entry in try watch.pendingOperations().prefix(3) {
                try watch.acknowledge(try phone.store.ingest(entry.operation), nowMs: 40)
            }
            let file = try phone.backup()
            try phone.restore(file)
            try other.restore(file, of: phone)
            if isReceiptFirst { try assertNotHeard(other.store, watch, name) }
            try watch.adoptPhone(try holdings(phone))
            try deliverAll(watch, phone.store)
            _ = try watch.finishWorkout(token: UUID(), workoutID: open, nowMs: 9_000)

            if isReceiptFirst { try assertNotHeard(other.store, watch, name) }
            let before = try dumpAll(watch)
            XCTAssertTrue(isConflict { try watch.adoptPhone(try holdings(other)) }, name)
            XCTAssertEqual(try dumpAll(watch), before, name)
            try assertNotHeard(other.store, watch, name)
            XCTAssertEqual(try phoneInUse(watch), phone.store.identity.databaseEpoch.uuidString, name)

            try watch.adoptPhone(try holdings(phone))
            try deliverPlan(phone.store, watch)
            try deliverAll(watch, phone.store)
            try assertSame(watch, phone.store, [done, open], name)

            // The way to the other phone is a backup of the one in use.
            let last: AppDatabase = phone.store
            try other.restore(try phone.backup(), of: phone)
            XCTAssertTrue(try watch.adoptPhone(try holdings(other)), name)
            try deliverPlan(other.store, watch)
            try deliverAll(watch, other.store)
            try assertSame(watch, other.store, [done, open], name)
            let late = try phoneState(last)
            XCTAssertTrue(isConflict { try watch.receivePlan(late.plan, isRestored: late.isRestored) }, name)
        }
    }

    // MARK: Fix round 2. The order of messages decides nothing

    /// A restored phone that replaces nothing here answers for a set before it says who it is. The watch
    /// refuses it, and the set goes to the phone the watch uses.
    func testTheReceiptOfAPhoneThatIsRefusedLaterSettlesNothing() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        let stranger = try makePhone("stranger")
        _ = try savePlan(stranger.store)
        try stranger.restore(try stranger.backup())
        _ = try watch.finishWorkout(token: UUID(), workoutID: history.openID, nowMs: 9_000)
        try assertNotHeard(stranger.store, watch, "before it said who it is")
        XCTAssertTrue(isConflict { try watch.adoptPhone(try holdings(stranger)) })
        try assertNotHeard(stranger.store, watch, "after that")
        XCTAssertNil(try phoneInUse(watch), "it hears the phone it knows as before")
        try deliverPlan(phone.store, watch)
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [history.finishedID, history.openID], "the phone in use")
    }

    /// A late receipt of the first store does not bring in a phone that replaces only that one. If the watch
    /// did not follow the second store yet, it follows whoever says so first, and that one gets everything.
    func testALateReceiptOfTheFirstStoreDecidesNothing() throws {
        for isFollowed in [true, false] {
            let name = "followed \(isFollowed)"
            let phone = try makePhone("phone \(isFollowed)")
            let other = try makePhone("other \(isFollowed)")
            let watch = try dir.open("watch \(isFollowed)", .watch)
            _ = try savePlan(phone.store)
            try deliverPlan(phone.store, watch)
            let file = try phone.backup()
            try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
            let (done, open) = try train(watch)
            let operations = try watch.pendingOperations().map(\.operation)
            let late = try phone.store.ingest(operations[0])
            try phone.restore(file)
            try other.restore(file, of: phone)
            if isFollowed { try watch.adoptPhone(try holdings(phone)) }
            for operation in operations.dropFirst(isFollowed ? 0 : 1) {
                let receipt = try phone.store.ingest(operation)
                XCTAssertEqual(isConflict { try watch.acknowledge(receipt, nowMs: 41) }, !isFollowed, name)
            }
            XCTAssertEqual(isConflict { try watch.acknowledge(late, nowMs: 99_000) }, isFollowed, name)
            XCTAssertEqual(isConflict { try watch.adoptPhone(try holdings(other)) }, isFollowed, name)
            let used = isFollowed ? phone : other
            XCTAssertEqual(isConflict { try watch.adoptPhone(try holdings(phone)) }, !isFollowed, name)
            try deliverAll(watch, used.store)
            try assertSame(watch, used.store, [done, open], name)
        }
    }

    /// Two restores in a row. After the first one the watch holds no plan and no answer of any phone, only
    /// the store it follows.
    func testASecondRestoreIsFollowedWhenTheFirstOneNeverAnswered() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        let file = try phone.backup()
        _ = try savePlan(phone.store)
        try deliverPlan(phone.store, watch)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
        let (done, open) = try train(watch)
        try deliverAll(watch, phone.store)
        try phone.restore(file)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        XCTAssertNil(try watch.watchPlan())
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM operation_outbox WHERE receiver_epoch IS NOT NULL"), 0)
        let lost = try phone.store.ingest(try XCTUnwrap(try watch.pendingOperations().first).operation)
        try phone.restore(file)
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)), "its answers count from now on")
        XCTAssertEqual(try phoneInUse(watch), phone.store.identity.databaseEpoch.uuidString)
        XCTAssertTrue(isConflict { try watch.acknowledge(lost, nowMs: 70) })
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [done, open], "the second restore")
    }

    /// The app was installed anew on the phone, without a restore, and restored later from its own backup. The
    /// watch has heard both stores that never restored; what only the first one has comes along.
    func testAPhoneThatReplacesOneOfTheStoresHeardIsFollowedAndGetsWhatTheOthersHad() throws {
        let first = try makePhone("first")
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(first.store)
        try deliverPlan(first.store, watch)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
        let (done, open) = try train(watch)
        for entry in try watch.pendingOperations().prefix(4) {
            try watch.acknowledge(try first.store.ingest(entry.operation), nowMs: 40)
        }
        for entry in try watch.pendingOperations() {
            try watch.acknowledge(try phone.store.ingest(entry.operation), nowMs: 41)
        }
        try phone.restore(try phone.backup())
        XCTAssertFalse(try holdings(phone).replacedEpochs.contains(first.store.identity.databaseEpoch))
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)))
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [done, open], "both")
    }

    /// On build 12 the watch took every phone's receipts and, without a plan, any phone's plan. After the update
    /// that is all it has about the restored phone, which replaces nothing else the watch heard.
    func testARestoredPhoneTheWatchTookBeforeItKnewMarksIsFollowed() throws {
        for isPlan in [true, false] {
            let name = isPlan ? "its plan" : "its receipts"
            let first = try makePhone("first \(isPlan)")
            let phone = try makePhone("phone \(isPlan)")
            let watch = try dir.open("watch \(isPlan)", .watch)
            _ = try savePlan(phone.store)
            try phone.restore(try phone.backup())
            if isPlan {
                try watch.receivePlan(try phoneState(phone.store).plan, nowMs: 20)
            } else {
                _ = try savePlan(first.store)
                try deliverPlan(first.store, watch)
            }
            try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.store.identity.installationID), nowMs: 12)
            let (done, open) = try train(watch)
            let operations = try watch.pendingOperations().map(\.operation)
            for operation in operations.prefix(4) { try watch.acknowledge(try first.store.ingest(operation), nowMs: 40) }
            for operation in operations.dropFirst(4) where !isPlan {
                let receipt = try phone.store.ingest(operation)
                XCTAssertEqual(receipt.isRestored, true, name)
                let asBuild12ReadIt = OperationReceipt(
                    operation: receipt.operation, disposition: receipt.disposition, reason: receipt.reason,
                    receiverInstallationID: receipt.receiverInstallationID, receiverEpoch: receipt.receiverEpoch)
                try watch.acknowledge(asBuild12ReadIt, nowMs: 41)
            }
            XCTAssertFalse(try holdings(phone).replacedEpochs.contains(first.store.identity.databaseEpoch), name)
            XCTAssertNil(try phoneInUse(watch), name)
            XCTAssertTrue(try watch.adoptPhone(try holdings(phone)), name)
            try deliverPlan(phone.store, watch)
            try deliverAll(watch, phone.store)
            try assertSame(watch, phone.store, [done, open], name)
        }
    }

    /// A phone that never restored says nothing, so nothing changes for a pair that never needed this.
    func testWithoutARestoreNothingIsSaid() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try fillPhone(phone.store, watch)
        XCTAssertNil(try phone.store.phoneHoldings())
        XCTAssertNil(try watch.phoneHoldings())
        let empty = PhoneHoldings(
            phoneInstallationID: UUID(), phoneEpoch: UUID(), replacedEpochs: [], hasPlan: false, kinds: [], held: [])
        let before = try dumpAll(watch)
        XCTAssertFalse(try watch.adoptPhone(empty))
        XCTAssertEqual(try dumpAll(watch), before)
        XCTAssertNil(try phoneInUse(watch), "it hears a phone as before")
    }

    /// A watch that heard no phone has nothing to compare. A restored one counts from the moment it says so.
    func testAWatchThatHeardNobodyFollowsTheFirstRestoredPhone() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try savePlan(phone.store)
        try phone.restore(try phone.backup())
        XCTAssertTrue(isConflict { try tell(watch, of: phone.store) })
        XCTAssertTrue(try watch.adoptPhone(try holdings(phone)), "its plan was refused and is read again")
        try deliverPlan(phone.store, watch)
        // What it takes came with the news of the restore.
        let (done, open) = try train(watch)
        try deliverAll(watch, phone.store)
        try assertSame(watch, phone.store, [done, open], "a new watch")
        XCTAssertNotNil(try phone.store.sessionFigures(workoutID: done))
        XCTAssertFalse(try watch.adoptPhone(try holdings(phone)))
    }

    // MARK: The guard of v13

    func testASettledOperationGoesBackOnlyWhenItsReceiverWasReplacedAndOtherwiseUnchanged() throws {
        let phone = try makePhone("phone")
        let watch = try dir.open("watch", .watch)
        _ = try fillPhone(phone.store, watch)
        let back = """
            UPDATE operation_outbox SET status = 'pending', receiver_installation_id = NULL, receiver_epoch = NULL,
                receipt_reason = NULL, settled_at_ms = NULL
            """
        XCTAssertThrowsError(try watch.rawWrite(back), "its receiver is still there")
        try watch.rawWrite(
            "INSERT INTO replaced_phone_epoch (epoch) VALUES (?)", [phone.store.identity.databaseEpoch.uuidString])
        for change in ["wire = x'00'", "sequence = sequence + 100", "created_at_ms = 0", "kind = 'voidSet'",
                       "operation_id = operation_id || 'x'"] {
            XCTAssertThrowsError(try watch.rawWrite(back + ", " + change + " WHERE sequence = 2"), change)
        }
        XCTAssertThrowsError(try watch.rawWrite("UPDATE operation_outbox SET settled_at_ms = 1"), "still settled")
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM operation_outbox"))
        XCTAssertNoThrow(try watch.rawWrite(back))
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM replaced_phone_epoch"))
        XCTAssertThrowsError(try watch.rawWrite("UPDATE replaced_phone_epoch SET epoch = 'x'"))
    }
}
