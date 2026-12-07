import Foundation
import GRDB
import XCTest
@testable import TrainingStore
@testable import TrainingSync

/// Build 14, fix round 2: the app goes on with the store a restore closed, until it is opened again. Every call on
/// that store throws, and nothing more lands in it.
final class ClosedStoreTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    private typealias Call = (name: String, run: () throws -> Void)

    private func assertClosed(_ calls: [Call], line: UInt = #line) {
        for call in calls {
            XCTAssertThrowsError(try call.run(), call.name, line: line) { error in
                XCTAssertEqual(error as? StoreError, StoreQueue.closed, call.name, line: line)
            }
        }
    }

    func testEveryCallOnAClosedStoreThrowsAndChangesNothing() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        let file = try phone.backup()
        let exercise = try XCTUnwrap(try watch.workoutState(workoutID: history.openID).exercises.first)
        let slot = try XCTUnwrap(exercise.slots.first { slot -> Bool in slot.live == nil })
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slot.occurrenceID, values: lift(5), nowMs: 8_000)
        let waiting = try XCTUnwrap(try watch.pendingOperations().first).operation
        let before = (phone: try dumpAll(phone.store), watch: try dumpAll(watch))
        let flushes = phone.store.flushes.status

        let closed = phone.store
        for _ in 0..<2 {
            closed.closeForGood()
            watch.closeForGood()
        }
        assertClosed([
            ("phoneStoreRead", { _ = try closed.phoneStoreRead() }), ("planLibrary", { _ = try closed.planLibrary() }),
            ("planState", { _ = try closed.planState() }), ("trainingBlocks", { _ = try closed.trainingBlocks() }),
            ("healthRunsRead", { _ = try closed.healthRunsRead() }), ("bjjSessions", { _ = try closed.bjjSessions() }),
            ("sessionEfforts", { _ = try closed.sessionEfforts() }), ("contents", { _ = try closed.contents() }),
            ("phoneSupport", { _ = try closed.phoneSupport() }), ("phoneHoldings", { _ = try closed.phoneHoldings() }),
            ("plannedRunsAreOn", { _ = try closed.plannedRunsAreOn() }),
            ("durabilitySettings", { _ = try closed.durabilitySettings() }),
            ("pendingOperations", { _ = try closed.pendingOperations() }),
            ("ingest", { _ = try closed.ingest(waiting, nowMs: 9_000) }),
            ("saveExercise", { try closed.saveExercise(PlanSample.pull, nowMs: 9_000) }),
            ("addAlternativesToPlan", { try closed.addAlternativesToPlan() }),
            ("turnPlannedRuns", { try closed.turnPlannedRuns(on: true) }),
            ("recordHealthRunsConnected", { try closed.recordHealthRunsConnected(nowMs: 9_000) }),
            ("createPing", { _ = try closed.createPing(nowMs: 9_000) }),
            ("recordLaunch", { _ = try closed.recordLaunch(build: "2", nowMs: 9_000) }),
        ])
        assertClosed([
            ("workoutState", { _ = try watch.workoutState(workoutID: history.openID) }),
            ("pendingOperations", { _ = try watch.pendingOperations() }),
            ("confirmSet", {
                _ = try watch.confirmSet(token: UUID(), occurrenceID: slot.occurrenceID, values: lift(5), nowMs: 9_000)
            }),
            ("finishWorkout", { _ = try watch.finishWorkout(token: UUID(), workoutID: history.openID, nowMs: 9_000) }),
        ])
        // Neither a backup of nothing, nor a restore that would not know whose phone this is.
        XCTAssertThrowsError(try phone.backup()) { error in XCTAssertEqual(error as? BackupProblem, .failed) }
        XCTAssertThrowsError(try phone.prepare(file)) { error in XCTAssertEqual(error as? BackupProblem, .failed) }
        XCTAssertEqual(closed.flushes.status, flushes, "nothing was committed")

        try phone.relaunch()
        XCTAssertEqual(try dumpAll(phone.store), before.phone)
        XCTAssertEqual(try dumpAll(try dir.open("watch", .watch)), before.watch)
    }

    // MARK: An access under way

    private final class Hook: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?

        func set(_ action: (() -> Void)?) {
            lock.lock()
            self.action = action
            lock.unlock()
        }

        func run() {
            lock.lock()
            let action = self.action
            self.action = nil
            lock.unlock()
            action?()
        }
    }

    private func makeQueue(_ name: String) throws -> DatabaseQueue {
        let queue = try DatabaseQueue(path: dir.path(name))
        try queue.write { db -> Void in try db.execute(sql: "CREATE TABLE item (value INTEGER)") }
        return queue
    }

    /// It has the connection, and the store is closed before it begins.
    func testAnAccessThatBeganJustBeforeTheCloseThrowsAndWritesNothing() throws {
        let insert = "INSERT INTO item (value) VALUES (1)"
        let calls: [(name: String, run: (StoreQueue) throws -> Void)] = [
            ("read", { queue in _ = try queue.read { db -> Int? in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item") } }),
            ("write", { queue in try queue.write { db -> Void in try db.execute(sql: insert) } }),
            ("writeWithoutTransaction", { queue in
                try queue.writeWithoutTransaction { db -> Void in try db.execute(sql: insert) }
            }),
        ]
        for call in calls {
            let hook = Hook()
            let queue = StoreQueue(try makeQueue(call.name), taken: { hook.run() })
            hook.set { queue.close() }
            assertClosed([(call.name, { try call.run(queue) }), (call.name + " again", { try call.run(queue) })])
            let count = try DatabaseQueue(path: dir.path(call.name)).read { db -> Int? in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item")
            }
            XCTAssertEqual(count, 0, call.name)
        }
    }

    /// Nobody has the connection after it, so GRDB closed the file.
    func testClosingLetsTheConnectionGo() throws {
        var made: DatabaseQueue? = try makeQueue("store")
        weak var connection = made
        let queue = StoreQueue(try XCTUnwrap(made))
        made = nil
        XCTAssertNotNil(connection)
        queue.close()
        XCTAssertNil(connection)
    }

    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var written = 0
        private var late = 0
        private var isClosed = false
        private var errors: [StoreError?] = []

        func close() {
            lock.lock()
            isClosed = true
            lock.unlock()
        }

        /// Whether `closeForGood` had returned.
        var wasClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isClosed
        }

        func succeeded(isWrite: Bool, afterClose: Bool) {
            lock.lock()
            if isWrite { written += 1 }
            if afterClose { late += 1 }
            lock.unlock()
        }

        func stopped(_ error: any Error) {
            lock.lock()
            errors.append(error as? StoreError)
            lock.unlock()
        }

        var result: (written: Int, late: Int, errors: [StoreError?]) {
            lock.lock()
            defer { lock.unlock() }
            return (written: written, late: late, errors: errors)
        }
    }

    /// Two threads write and two read without a pause while the store is closed.
    func testClosingUnderOtherThreadsStopsEachWithAnErrorAndLosesNothing() throws {
        for round in 0..<10 {
            let name = "phone \(round)"
            let store = try dir.open(name, .phone)
            let tally = Tally()
            let began = DispatchSemaphore(value: 0)
            let ended = DispatchSemaphore(value: 0)
            for index in 0..<4 {
                Thread.detachNewThread {
                    do {
                        for turn in 0..<1_000_000 {
                            let afterClose = tally.wasClosed
                            if index < 2 {
                                _ = try store.createPing(nowMs: 1)
                            } else {
                                _ = try store.launchSummary()
                            }
                            tally.succeeded(isWrite: index < 2, afterClose: afterClose)
                            if turn == 0 { began.signal() }
                        }
                    } catch {
                        tally.stopped(error)
                    }
                    ended.signal()
                }
            }
            for _ in 0..<4 { XCTAssertEqual(began.wait(timeout: .now() + 30), .success) }
            store.closeForGood()
            tally.close()
            for _ in 0..<4 { XCTAssertEqual(ended.wait(timeout: .now() + 30), .success, "it hangs") }
            let result = tally.result
            XCTAssertEqual(result.errors, [StoreError?](repeating: StoreQueue.closed, count: 4))
            XCTAssertEqual(result.late, 0, "no call that began after it succeeded")
            let stored = try dir.open(name, .phone).rawCount("SELECT COUNT(*) FROM probe_outbound")
            XCTAssertEqual(stored, result.written, "what was said to be saved is there, and nothing else")
        }
    }

    // MARK: The app until it is opened again

    /// The engine and the retry driver go on with the closed store. The watch gets no receipt, so its set waits, and
    /// the restored store gets it.
    func testTheLinkGoesOnWithAClosedStoreAndTheSetWaitsForTheRestoredOne() throws {
        for reachable in [false, true] {
            let phone = try BackupPhone(dir.url.appendingPathComponent("phone \(reachable)"))
            let watch = try dir.open("watch \(reachable)", .watch)
            try phone.store.saveExercise(PlanSample.press)
            try phone.store.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]))
            let old = LinkedPair(watch, phone.store)
            old.activate()
            old.settle()
            let started = try startNext(watch)
            old.watch.flush()
            old.settle()
            XCTAssertEqual(try watch.pendingOperations().count, 0)
            try phone.files.install(try phone.prepare(try phone.backup()), closing: phone.store, nowMs: 6_000)

            _ = try watch.confirmSet(
                token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(10), nowMs: 7_000)
            old.toPhone.reachable = reachable
            old.toWatch.reachable = reachable
            old.watch.flush()
            old.settle()
            old.activate()
            old.settle()
            old.phone.reconnected()
            old.phone.queuedTransferFailed("test")
            old.settle()
            let driver = RetryDriver(
                flush: { old.phone.flush() }, hasPending: { old.phone.hasPendingWork() },
                msUntilIntroduction: { old.phone.msUntilIntroduction() })
            driver.setActive(true, nowMs: 0)
            var wakes = 0
            for _ in 0..<100 {
                guard let dueMs = driver.dueAtMs, dueMs < 600_000 else { break }
                driver.fire(nowMs: dueMs)
                wakes += 1
            }
            XCTAssertLessThan(wakes, 20, "it tries again ever less often")
            old.settle()
            XCTAssertEqual(try watch.pendingOperations().count, 1, "no receipt")

            try phone.relaunch()
            let pair = LinkedPair(watch, phone.store)
            pair.activate()
            pair.settle()
            XCTAssertEqual(try watch.pendingOperations().count, 0)
            XCTAssertEqual(try phone.store.summary(workoutID: started.workoutID).totalReps, 10)
        }
    }
}
