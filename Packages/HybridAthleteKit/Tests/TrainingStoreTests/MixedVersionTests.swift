import Foundation
import XCTest
@testable import TrainingStore
import TrainingSync

/// Build 5's link decoder, as commit 2e6fd1e shipped it (`LinkWire.decode` in Operations.swift),
/// with build 5's own closed enums: the five F2 kinds and the F2 receipt reasons. It reads what
/// this build sends the way a device still on build 5 reads it: the whole envelope first (an
/// unknown kind or reason makes it "malformed"), then the version. Build 5's link engine calls
/// its store only after this decode succeeded; a failure is reported as an event, writes nothing
/// and sends no receipt. Pings and probe receipts use today's types, unchanged since F1.
enum BuildFive {
    enum Kind: String, Codable { case startWorkout, confirmSet, correctSet, voidSet, finishWorkout }
    enum Disposition: String, Codable { case applied, deferred, refused }
    enum Reason: String, Codable {
        case committed
        case missingWorkout, missingAttempt, missingPriorRevision
        case voidedSet, staleOrCompeting, idReusedWithDifferentContent, sequenceReused, wrongWriter, invalid
        case parentRefused
    }

    struct Operation: Codable, Equatable {
        let operationID: UUID
        let senderInstallationID: UUID
        let senderEpoch: UUID
        let sequence: Int64
        let writerGeneration: Int64
        let workoutID: UUID
        let kind: Kind
        let body: Data
    }

    struct Receipt: Codable, Equatable {
        let operation: Operation
        let disposition: Disposition
        let reason: Reason
        let receiverInstallationID: UUID
        let receiverEpoch: UUID
    }

    private struct Envelope: Codable {
        let version: Int
        let ping: ProbePing?
        let receipt: ProbeReceipt?
        let operation: Operation?
        let operationReceipt: Receipt?
    }

    enum Read: Equatable {
        /// Build 5 throws this and its link engine stops there.
        case declined(String)
        case operation(Operation)
        case operationReceipt(Receipt)
        case probe
    }

    static func read(_ data: Data) -> Read {
        guard data.count <= 32_768 else { return .declined("message is larger than 32768 bytes") }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            return .declined("message is malformed")
        }
        guard envelope.version == 1 else { return .declined("message version \(envelope.version) is not supported") }
        switch (envelope.ping, envelope.receipt, envelope.operation, envelope.operationReceipt) {
        case (_?, nil, nil, nil), (nil, _?, nil, nil):
            return .probe
        case (nil, nil, let operation?, nil):
            return .operation(operation)
        case (nil, nil, nil, let receipt?):
            return .operationReceipt(receipt)
        default:
            return .declined("message must carry exactly one item")
        }
    }

    /// An operation as build 5's watch writes it: a version 1 envelope, keys sorted.
    static func write(_ operation: WorkoutOperation) throws -> Data {
        let kind = try XCTUnwrap(Kind(rawValue: operation.kind.rawValue), "build 5 has no \(operation.kind)")
        let envelope = Envelope(
            version: 1, ping: nil, receipt: nil, operation: Operation(operation, kind: kind), operationReceipt: nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }
}

extension BuildFive.Operation {
    init(_ operation: WorkoutOperation, kind: BuildFive.Kind) {
        self.init(
            operationID: operation.operationID, senderInstallationID: operation.senderInstallationID,
            senderEpoch: operation.senderEpoch, sequence: operation.sequence,
            writerGeneration: operation.writerGeneration, workoutID: operation.workoutID, kind: kind,
            body: operation.body)
    }
}

/// Build 10's link decoder, as commit 287a1c4 has it (`LinkWire.decodeVersioned`): versions 1 and
/// 2, the six kinds and the receipt reasons it knows, and four items in an envelope. As with build
/// 5, its link engine calls its store only after this decode succeeded.
enum BuildTen {
    enum Kind: String, Codable { case startWorkout, confirmSet, correctSet, voidSet, finishWorkout, addSet }
    enum Reason: String, Codable {
        case committed
        case missingWorkout, missingAttempt, missingPriorRevision, missingSlot
        case voidedSet, staleOrCompeting, idReusedWithDifferentContent, sequenceReused, wrongWriter, invalid
        case parentRefused
    }

    struct Operation: Codable, Equatable {
        let operationID: UUID
        let senderInstallationID: UUID
        let senderEpoch: UUID
        let sequence: Int64
        let writerGeneration: Int64
        let workoutID: UUID
        let kind: Kind
        let body: Data
    }

    struct Receipt: Codable, Equatable {
        let operation: Operation
        let disposition: BuildFive.Disposition
        let reason: Reason
        let receiverInstallationID: UUID
        let receiverEpoch: UUID
    }

    private struct Envelope: Codable {
        let version: Int
        let ping: ProbePing?
        let receipt: ProbeReceipt?
        let operation: Operation?
        let operationReceipt: Receipt?
    }

    enum Read: Equatable {
        case declined(String)
        case operation(Operation)
        case operationReceipt(Receipt)
        case probe
    }

    static func read(_ data: Data) -> Read {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            return .declined("message is malformed")
        }
        guard (1...2).contains(envelope.version) else {
            return .declined("message version \(envelope.version) is not supported")
        }
        switch (envelope.ping, envelope.receipt, envelope.operation, envelope.operationReceipt) {
        case (_?, nil, nil, nil), (nil, _?, nil, nil):
            return .probe
        case (nil, nil, let operation?, nil):
            return .operation(operation)
        case (nil, nil, nil, let receipt?):
            return .operationReceipt(receipt)
        default:
            return .declined("message must carry exactly one item")
        }
    }

    /// An operation as build 10's watch writes it: a version 2 envelope, keys sorted.
    static func write(_ operation: WorkoutOperation) throws -> Data {
        let kind = try XCTUnwrap(Kind(rawValue: operation.kind.rawValue), "build 10 has no \(operation.kind)")
        let written = Operation(
            operationID: operation.operationID, senderInstallationID: operation.senderInstallationID,
            senderEpoch: operation.senderEpoch, sequence: operation.sequence,
            writerGeneration: operation.writerGeneration, workoutID: operation.workoutID, kind: kind,
            body: operation.body)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(
            Envelope(version: 2, ping: nil, receipt: nil, operation: written, operationReceipt: nil))
    }
}

/// F3-01a with one device on build 5 and the other on this build, in both upgrade orders. Linux
/// and macOS; no device.
final class MixedVersionTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-mixed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: dir.appendingPathComponent("\(name).sqlite").path, role: role, nowMs: 1)
    }

    /// Hands each immediate message straight to the peer engine and keeps what was sent and what
    /// came back.
    private final class DirectTransport: LinkTransport, @unchecked Sendable {
        weak var peer: LinkEngine?
        private(set) var sent: [Data] = []
        private(set) var answers: [Data] = []
        var isActivated: Bool { true }
        var isReachable: Bool { true }
        var queuedPayloads: [Data] { [] }

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
            sent.append(payload)
            guard let peer else { return failure(StoreError.invalid("no peer")) }
            guard let reply else { return peer.receive(payload) }
            let answer = peer.receiveExpectingReply(payload)
            if let answer { answers.append(answer) }
            reply(answer)
        }

        func enqueue(_ payload: Data) {
            XCTFail("nothing is queued while the peer is in reach")
        }
    }

    /// The same bytes with the envelope's version set to 1, as if build 5 had sent them.
    private func asVersionOne(_ wire: Data) -> Data {
        let text = String(decoding: wire, as: UTF8.self)
        XCTAssertTrue(text.hasSuffix(#""version":2}"#))
        return Data(text.replacingOccurrences(of: #""version":2}"#, with: #""version":1}"#).utf8)
    }

    // The watch is updated first; the phone is still on build 5.
    func testAnUpdatedWatchsOperationsWaitUntilTheBuildFivePhoneIsUpdated() throws {
        let watch = try open("watch", .watch)
        let seeded = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: 500)
        let bench = started.exercises[0]
        let added = try watch.addSet(token: UUID(), performedExerciseID: bench.performedExerciseID, kind: .working, nowMs: 600)
        _ = try watch.confirmSet(token: UUID(), occurrenceID: added.occurrenceID, values: lift(6), nowMs: 700)
        let firstWorking = try XCTUnwrap(bench.slots.first { slot -> Bool in slot.kind == .working })
        _ = try watch.confirmSet(token: UUID(), occurrenceID: firstWorking.occurrenceID, values: lift(10), nowMs: 800)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 900)
        let pending = try watch.pendingOperations()
        XCTAssertEqual(pending.map(\.operation.kind), [.startWorkout, .addSet, .confirmSet, .confirmSet, .finishWorkout])

        // Build 5 declines every one, the addSet as malformed (a kind it does not know) and the
        // rest on the version: its link engine then calls no store and sends no receipt, so each
        // stays pending on the watch.
        for entry in pending {
            let expected = entry.operation.kind == .addSet ? "message is malformed" : "message version 2 is not supported"
            XCTAssertEqual(BuildFive.read(entry.wire), .declined(expected), "\(entry.operation.kind)")
        }
        // Why every one: as version 1, build 5 would read the start in part (it has no warm-up
        // suggestion) and the set on the added slot in full, and refuse that set for ever (build
        // 5 refuses a set on a slot it does not hold as invalid).
        XCTAssertTrue(String(decoding: pending[0].operation.body, as: UTF8.self).contains("warmupSuggestedWeightGrams"))
        guard case .operation(let start) = BuildFive.read(asVersionOne(pending[0].wire)) else {
            return XCTFail("build 5 would read a version 1 start")
        }
        XCTAssertEqual(start.kind, .startWorkout)
        XCTAssertEqual(BuildFive.read(asVersionOne(pending[1].wire)), .declined("message is malformed"))
        guard case .operation(let extraSet) = BuildFive.read(asVersionOne(pending[2].wire)) else {
            return XCTFail("build 5 would read a version 1 set")
        }
        XCTAssertEqual(extraSet.kind, .confirmSet)
        // Version 1 never carries an addSet, in this build either.
        XCTAssertThrowsError(try LinkWire.decode(asVersionOne(pending[1].wire))) {
            XCTAssertEqual($0 as? StoreError, .invalid("message version 1 cannot carry this item"))
        }
        XCTAssertEqual(try watch.pendingOperations(), pending, "nothing changed on the watch")

        // The phone is updated: everything that waited arrives once, in version 2, and settles.
        let phone = try open("phone", .phone)
        for entry in pending {
            let (message, version) = try LinkWire.decodeVersioned(entry.wire)
            XCTAssertEqual(version, 2)
            guard case .operation(let operation) = message else { return XCTFail("not an operation") }
            let receipt = try phone.ingest(operation, nowMs: 1_000)
            let reply = try LinkWire.encodeReceipt(receipt, answering: version)
            XCTAssertEqual(try LinkWire.decodeVersioned(reply).version, 2)
            guard case .operationReceipt(let read) = try LinkWire.decode(reply) else { return XCTFail("not a receipt") }
            XCTAssertTrue(try watch.acknowledge(read, nowMs: 1_100))
        }
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
        XCTAssertEqual(try phone.summary(workoutID: started.workoutID), try watch.summary(workoutID: started.workoutID))
    }

    // Fix round 2, item 7. An operation build 5 wrote, still pending on the updated watch: flush
    // sends its stored version 1 bytes, which build 5 reads, and the receipt (version 1) settles it.
    func testAVersionOneOperationStoredOnTheWatchIsSentAsItsOwnBytesAndItsReceiptMatched() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        let start = try XCTUnwrap(try watch.pendingOperations().first)
        // The row as build 5 left it: the same operation in a version 1 envelope.
        try watch.rawWrite(
            "UPDATE operation_outbox SET wire = ? WHERE operation_id = ?",
            [asVersionOne(start.wire), start.operation.operationID.uuidString])
        let stored = try XCTUnwrap(try watch.pendingOperations().first)
        XCTAssertEqual(stored.operation, start.operation)
        XCTAssertEqual(try LinkWire.decodeVersioned(stored.wire).version, 1)

        let watchLink = DirectTransport()
        let phoneLink = DirectTransport()
        let watchEngine = LinkEngine(store: watch, transport: watchLink)
        let phoneEngine = LinkEngine(store: phone, transport: phoneLink)
        watchLink.peer = phoneEngine
        watchEngine.flush()

        // Sent as the bytes stored, which build 5 reads as the operation it wrote.
        XCTAssertEqual(watchLink.sent, [stored.wire])
        let kind = try XCTUnwrap(BuildFive.Kind(rawValue: start.operation.kind.rawValue))
        XCTAssertEqual(BuildFive.read(stored.wire), .operation(BuildFive.Operation(start.operation, kind: kind)))
        // Answered in version 1, which build 5 reads as that operation's receipt, and matched here.
        XCTAssertEqual(watchLink.answers.count, 1)
        let answer = try XCTUnwrap(watchLink.answers.first)
        XCTAssertEqual(try LinkWire.decodeVersioned(answer).version, 1)
        guard case .operationReceipt(let read) = BuildFive.read(answer) else {
            return XCTFail("build 5 cannot read the receipt")
        }
        XCTAssertEqual(read.operation, BuildFive.Operation(start.operation, kind: kind))
        XCTAssertEqual(read.reason, .committed)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try watch.outbox(.acknowledged).map(\.operation), [start.operation])
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
    }

    // The phone is updated first; the watch is still on build 5.
    func testABuildFiveWatchsOperationsAreAppliedAndAnsweredInVersionOne() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        // An F2 workout on the version 1 plan, its operations in build 5's bytes.
        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        _ = try watch.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(7))
        let operations = try workout.pending()
        let wires = try operations.map { operation -> Data in try BuildFive.write(operation) }

        // Newest first, then again in order: deferrals and commits, each answered in version 1,
        // which build 5 reads as the receipt for the operation it sent.
        var reasons: [ReceiptReason] = []
        for index in [2, 1, 0, 1, 2] {
            let (message, version) = try LinkWire.decodeVersioned(wires[index])
            XCTAssertEqual(version, 1)
            XCTAssertEqual(message, .operation(operations[index]))
            let receipt = try phone.ingest(operations[index], nowMs: 10)
            reasons.append(receipt.reason)
            let reply = try LinkWire.encodeReceipt(receipt, answering: version)
            guard case .operationReceipt(let read) = BuildFive.read(reply) else {
                return XCTFail("build 5 cannot read the receipt for \(operations[index].kind)")
            }
            let kind = try XCTUnwrap(BuildFive.Kind(rawValue: operations[index].kind.rawValue))
            XCTAssertEqual(read.operation, BuildFive.Operation(operations[index], kind: kind))
            XCTAssertEqual(read.reason.rawValue, receipt.reason.rawValue)
            XCTAssertEqual(read.disposition.rawValue, receipt.disposition.rawValue)
            // This build's watch reads it too.
            XCTAssertEqual(try LinkWire.decode(reply), .operationReceipt(receipt))
        }
        XCTAssertEqual(reasons, [.missingWorkout, .missingWorkout, .committed, .committed, .committed])
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
        XCTAssertEqual(try phone.syncStatus().deferredCount, 0)

        // A set build 5 sent for a slot the phone does not hold, while an earlier operation is
        // missing: the phone waits (missingSlot), a reason build 5 cannot read. That receipt goes
        // as version 2; build 5 declines it (as malformed: it fails on the reason before it
        // reaches the version), records nothing and offers the set again later.
        let strayBody = ConfirmSetBody(
            attemptID: UUID(), occurrenceID: UUID(), priorAttemptID: nil, values: lift(9), confirmedAtMs: 2_000)
        let stray = forge(operations[1], operationID: UUID(), sequence: 9, body: try encoded(strayBody))
        let (message, version) = try LinkWire.decodeVersioned(try BuildFive.write(stray))
        XCTAssertEqual(version, 1)
        XCTAssertEqual(message, .operation(stray))
        let receipt = try phone.ingest(stray, nowMs: 20)
        XCTAssertEqual(receipt.reason, .missingSlot)
        let reply = try LinkWire.encodeReceipt(receipt, answering: version)
        XCTAssertEqual(try LinkWire.decodeVersioned(reply).version, 2)
        XCTAssertEqual(BuildFive.read(reply), .declined("message is malformed"))
    }

    // MARK: F3-07b, build 10 (B6)

    /// The way to a phone still on build 10, with the system's ordered queue. That phone commits and
    /// answers an operation it can read, and does nothing with anything else. Once `updated` is set
    /// it runs this build.
    private final class BuildTenPhone: LinkTransport, @unchecked Sendable {
        let store: AppDatabase
        weak var watch: LinkEngine?
        var updated: LinkEngine?
        var isReachable = false
        private(set) var queuedPayloads: [Data] = []
        private(set) var declined: [Data] = []
        var isActivated: Bool { true }

        init(_ store: AppDatabase) {
            self.store = store
        }

        private func take(_ payload: Data) -> Data? {
            if let updated { return updated.receiveExpectingReply(payload) }
            guard case .operation = BuildTen.read(payload),
                  case .operation(let operation)? = try? LinkWire.decode(payload),
                  let receipt = try? store.ingest(operation, nowMs: 1_000)
            else {
                declined.append(payload)
                return nil
            }
            return try? LinkWire.encodeReceipt(receipt, answering: 2)
        }

        func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
            let answer = take(payload)
            reply?(answer)
        }

        func enqueue(_ payload: Data) {
            queuedPayloads.append(payload)
        }

        /// The queue's first transfer arrives, and its receipt comes back.
        func deliverNext() {
            guard !queuedPayloads.isEmpty else { return }
            if let answer = take(queuedPayloads.removeFirst()) { watch?.receive(answer) }
        }
    }

    // The watch is updated first; the phone is still on build 10 (fix round 1, 3). Through the
    // engine's own flush and an ordered queue: no figures stand before a later set or finish.
    func testABuildTenPhoneTakesEverySetAndFinishAndTheFiguresFollowItsUpdate() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let toPhone = BuildTenPhone(phone)
        let watchEngine = LinkEngine(store: watch, transport: toPhone)
        toPhone.watch = watchEngine
        let planned = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA).plannedSessionID
        let figures = SessionFigures(durationSeconds: 60, averageHeartRate: 120, activeKilocalories: 30)
        var measured: [UUID] = []
        for index in 1...3 {
            let base = Int64(index) * 10_000
            let workout = try watch.startWorkout(token: UUID(), plannedSessionID: planned, nowMs: base)
            _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: base + 1_000)
            XCTAssertTrue(try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: base + 2_000))
            measured.append(workout.workoutID)
            watchEngine.flush()
        }
        let last = try watch.startWorkout(token: UUID(), plannedSessionID: planned, nowMs: 50_000)
        let slot = last.exercises[0].slots[0].occurrenceID
        _ = try watch.confirmSet(token: UUID(), occurrenceID: slot, values: lift(8), nowMs: 51_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: last.workoutID, nowMs: 52_000)
        watchEngine.flush()

        // Nine operations, nine transfers: the set and the finish are the last two, and answered.
        XCTAssertEqual(toPhone.queuedPayloads.count, 9)
        for _ in 0..<9 { toPhone.deliverNext() }
        let settled = try watch.outbox(.acknowledged).map(\.operation.kind)
        XCTAssertEqual(settled.suffix(2), [.confirmSet, .finishWorkout])
        XCTAssertEqual(settled.count, 9)
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertEqual(try phone.summary(workoutID: last.workoutID), try watch.summary(workoutID: last.workoutID))
        XCTAssertEqual(try phone.syncStatus().missingCount, 0, "withheld figures leave no gap")
        XCTAssertFalse(watchEngine.hasPendingWork(), "the retry timer rests")
        toPhone.isReachable = true
        watchEngine.flush()
        XCTAssertTrue(toPhone.declined.isEmpty, "build 10 was never offered a figure")
        XCTAssertNil(try phone.sessionFigures(workoutID: measured[0]))

        // The phone is updated and opens: it says what it takes, and the figures arrive, once.
        let toWatch = DirectTransport()
        let phoneEngine = LinkEngine(store: phone, transport: toWatch)
        toWatch.peer = watchEngine
        toPhone.updated = phoneEngine
        phoneEngine.flush()
        for workoutID in measured { XCTAssertEqual(try phone.sessionFigures(workoutID: workoutID), figures) }
        XCTAssertTrue(try watch.pendingOperations().isEmpty)
        XCTAssertTrue(try watch.blockedOperations().isEmpty)
        XCTAssertEqual(try watch.outbox(.acknowledged).count, 12)
        XCTAssertEqual(try phone.syncStatus().missingCount, 0)

        // Why they waited: build 10 cannot read them. The Health access report it declines too, and
        // nothing waits for an answer to that.
        let sent = try XCTUnwrap(try watch.outbox(.acknowledged).last)
        XCTAssertEqual(sent.operation.kind, .sessionFigures)
        XCTAssertEqual(BuildTen.read(sent.wire), .declined("message is malformed"))
        let report = HealthAccessReport(
            senderInstallationID: watch.identity.installationID, access: .allowed, reportedAtMs: 10)
        XCTAssertEqual(
            BuildTen.read(try LinkWire.encode(.healthAccess(report))), .declined("message must carry exactly one item"))
    }

    // The phone is updated first; the watch is still on build 10.
    func testABuildTenWatchDeclinesAStartRequestAndKeepsSyncingWithThisPhone() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let request = StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)
        XCTAssertEqual(
            BuildTen.read(try LinkWire.encode(.startRequest(request))), .declined("message must carry exactly one item"))
        let support = PhoneSupport(senderInstallationID: phone.identity.installationID)
        XCTAssertEqual(
            BuildTen.read(try LinkWire.encode(.phoneSupport(support))), .declined("message must carry exactly one item"))

        let workout = try WatchWorkout.start(watch)
        let logged = try workout.confirm(0, reps: 8)
        _ = try watch.correctSet(token: UUID(), attemptID: logged.attemptID, expectedRevision: 1, values: lift(7))
        _ = try watch.addSet(
            token: UUID(), performedExerciseID: workout.started.exercises[0].performedExerciseID, kind: .working, nowMs: 2_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 3_000)
        for entry in try watch.pendingOperations() {
            let wire = try BuildTen.write(entry.operation)
            XCTAssertEqual(entry.wire, wire, "this build writes \(entry.operation.kind) as build 10 does")
            let (message, version) = try LinkWire.decodeVersioned(wire)
            XCTAssertEqual(message, .operation(entry.operation))
            let receipt = try phone.ingest(entry.operation, nowMs: 10)
            XCTAssertEqual(receipt.reason, .committed)
            guard case .operationReceipt(let read) = BuildTen.read(try LinkWire.encodeReceipt(receipt, answering: version)) else {
                return XCTFail("build 10 cannot read the receipt for \(entry.operation.kind)")
            }
            XCTAssertEqual(read.reason, .committed)
            XCTAssertEqual(read.operation.operationID, entry.operation.operationID)
        }
        XCTAssertEqual(try phone.summary(workoutID: workout.workoutID), try watch.summary(workoutID: workout.workoutID))
        XCTAssertNil(try phone.phoneStoreRead().workouts.first?.figures, "build 10 sends none")
    }
}
