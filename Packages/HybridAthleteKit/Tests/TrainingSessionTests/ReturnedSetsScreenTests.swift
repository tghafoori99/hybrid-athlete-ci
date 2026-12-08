import Foundation
import XCTest
import TrainingSession
@testable import TrainingSync
@testable import TrainingStore

/// F3-08: the watch's screen when sets it had lost come back from the phone. Synthetic data; no device.
final class ReturnedSetsScreenTests: XCTestCase {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func add(_ more: Int) {
            lock.lock()
            value += more
            lock.unlock()
        }

        var total: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private struct Setup {
        let folder: StoreFolder
        let watch: AppDatabase
        let phone: AppDatabase
        let session: WatchSession
    }

    /// The three-exercise workout, running, with its start on the phone.
    private func begin() throws -> Setup {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        try watch.recordPhoneSupport(try phone.phoneSupport(), nowMs: 1)
        let session = WatchSession(store: watch, plan: .gymA, nowMs: 0)
        try startWorkout(session, watch)
        try sync(watch, phone)
        return Setup(folder: folder, watch: watch, phone: phone, session: session)
    }

    private func copy(_ setup: Setup, _ name: String = "lost") throws -> AppDatabase {
        try AppDatabase.copy(setup.watch.dbQueue, to: URL(fileURLWithPath: setup.folder.path(name)))
        return try setup.folder.open(name, .watch)
    }

    private func logNext(_ session: WatchSession, _ store: AppDatabase, nowMs: Int64) throws {
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: nowMs)
    }

    private func relaunch(_ store: AppDatabase, _ scheduler: FakeScheduler, nowMs: Int64) -> WatchSession {
        let session = WatchSession(
            store: store, plan: .gymA, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: nowMs)
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: nowMs)
        return session
    }

    /// The link comes up, and the session reads the store again, as in the app after each event of the engine.
    /// Without a `session` that did not happen yet.
    private func connect(_ lost: AppDatabase, _ phone: AppDatabase, _ session: WatchSession?, nowMs: Int64) -> Int {
        let count = Count()
        let toPhone = FakeTransport()
        let toWatch = FakeTransport()
        let watchEngine = LinkEngine(store: lost, transport: toPhone, nowMs: { nowMs }, onEvent: { event in
            if case .setsReturned(let returned, _) = event { count.add(returned) }
        })
        let phoneEngine = LinkEngine(store: phone, transport: toWatch, nowMs: { nowMs })
        toPhone.peer = phoneEngine
        toWatch.peer = watchEngine
        withExtendedLifetime(phoneEngine) { watchEngine.activated() }
        session?.reload(nowMs: nowMs)
        return count.total
    }

    /// The returned sets complete the first exercise: the screen goes on to the next one. The rest that runs stays,
    /// with its notification, and nothing buzzes.
    func testTheSetsAppearTheNextSetIsTheRightOneAndTheRestGoesOn() throws {
        let setup = try begin()
        try logNext(setup.session, setup.watch, nowMs: 10_000)
        try sync(setup.watch, setup.phone)
        let lost = try copy(setup)
        for index in 1...3 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)

        let scheduler = FakeScheduler()
        let session = relaunch(lost, scheduler, nowMs: 15_000)
        var committed = 0
        session.onCommitted = { committed += 1 }
        let before = session.screen
        XCTAssertEqual(before.loggedSets.count, 1)
        XCTAssertNotNil(before.rest)
        XCTAssertEqual(scheduler.alerts.count, 1)
        let alerts = scheduler.alerts
        let calls = [scheduler.scheduleCalls, scheduler.cancelCalls]

        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 16_000), 3)
        let expected = WatchSession(store: setup.watch, plan: .gymA, nowMs: 16_000).screen
        XCTAssertNotEqual(before.exerciseID, expected.exerciseID)
        XCTAssertEqual(session.screen.exerciseID, expected.exerciseID)
        XCTAssertEqual(session.screen.current?.occurrenceID, expected.current?.occurrenceID)
        XCTAssertEqual(session.screen.current?.entry.values, expected.current?.entry.values)
        XCTAssertEqual(session.screen.loggedSets, expected.loggedSets)
        XCTAssertEqual(session.screen.exercises, expected.exercises)

        XCTAssertEqual(session.screen.rest, before.rest)
        XCTAssertEqual(session.screen.showsRest, before.showsRest)
        XCTAssertEqual(session.screen.status, before.status)
        XCTAssertEqual(scheduler.alerts, alerts)
        XCTAssertEqual([scheduler.scheduleCalls, scheduler.cancelCalls], calls, "the scheduler hears nothing")
        XCTAssertFalse(session.takeAppBuzz())
        XCTAssertEqual(committed, 0)

        // The next set goes on from there, and the phone takes it.
        try logNext(session, lost, nowMs: 20_000)
        try sync(lost, setup.phone)
        XCTAssertEqual(session.screen.loggedSets.count, 5)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
    }

    /// An extra set was chosen and not logged yet: it stays in front, and its Log works.
    func testAnExtraSetAlreadyChosenStaysInFront() throws {
        let setup = try begin()
        let lost = try copy(setup)
        for index in 1...4 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)

        let session = relaunch(lost, FakeScheduler(), nowMs: 15_000)
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 15_100))
        let shown = session.screen
        XCTAssertNotNil(shown.pendingAdd)
        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 16_000), 4)
        XCTAssertEqual(session.screen.pendingAdd, shown.pendingAdd)
        XCTAssertEqual(session.screen.exerciseID, shown.exerciseID)
        XCTAssertEqual(session.screen.current?.occurrenceID, shown.current?.occurrenceID)
        XCTAssertEqual(session.screen.loggedSets.count, 4)
        try logNext(session, lost, nowMs: 20_000)
        XCTAssertEqual(session.screen.loggedSets.count, 5)
    }

    /// Set 4 (extra) was chosen and its values turned, and then another set 4 (extra) comes back: it is set 5 now, with
    /// the same values and the same command.
    func testAChosenExtraSetGetsTheNextNumberAndKeepsItsValues() throws {
        let setup = try begin()
        for index in 1...4 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)
        let lost = try copy(setup)
        let first = try loggedSet(setup.session, 0).performedExerciseID
        _ = try setup.watch.addAndConfirmSet(
            addToken: UUID(), confirmToken: UUID(), performedExerciseID: first, kind: .working,
            values: SetValues(weightGrams: 30_000, reps: 5), nowMs: 15_000)
        try sync(setup.watch, setup.phone)

        let session = relaunch(lost, FakeScheduler(), nowMs: 16_000)
        XCTAssertTrue(session.selectExercise(first, from: session.screen.exerciseID, nowMs: 16_000))
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 16_100))
        session.adjust(by: 2)
        let before = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(before.setNumber, 4)
        let chosen = session.screen.pendingAdd
        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 17_000), 2)
        let after = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(after.setNumber, 5)
        XCTAssertEqual(after.entry, before.entry)
        XCTAssertEqual(after.key, before.key)
        XCTAssertEqual(session.screen.pendingAdd, chosen)

        try logNext(session, lost, nowMs: 20_000)
        let saved = try XCTUnwrap(session.screen.loggedSets.last { row -> Bool in row.performedExerciseID == first })
        XCTAssertEqual(saved.setNumber, 5)
        XCTAssertEqual(SetValues(weightGrams: saved.weightGrams, reps: saved.reps), before.entry.values)
        try sync(lost, setup.phone)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
    }

    /// Set 4 (extra) was chosen, and then a change comes back that leaves out one of the three planned sets. The store
    /// still counts that one, so the extra set stays number 4, on the screen and once it is saved.
    func testAChosenExtraSetKeepsItsNumberWhenASlotIsClosed() throws {
        let setup = try begin()
        let lost = try copy(setup)
        let workoutID = try XCTUnwrap(setup.session.screen.workoutID)
        let first = try XCTUnwrap(setup.session.screen.exerciseID)
        let slot = try XCTUnwrap(setup.session.screen.openSlots.last { row -> Bool in
            row.performedExerciseID == first && row.kind == .working
        })
        _ = try setup.watch.changeWorkout(
            token: UUID(), workoutID: workoutID, .leaveOut(slots: [slot.occurrenceID]), shownExerciseID: first,
            nowMs: 10_000)
        try sync(setup.watch, setup.phone)

        let session = relaunch(lost, FakeScheduler(), nowMs: 11_000)
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 11_100))
        XCTAssertEqual(session.screen.current?.setNumber, 4)
        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 12_000), 1)
        XCTAssertFalse(session.screen.openSlots.contains { row -> Bool in row.occurrenceID == slot.occurrenceID })
        XCTAssertEqual(session.screen.current?.isPendingAdd, true)
        XCTAssertEqual(session.screen.current?.setNumber, 4)
        try logNext(session, lost, nowMs: 13_000)
        XCTAssertEqual(session.screen.loggedSets.map(\.setNumber), [4])
        try sync(lost, setup.phone)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
    }

    /// An extra set is two operations. Only the first had reached the phone: the slot comes back empty, as the phone
    /// has it. It is offered like any other set, and the workout can also be finished without it.
    func testAnExtraSlotThatComesBackWithoutItsSetIsOrdinary() throws {
        let setup = try begin()
        for index in 1...4 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)
        let first = try loggedSet(setup.session, 0).performedExerciseID
        let stores = [try copy(setup, "logs it"), try copy(setup, "finishes without it")]
        _ = try setup.watch.addAndConfirmSet(
            addToken: UUID(), confirmToken: UUID(), performedExerciseID: first, kind: .working,
            values: SetValues(weightGrams: 30_000, reps: 5), nowMs: 15_000)
        let parts = try setup.watch.pendingOperations()
        XCTAssertEqual(parts.map(\.operation.kind), [.addSet, .confirmSet])

        for (index, lost) in stores.enumerated() {
            // Each with its own copy of the phone, which got the first of the two.
            let name = "phone \(index)"
            try AppDatabase.copy(setup.phone.dbQueue, to: URL(fileURLWithPath: setup.folder.path(name)))
            let phone = try setup.folder.open(name, .phone)
            XCTAssertEqual(try phone.ingest(parts[0].operation, nowMs: 50).reason, .committed)
            let session = relaunch(lost, FakeScheduler(), nowMs: 16_000)
            XCTAssertEqual(connect(lost, phone, session, nowMs: 17_000), 1)
            let offered = try XCTUnwrap(session.screen.current)
            XCTAssertEqual(offered.performedExerciseID, first)
            XCTAssertTrue(offered.isExtra)
            XCTAssertFalse(offered.isPendingAdd)
            XCTAssertEqual(offered.setNumber, 4)
            XCTAssertEqual(session.screen.loggedSets.count, 4)
            if index == 0 {
                try logNext(session, lost, nowMs: 20_000)
                XCTAssertEqual(session.screen.loggedSets.count, 5)
                XCTAssertNotEqual(session.screen.exerciseID, first, "and on to the next exercise")
            }
            try runCommand(session, session.beginFinish(openedFinishKey(session)), on: lost, nowMs: 30_000)
            XCTAssertEqual(session.screen.phase, .summary)
            try sync(lost, phone)
            XCTAssertEqual(try lost.pendingOperations().count, 0)
            XCTAssertEqual(try lost.blockedOperations().count, 0)
            let workoutID = try XCTUnwrap(session.screen.workoutID)
            let summary = try phone.summary(workoutID: workoutID)
            XCTAssertEqual(summary, try lost.summary(workoutID: workoutID))
            XCTAssertEqual(summary.status, .finished)
        }
    }

    // MARK: A tap and a return

    /// The answer comes after the tap and before its write. The set is saved as it was entered, and the return is
    /// dropped. When the write fails instead, the gate is free again and the next connection brings the sets.
    func testATapOnLogGoesBeforeAReturn() throws {
        for fails in [false, true] {
            let setup = try begin()
            let lost = try copy(setup)
            for index in 1...3 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
            try sync(setup.watch, setup.phone)
            let scheduler = FakeScheduler()
            let session = relaunch(lost, scheduler, nowMs: 15_000)
            session.adjust(by: 3)
            let entered = try XCTUnwrap(session.screen.current)
            let command = try XCTUnwrap(session.beginLog(entered.key))
            let calls = [scheduler.scheduleCalls, scheduler.cancelCalls]
            XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 16_000), 0)
            XCTAssertEqual(try lost.outbox(.acknowledged).count, 1, "only the start")
            XCTAssertEqual(session.screen.current?.occurrenceID, entered.occurrenceID)
            XCTAssertEqual([scheduler.scheduleCalls, scheduler.cancelCalls], calls)
            if fails {
                session.complete(command, .failed("disk full"), nowMs: 17_000)
                XCTAssertEqual(session.screen.current?.failure, "disk full")
                XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 18_000), 3)
                XCTAssertNotEqual(session.screen.current?.occurrenceID, entered.occurrenceID)
                XCTAssertNil(session.screen.current?.failure, "that was another set's")
                XCTAssertEqual(session.screen.loggedSets.count, 3)
            } else {
                session.complete(command, command.run(on: lost, nowMs: 17_000), nowMs: 17_000)
                XCTAssertEqual(session.screen.status, .saved)
                let saved = try loggedSet(session, 0)
                XCTAssertEqual(saved.occurrenceID, entered.occurrenceID)
                XCTAssertEqual(SetValues(weightGrams: saved.weightGrams, reps: saved.reps), entered.entry.values)
                XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 18_000), 0, "its number is used now")
                XCTAssertEqual(session.screen.loggedSets.count, 1)
            }
        }
    }

    /// Set by a test, run by the store just before the return commits.
    private final class DuringReturn: @unchecked Sendable {
        var run: () -> Void = {}
    }

    /// Taps while the sets are written, and after that until the screen shows them, do nothing and do not wait.
    func testNoTapIsAcceptedWhileAReturnIsWrittenOrNotYetShown() throws {
        let setup = try begin()
        _ = try copy(setup)
        for index in 1...3 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)
        let during = DuringReturn()
        let lost = try AppDatabase(
            path: setup.folder.path("lost"), role: .watch, nowMs: 1,
            beforeCommit: { _, name in if name == "takeReturnedSets" { during.run() } })
        let session = relaunch(lost, FakeScheduler(), nowMs: 15_000)
        let before = session.screen
        var taps = 0
        during.run = {
            taps += 1
            XCTAssertNil(session.beginLog(before.current?.key))
            XCTAssertNil(session.beginAddSet(before.addSetKey))
            XCTAssertEqual(session.screen, before)
        }
        XCTAssertEqual(connect(lost, setup.phone, nil, nowMs: 16_000), 3)
        XCTAssertEqual(taps, 1, "while they were written")
        XCTAssertEqual(session.screen, before)
        XCTAssertNil(session.beginLog(before.current?.key), "stored, and not on the screen yet")
        XCTAssertEqual(session.screen.loggedSets.count, 3, "now they are")
        XCTAssertNil(session.beginLog(before.current?.key), "it was drawn for a set that came back")
        try logNext(session, lost, nowMs: 17_000)
        XCTAssertEqual(session.screen.loggedSets.count, 4)
        try sync(lost, setup.phone)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
        during.run = {}
    }

    /// L9. The read after the return failed, the phone is out of reach, and nothing else reads the store. Once it can
    /// be read, one tap is dropped and shows what came back, and the next one is accepted, whichever button it is.
    func testAfterAFailedReadOnlyOneTapIsDropped() throws {
        let buttons: [(name: String, tap: (WatchSession) -> WatchCommand?)] = [
            ("log", { session in session.beginLog(session.screen.current?.key) }),
            ("add a set", { session in session.beginAddSet(session.screen.addSetKey) }),
            ("do now", { session in
                guard let last = session.screen.exercises.last else { return nil }
                return session.beginDoNow(last.performedExerciseID, from: session.screen.exerciseID)
            }),
            ("finish", { session in session.beginFinish(openedFinishKey(session)) }),
        ]
        for button in buttons {
            let setup = try begin()
            let lost = try copy(setup)
            for index in 1...3 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
            try sync(setup.watch, setup.phone)
            let session = relaunch(lost, FakeScheduler(), nowMs: 15_000)
            XCTAssertEqual(connect(lost, setup.phone, nil, nowMs: 16_000), 3, button.name)
            try lost.dbQueue.write { db -> Void in
                try db.execute(sql: "ALTER TABLE workout RENAME TO workout_unreadable")
            }
            session.reload(nowMs: 16_100)
            XCTAssertNotNil(session.screen.problem, button.name)
            XCTAssertNil(button.tap(session), button.name)
            XCTAssertEqual(session.screen.loggedSets.count, 0, button.name)
            try lost.dbQueue.write { db -> Void in
                try db.execute(sql: "ALTER TABLE workout_unreadable RENAME TO workout")
            }
            XCTAssertNil(button.tap(session), button.name)
            XCTAssertNil(session.screen.problem, button.name)
            XCTAssertEqual(session.screen.loggedSets.count, 3, button.name)
            let feedback = try runCommand(session, button.tap(session), on: lost, nowMs: 20_000)
            XCTAssertEqual(feedback.haptic, .success, button.name)
            try sync(lost, setup.phone)
            XCTAssertEqual(try lost.blockedOperations().count, 0, button.name)
        }
    }

    /// A session that goes away with a command still running gives the gate back.
    func testAReleasedSessionLeavesTheGateFree() throws {
        let setup = try begin()
        let lost = try copy(setup)
        for index in 1...3 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)
        do {
            let session = relaunch(lost, FakeScheduler(), nowMs: 15_000)
            XCTAssertNotNil(session.beginLog(session.screen.current?.key))
            XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 16_000), 0)
        }
        XCTAssertEqual(connect(lost, setup.phone, nil, nowMs: 17_000), 3)
    }

    /// The second tap of Undo comes while a return is being written: Undo stays armed, and the next tap works.
    func testAnUndoTapThatIsNotAcceptedLeavesUndoArmed() throws {
        let setup = try begin()
        let session = setup.session
        try logNext(session, setup.watch, nowMs: 10_000)
        XCTAssertTrue(session.armUndo(session.screen.undoKey, nowMs: 11_000))
        let confirm = try XCTUnwrap(session.screen.undoConfirmKey)
        let stored = setup.watch.commandGate.writeReturn { () -> Int in
            XCTAssertNil(session.beginUndo(confirm, nowMs: 11_500))
            return 0
        }
        XCTAssertEqual(stored, 0)
        XCTAssertEqual(session.screen.undoConfirmKey, confirm)
        try runCommand(session, session.beginUndo(confirm, nowMs: 12_000), on: setup.watch, nowMs: 12_000)
        XCTAssertNil(session.screen.undoConfirmKey)
        XCTAssertEqual(session.screen.loggedSets.count, 0)
    }

    /// A return that does not fit, or comes too late, leaves the gate free.
    func testAReturnThatStoresNothingLeavesTheScreenFree() throws {
        let setup = try begin()
        let lost = try copy(setup)
        for index in 1...2 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)
        let session = relaunch(lost, FakeScheduler(), nowMs: 15_000)
        let point = try XCTUnwrap(try lost.returnPoint())
        let sets = try XCTUnwrap(try setup.phone.returnAnswer(to: ReturnQuestion(point))).operations
        let first = try XCTUnwrap(sets.first)
        XCTAssertThrowsError(try lost.takeReturnedSets(Array(sets.dropFirst()), at: point, nowMs: 1))
        XCTAssertEqual(try lost.takeReturnedSets(sets, at: point.moved(to: first), nowMs: 1), 0)
        try logNext(session, lost, nowMs: 16_000)
        XCTAssertEqual(session.screen.loggedSets.count, 1)
    }

    /// The undo of a swap comes back while the watch shows the exercise that was swapped in. A tap on its Log from
    /// before the return is saved and the undo is dropped. One from after it does nothing.
    func testTheUndoOfASwapAndATapOnTheOtherExercise() throws {
        for tapsFirst in [true, false] {
            let setup = try begin()
            let workoutID = try XCTUnwrap(setup.session.screen.workoutID)
            let first = try XCTUnwrap(setup.session.screen.exerciseID)
            let option = SwapOption(
                id: "other", name: "Other", equipmentKey: "stack-machine", loadConvention: .machineStack,
                loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)
            let swap = try setup.watch.changeWorkout(
                token: UUID(), workoutID: workoutID, .swap(exerciseID: first, option: option), shownExerciseID: first,
                nowMs: 10_000)
            let other = try XCTUnwrap(swap.currentExerciseID)
            try sync(setup.watch, setup.phone)
            let lost = try copy(setup)
            _ = try setup.watch.changeWorkout(
                token: UUID(), workoutID: workoutID, .undo(number: swap.number), shownExerciseID: other, nowMs: 11_000)
            try sync(setup.watch, setup.phone)

            let session = relaunch(lost, FakeScheduler(), nowMs: 12_000)
            XCTAssertEqual(session.screen.exerciseID, other)
            // It has no weight yet.
            session.focus(.weight)
            session.adjust(by: 4)
            let key = try XCTUnwrap(session.screen.current).key
            if tapsFirst {
                let command = try XCTUnwrap(session.beginLog(key))
                XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 13_000), 0)
                session.complete(command, command.run(on: lost, nowMs: 14_000), nowMs: 14_000)
                XCTAssertEqual(session.screen.status, .saved)
                XCTAssertEqual(session.screen.loggedSets.map(\.performedExerciseID), [other])
                XCTAssertTrue(session.screen.exercises.contains { item -> Bool in item.performedExerciseID == other })
            } else {
                XCTAssertEqual(connect(lost, setup.phone, nil, nowMs: 13_000), 1)
                XCTAssertNil(session.beginLog(key), "not shown yet")
                session.reload(nowMs: 13_500)
                XCTAssertEqual(session.screen.exerciseID, first)
                XCTAssertFalse(session.screen.exercises.contains { item -> Bool in item.performedExerciseID == other })
                XCTAssertNil(session.beginLog(key))
                XCTAssertEqual(try lost.summary(workoutID: workoutID).totalReps, 0)
            }
        }
    }

    // MARK: The rest

    /// The set whose rest runs had been removed: its rest goes, and so does its notification.
    func testTheRestOfASetThatHadBeenRemovedEndsWithItsNotification() throws {
        let setup = try begin()
        try logNext(setup.session, setup.watch, nowMs: 10_000)
        try sync(setup.watch, setup.phone)
        let lost = try copy(setup)
        let logged = try loggedSet(setup.session, 0)
        _ = try setup.watch.voidSet(
            token: UUID(), attemptID: logged.attemptID, expectedRevision: logged.revision, nowMs: 11_000)
        try sync(setup.watch, setup.phone)

        let scheduler = FakeScheduler()
        let session = relaunch(lost, scheduler, nowMs: 12_000)
        XCTAssertNotNil(session.screen.rest)
        XCTAssertEqual(scheduler.alerts.count, 1)
        let calls = [scheduler.scheduleCalls, scheduler.cancelCalls]
        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 13_000), 1)
        XCTAssertEqual([scheduler.scheduleCalls, scheduler.cancelCalls], [calls[0], calls[1] + 1])
        XCTAssertNil(session.screen.rest)
        XCTAssertEqual(session.screen.loggedSets.count, 0)
        XCTAssertEqual(scheduler.alerts.count, 0)
        XCTAssertFalse(session.takeAppBuzz())
    }

    /// The same, and an ordinary read falls between the commit of the return and the moment it is counted: it takes the
    /// rest off the screen, and the read after the return still takes the notification away.
    func testAReadInTheMiddleOfAReturnDoesNotKeepTheNotification() throws {
        let setup = try begin()
        let scheduler = FakeScheduler()
        let session = relaunch(setup.watch, scheduler, nowMs: 9_000)
        try logNext(session, setup.watch, nowMs: 10_000)
        XCTAssertEqual(scheduler.alerts.count, 1)
        try sync(setup.watch, setup.phone)
        let other = try copy(setup, "other")
        let logged = try loggedSet(session, 0)
        _ = try other.voidSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: logged.revision, nowMs: 11_000)
        try sync(other, setup.phone)

        // A second connection to the same file commits the return; the session's own store counts it after the read.
        let second = try setup.folder.open("watch", .watch)
        let stored = setup.watch.commandGate.writeReturn { () -> Int in
            let count = connect(second, setup.phone, nil, nowMs: 12_000)
            session.reload(nowMs: 12_100)
            return count
        }
        XCTAssertEqual(stored, 1)
        XCTAssertNil(session.screen.rest)
        XCTAssertEqual(scheduler.alerts.count, 1, "the read was an ordinary one")
        session.reload(nowMs: 12_200)
        XCTAssertEqual(scheduler.alerts.count, 0)
    }
}
