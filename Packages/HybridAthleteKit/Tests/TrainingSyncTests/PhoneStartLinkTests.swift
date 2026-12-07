import Foundation
import XCTest
import TrainingStore
@testable import TrainingSync

/// F3-07b: the start request, the Health access report and the phone's support over the link
/// engine, through an in-process transport. WatchConnectivity and `startWatchApp` are the device test's.
final class PhoneStartLinkTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ value: Int64) { self.value = value }
        var nowMs: Int64 {
            get {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            set {
                lock.lock()
                value = newValue
                lock.unlock()
            }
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
        var requests: [StartRequest] {
            all.compactMap { event -> StartRequest? in
                guard case .startRequested(let request) = event else { return nil }
                return request
            }
        }
    }

    private final class Transport: LinkTransport, @unchecked Sendable {
        var isActivated = true
        var isReachable = true
        var failSends = false
        private(set) var sent: [Data] = []
        private(set) var queuedPayloads: [Data] = []
        weak var peer: LinkEngine?

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
            sent.append(payload)
            guard !failSends, let peer else { return failure(StoreError.storage("not delivered")) }
            guard let reply else { return peer.receive(payload) }
            reply(peer.receiveExpectingReply(payload))
        }

        func enqueue(_ payload: Data) {
            queuedPayloads.append(payload)
        }

        func deliverQueued() {
            let batch = queuedPayloads
            queuedPayloads.removeAll()
            for payload in batch { peer?.receive(payload) }
        }

        func dropQueued() {
            queuedPayloads.removeAll()
        }
    }

    private struct Pair {
        let watch: AppDatabase
        let phone: AppDatabase
        let watchEngine: LinkEngine
        let phoneEngine: LinkEngine
        let toPhone: Transport
        let toWatch: Transport
        let watchEvents: Events
        let phoneEvents: Events
        let clock: Clock
    }

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-start-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    /// Two new stores, in a folder of their own.
    private func makePair() throws -> Pair {
        let folder = dir.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let watch = try AppDatabase(path: folder.appendingPathComponent("watch.sqlite").path, role: .watch, nowMs: 1)
        let phone = try AppDatabase(path: folder.appendingPathComponent("phone.sqlite").path, role: .phone, nowMs: 1)
        let toPhone = Transport()
        let toWatch = Transport()
        let watchEvents = Events()
        let phoneEvents = Events()
        let clock = Clock(100_000)
        let watchEngine = LinkEngine(
            store: watch, transport: toPhone, nowMs: { clock.nowMs }, monotonicMs: { clock.nowMs },
            onEvent: { event in watchEvents.add(event) })
        // The phone's wall clock stands still: only its monotonic clock may age a request.
        let phoneEngine = LinkEngine(
            store: phone, transport: toWatch, nowMs: { 100_000 }, monotonicMs: { clock.nowMs },
            onEvent: { event in phoneEvents.add(event) })
        toPhone.peer = phoneEngine
        toWatch.peer = watchEngine
        return Pair(
            watch: watch, phone: phone, watchEngine: watchEngine, phoneEngine: phoneEngine, toPhone: toPhone,
            toWatch: toWatch, watchEvents: watchEvents, phoneEvents: phoneEvents, clock: clock)
    }

    private func access(_ pair: Pair) throws -> ReportedHealthAccess? {
        try pair.phone.phoneStoreRead().watchHealthAccess
    }

    /// The start requests among `payloads`.
    private func requests(_ payloads: [Data]) throws -> [StartRequest] {
        try payloads.compactMap { payload -> StartRequest? in
            guard case .startRequest(let request) = try LinkWire.decode(payload) else { return nil }
            return request
        }
    }

    // MARK: The request

    func testARequestReachesAWatchInReachAtOnceAndStartsNothingByItself() throws {
        let pair = try makePair()
        let request = StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)
        pair.phoneEngine.ask(request)
        XCTAssertEqual(pair.watchEvents.requests, [request])
        XCTAssertTrue(pair.toWatch.queuedPayloads.isEmpty)
        XCTAssertNil(try pair.watch.activeWorkoutID(), "the engine only hands it on")
        XCTAssertTrue(pair.phoneEvents.all.isEmpty, "that it arrived is not an answer (B1)")
    }

    // B2, fix round 1, 2: a request is sent live or not at all.
    func testARequestToAWatchOutOfReachIsNotQueuedAndGoesIfItComesInReachWithin60Seconds() throws {
        let pair = try makePair()
        pair.toWatch.isReachable = false
        let request = StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)
        pair.phoneEngine.ask(request)
        pair.phoneEngine.flush()
        XCTAssertEqual(try requests(pair.toWatch.queuedPayloads), [])
        XCTAssertEqual(try requests(pair.toWatch.sent), [])
        // The system opened the watch app: it is in reach now.
        pair.toWatch.isReachable = true
        pair.clock.nowMs = 159_999
        pair.phoneEngine.flush()
        XCTAssertEqual(pair.watchEvents.requests, [request])
        XCTAssertEqual(try requests(pair.toWatch.queuedPayloads), [])
    }

    func testARequestToAWatchThatComesInReachAfter60SecondsIsNeverSent() throws {
        let pair = try makePair()
        pair.toWatch.isReachable = false
        pair.phoneEngine.ask(StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000))
        pair.clock.nowMs = 160_000
        pair.toWatch.isReachable = true
        pair.phoneEngine.flush()
        pair.toWatch.deliverQueued()
        XCTAssertEqual(try requests(pair.toWatch.sent), [])
        XCTAssertEqual(pair.watchEvents.requests, [])
    }

    func testARequestWhoseMessageFailsIsNotQueuedAndIsSentAgain() throws {
        let pair = try makePair()
        pair.toWatch.failSends = true
        let request = StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)
        pair.phoneEngine.ask(request)
        XCTAssertEqual(pair.toWatch.sent.count, 1)
        XCTAssertTrue(pair.toWatch.queuedPayloads.isEmpty)
        pair.toWatch.failSends = false
        pair.phoneEngine.flush()
        XCTAssertEqual(pair.watchEvents.requests, [request])
    }

    // B2: after 60 s, or once it started, the phone does not offer it again.
    func testAnOldOrWithdrawnRequestIsNotOfferedAgain() throws {
        let pair = try makePair()
        let request = StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)
        pair.phoneEngine.ask(request)
        pair.clock.nowMs = 159_999
        pair.phoneEngine.flush()
        XCTAssertEqual(try requests(pair.toWatch.sent).count, 2, "under 60 s old: sent again")
        pair.clock.nowMs = 160_000
        pair.phoneEngine.flush()
        XCTAssertEqual(try requests(pair.toWatch.sent).count, 2)

        pair.phoneEngine.ask(StartRequest(plannedSessionID: UUID(), madeAtMs: 160_000))
        XCTAssertEqual(try requests(pair.toWatch.sent).count, 3)
        pair.phoneEngine.withdrawStartRequest()
        pair.phoneEngine.flush()
        XCTAssertEqual(try requests(pair.toWatch.sent).count, 3)
    }

    func testARequestMakesTheWatchOfferAWorkoutThePhoneHasNotHeardOf() throws {
        let pair = try makePair()
        let plan = try pair.watch.seedSyntheticPlan(token: UUID())
        let open = try pair.watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 90_000)
        XCTAssertNil(try pair.phone.activeWorkoutID())
        pair.phoneEngine.ask(StartRequest(plannedSessionID: plan.plannedSessionID, madeAtMs: 100_000))
        XCTAssertEqual(try pair.phone.activeWorkoutID(), open.workoutID, "its start record is the answer")
    }

    func testAPhoneDoesNotTakeAStartRequest() throws {
        let pair = try makePair()
        let payload = try LinkWire.encode(.startRequest(StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)))
        XCTAssertNil(pair.phoneEngine.receiveExpectingReply(payload))
        XCTAssertTrue(pair.phoneEvents.requests.isEmpty)
        XCTAssertEqual(pair.phoneEvents.all.count, 1, "refused")
    }

    // MARK: The phone's support

    // B6: the watch was still on build 10 when the phone said it; the next finish makes it say it again.
    func testAFinishMakesThePhoneSayAgainThatItTakesFigures() throws {
        let pair = try makePair()
        pair.toWatch.isReachable = false
        pair.phoneEngine.flush()
        pair.phoneEngine.flush()
        XCTAssertEqual(pair.toWatch.queuedPayloads.count, 1, "said once")
        pair.toWatch.dropQueued()
        pair.toWatch.isReachable = true
        pair.phoneEngine.flush()
        XCTAssertTrue(pair.toWatch.sent.isEmpty)

        let plan = try pair.watch.seedSyntheticPlan(token: UUID())
        let workout = try pair.watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 90_000)
        _ = try pair.watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 95_000)
        let figures = SessionFigures(durationSeconds: 5, averageHeartRate: 120, activeKilocalories: nil)
        try pair.watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 96_000)
        XCTAssertEqual(try pair.watch.pendingOperations().count, 2, "the start and the finish")
        pair.watchEngine.flush()
        XCTAssertEqual(try pair.phone.sessionFigures(workoutID: workout.workoutID), figures)
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.phone.syncStatus().missingCount, 0)
    }

    private func supports(_ payloads: [Data]) -> Int {
        payloads.filter { payload -> Bool in
            if case .phoneSupport? = try? LinkWire.decode(payload) { return true }
            return false
        }.count
    }

    // Build 12 fix round 1, 6: the watch was updated second, after the phone had said it and with every
    // finish acknowledged. The figures it stored go at the next activation or reconnection.
    func testAWatchUpdatedSecondHearsThatThePhoneTakesFiguresWhenTheyMeetAgain() throws {
        for activates in [false, true] {
            let pair = try makePair()
            pair.toWatch.isReachable = false
            pair.phoneEngine.flush()
            pair.toWatch.dropQueued()
            pair.toWatch.isReachable = true
            let plan = try pair.watch.seedSyntheticPlan(token: UUID())
            let workout = try pair.watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 90_000)
            _ = try pair.watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 95_000)
            for entry in try pair.watch.pendingOperations() {
                try pair.watch.acknowledge(try pair.phone.ingest(entry.operation, nowMs: 96_000), nowMs: 96_000)
            }
            let figures = SessionFigures(durationSeconds: 5, averageHeartRate: 120, activeKilocalories: nil)
            try pair.watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 97_000)
            pair.phoneEngine.flush()
            pair.watchEngine.flush()
            XCTAssertNil(try pair.phone.sessionFigures(workoutID: workout.workoutID))

            if activates { pair.phoneEngine.activated() } else { pair.phoneEngine.reconnected() }
            XCTAssertEqual(try pair.phone.sessionFigures(workoutID: workout.workoutID), figures, "activated: \(activates)")
            XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
            XCTAssertTrue(try pair.watch.blockedOperations().isEmpty)
            pair.phoneEngine.flush()
            pair.watchEngine.flush()
            XCTAssertEqual(supports(pair.toWatch.sent), 1, "once, and neither figures nor receipts bring another")
            XCTAssertTrue(pair.toWatch.queuedPayloads.isEmpty)
        }
    }

    /// A workout with its first exercise swapped, all of it on the phone, and a slot of the new exercise.
    private func swappedWorkout(_ pair: Pair) throws -> (id: UUID, slot: UUID) {
        pair.phoneEngine.flush()
        let plan = try pair.watch.seedSyntheticPlan(token: UUID())
        let workout = try pair.watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 90_000)
        let option = SwapOption(
            id: "machine-press", name: "Machine press", equipmentKey: "stack-machine", loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)
        let first = workout.exercises[0].performedExerciseID
        _ = try pair.watch.changeWorkout(
            token: UUID(), workoutID: workout.workoutID, .swap(exerciseID: first, option: option), shownExerciseID: first,
            nowMs: 91_000)
        pair.watchEngine.flush()
        XCTAssertEqual(try pair.watch.pendingOperationCount(), 0, "the swap is on the phone")
        let state = try pair.watch.workoutState(workoutID: workout.workoutID)
        let added = try XCTUnwrap(state.exercises.last)
        XCTAssertEqual(added.exerciseKey, "machine-press")
        return (id: workout.workoutID, slot: try XCTUnwrap(added.slots.first).occurrenceID)
    }

    private func assertAllArrived(_ pair: Pair, _ workoutID: UUID, line: UInt = #line) throws {
        XCTAssertEqual(try pair.watch.pendingOperationCount(), 0, line: line)
        XCTAssertTrue(try pair.watch.blockedOperations().isEmpty, line: line)
        XCTAssertEqual(
            try pair.phone.summary(workoutID: workoutID), try pair.watch.summary(workoutID: workoutID), line: line)
    }

    // Build 13, 1: the phone's message from before its update was still in the queue, and arrives after
    // the swap was acknowledged.
    func testALateSupportMessageFromBeforeTheUpdateHoldsNoSetBack() throws {
        let pair = try makePair()
        let workout = try swappedWorkout(pair)
        let late = PhoneSupport(senderInstallationID: pair.phone.identity.installationID, kinds: ["sessionFigures"])
        pair.watchEngine.receive(try LinkWire.encode(.phoneSupport(late)))
        _ = try pair.watch.confirmSet(
            token: UUID(), occurrenceID: workout.slot, values: SetValues(weightGrams: 40_000, reps: 12), nowMs: 92_000)
        XCTAssertEqual(try pair.watch.pendingOperations().count, 1)
        pair.watchEngine.flush()
        try assertAllArrived(pair, workout.id)
    }

    // Only a set waits, its swap arrived before. The support that comes after the finish sends it.
    func testSupportThatArrivesAfterTheFinishSendsASetThatWaitsAlone() throws {
        let pair = try makePair()
        let workout = try swappedWorkout(pair)
        try pair.watch.recordPhoneSupport(PhoneSupport(senderInstallationID: UUID(), kinds: []), nowMs: 91_500)
        _ = try pair.watch.confirmSet(
            token: UUID(), occurrenceID: workout.slot, values: SetValues(weightGrams: 40_000, reps: 12), nowMs: 92_000)
        pair.watchEngine.flush()
        XCTAssertEqual(try pair.watch.pendingOperations(), [], "another phone was heard: it is held back")
        XCTAssertFalse(pair.watchEngine.hasPendingWork(), "no retry for what cannot be sent")
        XCTAssertEqual(try pair.watch.pendingOperationCount(), 1)

        _ = try pair.watch.finishWorkout(token: UUID(), workoutID: workout.id, nowMs: 95_000)
        pair.watchEngine.flush()
        try assertAllArrived(pair, workout.id)
    }

    func testOutOfReachTheSupportWaitsInTheQueueOnce() throws {
        let pair = try makePair()
        pair.toWatch.isReachable = false
        for _ in 0..<3 {
            pair.phoneEngine.activated()
            pair.phoneEngine.reconnected()
            pair.phoneEngine.flush()
        }
        XCTAssertEqual(pair.toWatch.queuedPayloads.count, 1)
        XCTAssertEqual(supports(pair.toWatch.queuedPayloads), 1)
        XCTAssertTrue(pair.toWatch.sent.isEmpty)
    }

    func testSupportLostWithAFailedTransferIsQueuedAgain() throws {
        let pair = try makePair()
        pair.toWatch.isReachable = false
        pair.phoneEngine.flush()
        pair.toWatch.dropQueued()
        pair.phoneEngine.queuedTransferFailed("no connection")
        XCTAssertEqual(pair.toWatch.queuedPayloads.count, 1)
    }

    // MARK: Health access

    func testHealthAccessIsQueuedOncePerChangeAndStoredOnThePhone() throws {
        let pair = try makePair()
        pair.toPhone.isActivated = false
        pair.watchEngine.reportHealthAccess(.allowed)
        XCTAssertTrue(pair.toPhone.queuedPayloads.isEmpty, "the session is not ready")
        pair.toPhone.isActivated = true
        pair.watchEngine.flush()
        pair.watchEngine.flush()
        pair.watchEngine.reportHealthAccess(.allowed)
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1)
        XCTAssertTrue(pair.toPhone.sent.isEmpty, "never sent past the queue, so reports stay in order")
        XCTAssertNil(try access(pair))
        pair.toPhone.deliverQueued()
        XCTAssertEqual(try access(pair), .allowed)
        XCTAssertEqual(pair.phoneEvents.all, [.healthAccessReported])

        pair.watchEngine.reportHealthAccess(.off)
        pair.toPhone.deliverQueued()
        XCTAssertEqual(try access(pair), .off)
    }

    func testAHealthReportLostWithAFailedTransferIsQueuedAgain() throws {
        let pair = try makePair()
        pair.watchEngine.reportHealthAccess(.off)
        pair.toPhone.dropQueued()
        pair.watchEngine.queuedTransferFailed("no connection")
        XCTAssertEqual(pair.toPhone.queuedPayloads.count, 1)
        pair.toPhone.deliverQueued()
        XCTAssertEqual(try access(pair), .off)
    }

    func testTheNewEventsAreNeitherFailuresNorAcknowledgements() {
        let request = LinkEvent.startRequested(StartRequest(plannedSessionID: UUID(), madeAtMs: 1))
        for event in [request, .healthAccessReported, .introduced] {
            XCTAssertFalse(event.isFailure)
            XCTAssertFalse(event.isAcknowledgement)
            var log = LinkErrorLog()
            log.note("earlier", nowMs: 1)
            log.record(event, nowMs: 2)
            XCTAssertEqual(log.message, "earlier")
        }
    }
}
