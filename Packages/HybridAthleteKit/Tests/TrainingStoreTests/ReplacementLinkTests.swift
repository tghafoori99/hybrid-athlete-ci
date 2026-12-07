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

    init(_ watch: AppDatabase, _ phone: AppDatabase) {
        self.watch = LinkEngine(store: watch, transport: toPhone, nowMs: { 500 })
        self.phone = LinkEngine(store: phone, transport: toWatch, nowMs: { 400 })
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

    /// The largest plan a phone can send still goes out after a restore.
    func testTheMarkDoesNotMakeTheLargestPlanTooLarge() throws {
        func state(_ length: Int, revision: Int64, isRestored: Bool?) -> PlanState {
            let session = PlannedSessionRow(id: UUID(), programmeVersion: 1, name: String(repeating: "a", count: length))
            let workout = SnapshotWorkout(workoutID: UUID(), plan: PlanRows(session: session, exercises: []))
            let plan = PlanSnapshot(phoneInstallationID: UUID(), phoneEpoch: UUID(), revision: revision, workouts: [workout])
            return .phone(PhonePlanState(pairingID: UUID(), plan: plan, isRestored: isRestored))
        }
        let empty = try PlanStateWire.encode(state(0, revision: 9, isRestored: nil))
        let length = PlanStateWire.maximumBytes - empty.count
        XCTAssertEqual(try PlanStateWire.encode(state(length, revision: 9, isRestored: nil)).count, PlanStateWire.maximumBytes)
        XCTAssertThrowsError(try PlanStateWire.encode(state(length + 1, revision: 9, isRestored: nil)))
        let restored = state(length, revision: 10, isRestored: true)
        XCTAssertEqual(try PlanStateWire.decode(try PlanStateWire.encode(restored)), restored)
    }

    /// The new item beside another one is refused whole.
    func testAMessageWithTwoItemsIsRefused() throws {
        let holdings = PhoneHoldings(
            phoneInstallationID: UUID(), phoneEpoch: UUID(), replacedEpochs: [UUID()], hasPlan: false, held: [])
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
