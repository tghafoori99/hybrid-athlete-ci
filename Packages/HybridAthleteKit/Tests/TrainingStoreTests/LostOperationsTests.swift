import Foundation
import GRDB
import XCTest
@testable import TrainingStore
@testable import TrainingSync

/// A pair with a plan and an open workout whose first set the phone has: numbers 1 and 2.
private struct Pair {
    let phone: AppDatabase
    let watch: AppDatabase
    let workoutID: UUID
    let exerciseID: UUID
    let slots: [UUID]
    let first: SetRecord
}

/// What the watch lost, what it did since, and how many live sets and extra slots both must end with.
private struct Case {
    let name: String
    let lost: (AppDatabase, Pair) throws -> Void
    let since: (AppDatabase, Pair) throws -> Void
    let reps: [Int64]
    let extra: Int
}

private func logSet(_ store: AppDatabase, _ slot: UUID, _ reps: Int64, _ nowMs: Int64) throws -> SetRecord {
    try store.confirmSet(token: UUID(), occurrenceID: slot, values: lift(reps), nowMs: nowMs)
}

private func correctFirst(_ store: AppDatabase, _ pair: Pair, _ revision: Int64, _ reps: Int64) throws {
    _ = try store.correctSet(
        token: UUID(), attemptID: pair.first.attemptID, expectedRevision: revision, values: lift(reps), nowMs: 4_500)
}

private func addExtra(_ store: AppDatabase, _ pair: Pair, _ reps: Int64, _ nowMs: Int64) throws {
    _ = try store.addAndConfirmSet(
        addToken: UUID(), confirmToken: UUID(), performedExerciseID: pair.exerciseID, kind: .working,
        values: lift(reps), nowMs: nowMs)
}

/// F3-05, part B (R7, R8, R9): a watch that lost its newest commits. A lost commit is a copy of the store
/// made before it; nothing here cuts power to a device.
final class LostOperationsTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    // MARK: Helpers

    private func snapshot(_ store: AppDatabase, as name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase.copy(store.dbQueue, to: URL(fileURLWithPath: dir.path(name)))
        return try dir.open(name, role)
    }

    private func makePair(_ name: String) throws -> Pair {
        let phone = try dir.open("phone \(name)", .phone)
        let watch = try dir.open("watch \(name)", .watch)
        try savePlanAndDeliver(phone, watch)
        let started = try startNext(watch, nowMs: 1_000)
        let slots = started.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
        let first = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
        try syncOperations(watch, phone)
        return Pair(
            phone: phone, watch: watch, workoutID: started.workoutID,
            exerciseID: started.exercises[0].performedExerciseID, slots: slots, first: first)
    }

    private func savePlanAndDeliver(_ phone: AppDatabase, _ watch: AppDatabase) throws {
        try phone.saveExercise(PlanSample.press, nowMs: 10)
        try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]), nowMs: 11)
        try deliverPlan(phone, watch)
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 12)
    }

    /// The watch as it was before `commands`, all of which reached the phone.
    private func lose(_ pair: Pair, _ name: String, _ commands: (AppDatabase) throws -> Void) throws -> AppDatabase {
        let older = try snapshot(pair.watch, as: "older \(name)", .watch)
        try commands(pair.watch)
        try syncOperations(pair.watch, pair.phone)
        return older
    }

    private func deliver(_ watch: AppDatabase, _ phone: AppDatabase, reversed: Bool = false) throws {
        for _ in 0..<8 {
            let pending = try watch.pendingOperations().map(\.operation)
            for operation in reversed ? pending.reversed() : pending {
                try watch.acknowledge(try phone.ingest(operation, nowMs: 50), nowMs: 60)
            }
        }
    }

    /// The question and the answer, both over the wire.
    private func ask(_ watch: AppDatabase, _ phone: AppDatabase) throws -> ReturnedOperations? {
        let holdings = try XCTUnwrap(try watch.watchHoldings())
        guard case .watchHoldings(let asked) = try LinkWire.decode(try LinkWire.encode(.watchHoldings(holdings))) else {
            throw StoreError.invalid("another message")
        }
        guard let answer = try phone.lostOperations(asked) else { return nil }
        guard case .returnedOperations(let returned) = try LinkWire.decode(try LinkWire.encode(.returnedOperations(answer)))
        else { throw StoreError.invalid("another message") }
        XCTAssertEqual(returned, answer)
        return returned
    }

    /// Every row that says what was trained, with its IDs, revisions and times.
    private func training(_ store: AppDatabase) throws -> [[DumpRow]] {
        try store.dbQueue.read { db -> [[DumpRow]] in
            try [
                "SELECT id, planned_session_id, status, started_at_ms, finished_at_ms, writer_generation, revision FROM workout ORDER BY id",
                "SELECT * FROM performed_exercise ORDER BY id",
                "SELECT * FROM set_occurrence ORDER BY id",
                "SELECT occurrence_id FROM set_occurrence_added ORDER BY occurrence_id",
                "SELECT * FROM set_attempt ORDER BY id",
                "SELECT * FROM session_figures ORDER BY workout_id",
            ].map { sql -> [DumpRow] in try DumpRow.fetchAll(db, sql) }
        }
    }

    private func reps(_ store: AppDatabase) throws -> [Int64] {
        try store.dbQueue.read { db -> [Int64] in
            try Int64.fetchAll(db, sql: "SELECT reps FROM set_attempt WHERE status = 'live' ORDER BY reps")
        }
    }

    private func assertAgree(_ watch: AppDatabase, _ phone: AppDatabase, _ name: String, blocked: Int = 0) throws {
        XCTAssertEqual(try watch.pendingOperations().count, 0, name)
        XCTAssertEqual(try watch.blockedOperations().count, blocked, name)
        XCTAssertEqual(try training(watch), try training(phone), name)
        let status = try phone.syncStatus()
        XCTAssertEqual([status.missingCount, status.deferredCount], [0, 0], name)
    }

    // MARK: R7

    /// Every kind of operation, as the watch and the phone were after each.
    func testAWatchThatLostItsLastCommitsHasThemAgainExactlyAsThePhone() throws {
        let phone = try dir.open("phone", .phone)
        let watch = try dir.open("watch", .watch)
        try savePlanAndDeliver(phone, watch)
        var held: [(watch: AppDatabase, phone: AppDatabase)] = []
        func keep() throws {
            try syncOperations(watch, phone)
            let count = held.count
            held.append((watch: try snapshot(watch, as: "watch \(count)", .watch), phone: try snapshot(phone, as: "phone \(count)", .phone)))
        }
        try keep()
        let done = try startNext(watch, nowMs: 1_000)
        try keep()
        let slots = done.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
        let first = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
        try keep()
        _ = try watch.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: first.revision, values: lift(9), nowMs: 2_100)
        try keep()
        let second = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(8), nowMs: 3_000)
        try keep()
        _ = try watch.voidSet(token: UUID(), attemptID: second.attemptID, expectedRevision: second.revision, nowMs: 3_100)
        try keep()
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(7), nowMs: 3_200)
        try keep()
        let added = try watch.addSet(
            token: UUID(), performedExerciseID: done.exercises[0].performedExerciseID, kind: .working, nowMs: 3_300)
        try keep()
        _ = try watch.confirmSet(token: UUID(), occurrenceID: added.occurrenceID, values: lift(6), nowMs: 3_400)
        try keep()
        _ = try watch.finishWorkout(token: UUID(), workoutID: done.workoutID, nowMs: 5_000)
        try keep()
        try watch.recordSessionFigures(workoutID: done.workoutID, HealthMarks.figures, nowMs: 5_100)
        try keep()
        let open = try startNext(watch, nowMs: 6_000)
        try keep()
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: open.exercises[0].slots[0].occurrenceID, values: lift(5), nowMs: 7_000)
        try keep()
        XCTAssertEqual(held.count, 13)

        for end in 1..<held.count {
            for count in 1...5 where count <= end {
                let name = "after \(end), lost \(count)"
                let older = try snapshot(held[end - count].watch, as: "lost \(end) \(count)", .watch)
                let peer = try snapshot(held[end].phone, as: "peer \(end) \(count)", .phone)
                let answer = try XCTUnwrap(try ask(older, peer), name)
                XCTAssertEqual(answer.operations.count, count, name)
                XCTAssertEqual(try older.takeBack(answer, nowMs: 8_000).operations, count, name)
                XCTAssertEqual(try training(older), try training(held[end].watch), name)
                XCTAssertEqual(
                    try older.outbox(.acknowledged).map(\.operation), try held[end].watch.outbox(.acknowledged).map(\.operation), name)
                try assertAgree(older, peer, name)
                XCTAssertNil(try ask(older, peer), name)

                // A second copy of the answer changes nothing.
                let before = try dumpAll(older)
                XCTAssertEqual(try older.takeBack(answer, nowMs: 8_100), TakenBack(operations: 0, finished: []), name)
                XCTAssertEqual(try dumpAll(older), before, name)

                // The next number is a new one.
                if let workoutID = try older.activeWorkoutID() {
                    _ = try older.finishWorkout(token: UUID(), workoutID: workoutID, nowMs: 9_000)
                } else {
                    _ = try startNext(older, nowMs: 9_000)
                }
                XCTAssertEqual(try older.pendingOperations().map(\.operation.sequence), [Int64(end + 1)], name)
                try deliver(older, peer)
                try assertAgree(older, peer, name)
            }
        }
    }

    func testAnInterruptedReturnChangesNothingAndTheNextOneWorks() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in
            _ = try watch.confirmSet(token: UUID(), occurrenceID: pair.slots[1], values: lift(9), nowMs: 3_000)
            _ = try watch.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 4_000)
        }
        let answer = try XCTUnwrap(try ask(older, pair.phone))
        let fault = FaultSwitch(on: true)
        let failing = try dir.failing("older a", .watch, command: "takeBack", fault: fault)
        let before = try dumpAll(failing)
        XCTAssertThrowsError(try failing.takeBack(answer, nowMs: 5_000))
        XCTAssertEqual(try dumpAll(failing), before)
        fault.set(false)
        XCTAssertEqual(try failing.takeBack(answer, nowMs: 5_000), TakenBack(operations: 2, finished: [pair.workoutID]))
        try assertAgree(failing, pair.phone, "after the failure")
    }

    /// A removed set's rest goes with it, as when it was removed.
    func testAReturnedRemovalEndsTheRestOfItsSlot() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in
            _ = try watch.voidSet(
                token: UUID(), attemptID: pair.first.attemptID, expectedRevision: pair.first.revision, nowMs: 3_000)
        }
        XCTAssertNotNil(try older.restTimer(workoutID: pair.workoutID))
        try older.takeBack(try XCTUnwrap(try ask(older, pair.phone)), nowMs: 4_000)
        XCTAssertNil(try older.restTimer(workoutID: pair.workoutID))
    }

    /// More than one message carries: the first ones come first, and the next question gets the rest.
    func testALongLossComesBackInParts() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in
            _ = try watch.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 3_000)
            for _ in 0..<30 {
                let next = try startNext(watch, nowMs: 3_100)
                _ = try watch.finishWorkout(token: UUID(), workoutID: next.workoutID, nowMs: 3_200)
            }
        }
        var parts = 0
        while let answer = try ask(older, pair.phone) {
            XCTAssertLessThanOrEqual(try LinkWire.encode(.returnedOperations(answer)).count, LinkWire.maximumBytes)
            try older.takeBack(answer, nowMs: 4_000)
            parts += 1
            guard parts < 20 else { return XCTFail("no end") }
        }
        XCTAssertGreaterThan(parts, 1)
        try assertAgree(older, pair.phone, "all parts")
    }

    // MARK: R8

    private var cases: [Case] {
        [
            Case(
                name: "the same slot",
                lost: { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
                since: { store, pair in _ = try logSet(store, pair.slots[1], 8, 4_000) },
                reps: [8, 9, 10], extra: 1),
            Case(
                name: "another slot",
                lost: { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
                since: { store, pair in _ = try logSet(store, pair.slots[2], 8, 4_000) },
                reps: [8, 9, 10], extra: 0),
            Case(
                name: "the same slot, corrected, and the workout went on",
                lost: { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
                since: { store, pair in
                    let set = try logSet(store, pair.slots[1], 8, 4_000)
                    _ = try store.correctSet(
                        token: UUID(), attemptID: set.attemptID, expectedRevision: set.revision, values: lift(7), nowMs: 4_100)
                    _ = try logSet(store, pair.slots[2], 6, 4_200)
                    _ = try store.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 5_000)
                },
                reps: [6, 7, 9, 10], extra: 1),
            Case(
                name: "three lost, one number used",
                lost: { store, pair in
                    let set = try logSet(store, pair.slots[1], 9, 3_000)
                    _ = try store.correctSet(
                        token: UUID(), attemptID: set.attemptID, expectedRevision: set.revision, values: lift(4), nowMs: 3_100)
                    _ = try logSet(store, pair.slots[2], 3, 3_200)
                },
                since: { store, pair in _ = try logSet(store, pair.slots[1], 8, 4_000) },
                reps: [3, 4, 8, 10], extra: 1),
            Case(
                name: "one lost, its slot filled under the number after it",
                lost: { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
                since: { store, pair in
                    try correctFirst(store, pair, 1, 2)
                    _ = try logSet(store, pair.slots[1], 8, 4_000)
                },
                reps: [2, 8, 9], extra: 1),
            Case(
                name: "an extra set, added again",
                lost: { store, pair in try addExtra(store, pair, 9, 3_000) },
                since: { store, pair in try addExtra(store, pair, 8, 4_000) },
                reps: [8, 9, 10], extra: 2),
            Case(
                name: "two changes of an older set, of which the second waits on the phone",
                lost: { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
                since: { store, pair in
                    try correctFirst(store, pair, 1, 3)
                    try correctFirst(store, pair, 2, 4)
                },
                reps: [4, 9], extra: 0),
            Case(
                name: "the finish, and a set logged since",
                lost: { store, pair in _ = try store.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 3_000) },
                since: { store, pair in _ = try logSet(store, pair.slots[1], 8, 4_000) },
                reps: [8, 10], extra: 0),
            Case(
                name: "a removal and a new set in its slot since",
                lost: { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
                since: { store, pair in
                    _ = try store.voidSet(token: UUID(), attemptID: pair.first.attemptID, expectedRevision: 1, nowMs: 4_000)
                    _ = try logSet(store, pair.slots[0], 8, 4_100)
                },
                reps: [8, 9], extra: 0),
        ]
    }

    func testANumberGivenTwiceEndsWithBothSetsOnceOnBothDevices() throws {
        for (index, item) in cases.enumerated() {
            for reversed in [false, true] {
                let name = "\(item.name), reversed \(reversed)"
                let pair = try makePair("\(index) \(reversed)")
                let older = try lose(pair, "\(index) \(reversed)") { watch in try item.lost(watch, pair) }
                try item.since(older, pair)
                // Nothing is moved while an operation of the watch is on its way.
                XCTAssertEqual(try older.watchHoldings()?.reused, [], name)
                try deliver(older, pair.phone)
                XCTAssertGreaterThan(try older.blockedOperations().count, 0, name)
                let rest = try older.restTimer(workoutID: pair.workoutID)
                let resting = """
                    SELECT a.reps FROM workout w JOIN set_attempt a ON a.occurrence_id = w.rest_occurrence_id AND a.status = 'live'
                    """
                let restingReps = try older.rawCount(resting)

                let answer = try XCTUnwrap(try ask(older, pair.phone), name)
                XCTAssertGreaterThan(try older.takeBack(answer, nowMs: 6_000).operations, 0, name)
                XCTAssertEqual(try older.blockedOperations().count, 0, name)
                if try older.activeWorkoutID() == nil {
                    XCTAssertNil(try older.restTimer(workoutID: pair.workoutID), name)
                } else {
                    XCTAssertEqual(try older.restTimer(workoutID: pair.workoutID)?.deadlineMs, rest?.deadlineMs, name)
                    XCTAssertEqual(try older.rawCount(resting), restingReps, "the rest is still that set's, \(name)")
                }
                try deliver(older, pair.phone, reversed: reversed)

                try assertAgree(older, pair.phone, name)
                XCTAssertEqual(try reps(older), item.reps, name)
                XCTAssertEqual(try older.rawCount("SELECT COUNT(*) FROM set_occurrence_added"), item.extra, name)
                XCTAssertEqual(
                    try older.summary(workoutID: pair.workoutID), try pair.phone.summary(workoutID: pair.workoutID), name)
                XCTAssertNil(try ask(older, pair.phone), name)
                try older.dbQueue.read { db -> Void in try AppDatabase.requireIntact(db) }
            }
        }
    }

    /// The refused start takes its whole workout with it; all of it comes again.
    func testAWorkoutWhoseStartGotAUsedNumberReachesThePhone() throws {
        for reversed in [false, true] {
            let name = "reversed \(reversed)"
            let pair = try makePair(name)
            _ = try pair.watch.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 2_500)
            try syncOperations(pair.watch, pair.phone)
            let older = try lose(pair, name) { watch in try correctFirst(watch, pair, 1, 7) }
            let next = try startNext(older, nowMs: 4_000)
            _ = try logSet(older, next.exercises[0].slots[0].occurrenceID, 6, 4_100)
            _ = try older.finishWorkout(token: UUID(), workoutID: next.workoutID, nowMs: 5_000)
            try deliver(older, pair.phone)
            XCTAssertEqual(try older.blockedOperations().map(\.reason), [.sequenceReused, .parentRefused, .parentRefused], name)
            try older.takeBack(try XCTUnwrap(try ask(older, pair.phone)), nowMs: 6_000)
            try deliver(older, pair.phone, reversed: reversed)
            try assertAgree(older, pair.phone, name)
            XCTAssertEqual(try reps(older), [6, 7], name)
        }
    }

    /// Where the two histories cannot both be true, everything stays as it was.
    func testWhatCannotBeSolvedStaysBlockedAndUnchanged() throws {
        let finish: (AppDatabase, Pair) throws -> Void = { store, pair in
            _ = try store.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 3_000)
        }
        let removal: (AppDatabase, Pair) throws -> Void = { store, pair in
            _ = try store.voidSet(token: UUID(), attemptID: pair.first.attemptID, expectedRevision: 1, nowMs: 3_000)
        }
        let items: [(String, (AppDatabase, Pair) throws -> Void, (AppDatabase, Pair) throws -> Void)] = [
            ("finished twice", finish, finish),
            ("removed, and corrected since", removal, { store, pair in try correctFirst(store, pair, 1, 3) }),
            ("corrected twice", { store, pair in try correctFirst(store, pair, 1, 5) },
             { store, pair in try correctFirst(store, pair, 1, 3) }),
            ("a set in the slot that was removed again", { store, pair in _ = try logSet(store, pair.slots[1], 9, 3_000) },
             { store, pair in
                 let set = try logSet(store, pair.slots[1], 8, 4_000)
                 _ = try store.voidSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, nowMs: 4_100)
             }),
        ]
        for (index, item) in items.enumerated() {
            let pair = try makePair("\(index)")
            let older = try lose(pair, "\(index)") { watch in try item.1(watch, pair) }
            try item.2(older, pair)
            try deliver(older, pair.phone)
            let watchBefore = try dumpAll(older)
            let phoneBefore = try dumpAll(pair.phone)
            let answer = try XCTUnwrap(try ask(older, pair.phone), item.0)
            XCTAssertTrue(isConflict { try older.takeBack(answer, nowMs: 6_000) }, item.0)
            XCTAssertEqual(try dumpAll(older), watchBefore, item.0)
            XCTAssertEqual(try dumpAll(pair.phone), phoneBefore, item.0)
            XCTAssertGreaterThan(try older.blockedOperations().count, 0, item.0)
        }
    }

    /// Two workouts were started, one after the other was forgotten. Only one can be open.
    func testALostStartNeverOpensASecondWorkout() throws {
        let phone = try dir.open("phone", .phone)
        let watch = try dir.open("watch", .watch)
        try savePlanAndDeliver(phone, watch)
        let older = try snapshot(watch, as: "older", .watch)
        _ = try startNext(watch, nowMs: 1_000)
        try syncOperations(watch, phone)
        let start = try XCTUnwrap(try ask(older, phone))
        let empty = try dumpAll(older)
        for other in [forge(start.operations[0], sender: UUID()), forge(start.operations[0], epoch: UUID())] {
            XCTAssertThrowsError(try older.takeBack(ReturnedOperations(
                phoneInstallationID: start.phoneInstallationID, phoneEpoch: start.phoneEpoch, operations: [other])))
        }
        XCTAssertEqual(try dumpAll(older), empty, "a start of another store")
        let mine = try startNext(older, nowMs: 2_000)
        try deliver(older, phone)
        let before = try dumpAll(older)
        let answer = try XCTUnwrap(try ask(older, phone))
        XCTAssertTrue(isConflict { try older.takeBack(answer, nowMs: 3_000) })
        XCTAssertEqual(try dumpAll(older), before)
        XCTAssertEqual(try older.activeWorkoutID(), mine.workoutID)
    }

    /// An answer that arrives when the watch has gone on waits for the phone's word on that first.
    func testAnAnswerThatCrossesANewSetChangesNothing() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in _ = try logSet(watch, pair.slots[1], 9, 3_000) }
        let answer = try XCTUnwrap(try ask(older, pair.phone))
        _ = try logSet(older, pair.slots[1], 8, 4_000)
        let before = try dumpAll(older)
        XCTAssertTrue(isConflict { try older.takeBack(answer, nowMs: 5_000) })
        XCTAssertEqual(try dumpAll(older), before)
        try deliver(older, pair.phone)

        // The number is free now, and another operation is on its way.
        try correctFirst(older, pair, 1, 7)
        let later = try dumpAll(older)
        XCTAssertTrue(isConflict { try older.takeBack(answer, nowMs: 5_500) })
        XCTAssertEqual(try dumpAll(older), later)
        try deliver(older, pair.phone)
        try older.takeBack(answer, nowMs: 6_000)
        try deliver(older, pair.phone)
        try assertAgree(older, pair.phone, "after the receipts")
        XCTAssertEqual(try reps(older), [7, 8, 9])
    }

    /// The command that logged the set is repeated after its operation got a new number.
    func testARepeatedCommandFindsItsSetUnderTheNewNumber() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in _ = try logSet(watch, pair.slots[1], 9, 3_000) }
        let token = UUID()
        let set = try older.confirmSet(token: token, occurrenceID: pair.slots[2], values: lift(8), nowMs: 4_000)
        try deliver(older, pair.phone)
        try older.takeBack(try XCTUnwrap(try ask(older, pair.phone)), nowMs: 5_000)
        let before = try dumpAll(older)
        let again = try older.confirmSet(token: token, occurrenceID: pair.slots[2], values: lift(8), nowMs: 6_000)
        XCTAssertEqual(again.attemptID, set.attemptID)
        XCTAssertEqual(again.restDeadlineMs, set.restDeadlineMs)
        XCTAssertEqual(again.sequence, 4)
        XCTAssertEqual(
            try older.rawCount("SELECT COUNT(*) FROM confirm_rest r JOIN operation_outbox o ON o.operation_id = r.operation_id"), 2)
        XCTAssertEqual(try dumpAll(older), before)
    }

    // MARK: What was blocked before

    func testTheMigrationMarksWhatWasBlockedAndChangesNoOperation() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v10-session-effort")
        try queue.write { db -> Void in
            try db.execute(sql: """
                INSERT INTO workout (id, status, started_at_ms, writer_installation_id, writer_epoch, writer_generation, revision)
                    VALUES ('w', 'active', 1, 'i', 'e', 1, 1);
                INSERT INTO operation_outbox (operation_id, sequence, kind, workout_id, wire, created_at_ms, status,
                    receiver_installation_id, receiver_epoch, receipt_reason, settled_at_ms)
                VALUES ('a', 1, 'startWorkout', 'w', x'01', 1, 'acknowledged', 'p', 'q', 'committed', 2),
                    ('b', 2, 'confirmSet', 'w', x'02', 1, 'blocked', 'p', 'q', 'sequenceReused', 2),
                    ('c', 3, 'confirmSet', 'w', x'03', 1, 'pending', NULL, NULL, NULL, NULL);
                """)
        }
        let outbox = "SELECT * FROM operation_outbox ORDER BY rowid"
        let before = try queue.read { db -> [DumpRow] in try DumpRow.fetchAll(db, outbox) }
        try AppDatabase.migrator.migrate(queue)
        try queue.read { db -> Void in
            XCTAssertEqual(try DumpRow.fetchAll(db, outbox), before)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT operation_id FROM blocked_before_recovery"), ["b"])
        }
    }

    /// An older one stays as it is, and a later loss is solved beside it.
    func testWhatWasBlockedBeforeStaysAndALaterLossIsSolved() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in _ = try logSet(watch, pair.slots[1], 9, 3_000) }
        _ = try logSet(older, pair.slots[1], 8, 4_000)
        try deliver(older, pair.phone)
        // As the migration does.
        try older.rawWrite(
            "INSERT INTO blocked_before_recovery (operation_id) SELECT operation_id FROM operation_outbox WHERE status = 'blocked'")
        XCTAssertEqual(try older.watchHoldings()?.reused, [])
        XCTAssertNil(try ask(older, pair.phone))
        let blocked = try older.blockedOperations()

        let oldest = try snapshot(older, as: "oldest", .watch)
        _ = try logSet(older, pair.slots[2], 7, 5_000)
        try syncOperations(older, pair.phone)
        try addExtra(oldest, pair, 6, 6_000)
        try deliver(oldest, pair.phone)
        XCTAssertEqual(try oldest.watchHoldings()?.reused, [4])
        try oldest.takeBack(try XCTUnwrap(try ask(oldest, pair.phone)), nowMs: 7_000)
        try deliver(oldest, pair.phone)
        XCTAssertEqual(try oldest.blockedOperations(), blocked)
        XCTAssertEqual(try oldest.pendingOperations().count, 0)
        XCTAssertEqual(try reps(oldest), [6, 7, 8, 10])
        XCTAssertEqual(try reps(pair.phone), [6, 7, 9, 10], "the slot of the older one differs, as before")
    }

    // MARK: Who is heard

    func testOnlyThisWatchsOperationsFromItsOwnPhoneAreTaken() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in
            _ = try logSet(watch, pair.slots[1], 9, 3_000)
            _ = try logSet(watch, pair.slots[2], 8, 3_100)
        }
        let answer = try XCTUnwrap(try ask(older, pair.phone))
        let one = answer.operations[0]
        let two = answer.operations[1]
        func from(_ epoch: UUID, _ operations: [WorkoutOperation]) -> ReturnedOperations {
            ReturnedOperations(phoneInstallationID: answer.phoneInstallationID, phoneEpoch: epoch, operations: operations)
        }
        let held = try XCTUnwrap(try older.outbox(.acknowledged).last?.operation)
        let bad: [(String, ReturnedOperations)] = [
            ("another watch", from(answer.phoneEpoch, [forge(one, sender: UUID())])),
            ("another store of this watch", from(answer.phoneEpoch, [forge(one, epoch: UUID())])),
            ("one of them another watch's", from(answer.phoneEpoch, [one, forge(two, sender: UUID())])),
            ("another phone", from(UUID(), answer.operations)),
            ("a gap", from(answer.phoneEpoch, [two])),
            ("a number twice", from(answer.phoneEpoch, [one, forge(two, sequence: one.sequence)])),
            ("an operation it has, with other content", from(answer.phoneEpoch, [forge(held, body: one.body)])),
            ("the number of one the phone applied", from(answer.phoneEpoch, [forge(one, sequence: held.sequence)])),
            ("another writer generation", from(answer.phoneEpoch, [forge(one, generation: 2)])),
            ("a body that cannot be read", from(answer.phoneEpoch, [forge(one, body: Data("{}".utf8))])),
        ]
        let before = try dumpAll(older)
        for (name, returned) in bad {
            XCTAssertThrowsError(try older.takeBack(returned, nowMs: 4_000), name)
            XCTAssertEqual(try dumpAll(older), before, name)
        }
        XCTAssertThrowsError(try pair.phone.takeBack(answer, nowMs: 4_000), "only a watch")

        // The phone's store was replaced since: its answer counts for nothing.
        let replaced = try snapshot(older, as: "replaced", .watch)
        try replaced.rawWrite("INSERT INTO replaced_phone_epoch (epoch) VALUES (?)", [answer.phoneEpoch.uuidString])
        XCTAssertTrue(isConflict { try replaced.takeBack(answer, nowMs: 4_000) })
        XCTAssertNoThrow(try older.takeBack(answer, nowMs: 4_000))
    }

    func testThePhoneReturnsOnlyWhatItAppliedFromThatWatchAndWritesNothing() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in _ = try logSet(watch, pair.slots[1], 9, 3_000) }
        // Number 4 waits on the phone for a set it does not have; 5 is applied.
        let body = CorrectSetBody(attemptID: UUID(), occurrenceID: pair.slots[2], expectedRevision: 1, values: lift(3))
        let last = try XCTUnwrap(try pair.watch.outbox(.acknowledged).last?.operation)
        XCTAssertEqual(
            try pair.phone.ingest(
                forge(last, operationID: UUID(), sequence: 4, kind: .correctSet, body: try encoded(body))).reason,
            .missingAttempt)
        let set = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: pair.slots[2], priorAttemptID: nil, values: lift(4), confirmedAtMs: 3_500)
        XCTAssertEqual(
            try pair.phone.ingest(forge(last, operationID: UUID(), sequence: 5, body: try encoded(set))).reason, .committed)
        let before = try dumpAll(pair.phone)
        let asked = try XCTUnwrap(try older.watchHoldings())
        XCTAssertEqual(try pair.phone.lostOperations(asked)?.operations, [last], "up to the first that was not applied")
        for other in [
            WatchHoldings(watchInstallationID: UUID(), watchEpoch: asked.watchEpoch, through: 3, reused: [1, 2]),
            WatchHoldings(watchInstallationID: asked.watchInstallationID, watchEpoch: UUID(), through: 0, reused: []),
            WatchHoldings(watchInstallationID: asked.watchInstallationID, watchEpoch: asked.watchEpoch, through: 5, reused: []),
        ] {
            XCTAssertNil(try pair.phone.lostOperations(other))
        }
        XCTAssertThrowsError(try older.lostOperations(asked), "only a phone")
        XCTAssertNil(try pair.phone.watchHoldings())
        XCTAssertEqual(try dumpAll(pair.phone), before)
    }

    // MARK: The guards

    func testABlockedOperationAndASetChangeOnlyAsRecorded() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in _ = try logSet(watch, pair.slots[1], 9, 3_000) }
        _ = try logSet(older, pair.slots[1], 8, 4_000)
        try deliver(older, pair.phone)
        let again = """
            UPDATE operation_outbox SET operation_id = 'n', sequence = 9, status = 'pending', receiver_installation_id = NULL,
                receiver_epoch = NULL, receipt_reason = NULL, settled_at_ms = NULL
            """
        XCTAssertThrowsError(try older.rawWrite(again + " WHERE sequence = 3"), "no new number was recorded")
        try older.rawWrite("""
            INSERT INTO renumbered_operation (old_operation_id, old_sequence, old_wire, new_operation_id, new_sequence,
                renumbered_at_ms)
            SELECT operation_id, sequence, wire, 'n', 9, 1 FROM operation_outbox WHERE sequence IN (2, 3) AND status = 'blocked'
            """)
        XCTAssertThrowsError(try older.rawWrite(again + ", kind = 'voidSet' WHERE sequence = 3"))
        XCTAssertThrowsError(try older.rawWrite(again + " WHERE sequence = 2"), "another operation")
        let other = again.replacingOccurrences(of: "sequence = 9", with: "sequence = 10")
        XCTAssertThrowsError(try older.rawWrite(other + " WHERE sequence = 3"), "another number")
        XCTAssertNoThrow(try older.rawWrite(again + " WHERE sequence = 3"))
        XCTAssertThrowsError(try older.rawWrite("UPDATE renumbered_operation SET new_sequence = 10"))
        XCTAssertThrowsError(try older.rawWrite("DELETE FROM renumbered_operation"))

        let slot = pair.slots[2].uuidString
        let set = pair.first.attemptID.uuidString
        XCTAssertThrowsError(try older.rawWrite("UPDATE set_attempt SET occurrence_id = ? WHERE id = ?", [slot, set]))
        try older.rawWrite(
            "INSERT INTO moved_set (attempt_id, from_occurrence_id, to_occurrence_id) VALUES (?, ?, ?)",
            [set, pair.slots[0].uuidString, slot])
        XCTAssertThrowsError(
            try older.rawWrite("UPDATE set_attempt SET occurrence_id = ?, reps = reps + 1 WHERE id = ?", [slot, set]))
        XCTAssertThrowsError(try older.rawWrite("UPDATE set_attempt SET reps = reps + 1 WHERE id = ?", [set]))
        XCTAssertNoThrow(try older.rawWrite("UPDATE set_attempt SET occurrence_id = ? WHERE id = ?", [slot, set]))
        XCTAssertThrowsError(try older.rawWrite("UPDATE moved_set SET to_occurrence_id = from_occurrence_id"))
        XCTAssertThrowsError(try older.rawWrite("DELETE FROM moved_set"))
    }

    // MARK: The link

    private final class Taken: @unchecked Sendable {
        private let lock = NSLock()
        private var finishes: [[UUID]] = []
        func add(_ event: LinkEvent) {
            guard case .operationsTakenBack(let finished) = event else { return }
            lock.lock()
            finishes.append(finished)
            lock.unlock()
        }
        var all: [[UUID]] {
            lock.lock()
            defer { lock.unlock() }
            return finishes
        }
    }

    func testConnectingBringsTheLostSetsBackBeforeAnythingElse() throws {
        for reachable in [false, true] {
            let name = "reachable \(reachable)"
            let pair = try makePair(name)
            let older = try lose(pair, name) { watch in
                _ = try logSet(watch, pair.slots[1], 9, 3_000)
                _ = try watch.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 4_000)
            }
            let linked = LinkedPair(older, pair.phone)
            linked.toPhone.reachable = reachable
            linked.toWatch.reachable = reachable
            linked.activate()
            linked.settle()
            try assertAgree(older, pair.phone, name)
            XCTAssertNil(try older.activeWorkoutID(), name)
        }
    }

    /// The set was logged again before the two met. No second connection is needed.
    func testANumberGivenTwiceIsSolvedOverTheLinkWithoutReconnecting() throws {
        for reachable in [false, true] {
            let name = "reachable \(reachable)"
            let pair = try makePair(name)
            let older = try lose(pair, name) { watch in _ = try logSet(watch, pair.slots[1], 9, 3_000) }
            let set = try logSet(older, pair.slots[1], 8, 4_000)
            _ = try older.correctSet(
                token: UUID(), attemptID: set.attemptID, expectedRevision: 1, values: lift(7), nowMs: 4_100)
            let linked = LinkedPair(older, pair.phone)
            linked.toPhone.reachable = reachable
            linked.toWatch.reachable = reachable
            linked.activate()
            linked.settle()
            linked.watch.flush()
            linked.settle()
            try assertAgree(older, pair.phone, name)
            XCTAssertEqual(try reps(older), [7, 9, 10], name)
        }
    }

    /// What cannot be solved is asked once per connection, not without end.
    func testAnUnsolvedNumberEndsTheConversation() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in try correctFirst(watch, pair, 1, 5) }
        try correctFirst(older, pair, 1, 3)
        let linked = LinkedPair(older, pair.phone)
        linked.toPhone.reachable = true
        linked.toWatch.reachable = true
        linked.activate()
        linked.settle()
        XCTAssertEqual(try older.blockedOperations().map(\.reason), [.sequenceReused])
        XCTAssertEqual(try older.pendingOperations().count, 0)
    }

    func testTheAppHearsOfAFinishThatCameBack() throws {
        let pair = try makePair("a")
        let older = try lose(pair, "a") { watch in
            _ = try watch.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 4_000)
        }
        let taken = Taken()
        let link = TestLink()
        let engine = LinkEngine(store: older, transport: link, nowMs: { 500 }, onEvent: { event in taken.add(event) })
        let payload = try LinkWire.encode(.returnedOperations(try XCTUnwrap(try ask(older, pair.phone))))
        engine.receive(payload)
        engine.receive(payload)
        XCTAssertEqual(taken.all, [[pair.workoutID]])
        let event = LinkEvent.operationsTakenBack(finished: [])
        XCTAssertFalse(event.isFailure)
        XCTAssertFalse(event.isAcknowledgement)
    }
}
