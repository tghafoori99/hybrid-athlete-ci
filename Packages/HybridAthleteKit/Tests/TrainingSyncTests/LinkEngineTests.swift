import Foundation
import XCTest
import TrainingStore
@testable import TrainingSync

/// Drives two engines against each other through an in-process transport. This checks the
/// delivery logic that sits above WatchConnectivity; it does not exercise WatchConnectivity
/// itself or a physical device.
final class LinkEngineTests: XCTestCase {
    private enum FakeError: Error { case notDelivered, replyLost }

    /// Delivers synchronously to the peer engine. Each switch models one thing a real link does.
    private final class FakeTransport: LinkTransport, @unchecked Sendable {
        var activated = true
        var reachable = true
        /// The message is not delivered at all.
        var failNextSend = false
        /// The message is delivered and handled, but the reply never arrives.
        var dropNextReply = false
        /// The peer answers without having handled the message.
        var answerNothingOnce = false
        private(set) var queue: [Data] = []
        weak var peer: LinkEngine?

        var isActivated: Bool { activated }
        var isReachable: Bool { reachable }
        var queuedPayloads: [Data] { queue }

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
            if failNextSend {
                failNextSend = false
                failure(FakeError.notDelivered)
                return
            }
            guard let peer else {
                failure(FakeError.notDelivered)
                return
            }
            guard let reply else {
                peer.receive(payload)
                return
            }
            if answerNothingOnce {
                answerNothingOnce = false
                reply(nil)
                return
            }
            let answer = peer.receiveExpectingReply(payload)
            if dropNextReply {
                dropNextReply = false
                failure(FakeError.replyLost)
                return
            }
            reply(answer)
        }

        func enqueue(_ payload: Data) {
            queue.append(payload)
        }

        /// Hands every queued payload to the peer, as the system does once the peer is in reach.
        func deliverQueued() {
            let batch = queue
            queue.removeAll()
            for payload in batch {
                peer?.receive(payload)
            }
        }

        /// The system gave up on every queued transfer: nothing waiting was delivered.
        func dropQueued() {
            queue.removeAll()
        }

        /// Hands every queued payload to the peer newest first: the worst order for dependencies.
        func deliverQueuedNewestFirst() {
            let batch = queue
            queue.removeAll()
            for payload in batch.reversed() {
                peer?.receive(payload)
            }
        }
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [LinkEvent] = []
        func add(_ event: LinkEvent) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }
        var all: [LinkEvent] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
        var refusals: [LinkEvent] {
            all.filter { if case .refused = $0 { return true } else { return false } }
        }
    }

    private struct Pair {
        let watch: AppDatabase
        let phone: AppDatabase
        let watchLink: LinkEngine
        let phoneLink: LinkEngine
        /// The watch's transport: what it sends goes to the phone.
        let toPhone: FakeTransport
        /// The phone's transport: what it sends goes to the watch.
        let toWatch: FakeTransport
        let watchEvents: EventLog
        let phoneEvents: EventLog
    }

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func makePair() throws -> Pair {
        let watch = try AppDatabase(path: dir.appendingPathComponent("watch.sqlite").path, role: .watch, nowMs: 1)
        let phone = try AppDatabase(path: dir.appendingPathComponent("phone.sqlite").path, role: .phone, nowMs: 1)
        let toPhone = FakeTransport()
        let toWatch = FakeTransport()
        let watchEvents = EventLog()
        let phoneEvents = EventLog()
        let watchLink = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 }, onEvent: { watchEvents.add($0) })
        let phoneLink = LinkEngine(store: phone, transport: toWatch, nowMs: { 400 }, onEvent: { phoneEvents.add($0) })
        toPhone.peer = phoneLink
        toWatch.peer = watchLink
        return Pair(
            watch: watch, phone: phone, watchLink: watchLink, phoneLink: phoneLink,
            toPhone: toPhone, toWatch: toWatch, watchEvents: watchEvents, phoneEvents: phoneEvents)
    }

    private func assertSettled(_ pair: Pair, pings: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try pair.watch.pendingPings().isEmpty, "watch still has pending pings", file: file, line: line)
        XCTAssertEqual(try pair.watch.probeSnapshot().acknowledged, pings, file: file, line: line)
        XCTAssertEqual(try pair.phone.probeSnapshot().received, pings, "phone must hold each ping exactly once", file: file, line: line)
    }

    func testReachablePingIsCommittedAndAcknowledgedInOneExchange() throws {
        let pair = try makePair()
        _ = try pair.watch.createPing(nowMs: 100)
        pair.watchLink.flush()
        try assertSettled(pair, pings: 1)
        XCTAssertTrue(pair.toPhone.queuedPayloads.isEmpty)
        XCTAssertEqual(pair.phoneEvents.all, [.committedPing])
        XCTAssertEqual(pair.watchEvents.all, [.acknowledged])
    }

    func testUnreachablePingIsQueuedOnceAndAcknowledgedAfterDelivery() throws {
        let pair = try makePair()
        pair.toPhone.reachable = false
        pair.toWatch.reachable = false
        _ = try pair.watch.createPing(nowMs: 100)

        pair.watchLink.flush()
        pair.watchLink.flush()
        pair.watchLink.flush()
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1, "repeated flushes must not queue the same ping again")
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 0)

        pair.toPhone.deliverQueued()
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 1)
        XCTAssertEqual(try pair.watch.pendingPings().count, 1, "delivery alone must not acknowledge")
        XCTAssertEqual(pair.toWatch.queuedPayloads.count, 1, "the receipt waits in the phone's queue")

        pair.toWatch.deliverQueued()
        try assertSettled(pair, pings: 1)
    }

    func testLostReplyFallsBackToTheQueueAndTheSameReceiptAcknowledges() throws {
        let pair = try makePair()
        pair.toPhone.dropNextReply = true
        _ = try pair.watch.createPing(nowMs: 100)

        pair.watchLink.flush()
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 1, "the phone committed before the reply was lost")
        XCTAssertEqual(try pair.watch.pendingPings().count, 1)
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1)

        pair.toPhone.deliverQueued()
        try assertSettled(pair, pings: 1)
        XCTAssertTrue(pair.watchEvents.refusals.isEmpty)
        XCTAssertTrue(pair.phoneEvents.refusals.isEmpty)
    }

    func testReplyWithoutAReceiptAcknowledgesNothingAndThePingIsRetried() throws {
        let pair = try makePair()
        pair.toPhone.answerNothingOnce = true
        _ = try pair.watch.createPing(nowMs: 100)

        pair.watchLink.flush()
        XCTAssertEqual(pair.watchEvents.all, [.peerDidNotCommit])
        XCTAssertEqual(try pair.watch.pendingPings().count, 1, "an empty reply must never acknowledge")
        XCTAssertEqual(try pair.watch.probeSnapshot().acknowledged, 0)
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 0)
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1, "the ping is retried through the queue")

        pair.toPhone.deliverQueued()
        try assertSettled(pair, pings: 1)
    }

    func testSendFailureFallsBackToTheQueue() throws {
        let pair = try makePair()
        pair.toPhone.failNextSend = true
        _ = try pair.watch.createPing(nowMs: 100)

        pair.watchLink.flush()
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 0)
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1)
        XCTAssertEqual(pair.watchEvents.all.count, 1)

        pair.toPhone.deliverQueued()
        try assertSettled(pair, pings: 1)
    }

    func testNothingIsSentBeforeTheLinkIsActivated() throws {
        let pair = try makePair()
        pair.toPhone.activated = false
        _ = try pair.watch.createPing(nowMs: 100)

        pair.watchLink.flush()
        XCTAssertTrue(pair.toPhone.queuedPayloads.isEmpty)
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 0)
        XCTAssertEqual(try pair.watch.pendingPings().count, 1)

        pair.toPhone.activated = true
        pair.watchLink.flush()
        try assertSettled(pair, pings: 1)
    }

    func testMalformedDataAndForeignReceiptsChangeNothing() throws {
        let pair = try makePair()
        let ping = try pair.watch.createPing(nowMs: 100)

        pair.phoneLink.receive(Data("junk".utf8))
        XCTAssertNil(pair.phoneLink.receiveExpectingReply(Data("junk".utf8)))
        XCTAssertEqual(pair.phoneEvents.refusals.count, 2)
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 0)
        XCTAssertTrue(pair.toWatch.queuedPayloads.isEmpty, "nothing is sent back for refused input")

        // A receipt for a ping this watch never wrote, from some other pair of devices.
        let otherWatch = try AppDatabase(path: dir.appendingPathComponent("other.sqlite").path, role: .watch, nowMs: 1)
        let foreign = try pair.phone.receive(try otherWatch.createPing(nowMs: 5), nowMs: 6)
        pair.watchLink.receive(try ProbeWire.encode(.receipt(foreign)))
        XCTAssertEqual(pair.watchEvents.refusals.count, 1)
        XCTAssertEqual(try pair.watch.pendingPings(), [ping])
    }

    func testBacklogConvergesWhenBothPathsDeliverTheSamePings() throws {
        let pair = try makePair()
        pair.toPhone.reachable = false
        for i in 1...20 { _ = try pair.watch.createPing(nowMs: Int64(i)) }
        pair.watchLink.flush()
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 20)

        // The phone comes into reach before the queue drains: every ping also goes as a message.
        pair.toPhone.reachable = true
        pair.watchLink.flush()
        try assertSettled(pair, pings: 20)

        // The queued copies arrive late. Nothing is committed or acknowledged a second time.
        pair.toPhone.deliverQueued()
        try assertSettled(pair, pings: 20)
        XCTAssertTrue(pair.watchEvents.refusals.isEmpty)
        XCTAssertTrue(pair.phoneEvents.refusals.isEmpty)
        XCTAssertEqual(pair.watchEvents.all.filter { $0 == .acknowledged }.count, 20)
    }

    // MARK: F2 workout operations

    /// Seeds the synthetic plan on the watch, starts a workout and confirms up to three sets.
    private func startWorkout(_ store: AppDatabase, sets: Int) throws -> UUID {
        let plan = try store.seedSyntheticPlan(token: UUID())
        let started = try store.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 10)
        let slots = started.exercises[0].slots.map(\.occurrenceID)
        for (index, reps) in [Int64(10), 9, 8].prefix(sets).enumerated() {
            _ = try store.confirmSet(
                token: UUID(), occurrenceID: slots[index], values: SetValues(weightGrams: 28_000, reps: reps, rir: 2), nowMs: 20)
        }
        return started.workoutID
    }

    /// F3-01a, mixed versions: the phone answers an operation in the version it arrived in, so
    /// a watch still on build 5 (version 1) can read the receipt; this build's operations
    /// (version 2) are answered in version 2. The watch reads both.
    func testTheReceiptIsWrittenInTheVersionOfTheOperationItAnswers() throws {
        struct Versioned: Decodable { let version: Int }
        func version(_ data: Data?) throws -> Int {
            try JSONDecoder().decode(Versioned.self, from: XCTUnwrap(data)).version
        }
        let pair = try makePair()
        let workoutID = try startWorkout(pair.watch, sets: 1)
        let entries = try pair.watch.pendingOperations()
        XCTAssertEqual(entries.count, 2)
        let text = String(decoding: entries[0].wire, as: UTF8.self)
        XCTAssertTrue(text.hasSuffix(#""version":2}"#))
        let older = Data(text.replacingOccurrences(of: #""version":2}"#, with: #""version":1}"#).utf8)

        let first = pair.phoneLink.receiveExpectingReply(older)
        XCTAssertEqual(try version(first), 1)
        pair.watchLink.receive(try XCTUnwrap(first))
        let second = pair.phoneLink.receiveExpectingReply(entries[1].wire)
        XCTAssertEqual(try version(second), 2)
        pair.watchLink.receive(try XCTUnwrap(second))
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(pair.watchEvents.refusals, [])
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID), try pair.watch.summary(workoutID: workoutID))
    }

    func testOperationsFlowInSequenceOrderAndSettleInOneFlush() throws {
        let pair = try makePair()
        let workoutID = try startWorkout(pair.watch, sets: 3)
        pair.watchLink.flush()
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID), try pair.watch.summary(workoutID: workoutID))
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID).exercises[0].volumeGramReps, 1_512_000)
        XCTAssertEqual(pair.phoneEvents.all, [LinkEvent](repeating: .ingestedOperation(.applied), count: 4))
        XCTAssertEqual(pair.watchEvents.all, [LinkEvent](repeating: .operationSettled(.applied), count: 4))
        XCTAssertTrue(pair.toPhone.queuedPayloads.isEmpty)

        pair.watchLink.flush()
        XCTAssertEqual(pair.phoneEvents.all.count, 4, "nothing is pending, so nothing is sent again")
    }

    func testQueuedOperationsDeliveredNewestFirstAreDeferredThenSettle() throws {
        let pair = try makePair()
        pair.toPhone.reachable = false
        pair.toWatch.reachable = false
        let workoutID = try startWorkout(pair.watch, sets: 3)
        pair.watchLink.flush()
        pair.watchLink.flush()
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 4, "repeated flushes queue each operation once")

        pair.toPhone.deliverQueuedNewestFirst()
        XCTAssertEqual(try pair.phone.syncStatus().deferredCount, 3, "the sets arrived before their workout")
        XCTAssertEqual(pair.toWatch.queuedPayloads.count, 4, "every operation gets a receipt, deferred ones too")
        pair.toWatch.deliverQueued()
        XCTAssertEqual(try pair.watch.pendingOperations().count, 3, "only the start is acknowledged")

        pair.watchLink.flush()
        pair.toPhone.deliverQueued()
        pair.toWatch.deliverQueued()
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID), try pair.watch.summary(workoutID: workoutID))
        XCTAssertFalse(try pair.phone.syncStatus().isStale)
        XCTAssertTrue(pair.watchEvents.refusals.isEmpty)
        XCTAssertTrue(pair.phoneEvents.refusals.isEmpty)
    }

    func testLostReceiptForAnOperationIsRecoveredThroughTheQueue() throws {
        let pair = try makePair()
        pair.toPhone.dropNextReply = true
        let workoutID = try startWorkout(pair.watch, sets: 0)
        pair.watchLink.flush()
        XCTAssertEqual(try pair.phone.syncStatus().senders.map(\.contiguousThrough), [1], "the phone committed before the reply was lost")
        XCTAssertEqual(try pair.watch.pendingOperations().count, 1)
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1)

        pair.toPhone.deliverQueued()
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID).dataRevision, 1, "applied once")
    }

    func testRefusedOperationIsBlockedThroughTheLinkAndThePingProbeStillWorks() throws {
        let pair = try makePair()
        // An earlier watch database used the same token, and the phone already holds its operation.
        let token = UUID()
        let old = try AppDatabase(path: dir.appendingPathComponent("old-watch.sqlite").path, role: .watch, nowMs: 1)
        let oldPlan = try old.seedSyntheticPlan(token: UUID())
        _ = try old.startWorkout(token: token, plannedSessionID: oldPlan.plannedSessionID, nowMs: 5)
        _ = try pair.phone.ingest(try old.pendingOperations()[0].operation, nowMs: 6)

        let plan = try pair.watch.seedSyntheticPlan(token: UUID())
        let started = try pair.watch.startWorkout(token: token, plannedSessionID: plan.plannedSessionID, nowMs: 7)
        // One set is confirmed offline before the flush. Its workout's start will be refused.
        _ = try pair.watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID,
            values: SetValues(weightGrams: 28_000, reps: 8, rir: 2), nowMs: 8)
        _ = try pair.watch.createPing(nowMs: 9)
        pair.watchLink.flush()
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty, "nothing stays pending for ever")
        XCTAssertEqual(try pair.watch.blockedOperations().map(\.reason), [.idReusedWithDifferentContent, .parentRefused])
        XCTAssertEqual(pair.watchEvents.all, [.acknowledged, .operationSettled(.refused), .operationSettled(.refused)])
        XCTAssertEqual(pair.phoneEvents.all, [.committedPing, .ingestedOperation(.refused), .ingestedOperation(.refused)])
        XCTAssertTrue(try pair.watch.pendingPings().isEmpty)
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 1)
    }

    // MARK: F2 brief A: offered again after a failed queued transfer (A6)

    func testFailedQueuedTransferIsOfferedAgainWithoutUserActionAndAppliedOnce() throws {
        let pair = try makePair()
        pair.toPhone.reachable = false
        pair.toWatch.reachable = false
        let workoutID = try startWorkout(pair.watch, sets: 2)
        _ = try pair.watch.createPing(nowMs: 30)
        XCTAssertTrue(pair.watchLink.hasPendingWork())
        pair.watchLink.flush()
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 4)

        // The transfers fail: nothing reaches the phone, and the system reports it.
        pair.toPhone.dropQueued()
        pair.watchLink.queuedTransferFailed("couldn't communicate with a helper application")
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 4, "every pending item is queued again")
        XCTAssertEqual(pair.watchEvents.all, [.queuedTransferFailed("couldn't communicate with a helper application")])
        // Each further failure report re-offers; nothing is queued twice.
        pair.watchLink.queuedTransferFailed("again")
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 4)

        // This time the transfers arrive, but a failure is reported for them anyway; the copies
        // offered again arrive too.
        pair.toPhone.deliverQueued()
        pair.watchLink.queuedTransferFailed("reported late")
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 4, "still pending, so offered again")
        pair.toPhone.deliverQueued()
        pair.toWatch.deliverQueued()

        XCTAssertFalse(pair.watchLink.hasPendingWork())
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.phone.probeSnapshot().received, 1, "the ping is committed once")
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID).dataRevision, 3, "start and two sets, each applied once")
        XCTAssertEqual(try pair.phone.summary(workoutID: workoutID), try pair.watch.summary(workoutID: workoutID))
        XCTAssertTrue(pair.phoneEvents.refusals.isEmpty)
    }

    func testRetryTimerFlushOffersAQuietlyLostItemAgain() throws {
        let pair = try makePair()
        pair.toPhone.reachable = false
        pair.toWatch.reachable = false
        _ = try startWorkout(pair.watch, sets: 1)
        pair.watchLink.flush()
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 2)
        pair.toPhone.dropQueued()

        var timer = RetryTimer()
        timer.update(isActive: true, hasPending: pair.watchLink.hasPendingWork(), nowMs: 0)
        XCTAssertFalse(timer.fire(nowMs: 4_999))
        XCTAssertTrue(timer.fire(nowMs: 5_000))
        pair.watchLink.flush()
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 2, "the timed flush queued the lost items again")

        pair.toPhone.deliverQueued()
        pair.toWatch.deliverQueued()
        timer.acknowledged(nowMs: 6_000)
        timer.update(isActive: true, hasPending: pair.watchLink.hasPendingWork(), nowMs: 6_000)
        XCTAssertNil(timer.dueAtMs)
    }
}
