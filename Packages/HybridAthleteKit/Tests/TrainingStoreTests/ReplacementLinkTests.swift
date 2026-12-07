import Foundation
import XCTest
@testable import TrainingStore
@testable import TrainingSync

/// Two engines over an in-process link with a queue, an application context and no radio.
final class TestLink: LinkTransport, @unchecked Sendable {
    var reachable = false
    var canPublishState = true
    weak var peer: LinkEngine?
    weak var peerLink: TestLink?
    private(set) var queue: [Data] = []
    private(set) var publishedState: Data?
    private(set) var receivedState: Data?
    private var stateOnTheWay: Data?

    var isActivated: Bool { true }
    var isReachable: Bool { reachable }
    var queuedPayloads: [Data] { queue }

    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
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
    func publishState(_ payload: Data) throws {
        publishedState = payload
        stateOnTheWay = payload
    }

    /// Delivers the context and everything queued. False when there was nothing.
    func deliver() -> Bool {
        let batch = queue
        queue = []
        let state = stateOnTheWay
        stateOnTheWay = nil
        if let state {
            peerLink?.receivedState = state
            peer?.receiveState(state)
        }
        for payload in batch { peer?.receive(payload) }
        return state != nil || !batch.isEmpty
    }

    /// Loses what is queued and matches. Returns how many.
    func lose(_ isLost: (Data) -> Bool) -> Int {
        let before = queue.count
        queue.removeAll(where: isLost)
        return before - queue.count
    }

    /// Takes what is queued off the link.
    func take() -> [Data] {
        let batch = queue
        queue = []
        return batch
    }
}

struct LinkedPair {
    let watch: LinkEngine
    let phone: LinkEngine
    let toPhone = TestLink()
    let toWatch = TestLink()

    init(
        _ watch: AppDatabase, _ phone: AppDatabase,
        monotonicMs: @escaping @Sendable () -> Int64 = { MonotonicClock.nowMs() },
        onPhoneEvent: @escaping @Sendable (LinkEvent) -> Void = { _ in }
    ) {
        self.watch = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 }, monotonicMs: monotonicMs)
        self.phone = LinkEngine(
            store: phone, transport: toWatch, nowMs: { 400 }, monotonicMs: monotonicMs, onEvent: onPhoneEvent)
        toPhone.peer = self.phone
        toWatch.peer = self.watch
        toPhone.peerLink = toWatch
        toWatch.peerLink = toPhone
    }

    func activate() {
        phone.activated()
        watch.activated()
    }

    func settle(file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<20 {
            let one = toWatch.deliver()
            let other = toPhone.deliver()
            if !one, !other { return }
        }
        XCTFail("the two devices answer each other without end", file: file, line: line)
    }
}

/// F3-05, R6 and R9: a restore, seen from the link.
final class ReplacementLinkTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    /// Out of reach during the restore, with receipts of the old store still on their way.
    func testAfterARestoreThePairAgreesAgainAndLateReceiptsCountForNothing() throws {
        for reachable in [false, true] {
            let name = "reachable \(reachable)"
            let phone = try BackupPhone(dir.url.appendingPathComponent("phone \(reachable)"))
            let watch = try dir.open("watch \(reachable)", .watch)
            try phone.store.saveExercise(PlanSample.press)
            let plan = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)])
            try phone.store.saveWorkout(plan)
            let before = LinkedPair(watch, phone.store)
            before.activate()
            before.settle()
            let file = try phone.backup()
            let started = try startNext(watch)
            let slots = started.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
            _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
            before.watch.flush()
            before.settle()
            XCTAssertEqual(try watch.pendingOperations().count, 0, name)
            _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(9), nowMs: 3_000)
            before.watch.flush()
            _ = before.toPhone.deliver()
            let late = before.toWatch.take()
            XCTAssertFalse(late.isEmpty, name)
            try phone.store.saveWorkout(WorkoutDetails(id: plan.id, name: "Later", lines: plan.lines))
            before.phone.flush()
            before.settle()
            XCTAssertEqual(try watch.watchPlan()?.next?.name, "Later", name)

            try phone.restore(file)
            let after = LinkedPair(watch, phone.store)
            after.toPhone.reachable = reachable
            after.toWatch.reachable = reachable
            after.activate()
            after.settle()
            for payload in late { after.watch.receive(payload) }
            after.watch.flush()
            after.settle()
            XCTAssertEqual(try watch.watchPlan()?.next?.name, "Day 1", name)
            XCTAssertEqual(try phone.store.planLibrary().waitingChanges, 0, name)
            XCTAssertEqual(try watch.pendingOperations().count, 0, name)
            XCTAssertEqual(try watch.blockedOperations().count, 0, name)
            XCTAssertEqual(
                try phone.store.summary(workoutID: started.workoutID), try watch.summary(workoutID: started.workoutID), name)
            XCTAssertEqual(try phone.store.summary(workoutID: started.workoutID).totalReps, 19, name)
            XCTAssertEqual(try watch.activeWorkoutID(), started.workoutID, name)
        }
    }

    /// R9: the items builds 11 and 12 know. With none of them set they refuse the message before their
    /// store is asked anything, and nothing else travels differently.
    private struct Build12Envelope: Decodable {
        let version: Int
        let ping: ProbePing?
        let receipt: ProbeReceipt?
        let operation: WorkoutOperation?
        let operationReceipt: OperationReceipt?
        let startRequest: StartRequest?
        let healthAccess: HealthAccessReport?
        let phoneSupport: PhoneSupport?
    }

    func testAnOlderBuildFindsNoItemItKnowsInTheNewMessage() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        _ = try fillPhone(phone.store, watch)
        try phone.restore(try phone.backup())
        let payload = try LinkWire.encode(.phoneHoldings(try XCTUnwrap(try phone.store.phoneHoldings())))
        let read = try JSONDecoder().decode(Build12Envelope.self, from: payload)
        XCTAssertTrue(read.ping == nil && read.receipt == nil && read.operation == nil && read.operationReceipt == nil)
        XCTAssertTrue(read.startRequest == nil && read.healthAccess == nil && read.phoneSupport == nil)
        XCTAssertLessThan(payload.count, 32_768)
    }

    /// Only a restored phone marks what it says.
    func testAPhoneThatNeverRestoredSendsNothingNew() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        _ = try watch.finishWorkout(token: UUID(), workoutID: history.openID, nowMs: 9_000)
        let operation = try XCTUnwrap(try watch.pendingOperations().first).operation
        for isRestored in [false, true] {
            if isRestored { try phone.restore(try phone.backup()) }
            let receipt = try phone.store.ingest(operation)
            let sent = [try LinkWire.encode(.operationReceipt(receipt)), try XCTUnwrap(try phone.store.planState())]
            for data in sent {
                XCTAssertEqual(String(decoding: data, as: UTF8.self).contains("isRestored"), isRestored)
            }
            guard case .operationReceipt(let read) = try LinkWire.decode(sent[0]) else { return XCTFail("another message") }
            XCTAssertEqual(read, receipt)
            XCTAssertEqual(read.isRestored, isRestored ? true : nil)
            let support = try phone.store.phoneSupport()
            let data = try LinkWire.encode(.phoneSupport(support))
            XCTAssertEqual(String(decoding: data, as: UTF8.self).contains("restoredEpoch"), isRestored)
            guard case .phoneSupport(let said) = try LinkWire.decode(data) else { return XCTFail("another message") }
            XCTAssertEqual(said, support)
            XCTAssertEqual(said.restoredEpoch, isRestored ? phone.store.identity.databaseEpoch : nil)
        }
    }

    /// The plan overtakes the news of the restore. It waits, and is taken from the last state once the watch
    /// follows the phone.
    func testAPlanThatComesBeforeTheNewsOfTheRestoreIsTakenAfterIt() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        try phone.store.saveExercise(PlanSample.press)
        try phone.store.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]))
        try phone.restore(try phone.backup())
        let pair = LinkedPair(watch, phone.store)
        pair.phone.activated()
        let news = pair.toWatch.take()
        XCTAssertFalse(news.isEmpty)
        XCTAssertTrue(pair.toWatch.deliver())
        XCTAssertNil(try watch.watchPlan())
        XCTAssertNil(try watchState(watch).heardPairingID)
        for payload in news { pair.watch.receive(payload) }
        XCTAssertEqual(try watch.watchPlan()?.next?.name, "Day 1")
        pair.settle()
        XCTAssertEqual(try phone.store.planLibrary().waitingChanges, 0)
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0

        var nowMs: Int64 {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func advance(_ ms: Int64) {
            lock.lock()
            value += ms
            lock.unlock()
        }
    }

    private func isIntroduction(_ payload: Data) -> Bool {
        guard let message = try? LinkWire.decode(payload), case .phoneHoldings = message else { return false }
        return true
    }

    /// The first introduction and the next two are lost. Both stay connected, nobody activates again, and
    /// the watch only offers its set as it always does.
    func testALostIntroductionIsRepeatedWithTheReceiptsUntilTheSetsCount() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        try phone.store.saveExercise(PlanSample.press)
        try phone.store.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]))
        try deliverPlan(phone.store, watch)
        let started = try startNext(watch)
        try syncOperations(watch, phone.store)
        try phone.restore(try phone.backup())
        let clock = Clock()
        let pair = LinkedPair(watch, phone.store, monotonicMs: { clock.nowMs })
        pair.activate()
        let first = pair.toWatch.lose { payload -> Bool in isIntroduction(payload) }
        XCTAssertEqual(first, 1)
        pair.settle()
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(10), nowMs: 2_000)

        var sentAt: [Int64] = []
        while sentAt.count < 3, clock.nowMs < 600_000 {
            pair.watch.flush()
            _ = pair.toPhone.deliver()
            let introductions = pair.toWatch.queuedPayloads.filter { payload -> Bool in isIntroduction(payload) }
            for _ in introductions { sentAt.append(clock.nowMs / 1_000) }
            if sentAt.count < 3 {
                _ = pair.toWatch.lose { payload -> Bool in isIntroduction(payload) }
                _ = pair.toWatch.deliver()
                XCTAssertEqual(try watch.pendingOperations().count, 1, "no receipt counts yet")
            }
            clock.advance(10_000)
        }
        XCTAssertEqual(sentAt, [30, 90, 210])
        pair.settle()
        XCTAssertEqual(try watch.pendingOperations().count, 0)
        XCTAssertEqual(try phone.store.summary(workoutID: started.workoutID).totalReps, 10)
        XCTAssertEqual(try phone.store.planLibrary().waitingChanges, 0)
    }

    /// A watch on build 11 or 12 never shows that it knows. The phone does not go on and on, and one that never
    /// restored says nothing at all.
    func testTheIntroductionIsRepeatedLessAndLessOften() throws {
        for isRestored in [true, false] {
            let phone = try BackupPhone(dir.url.appendingPathComponent("phone \(isRestored)"))
            if isRestored { try phone.restore(try phone.backup()) }
            let clock = Clock()
            let pair = LinkedPair(try dir.open("watch \(isRestored)", .watch), phone.store, monotonicMs: { clock.nowMs })
            func introductions() -> Int { pair.toWatch.take().filter { payload -> Bool in isIntroduction(payload) }.count }
            pair.phone.activated()
            XCTAssertEqual(introductions(), isRestored ? 1 : 0)
            var sentAt: [Int64] = []
            while clock.nowMs < 3_600_000 {
                clock.advance(10_000)
                pair.phone.flush()
                for _ in 0..<introductions() { sentAt.append(clock.nowMs / 1_000) }
            }
            XCTAssertEqual(sentAt, isRestored ? [30, 90, 210, 450, 930, 1_890] : [])
            while clock.nowMs < 86_400_000 {
                clock.advance(600_000)
                pair.phone.flush()
                for _ in 0..<introductions() { sentAt.append(clock.nowMs / 1_000) }
            }
            XCTAssertLessThanOrEqual(sentAt.count, 11)
            pair.phone.reconnected()
            XCTAssertEqual(introductions(), isRestored ? 1 : 0, "a new connection starts again")
        }
    }

    /// The phone's app in front: its retry driver, with the events the engine gives it.
    private final class PhoneInFront {
        private final class Events: @unchecked Sendable {
            private let lock = NSLock()
            private var list: [LinkEvent] = []

            func add(_ event: LinkEvent) {
                lock.lock()
                list.append(event)
                lock.unlock()
            }

            func take() -> [LinkEvent] {
                lock.lock()
                defer { lock.unlock() }
                let taken = list
                list = []
                return taken
            }
        }

        let clock: Clock
        let pair: LinkedPair
        let driver: RetryDriver
        private let events: Events

        init(_ watch: AppDatabase, _ phone: AppDatabase) {
            let clock = Clock()
            let events = Events()
            self.clock = clock
            self.events = events
            let pair = LinkedPair(
                watch, phone, monotonicMs: { clock.nowMs }, onPhoneEvent: { event in events.add(event) })
            self.pair = pair
            driver = RetryDriver(
                flush: { pair.phone.flush() }, hasPending: { pair.phone.hasPendingWork() },
                msUntilIntroduction: { pair.phone.msUntilIntroduction() })
            driver.setActive(true, nowMs: clock.nowMs)
        }

        /// As the app does: each event goes to the driver after the engine is done.
        func hear() {
            for event in events.take() { driver.note(event, nowMs: clock.nowMs) }
        }

        /// Sleeps until the driver is due. Nil when it is not before `endMs`; otherwise the second.
        func wake(before endMs: Int64) -> Int64? {
            guard let dueMs = driver.dueAtMs, dueMs < endMs else { return nil }
            clock.advance(max(0, dueMs - clock.nowMs))
            driver.fire(nowMs: clock.nowMs)
            hear()
            return clock.nowMs / 1_000
        }
    }

    /// Build 14, fix round 1. The watch was updated first: its change waits for a phone that takes changes, so it
    /// offers nothing. Then the phone was updated and restored, and three introductions are lost. Both stay connected,
    /// with no other set, finish or reconnection.
    func testALostIntroductionGoesAgainWithNothingElseToSend() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        for exercise in [PlanSample.press, PlanSample.squat] { try phone.store.saveExercise(exercise) }
        try phone.store.saveWorkout(
            WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)]))
        try deliverPlan(phone.store, watch)
        try watch.recordPhoneSupport(
            PhoneSupport(senderInstallationID: phone.store.identity.installationID, kinds: ["sessionFigures"]), nowMs: 12)
        let started = try startNext(watch)
        try syncOperations(watch, phone.store)
        let shown = started.exercises[0].performedExerciseID
        _ = try watch.changeWorkout(
            token: UUID(), workoutID: started.workoutID, .skip(exerciseID: shown), shownExerciseID: shown, nowMs: 2_000)
        let waiting = "SELECT COUNT(*) FROM operation_outbox WHERE status = 'pending'"
        XCTAssertEqual(try watch.pendingOperations().count, 0, "nothing this phone takes")
        XCTAssertEqual(try watch.rawCount(waiting), 1)
        try phone.restore(try phone.backup())

        let front = PhoneInFront(watch, phone.store)
        let pair = front.pair
        pair.activate()
        front.hear()
        func lose() -> Int { pair.toWatch.lose { payload -> Bool in isIntroduction(payload) } }
        XCTAssertEqual(lose(), 1)
        pair.settle()
        front.hear()
        var sentAt: [Int64] = []
        for _ in 0..<40 where sentAt.count < 3 {
            guard let second = front.wake(before: 600_000) else { break }
            guard pair.toWatch.queuedPayloads.contains(where: { payload -> Bool in isIntroduction(payload) }) else { continue }
            sentAt.append(second)
            if sentAt.count < 3 {
                XCTAssertEqual(lose(), 1)
                pair.settle()
                front.hear()
                XCTAssertEqual(try watch.rawCount(waiting), 1)
            }
        }
        XCTAssertEqual(sentAt, [30, 90, 210], "the waits of F3-05")
        pair.settle()
        XCTAssertEqual(try watch.rawCount(waiting), 0)
        XCTAssertEqual(
            try phone.store.summary(workoutID: started.workoutID), try watch.summary(workoutID: started.workoutID))
        XCTAssertTrue(try phone.store.summary(workoutID: started.workoutID).exercises.contains { item -> Bool in
            item.change.isSkipped
        })
    }

    /// Only a restored phone wakes for this, only in front, and no more often than before.
    func testThePhoneWakesForItsIntroductionsWithinTheBound() throws {
        for isRestored in [true, false] {
            let phone = try BackupPhone(dir.url.appendingPathComponent("phone \(isRestored)"))
            if isRestored { try phone.restore(try phone.backup()) }
            let front = PhoneInFront(try dir.open("watch \(isRestored)", .watch), phone.store)
            XCTAssertNil(front.driver.dueAtMs, "nothing was sent yet")
            front.pair.phone.activated()
            front.hear()
            XCTAssertEqual(front.driver.dueAtMs, isRestored ? 30_000 : nil)
            _ = front.pair.toWatch.take()
            var wakes: [Int64] = []
            var sent = 0
            for _ in 0..<40 {
                guard let second = front.wake(before: 3_600_000) else { break }
                wakes.append(second)
                sent += front.pair.toWatch.take().count
            }
            XCTAssertEqual(wakes, isRestored ? [30, 90, 210, 450, 930, 1_890] : [])
            XCTAssertEqual(sent, wakes.count, "one introduction each time and nothing else")
            front.driver.setActive(false, nowMs: front.clock.nowMs)
            XCTAssertNil(front.driver.dueAtMs, "not in the background")

            // The store cannot be read when the next one is due: it stays due, after the next wait.
            try phone.store.closeForGood()
            front.clock.advance(3_600_000)
            front.pair.phone.flush()
            XCTAssertEqual(front.pair.phone.msUntilIntroduction() != nil, isRestored)
        }
    }

    private func state(_ plan: PlanSnapshot, name length: Int, isRestored: Bool?) -> PhonePlanState {
        let session = PlannedSessionRow(id: plan.phoneEpoch, programmeVersion: 1, name: String(repeating: "a", count: length))
        let workout = SnapshotWorkout(workoutID: plan.phoneEpoch, plan: PlanRows(session: session, exercises: []))
        let long = PlanSnapshot(
            phoneInstallationID: plan.phoneInstallationID, phoneEpoch: plan.phoneEpoch, revision: plan.revision,
            workouts: [workout])
        return PhonePlanState(pairingID: plan.phoneEpoch, plan: long, isRestored: isRestored)
    }

    /// The limit build 12 has, with the mark inside it. Nothing larger is sent or taken in.
    func testTheMarkCountsInsideTheLimitOfThePlanState() throws {
        let plan = PlanSnapshot(phoneInstallationID: UUID(), phoneEpoch: UUID(), revision: 9, workouts: [])
        for isRestored in [nil, true] as [Bool?] {
            let empty = try PlanStateWire.encode(.phone(state(plan, name: 0, isRestored: isRestored)))
            let length = PlanStateWire.maximumBytes - empty.count
            let largest = PlanState.phone(state(plan, name: length, isRestored: isRestored))
            let data = try PlanStateWire.encode(largest)
            XCTAssertEqual(data.count, PlanStateWire.maximumBytes)
            XCTAssertEqual(try PlanStateWire.decode(data), largest)
            XCTAssertThrowsError(try PlanStateWire.encode(.phone(state(plan, name: length + 1, isRestored: isRestored))))
            // The same state with a space more.
            XCTAssertThrowsError(try PlanStateWire.decode(Data("{ ".utf8) + Data(data.dropFirst())))
            if isRestored == nil {
                XCTAssertThrowsError(try PlanStateWire.encode(.phone(state(plan, name: length, isRestored: true))))
            }
        }
    }

    /// A plan that fitted and no longer does, now that the phone says it was restored. It is not sent, as any
    /// plan that is too large. The history comes back all the same, and the next smaller plan goes out.
    func testAPlanThatNoLongerFitsDoesNotStopARestore() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        let current = try waitingSnapshot(phone.store)
        let plan = PlanSnapshot(
            phoneInstallationID: current.phoneInstallationID, phoneEpoch: current.phoneEpoch, revision: current.revision + 1,
            workouts: [])
        let empty = try PlanStateWire.encode(.phone(state(plan, name: 0, isRestored: nil)))
        let largest = state(plan, name: PlanStateWire.maximumBytes - empty.count, isRestored: nil).plan
        try phone.store.rawWrite(
            "UPDATE plan_outgoing SET revision = ?, body = ?", [largest.revision, try JSONEncoder().encode(largest)])
        XCTAssertEqual(try phone.store.planState()?.count, PlanStateWire.maximumBytes)
        try phone.restore(try phone.backup())
        XCTAssertEqual(
            try phone.store.summary(workoutID: history.finishedID), try watch.summary(workoutID: history.finishedID))
        XCTAssertThrowsError(try phone.store.planState())
        try phone.store.saveWorkout(WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.press)]), nowMs: 9_000)
        XCTAssertNotNil(try phone.store.planState())
    }

    /// The new item beside another one is refused whole.
    func testAMessageWithTwoItemsIsRefused() throws {
        let holdings = PhoneHoldings(
            phoneInstallationID: UUID(), phoneEpoch: UUID(), replacedEpochs: [UUID()], hasPlan: false, kinds: [], held: [])
        let first = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: try LinkWire.encode(.phoneHoldings(holdings))) as? [String: Any])
        let watch = try dir.open("watch", .watch)
        for other in [LinkMessage.phoneSupport(PhoneSupport(senderInstallationID: UUID())), .ping(try watch.createPing(nowMs: 1))] {
            var both = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: try LinkWire.encode(other)) as? [String: Any])
            both["phoneHoldings"] = first["phoneHoldings"]
            let data = try JSONSerialization.data(withJSONObject: both)
            XCTAssertThrowsError(try LinkWire.decode(data))
        }
    }
}
