import Foundation
import XCTest
import TrainingStore
@testable import TrainingSync

/// F3-02: the plan over the link. Two engines over an in-process transport; this does not exercise
/// WatchConnectivity or a device.
final class PlanLinkTests: XCTestCase {
    /// A state waits in `stateOnTheWay` until the test delivers it; a newer one replaces it there.
    private final class Transport: LinkTransport, @unchecked Sendable {
        var reachable = true
        var appInstalled = true
        var failPublishing = false
        weak var peer: LinkEngine?
        weak var peerTransport: Transport?
        private(set) var queue: [Data] = []
        private(set) var sent = 0
        /// F3-07b: how many states had been published at each start request.
        private(set) var statesBeforeRequest: [Int] = []
        private(set) var receivedState: Data?
        private let lock = NSLock()
        private var published: [Data] = []
        private var stateOnTheWay: Data?
        private var lastPublished: Data?
        private var interruption: (@Sendable () -> Void)?

        var isActivated: Bool { true }
        var isReachable: Bool { reachable }
        var queuedPayloads: [Data] { queue }
        var canPublishState: Bool { appInstalled }

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
            sent += 1
            if case .startRequest? = try? LinkWire.decode(payload) { statesBeforeRequest.append(publishedStates.count) }
            guard let peer else {
                failure(StoreError.storage("no peer"))
                return
            }
            guard let reply else {
                peer.receive(payload)
                return
            }
            reply(peer.receiveExpectingReply(payload))
        }

        func enqueue(_ payload: Data) { queue.append(payload) }

        func deliverQueued() {
            let batch = queue
            queue.removeAll()
            for payload in batch { peer?.receive(payload) }
        }

        /// Runs once, after the next publish has read the store and before it hands the state over.
        func interruptNextPublish(_ action: @escaping @Sendable () -> Void) {
            lock.lock()
            interruption = action
            lock.unlock()
        }

        var publishedState: Data? {
            lock.lock()
            let action = interruption
            interruption = nil
            lock.unlock()
            action?()
            lock.lock()
            defer { lock.unlock() }
            return lastPublished
        }

        func publishState(_ payload: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            // Even a failed call may leave the payload as the one last set.
            lastPublished = payload
            if failPublishing { throw StoreError.storage("no transfer") }
            published.append(payload)
            stateOnTheWay = payload
        }

        var publishedStates: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return published
        }

        /// The state reaches the other device. Without `toApp` only the system there has it.
        @discardableResult
        func deliverState(toApp: Bool = true) -> Bool {
            lock.lock()
            let payload = stateOnTheWay
            stateOnTheWay = nil
            lock.unlock()
            guard let payload else { return false }
            peerTransport?.receivedState = payload
            if toApp { peer?.receiveState(payload) }
            return true
        }
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [LinkEvent] = []
        func add(_ event: LinkEvent) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }
        var requests: [StartRequest] {
            lock.lock()
            defer { lock.unlock() }
            return events.compactMap { item -> StartRequest? in
                guard case .startRequested(let request) = item else { return nil }
                return request
            }
        }
        func count(_ event: LinkEvent) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return events.filter { item -> Bool in item == event }.count
        }
        var refusals: Int {
            lock.lock()
            defer { lock.unlock() }
            return events.filter { item -> Bool in
                if case .refused = item { return true }
                return false
            }.count
        }
    }

    private struct Pair {
        let watch: AppDatabase
        let phone: AppDatabase
        let watchLink: LinkEngine
        let phoneLink: LinkEngine
        let toPhone: Transport
        let toWatch: Transport
        let watchEvents: Events
        let phoneEvents: Events

        func reachable(_ on: Bool) {
            toPhone.reachable = on
            toWatch.reachable = on
        }

        /// Delivers states both ways until neither device has a new one.
        func settle(file: StaticString = #filePath, line: UInt = #line) {
            for _ in 0..<10 {
                let toWatchDelivered = toWatch.deliverState()
                let toPhoneDelivered = toPhone.deliverState()
                if !toWatchDelivered, !toPhoneDelivered { return }
            }
            XCTFail("the two devices answer each other without end", file: file, line: line)
        }

        func waiting() throws -> Int64 { try phone.planLibrary().waitingChanges }
    }

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-planlink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: dir.appendingPathComponent("\(name).sqlite").path, role: role, nowMs: 1)
    }

    private func connect(_ watch: AppDatabase, _ phone: AppDatabase) -> Pair {
        let toPhone = Transport()
        let toWatch = Transport()
        let watchEvents = Events()
        let phoneEvents = Events()
        let watchLink = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 }, onEvent: { watchEvents.add($0) })
        let phoneLink = LinkEngine(store: phone, transport: toWatch, nowMs: { 400 }, onEvent: { phoneEvents.add($0) })
        toPhone.peer = phoneLink
        toWatch.peer = watchLink
        toPhone.peerTransport = toWatch
        toWatch.peerTransport = toPhone
        return Pair(
            watch: watch, phone: phone, watchLink: watchLink, phoneLink: phoneLink, toPhone: toPhone, toWatch: toWatch,
            watchEvents: watchEvents, phoneEvents: phoneEvents)
    }

    private let press = ExerciseDetails(id: "press", name: "Press")

    private func save(_ name: String, id: UUID, on phone: AppDatabase) throws {
        try phone.saveWorkout(WorkoutDetails(id: id, name: name, lines: [WorkoutLine(press)]))
    }

    private func revision(_ payload: Data?) throws -> Int64 {
        guard case .phone(let state) = try PlanStateWire.decode(try XCTUnwrap(payload)) else {
            throw StoreError.invalid("not a phone's state")
        }
        return state.plan.revision
    }

    /// How many payloads are the phone's word that it takes figures (F3-07b), sent at its first flush.
    private func supports(_ payloads: [Data]) -> Int {
        payloads.filter { payload -> Bool in
            if case .phoneSupport? = try? LinkWire.decode(payload) { return true }
            return false
        }.count
    }

    func testAnEditReachesTheWatchAndTheWatchsStateAcknowledgesIt() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        try pair.phone.saveExercise(press)
        try save("Day 1", id: UUID(), on: pair.phone)
        pair.phoneLink.flush()
        XCTAssertTrue(pair.toWatch.deliverState())
        XCTAssertEqual(try pair.watch.watchPlan()?.choices.map(\.name), ["Day 1"])
        XCTAssertEqual(try pair.waiting(), 1, "delivery alone does not acknowledge")
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
        XCTAssertEqual(pair.watchEvents.count(.planStored), 1)
        XCTAssertEqual(pair.phoneEvents.count(.planAcknowledged), 1)
        let published = pair.toWatch.publishedStates.count
        pair.phoneLink.flush()
        XCTAssertEqual(pair.toWatch.publishedStates.count, published, "the same state is not published again")
        XCTAssertEqual(pair.toWatch.sent, 1, "the phone's support (F3-07b), and nothing of the plan")
        XCTAssertEqual(pair.toPhone.sent, 0)
        XCTAssertTrue(pair.toWatch.queue.isEmpty && pair.toPhone.queue.isEmpty, "nothing of the plan in the queue")
    }

    func testEditsOutOfReachLeaveOnlyTheNewestPlanAndCountEveryChange() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        pair.reachable(false)
        try pair.phone.saveExercise(press)
        let id = UUID()
        for name in ["One", "Two", "Three"] {
            try save(name, id: id, on: pair.phone)
            pair.phoneLink.flush()
        }
        XCTAssertEqual(pair.toWatch.queue.count, 1, "nothing of the plan in the queue")
        XCTAssertEqual(supports(pair.toWatch.queue), 1)
        XCTAssertEqual(try pair.waiting(), 3)
        pair.settle()
        XCTAssertEqual(try pair.watch.watchPlan()?.choices.map(\.name), ["Three"])
        XCTAssertEqual(pair.watchEvents.count(.planStored), 1)
        XCTAssertEqual(try pair.waiting(), 0)

        // An older one that arrives late changes nothing.
        let held = try pair.watch.watchPlan()
        pair.watchLink.receiveState(pair.toWatch.publishedStates[0])
        XCTAssertEqual(try pair.watch.watchPlan(), held)
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
    }

    /// Build 10 has no handler for a state: it never reaches its engine. Sets, the finish and their
    /// receipts pass as if there were no plan, in both directions.
    func testABuild10PeerGetsItsReceiptsWithAPlanPending() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        pair.reachable(false)
        try pair.phone.saveExercise(press)
        try save("Day 1", id: UUID(), on: pair.phone)
        pair.phoneLink.activated()
        pair.watchLink.activated()
        XCTAssertEqual(pair.toWatch.publishedStates.count, 1)
        XCTAssertFalse(pair.phoneLink.hasPendingWork(), "an unread plan does not keep the retry timer running")
        XCTAssertFalse(pair.watchLink.hasPendingWork())

        let seeded = try pair.watch.seedSyntheticPlan(token: UUID())
        let started = try pair.watch.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 10)
        _ = try pair.watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID,
            values: SetValues(weightGrams: 28_000, reps: 8), nowMs: 20)
        _ = try pair.watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 30)
        let sent = try pair.watch.pendingOperations().map(\.operation.operationID)
        XCTAssertEqual(sent.count, 3)
        pair.watchLink.flush()
        pair.toPhone.deliverQueued()
        let receipts = try pair.toWatch.queue.compactMap { payload -> UUID? in
            guard case .operationReceipt(let receipt) = try LinkWire.decode(payload) else { return nil }
            return receipt.operationID
        }
        XCTAssertEqual(receipts, sent, "the receipts, in order")
        XCTAssertEqual(pair.toWatch.queue.count, sent.count + 1, "and nothing else but the support, which build 10 declines")
        XCTAssertEqual(supports(pair.toWatch.queue), 1)
        pair.toWatch.deliverQueued()
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.waiting(), 1)

        // The watch is updated: the state that was waiting for it is read at its first activation.
        XCTAssertTrue(pair.toWatch.deliverState(toApp: false))
        XCTAssertNil(try pair.watch.watchPlan())
        pair.watchLink.activated()
        XCTAssertEqual(try pair.watch.watchPlan()?.choices.map(\.name), ["Day 1"])
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
    }

    /// The second publish starts when the first has read revision 1 and not yet handed it over.
    func testConcurrentPublishingNeverPutsAnOlderRevisionOverANewerOne() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        try pair.phone.saveExercise(press)
        let id = UUID()
        try save("One", id: id, on: pair.phone)
        let phone = pair.phone
        let link = pair.phoneLink
        let second = WorkoutDetails(id: id, name: "Two", lines: [WorkoutLine(press)])
        let finished = DispatchSemaphore(value: 0)
        pair.toWatch.interruptNextPublish {
            Thread.detachNewThread {
                try? phone.saveWorkout(second)
                link.flush()
                finished.signal()
            }
            // Time for the other publish to finish, if nothing keeps it waiting.
            _ = finished.wait(timeout: .now() + 1)
        }
        link.flush()
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "the second waited for the first")
        XCTAssertEqual(try pair.toWatch.publishedStates.map { payload -> Int64 in try revision(payload) }, [1, 2])

        DispatchQueue.concurrentPerform(iterations: 12) { index in
            try? phone.saveWorkout(WorkoutDetails(id: id, name: "Name \(index)", lines: second.lines))
            link.flush()
        }
        let revisions = try pair.toWatch.publishedStates.map { payload -> Int64 in try revision(payload) }
        XCTAssertEqual(revisions, revisions.sorted())
        XCTAssertEqual(revisions.last, 14)
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
    }

    func testALateStateOfAReplacedWatchNeverMarksTheNewOneUpToDate() throws {
        let phone = try open("phone", .phone)
        let old = connect(try open("old", .watch), phone)
        try phone.saveExercise(press)
        try save("Day 1", id: UUID(), on: phone)
        old.phoneLink.flush()
        old.settle()
        XCTAssertEqual(try old.waiting(), 0)
        let late = try XCTUnwrap(old.toPhone.publishedStates.last)

        let new = connect(try open("new", .watch), phone)
        new.phoneLink.watchMayHaveChanged()
        XCTAssertEqual(try new.waiting(), 1, "nothing is known about the new watch")
        new.phoneLink.receiveState(late)
        XCTAssertEqual(try new.waiting(), 1)
        XCTAssertNil(try new.watch.watchPlan())
        new.phoneLink.activated()
        new.watchLink.activated()
        new.settle()
        XCTAssertEqual(try new.watch.watchPlan()?.choices.map(\.name), ["Day 1"])
        XCTAssertEqual(try new.waiting(), 0)

        // Later still: the phone asks again, and only the watch that answers counts.
        new.phoneLink.receiveState(late)
        XCTAssertEqual(try new.waiting(), 1)
        new.settle()
        XCTAssertEqual(try new.waiting(), 0)
    }

    func testAReinstalledWatchAppGetsThePlanAgain() throws {
        let phone = try open("phone", .phone)
        let first = connect(try open("watch", .watch), phone)
        try phone.saveExercise(press)
        try save("Day 1", id: UUID(), on: phone)
        first.phoneLink.flush()
        first.settle()

        let second = connect(try open("fresh", .watch), phone)
        second.watchLink.activated()
        XCTAssertTrue(second.toPhone.deliverState())
        XCTAssertEqual(try second.waiting(), 1, "its state says it holds nothing")
        second.settle()
        XCTAssertEqual(try second.watch.watchPlan()?.choices.map(\.name), ["Day 1"])
        XCTAssertEqual(try second.waiting(), 0)
    }

    func testAFailedPublishIsTriedAgainAndOnReconnecting() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        try pair.phone.saveExercise(press)
        let id = UUID()
        try save("One", id: id, on: pair.phone)
        let failure = LinkEvent.stateNotPublished("\(StoreError.storage("no transfer"))")
        XCTAssertTrue(failure.isFailure)
        XCTAssertFalse(failure.isAcknowledgement)
        pair.toWatch.failPublishing = true
        pair.phoneLink.flush()
        XCTAssertEqual(pair.phoneEvents.count(failure), 1)
        XCTAssertTrue(pair.phoneLink.hasPendingWork(), "the retry timer runs")
        pair.toWatch.failPublishing = false
        pair.phoneLink.flush()
        XCTAssertFalse(pair.phoneLink.hasPendingWork())
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)

        // The watch's own state fails; the two meet again later.
        try save("Two", id: id, on: pair.phone)
        pair.toPhone.failPublishing = true
        pair.phoneLink.flush()
        pair.settle()
        XCTAssertEqual(try pair.watch.watchPlan()?.choices.map(\.name), ["Two"])
        XCTAssertEqual(try pair.waiting(), 1)
        pair.toPhone.failPublishing = false
        pair.watchLink.reconnected()
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)

        // Reconnecting publishes again also when nothing changed, and that ends by itself.
        let published = pair.toWatch.publishedStates.count
        pair.phoneLink.reconnected()
        XCTAssertEqual(pair.toWatch.publishedStates.count, published + 1)
        pair.settle()

        // Without the app on the other side nothing is published, and nothing has failed.
        pair.toWatch.appInstalled = false
        try save("Three", id: id, on: pair.phone)
        pair.phoneLink.flush()
        XCTAssertEqual(pair.toWatch.publishedStates.count, published + 1)
        XCTAssertFalse(pair.phoneLink.hasPendingWork())
        pair.toWatch.appInstalled = true
        pair.phoneLink.flush()
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
    }

    func testAMalformedPlanLeavesThePlanHeldAndIsNotReportedAsHeld() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        try pair.phone.saveExercise(press)
        let id = UUID()
        try save("One", id: id, on: pair.phone)
        pair.phoneLink.flush()
        pair.settle()
        let held = try pair.watch.watchPlan()
        XCTAssertNotNil(held)

        try save("Two", id: id, on: pair.phone)
        // A new pairing too, so the watch has something to answer.
        pair.phoneLink.watchMayHaveChanged()
        let good = String(decoding: try XCTUnwrap(try pair.phone.planState()), as: UTF8.self)
        let bad = good.replacingOccurrences(of: "\"loadStepGrams\":2000", with: "\"loadStepGrams\":0")
        XCTAssertNotEqual(bad, good)
        pair.watchLink.receiveState(Data(bad.utf8))
        XCTAssertEqual(pair.watchEvents.refusals, 1)
        XCTAssertEqual(try pair.watch.watchPlan(), held)
        XCTAssertTrue(pair.toPhone.deliverState())
        XCTAssertEqual(try pair.waiting(), 1, "the watch answers with the revision it still holds")

        pair.watchLink.receiveState(Data("not a state".utf8))
        XCTAssertEqual(pair.watchEvents.refusals, 2)
        pair.watchLink.receiveState(Data(good.utf8))
        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
    }

    func testAPhoneThatIsNotTheOneKnownIsRefusedAndItsPlanStaysWaiting() throws {
        let watch = try open("watch", .watch)
        let first = connect(watch, try open("phone", .phone))
        try first.phone.saveExercise(press)
        try save("Day 1", id: UUID(), on: first.phone)
        first.phoneLink.flush()
        first.settle()
        let held = try watch.watchPlan()

        let other = connect(watch, try open("other", .phone))
        try other.phone.saveExercise(press)
        try save("Foreign", id: UUID(), on: other.phone)
        other.phoneLink.flush()
        other.settle()
        XCTAssertEqual(try watch.watchPlan(), held)
        XCTAssertEqual(try other.waiting(), 1)
    }

    // MARK: F3-07b. An edit, then Start on watch at once

    private func shownFirst(_ phone: AppDatabase) throws -> UUID {
        try XCTUnwrap(try phone.phoneStoreRead().plans.first).plannedSessionID
    }

    /// The edit goes out before the request. The request overtakes it: the watch holds only the
    /// older version and starts nothing. Once the plan is there, the watch's own state makes the
    /// phone send the request again, and the edited version starts.
    func testAStartRightAfterAnEditStartsTheEditedVersionOrNothing() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        try pair.phone.saveExercise(press)
        let id = UUID()
        try save("Day 1", id: id, on: pair.phone)
        pair.phoneLink.flush()
        pair.settle()
        let held = try shownFirst(pair.phone)
        let published = pair.toWatch.publishedStates.count

        try save("Day 1 edited", id: id, on: pair.phone)
        let wanted = try shownFirst(pair.phone)
        XCTAssertNotEqual(wanted, held)
        let request = try pair.phone.makeStartRequest(plannedSessionID: wanted, nowMs: 400)
        pair.phoneLink.ask(request)
        XCTAssertEqual(pair.toWatch.statesBeforeRequest, [published + 1], "the plan first, without another flush")
        XCTAssertEqual(pair.watchEvents.requests, [request])
        XCTAssertEqual(try pair.watch.answerStartRequest(request, nowMs: 500), .refused(.unknownWorkout))
        XCTAssertNil(try pair.watch.activeWorkoutID(), "never the older version")

        pair.settle()
        XCTAssertEqual(try pair.waiting(), 0)
        XCTAssertEqual(pair.watchEvents.requests, [request, request], "sent again at once")
        guard case .started(let started) = try pair.watch.answerStartRequest(request, nowMs: 600) else {
            return XCTFail("the edited version did not start")
        }
        pair.watchLink.flush()
        XCTAssertEqual(try pair.phone.activeWorkoutID(), started.workoutID)
        XCTAssertTrue(try pair.phone.hasCommittedStart(askID: request.askID))
        XCTAssertEqual(try pair.phone.phoneStoreRead().workouts.map(\.planName), ["Day 1 edited"])
        XCTAssertEqual(try pair.watch.answerStartRequest(request, nowMs: 700), .refused(.repeated), "one start")
    }

    /// The plan is a state, the request a live message, the receipts messages or a queue: each
    /// arrives whatever the others do.
    func testThePlanTheRequestAndTheReceiptsDoNotReplaceOrHoldUpEachOther() throws {
        let pair = connect(try open("watch", .watch), try open("phone", .phone))
        pair.reachable(false)
        let seeded = try pair.watch.seedSyntheticPlan(token: UUID())
        let started = try pair.watch.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 10)
        _ = try pair.watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID,
            values: SetValues(weightGrams: 28_000, reps: 8), nowMs: 20)
        pair.watchLink.flush()
        try pair.phone.saveExercise(press)
        try save("Day 1", id: UUID(), on: pair.phone)
        let request = try pair.phone.makeStartRequest(plannedSessionID: try shownFirst(pair.phone), nowMs: 400)
        pair.phoneLink.ask(request)
        pair.phoneLink.flush()
        XCTAssertEqual(try pair.toWatch.publishedStates.map { payload -> Int64 in try revision(payload) }, [1])
        XCTAssertEqual(pair.watchEvents.requests, [], "out of reach: not sent and not queued")

        // The sets' queue first: the receipts come back with the plan and the request still waiting.
        pair.toPhone.deliverQueued()
        pair.toWatch.deliverQueued()
        XCTAssertTrue(try pair.watch.pendingOperations().isEmpty)
        XCTAssertEqual(try pair.watch.blockedOperations().count, 0, "applied, not refused")
        let received = try XCTUnwrap(try pair.phone.summary(workoutID: started.workoutID).exercises.first)
        let sets = received.warmups + received.sets
        XCTAssertEqual(sets.map(\.occurrenceID), [started.exercises[0].slots[0].occurrenceID])
        XCTAssertEqual(sets.map(\.weightGrams), [28_000])
        XCTAssertEqual(sets.map(\.reps), [8])
        XCTAssertNil(try pair.watch.watchPlan())
        XCTAssertEqual(pair.watchEvents.requests, [])

        // Publishing fails: the request goes all the same, and then the plan.
        pair.reachable(true)
        pair.toWatch.failPublishing = true
        pair.phoneLink.reconnected()
        XCTAssertEqual(pair.watchEvents.requests, [request])
        pair.toWatch.failPublishing = false
        pair.phoneLink.flush()
        XCTAssertEqual(pair.toWatch.statesBeforeRequest, [1, 2], "once it can, the plan goes before the request")
        pair.settle()
        XCTAssertEqual(try pair.watch.watchPlan()?.choices.map(\.name), ["Day 1"])
        XCTAssertEqual(try pair.waiting(), 0)
        XCTAssertEqual(try pair.watch.answerStartRequest(request, nowMs: 500), .refused(.workoutOpen), "B3")
    }

    func testThePlanEventsCountAsProgressAndNotAsErrors() {
        var log = LinkErrorLog()
        log.record(.queuedTransferFailed("gone"), nowMs: 5)
        XCTAssertNotEqual(log, LinkErrorLog())
        log.record(.planStored, nowMs: 6)
        XCTAssertNotEqual(log, LinkErrorLog())
        log.record(.planAcknowledged, nowMs: 7)
        XCTAssertEqual(log, LinkErrorLog())
        log.record(.stateNotPublished("gone"), nowMs: 8)
        XCTAssertEqual(log.message, "plan not published, tried again: gone")
    }
}
