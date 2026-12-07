import Foundation
import XCTest
import TrainingStore
import TrainingSync

/// A6, fix rounds of 2 December: an immediate offer that never answers stops blocking its item
/// after 30 s on the monotonic clock; an item that settles by any path stops waiting, and a late
/// failure for it changes nothing; flushes on several threads queue each payload once.
final class LinkEngineOfferTests: XCTestCase {
    private struct LateFailure: Error {}

    /// A thread-safe transport whose immediate replies and failures are held until the test
    /// releases them.
    private final class HoldingTransport: LinkTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var reachableValue = true
        private var queue: [Data] = []
        private var held: [(Data, @Sendable (Data?) -> Void, @Sendable (any Error) -> Void)] = []
        private var sendCount = 0
        weak var peer: LinkEngine?

        var isActivated: Bool { true }
        var isReachable: Bool {
            lock.lock()
            defer { lock.unlock() }
            return reachableValue
        }
        var queuedPayloads: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return queue
        }
        var sends: Int {
            lock.lock()
            defer { lock.unlock() }
            return sendCount
        }

        func setReachable(_ value: Bool) {
            lock.lock()
            reachableValue = value
            lock.unlock()
        }

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
            lock.lock()
            sendCount += 1
            if let reply { held.append((payload, reply, failure)) }
            lock.unlock()
            // A message without a reply (a receipt) is delivered at once.
            if reply == nil { peer?.receive(payload) }
        }

        func enqueue(_ payload: Data) {
            lock.lock()
            queue.append(payload)
            lock.unlock()
        }

        private func takeHeld() -> [(Data, @Sendable (Data?) -> Void, @Sendable (any Error) -> Void)] {
            lock.lock()
            defer { lock.unlock() }
            let batch = held
            held.removeAll()
            return batch
        }

        /// The peer handles each held message now and its answer comes back.
        func releaseHeld() {
            for (payload, reply, _) in takeHeld() {
                reply(peer?.receiveExpectingReply(payload))
            }
        }

        /// Each held message fails now, as a late transport error would.
        func failHeld() {
            for (_, _, failure) in takeHeld() {
                failure(LateFailure())
            }
        }

        func deliverQueued() {
            lock.lock()
            let batch = queue
            queue.removeAll()
            lock.unlock()
            for payload in batch { peer?.receive(payload) }
        }
    }

    /// Never reachable. The first two readers of `queuedPayloads` meet: the first waits inside its
    /// read until a second reader arrives (or one second passes). Without the engine's lock around
    /// the check and the enqueue, both readers see an empty queue and both enqueue; with it, the
    /// second reader cannot start its check before the first has enqueued. No timing decides the
    /// outcome: the wait only ends early when the lock is missing.
    private final class RendezvousTransport: LinkTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [Data] = []
        private var readers = 0
        private let secondReader = DispatchSemaphore(value: 0)

        var isActivated: Bool { true }
        var isReachable: Bool { false }
        var queuedPayloads: [Data] {
            lock.lock()
            readers += 1
            let reader = readers
            let snapshot = queue
            lock.unlock()
            if reader == 1 {
                _ = secondReader.wait(timeout: .now() + 1)
            } else if reader == 2 {
                secondReader.signal()
            }
            return snapshot
        }
        var enqueued: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return queue
        }

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {}

        func enqueue(_ payload: Data) {
            lock.lock()
            queue.append(payload)
            lock.unlock()
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ start: Int64 = 0) { value = start }
        var nowMs: Int64 {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ ms: Int64) {
            lock.lock()
            value = ms
            lock.unlock()
        }
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [LinkEvent] = []
        func add(_ event: LinkEvent) {
            lock.lock()
            list.append(event)
            lock.unlock()
        }
        var all: [LinkEvent] {
            lock.lock()
            defer { lock.unlock() }
            return list
        }
    }

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-offer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: dir.appendingPathComponent("\(name).sqlite").path, role: role, nowMs: 1)
    }

    func testAnOfferWithNoAnswerFor30SecondsFallsBackToTheQueueOnceAndIsAppliedOnce() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let clock = Clock()
        let toPhone = HoldingTransport()
        let toWatch = HoldingTransport()
        let watchLink = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 }, monotonicMs: { clock.nowMs })
        let phoneLink = LinkEngine(store: phone, transport: toWatch, nowMs: { 400 })
        toPhone.peer = phoneLink
        toWatch.peer = watchLink
        _ = try watch.createPing(nowMs: 100)

        watchLink.flush()
        XCTAssertEqual(toPhone.sends, 1)
        clock.set(10_000)
        watchLink.flush()
        XCTAssertEqual(toPhone.sends, 1, "the waiting offer blocks a second one")
        XCTAssertEqual(toPhone.queuedPayloads.count, 0)

        clock.set(30_000)
        watchLink.flush()
        XCTAssertEqual(toPhone.sends, 1)
        XCTAssertEqual(toPhone.queuedPayloads.count, 1, "after 30 s it goes on the queued path")
        clock.set(31_000)
        watchLink.flush()
        XCTAssertEqual(toPhone.queuedPayloads.count, 1, "once")

        toPhone.deliverQueued()
        XCTAssertEqual(try phone.probeSnapshot().received, 1)
        XCTAssertEqual(try watch.pendingPings().count, 0)
        XCTAssertEqual(watchLink.waitingOffers, 0, "the queued receipt settled the item")

        // The original answer arrives at last: the same receipt, nothing applied twice.
        toPhone.releaseHeld()
        XCTAssertEqual(try phone.probeSnapshot().received, 1)
        XCTAssertEqual(try watch.probeSnapshot().acknowledged, 1)
    }

    func testAQueuedReceiptSettlesAWaitingOfferAndItsLateFailureChangesNothing() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let events = Events()
        let toPhone = HoldingTransport()
        let toWatch = HoldingTransport()
        let watchLink = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 }, onEvent: { events.add($0) })
        let phoneLink = LinkEngine(store: phone, transport: toWatch, nowMs: { 400 })
        toPhone.peer = phoneLink
        toWatch.peer = watchLink
        _ = try watch.createPing(nowMs: 100)

        watchLink.flush()
        XCTAssertEqual(watchLink.waitingOffers, 1, "the immediate offer waits for its answer")

        // The phone goes out of reach; the next flush queues the ping, which arrives and is
        // answered with a receipt by the queued path.
        toPhone.setReachable(false)
        watchLink.flush()
        XCTAssertEqual(toPhone.queuedPayloads.count, 1)
        toPhone.deliverQueued()
        XCTAssertEqual(try watch.pendingPings().count, 0)
        XCTAssertEqual(watchLink.waitingOffers, 0, "a settled item no longer waits")

        // The held immediate offer now fails: nothing is queued and no link error is recorded.
        toPhone.failHeld()
        XCTAssertEqual(toPhone.queuedPayloads.count, 0)
        XCTAssertFalse(events.all.contains { event -> Bool in
            if case .transportFailed = event { return true }
            return false
        })
        XCTAssertEqual(watchLink.waitingOffers, 0)
    }

    func testAWallClockSetBackDoesNotLengthenTheWait() throws {
        let watch = try open("watch", .watch)
        let wall = Clock(100_000)
        let monotonic = Clock(0)
        let toPhone = HoldingTransport()
        let watchLink = LinkEngine(
            store: watch, transport: toPhone, nowMs: { wall.nowMs }, monotonicMs: { monotonic.nowMs })
        _ = try watch.createPing(nowMs: 100)

        watchLink.flush()
        XCTAssertEqual(toPhone.sends, 1)
        // The person sets the watch clock back by a minute and a half while 30 s pass.
        wall.set(10_000)
        monotonic.set(30_000)
        watchLink.flush()
        XCTAssertEqual(toPhone.queuedPayloads.count, 1, "the wait is measured on the monotonic clock")
    }

    func testTwoFlushesAtOnceQueueAPayloadOnce() throws {
        let watch = try open("watch", .watch)
        let transport = RendezvousTransport()
        let watchLink = LinkEngine(store: watch, transport: transport, nowMs: { 500 })
        _ = try watch.createPing(nowMs: 100)
        DispatchQueue.concurrentPerform(iterations: 2) { _ in watchLink.flush() }
        XCTAssertEqual(transport.enqueued.count, 1, "the check and the enqueue are one step")
    }

    func testFlushesOnSeveralThreadsSendEachItemOnce() throws {
        let watch = try open("watch", .watch)
        let toPhone = HoldingTransport()
        let watchLink = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 })
        for index in 0..<3 {
            _ = try watch.createPing(nowMs: 100 + Int64(index))
        }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in watchLink.flush() }
        XCTAssertEqual(toPhone.sends, 3, "one immediate offer per ping while the replies are held")
        XCTAssertEqual(toPhone.queuedPayloads.count, 0)
    }
}
