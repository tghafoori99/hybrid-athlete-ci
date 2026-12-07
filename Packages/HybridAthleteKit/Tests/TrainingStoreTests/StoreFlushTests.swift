import Foundation
import GRDB
import XCTest
@testable import TrainingStore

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
