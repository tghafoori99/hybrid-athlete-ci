import Foundation
import GRDB
import XCTest
@testable import TrainingStore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// F3-07c, R4: when the store asks for a full flush. That the drive then keeps the data through a
/// forced restart, only a watch can show.
final class StoreFlushTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-flush-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private var path: String { dir.appendingPathComponent("watch.sqlite").path }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ event: String) {
            lock.lock()
            list.append(event)
            lock.unlock()
        }
        /// The events since the last call.
        func take() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let taken = list
            list = []
            return taken
        }
    }

    /// Notes how many launches a second connection sees at the flush: only what is committed.
    private final class WatchingFlusher: StoreFlusher, @unchecked Sendable {
        let path: String
        let events: Events
        let failing = FaultSwitch(on: false)

        init(path: String, events: Events) {
            self.path = path
            self.events = events
        }

        func flush() -> Bool {
            do {
                let other = try DatabaseQueue(path: path)
                let launches = try other.read { db -> Int in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM launch") ?? -1
                }
                events.add("flush, \(launches) committed")
            } catch {
                events.add("flush, \(error)")
            }
            return !failing.isOn
        }
    }

    func testTheFlushComesAfterTheCommitAndBeforeTheReturnAndNotForARead() throws {
        let events = Events()
        let store = try AppDatabase(
            path: path, role: .watch, nowMs: 1, flusher: WatchingFlusher(path: path, events: events),
            beforeCommit: { _, operation in events.add("\(operation), before COMMIT") })
        XCTAssertEqual(events.take(), ["flush, 0 committed"], "the schema and the identity")

        for count in 1...2 {
            try store.recordLaunch(build: "11", nowMs: 2)
            events.add("returned")
            XCTAssertEqual(events.take(), ["recordLaunch, before COMMIT", "flush, \(count) committed", "returned"])
        }

        _ = try store.launchSummary()
        _ = try store.durabilitySettings()
        _ = try store.pendingOperations()
        _ = try store.lastBlockedOperations()
        XCTAssertEqual(events.take(), [])
    }

    func testARollbackAndAFailedCommitAreNotFlushed() throws {
        let events = Events()
        let refusesBody = FaultSwitch(on: true)
        let refusesCommit = FaultSwitch(on: false)
        let store = try AppDatabase(
            path: path, role: .watch, nowMs: 1, flusher: WatchingFlusher(path: path, events: events),
            beforeCommit: { db, _ in
                if refusesBody.isOn { throw StoreError.storage("injected failure") }
                guard refusesCommit.isOn else { return }
                // A deferred foreign key is checked only at COMMIT.
                try db.execute(sql: """
                    CREATE TABLE fault_parent (id INTEGER PRIMARY KEY);
                    CREATE TABLE fault_child (
                        parent_id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
                    INSERT INTO fault_child (parent_id) VALUES (42);
                    """)
            })
        _ = events.take()
        XCTAssertThrowsError(try store.recordLaunch(build: "11", nowMs: 2)) { error in
            XCTAssertEqual(error as? StoreError, .storage("injected failure"))
        }
        XCTAssertEqual(events.take(), [])
        refusesBody.set(false)
        refusesCommit.set(true)
        XCTAssertThrowsError(try store.recordLaunch(build: "11", nowMs: 3))
        XCTAssertEqual(events.take(), [])
        refusesCommit.set(false)
        XCTAssertEqual(try store.recordLaunch(build: "11", nowMs: 4).launchCount, 1)
        XCTAssertEqual(events.take(), ["flush, 1 committed"])
    }

    func testAFailedFlushIsCountedAndTheCommitStands() throws {
        let flusher = WatchingFlusher(path: path, events: Events())
        do {
            let store = try AppDatabase(path: path, role: .watch, nowMs: 1, flusher: flusher, beforeCommit: nil)
            XCTAssertEqual(store.flushStatus.failures, 0)
            XCTAssertNotNil(store.flushStatus.lastMs)
            flusher.failing.set(true)
            XCTAssertEqual(try store.recordLaunch(build: "11", nowMs: 2).launchCount, 1)
            XCTAssertEqual(try store.recordLaunch(build: "11", nowMs: 3).launchCount, 2)
            XCTAssertEqual(store.flushStatus.failures, 2)
            XCTAssertTrue(store.flushStatus.line.hasSuffix(" ms · 2 failed"), store.flushStatus.line)
            flusher.failing.set(false)
            try store.recordLaunch(build: "11", nowMs: 4)
            XCTAssertEqual(store.flushStatus.failures, 2)
        }
        XCTAssertEqual(try AppDatabase(path: path, role: .watch, nowMs: 5).launchSummary().launchCount, 3)
    }

    /// The file a path or an open descriptor names.
    private struct FileID: Equatable {
        let device: UInt64
        let inode: UInt64

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            self.init(info)
        }

        init?(descriptor: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return nil }
            self.init(info)
        }

        private init(_ info: stat) {
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(truncatingIfNeeded: info.st_ino)
        }
    }

    /// Stands in for the system call: notes each descriptor, then makes the real call unless told
    /// to fail with an error number first.
    private final class SyncCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var descriptors: [Int32] = []
        private var failures: [Int32] = []

        func failNext(_ errors: [Int32]) {
            lock.lock()
            failures = errors
            lock.unlock()
        }

        /// The descriptors since the last call.
        func take() -> [Int32] {
            lock.lock()
            defer { lock.unlock() }
            let taken = descriptors
            descriptors = []
            return taken
        }

        func call(_ descriptor: Int32) -> Int32 {
            lock.lock()
            descriptors.append(descriptor)
            let failure = failures.isEmpty ? nil : failures.removeFirst()
            lock.unlock()
            guard let failure else { return WALFlusher.systemSync(descriptor) }
            errno = failure
            return -1
        }
    }

    func testEachCommitMakesTheSystemCallOnTheWriteAheadLog() throws {
        let calls = SyncCalls()
        let store = try AppDatabase(
            path: path, role: .watch, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        let opened = calls.take()
        XCTAssertEqual(opened.count, 1)
        let descriptor = try XCTUnwrap(opened.first)
        let log = try XCTUnwrap(FileID(path: path + "-wal"))
        for count in 1...3 {
            XCTAssertEqual(try store.recordLaunch(build: "11", nowMs: 2).launchCount, count)
            XCTAssertEqual(calls.take(), [descriptor], "one call, on the descriptor that is kept")
            XCTAssertEqual(FileID(descriptor: descriptor), log)
        }
        XCTAssertEqual(store.flushStatus.failures, 0)

        // The call fails after a good open: counted, and the commit stands.
        calls.failNext([EIO])
        XCTAssertEqual(try store.recordLaunch(build: "11", nowMs: 3).launchCount, 4)
        XCTAssertEqual(calls.take(), [descriptor])
        XCTAssertEqual(store.flushStatus.failures, 1)
        // An interrupted call is made again.
        calls.failNext([EINTR, EINTR])
        XCTAssertEqual(try store.recordLaunch(build: "11", nowMs: 4).launchCount, 5)
        XCTAssertEqual(calls.take(), [descriptor, descriptor, descriptor])
        XCTAssertEqual(store.flushStatus.failures, 1)
    }

    func testEachApprovalAndEndOfABlockIsFlushed() throws {
        // F5-01's writes use the same transaction.
        let calls = SyncCalls()
        let phone = try AppDatabase(
            path: path, role: .phone, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        XCTAssertEqual(calls.take().count, 1)
        let draft = BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()]]))
        XCTAssertTrue(try phone.approve(draft))
        XCTAssertEqual(calls.take().count, 1)
        XCTAssertTrue(try phone.endBlock(draft.blockID, timeZone: BlockSample.utc, nowMs: BlockSample.noon(1)))
        XCTAssertEqual(calls.take().count, 1)
        _ = try phone.trainingBlocks()
        XCTAssertEqual(calls.take().count, 0)
    }

    func testEachReviewAnswerIsFlushedOnce() throws {
        // F5-05's writes use the same transaction (R7).
        let calls = SyncCalls()
        let phone = try AppDatabase(
            path: path, role: .phone, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        let draft = BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()]]))
        try phone.approve(draft)
        _ = calls.take()
        let over = BlockSample.noon(28)
        let line = TryNextDraft(sport: .bjj, words: "Plan fewer", measure: .coreSessions)
        XCTAssertTrue(try phone.addTryNext(line, after: draft.blockID, timeZone: BlockSample.utc, nowMs: over))
        XCTAssertEqual(calls.take().count, 1)
        for answer in [ReviewAnswer.goal(.yes), .isClosed(true)] {
            XCTAssertTrue(try phone.answerReview(draft.blockID, answer, timeZone: BlockSample.utc, nowMs: over))
            XCTAssertEqual(calls.take().count, 1)
        }
        _ = try phone.reviewBlocks()
        _ = try phone.blockReviewAnswers()
        _ = try phone.blockReview(draft.blockID)
        XCTAssertEqual(calls.take().count, 0)
    }

    func testEachWriteOfPlannedRunsIsFlushed() throws {
        // F4-05's writes use the same transaction.
        let calls = SyncCalls()
        let phone = try AppDatabase(
            path: path, role: .phone, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        XCTAssertEqual(calls.take().count, 1)
        try phone.approve(BlockSample.draft(BlockSample.plan([1: [BlockSample.easy()]])))
        let run = HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: "Source", sourceBundle: "com.example.one", device: nil,
            startedAtMs: BlockSample.noon(1), endedAtMs: BlockSample.noon(1) + 1_800_000, durationSeconds: 1_800,
            distanceMeters: nil, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: BlockSample.noon(1))
        XCTAssertEqual(calls.take().count, 2)
        try phone.turnPlannedRuns(on: true)
        XCTAssertEqual(calls.take().count, 1)
        let block = try phone.onlyBlock()
        let plan = PlannedRun.planID(versionID: block.versions[0].id, day: BlockSample.monday.adding(1), place: 0)
        XCTAssertTrue(try phone.recordRunPlans([run.healthUUID: plan], while: block))
        XCTAssertEqual(calls.take().count, 1)
        try phone.turnPlannedRuns(on: false)
        XCTAssertEqual(calls.take().count, 1)
        _ = try phone.plannedRunsAreOn()
        XCTAssertEqual(calls.take().count, 0)
    }

    func testEachMarkAndAnswerIsFlushed() throws {
        // F5-02's writes use the same transaction.
        let calls = SyncCalls()
        let phone = try AppDatabase(
            path: path, role: .phone, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        let own = WorkoutDetails.own()
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 2) }
        try phone.saveWorkout(own, nowMs: 3)
        _ = calls.take()
        let gym = [BlockSample.gym(own.id)]
        try phone.approve(BlockSample.draft(BlockSample.plan([0: gym, 3: gym])))
        XCTAssertEqual(calls.take().count, 1)
        try phone.mark(3, .cannotTrain, on: 1)
        XCTAssertEqual(calls.take().count, 1)
        let move = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertEqual(calls.take().count, 0)
        try phone.declineSuggestion(move, nowMs: BlockSample.noon(1))
        XCTAssertEqual(calls.take().count, 1)
        let missed = try XCTUnwrap(try phone.suggestion(day: 1))
        XCTAssertTrue(try phone.approve(missed, day: 1))
        XCTAssertEqual(calls.take().count, 1)
    }

    func testEachBJJSaveEditAndDeleteIsFlushed() throws {
        // F4-03's writes use the same transaction.
        let calls = SyncCalls()
        let phone = try AppDatabase(
            path: path, role: .phone, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        XCTAssertEqual(calls.take().count, 1)
        let session = UUID()
        let logged = BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 20)
        let changed = BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 30)
        XCTAssertTrue(try phone.logBJJSession(session, logged, nowMs: 10_000_000))
        XCTAssertEqual(calls.take().count, 1)
        XCTAssertTrue(try phone.editBJJSession(session, from: 1, to: changed, nowMs: 10_001_000))
        XCTAssertEqual(calls.take().count, 1)
        XCTAssertTrue(try phone.deleteBJJSession(session, from: 2, nowMs: 10_002_000))
        XCTAssertEqual(calls.take().count, 1)
        XCTAssertEqual(phone.flushStatus.failures, 0)
    }

    func testEachEffortForAWorkoutAndARunIsFlushed() throws {
        // F4-04's writes use the same transaction.
        let calls = SyncCalls()
        let phone = try AppDatabase(
            path: path, role: .phone, nowMs: 1,
            flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        let watch = try AppDatabase(path: path + "-watch", role: .watch, nowMs: 1)
        let workout = try WatchWorkout.start(watch)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 2_000)
        try syncOperations(watch, phone)
        let run = UUID()
        try phone.commitHealthRuns(
            HealthRunPage(
                added: [HealthRunSample(
                    healthUUID: run, activity: .running, sourceName: "Source", sourceBundle: "com.example.runner",
                    device: nil, startedAtMs: 1_000, endedAtMs: 1_801_000, durationSeconds: 1_800, distanceMeters: 5_000,
                    averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)],
                deleted: [], anchor: Data([1])),
            nowMs: 2_000_000)
        _ = calls.take()
        try phone.rateWorkout(workout.workoutID, effort: 7, nowMs: 2_000_001)
        XCTAssertEqual(calls.take().count, 1)
        try phone.rateRun(run, recordings: [run], effort: 7, nowMs: 2_000_002)
        XCTAssertEqual(calls.take().count, 1)
        XCTAssertEqual(phone.flushStatus.failures, 0)
    }

    func testEachPhoneStartAndFiguresWriteIsFlushed() throws {
        // F3-07b's writes use the same transaction.
        let calls = SyncCalls()
        func open(_ path: String, _ role: DeviceRole) throws -> AppDatabase {
            try AppDatabase(
                path: path, role: role, nowMs: 1,
                flusher: WALFlusher(databasePath: path, sync: { descriptor in calls.call(descriptor) }), beforeCommit: nil)
        }
        let watch = try open(path, .watch)
        let phone = try open(path + "-phone", .phone)
        let planned = try watch.seedSyntheticPlan(token: UUID()).plannedSessionID
        let watchID = watch.identity.installationID
        let phoneID = phone.identity.installationID
        _ = calls.take()

        let request = try phone.makeStartRequest(plannedSessionID: planned, nowMs: 100_000)
        XCTAssertEqual(calls.take().count, 1, "the wish, before it is sent")
        XCTAssertEqual(
            try watch.declineStartRequest(StartRequest(plannedSessionID: planned, madeAtMs: 1), busy: false, nowMs: 100_500),
            .stale)
        XCTAssertEqual(calls.take().count, 1)
        guard case .started(let started) = try watch.answerStartRequest(request, nowMs: 101_000) else {
            return XCTFail("the request was refused")
        }
        XCTAssertEqual(calls.take().count, 1, "the start and its answer, together")
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 200_000)
        _ = calls.take()
        try watch.recordSessionFigures(
            workoutID: started.workoutID, SessionFigures(durationSeconds: 99, averageHeartRate: nil, activeKilocalories: nil),
            nowMs: 201_000)
        XCTAssertEqual(calls.take().count, 1)
        XCTAssertTrue(try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phoneID), nowMs: 202_000))
        XCTAssertEqual(calls.take().count, 1)
        try phone.recordWatchHealthAccess(
            HealthAccessReport(senderInstallationID: watchID, access: .allowed, reportedAtMs: 1), nowMs: 2)
        XCTAssertEqual(calls.take().count, 1)
        for entry in try watch.pendingOperations() {
            XCTAssertEqual(try phone.ingest(entry.operation, nowMs: 203_000).disposition, .applied)
            XCTAssertEqual(calls.take().count, 1, "\(entry.operation.kind)")
        }
        XCTAssertEqual(watch.flushStatus.failures + phone.flushStatus.failures, 0)
    }

    func testTheSystemCallReportsAFailure() {
        let result = WALFlusher.systemSync(-1)
        let error = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(error, EBADF)
    }

    func testTheAppsFlusherFlushesTheWriteAheadLog() throws {
        let flusher = WALFlusher(databasePath: path)
        XCTAssertFalse(flusher.flush(), "there is no log yet")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-wal"), "and it does not make one")
        let store = try AppDatabase(path: path, role: .watch, nowMs: 1)
        XCTAssertTrue(flusher.flush(), "the same one, now that the log exists")
        try store.recordLaunch(build: "11", nowMs: 2)
        XCTAssertTrue(flusher.flush())
        XCTAssertEqual(store.flushStatus.failures, 0, "the store's own")
        XCTAssertNotNil(store.flushStatus.lastMs)
    }
}
