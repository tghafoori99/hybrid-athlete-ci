import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// A flag a test can flip from outside a database closure.
private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(on: Bool) { value = on }
    var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ on: Bool) {
        lock.lock()
        value = on
        lock.unlock()
    }
}

/// Host tests for the native store. They run on Linux and macOS; they do not exercise
/// WatchConnectivity or a physical device.
final class AppDatabaseTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-kit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func path(_ name: String) -> String {
        dir.appendingPathComponent("\(name).sqlite").path
    }

    private func open(_ name: String, _ role: DeviceRole, nowMs: Int64 = 1_000) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: nowMs)
    }

    private func altered(_ ping: ProbePing, sentAtMs: Int64) -> ProbePing {
        ProbePing(
            pingID: ping.pingID, senderInstallationID: ping.senderInstallationID,
            senderEpoch: ping.senderEpoch, senderSequence: ping.senderSequence, sentAtMs: sentAtMs)
    }

    // MARK: Identity and durability

    func testIdentityIsCreatedOnceAndSurvivesReopen() throws {
        let first: InstallationIdentity
        do {
            let db = try open("watch", .watch, nowMs: 1_000)
            first = db.identity
        }
        XCTAssertEqual(first.role, .watch)
        XCTAssertEqual(first.createdAtMs, 1_000)
        XCTAssertNotEqual(first.installationID, first.databaseEpoch)

        let reopened = try open("watch", .watch, nowMs: 9_999)
        XCTAssertEqual(reopened.identity, first)
    }

    func testEachDatabaseGetsItsOwnIdentity() throws {
        let a = try open("a", .watch).identity
        let b = try open("b", .watch).identity
        XCTAssertNotEqual(a.installationID, b.installationID)
        XCTAssertNotEqual(a.databaseEpoch, b.databaseEpoch)
    }

    func testReopenWithTheOtherRoleIsRefused() throws {
        do { _ = try open("watch", .watch) }
        XCTAssertThrowsError(try open("watch", .phone)) { error in
            XCTAssertEqual(error as? StoreError, .roleMismatch(expected: .phone, found: "watch"))
        }
    }

    func testConnectionIsWALWithFullSynchronous() throws {
        let settings = try open("watch", .watch).durabilitySettings()
        XCTAssertEqual(settings.journalMode.lowercased(), "wal")
        XCTAssertEqual(settings.synchronous, 2, "2 is FULL; NORMAL (1) can lose the newest commits on power failure")
        XCTAssertEqual(settings.foreignKeys, 1)
        XCTAssertFalse(settings.sqliteVersion.isEmpty)
        #if canImport(Darwin)
        XCTAssertEqual(settings.fullFsync, 1)
        XCTAssertEqual(settings.checkpointFullFsync, 1)
        #endif
    }

    func testLaunchLogSurvivesReopenAndListsEachBuildOnce() throws {
        do {
            let db = try open("phone", .phone)
            XCTAssertEqual(try db.launchSummary().launchCount, 0)
            try db.recordLaunch(build: "0.1.0 (3)", nowMs: 10)
            try db.recordLaunch(build: "0.1.0 (3)", nowMs: 20)
        }
        let afterUpdate = try open("phone", .phone)
        let summary = try afterUpdate.recordLaunch(build: "0.1.0 (4)", nowMs: 30)
        XCTAssertEqual(summary.launchCount, 3)
        XCTAssertEqual(summary.builds, ["0.1.0 (3)", "0.1.0 (4)"])
        XCTAssertEqual(
            summary.appliedMigrations,
            ["v1-installation-launch-probe", "v2-workout-sets-operations", "v3-sessions-extra-sets-rest",
             "v4-watch-settings-warmup-rest", "v5-watch-health-workout", "v6-session-figures", "v7-plan-library",
             "v8-health-runs", "v9-bjj-sessions", "v10-session-effort", "v11-training-block", "v12-workout-changes", "v13-recovery", "v14-planned-runs", "v15-adapting-plan", "v16-block-review", "v17-typical-effort"])
        XCTAssertEqual(try afterUpdate.launchSummary(), summary)
    }

    // MARK: Ping and receipt

    func testPingIsAcknowledgedOnlyByItsCommittedReceipt() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)

        let ping = try watch.createPing(nowMs: 100)
        XCTAssertEqual(ping.senderSequence, 1)
        XCTAssertEqual(ping.senderInstallationID, watch.identity.installationID)
        XCTAssertEqual(ping.senderEpoch, watch.identity.databaseEpoch)
        XCTAssertEqual(try watch.pendingPings(), [ping])

        let receipt = try phone.receive(ping, nowMs: 150)
        XCTAssertEqual(receipt.ping, ping)
        XCTAssertEqual(receipt.receiverInstallationID, phone.identity.installationID)
        XCTAssertEqual(receipt.receiverEpoch, phone.identity.databaseEpoch)
        XCTAssertEqual(receipt.receiverSequence, 1)
        XCTAssertEqual(receipt.committedAtMs, 150)
        XCTAssertEqual(try watch.pendingPings(), [ping], "delivery alone must not acknowledge")

        XCTAssertTrue(try watch.acknowledge(receipt, nowMs: 400))
        XCTAssertFalse(try watch.acknowledge(receipt, nowMs: 500), "a repeated receipt changes nothing")
        XCTAssertTrue(try watch.pendingPings().isEmpty)

        let sender = try watch.probeSnapshot()
        XCTAssertEqual(sender.sent, 1)
        XCTAssertEqual(sender.acknowledged, 1)
        XCTAssertEqual(sender.received, 0)
        XCTAssertEqual(sender.lastRoundTripMs, 300)
        XCTAssertEqual(sender.peerInstallationID, phone.identity.installationID)
        XCTAssertEqual(sender.peerEpoch, phone.identity.databaseEpoch)
        XCTAssertEqual(try phone.probeSnapshot().received, 1)
    }

    func testCreatingAPingAgainWithTheSameTokenReturnsTheFirst() throws {
        let watch = try open("watch", .watch)
        let token = UUID()
        let first = try watch.createPing(id: token, nowMs: 100)
        let retry = try watch.createPing(id: token, nowMs: 999)
        XCTAssertEqual(first, retry)
        XCTAssertEqual(try watch.pendingPings().count, 1)
        XCTAssertEqual(try watch.createPing(nowMs: 200).senderSequence, 2)
    }

    func testRepeatedDeliveryReturnsTheOriginalReceiptAcrossReopen() throws {
        let watch = try open("watch", .watch)
        let ping = try watch.createPing(nowMs: 100)
        let first: ProbeReceipt
        do {
            let phone = try open("phone", .phone)
            first = try phone.receive(ping, nowMs: 150)
        }
        let phone = try open("phone", .phone)
        let second = try phone.receive(ping, nowMs: 9_000)
        XCTAssertEqual(first, second)
        XCTAssertEqual(try phone.probeSnapshot().received, 1)
    }

    func testPingIDReusedWithDifferentContentIsRefused() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let ping = try watch.createPing(nowMs: 100)
        _ = try phone.receive(ping, nowMs: 150)
        XCTAssertThrowsError(try phone.receive(altered(ping, sentAtMs: 101), nowMs: 160)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("ping ID reused with different content"))
        }
        XCTAssertEqual(try phone.probeSnapshot().received, 1)
    }

    func testSenderSequenceReusedByAnotherPingIsRefused() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let ping = try watch.createPing(nowMs: 100)
        _ = try phone.receive(ping, nowMs: 150)
        let clash = ProbePing(
            pingID: UUID(), senderInstallationID: ping.senderInstallationID,
            senderEpoch: ping.senderEpoch, senderSequence: ping.senderSequence, sentAtMs: 200)
        XCTAssertThrowsError(try phone.receive(clash, nowMs: 210)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("sender sequence reused by a different ping"))
        }
        XCTAssertEqual(try phone.probeSnapshot().received, 1)
    }

    func testInvalidPingsWriteNothing() throws {
        let phone = try open("phone", .phone)
        let own = try phone.createPing(nowMs: 100)
        XCTAssertThrowsError(try phone.receive(own, nowMs: 110), "a device cannot receive its own ping")
        let zero = ProbePing(
            pingID: UUID(), senderInstallationID: UUID(), senderEpoch: UUID(), senderSequence: 0, sentAtMs: 1)
        XCTAssertThrowsError(try phone.receive(zero, nowMs: 120))
        XCTAssertEqual(try phone.probeSnapshot().received, 0)
    }

    func testReceiptThatDoesNotMatchTheDurablePingIsRefused() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let ping = try watch.createPing(nowMs: 100)
        let genuine = try phone.receive(ping, nowMs: 150)

        let forged = ProbeReceipt(
            ping: altered(ping, sentAtMs: 101), receiverInstallationID: genuine.receiverInstallationID,
            receiverEpoch: genuine.receiverEpoch, receiverSequence: genuine.receiverSequence,
            committedAtMs: genuine.committedAtMs)
        XCTAssertThrowsError(try watch.acknowledge(forged, nowMs: 300)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("receipt does not match the durable ping"))
        }

        let stranger = try open("other-watch", .watch)
        let unknown = try phone.receive(try stranger.createPing(nowMs: 1), nowMs: 160)
        XCTAssertThrowsError(try watch.acknowledge(unknown, nowMs: 310)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("receipt is for a ping this database never wrote"))
        }
        XCTAssertEqual(try watch.pendingPings(), [ping])
    }

    func testReceiptForAnEarlierDatabaseIsRefusedByItsReplacement() throws {
        // After a wipe or restore the sender has a new epoch. A receipt issued for the old
        // database must not acknowledge a ping in the new one, even with the same ID and time.
        let phone = try open("phone", .phone)
        let token = UUID()
        let oldReceipt: ProbeReceipt
        do {
            let old = try open("watch-old", .watch)
            oldReceipt = try phone.receive(try old.createPing(id: token, nowMs: 100), nowMs: 150)
        }
        let replacement = try open("watch-new", .watch)
        _ = try replacement.createPing(id: token, nowMs: 100)
        XCTAssertThrowsError(try replacement.acknowledge(oldReceipt, nowMs: 200)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("receipt does not match the durable ping"))
        }
        XCTAssertEqual(try replacement.pendingPings().count, 1)
    }

    func testSecondReceiptFromADifferentReceiverIsRefused() throws {
        let watch = try open("watch", .watch)
        let phoneA = try open("phone-a", .phone)
        let phoneB = try open("phone-b", .phone)
        let ping = try watch.createPing(nowMs: 100)
        XCTAssertTrue(try watch.acknowledge(try phoneA.receive(ping, nowMs: 150), nowMs: 200))
        let second = try phoneB.receive(ping, nowMs: 160)
        XCTAssertThrowsError(try watch.acknowledge(second, nowMs: 210)) { error in
            XCTAssertEqual(error as? StoreError, .conflict("a different receipt is already recorded for this ping"))
        }
        XCTAssertEqual(try watch.probeSnapshot().peerInstallationID, phoneA.identity.installationID)
    }

    func testPendingPingsSurviveReopenInSequenceOrder() throws {
        do {
            let watch = try open("watch", .watch)
            for i in 1...5 { _ = try watch.createPing(nowMs: Int64(i)) }
        }
        let reopened = try open("watch", .watch)
        XCTAssertEqual(try reopened.pendingPings().map(\.senderSequence), [1, 2, 3, 4, 5])
    }

    func testOfflineBacklogDeliveredInReverseWithRepeatsConverges() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        for i in 1...20 { _ = try watch.createPing(nowMs: Int64(i)) }
        let backlog = try watch.pendingPings()
        XCTAssertEqual(backlog.count, 20)

        for ping in backlog.reversed() {
            _ = try phone.receive(ping, nowMs: 500)        // this receipt is lost
            let receipt = try phone.receive(ping, nowMs: 600)
            try watch.acknowledge(receipt, nowMs: 700)
            try watch.acknowledge(receipt, nowMs: 800)     // and this one arrives twice
        }
        XCTAssertTrue(try watch.pendingPings().isEmpty)
        XCTAssertEqual(try watch.probeSnapshot().acknowledged, 20)
        XCTAssertEqual(try phone.probeSnapshot().received, 20)
    }

    // MARK: Failure before and at COMMIT

    func testFailureInsideTheTransactionKeepsNothingAndTheRetrySucceeds() throws {
        let watch = try open("watch", .watch)
        let ping = try watch.createPing(nowMs: 100)
        let failing = Switch(on: true)
        do {
            let phone = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1_000) { _, operation in
                if operation == "receive", failing.isOn {
                    throw StoreError.storage("injected failure after the insert")
                }
            }
            XCTAssertThrowsError(try phone.receive(ping, nowMs: 150)) { error in
                XCTAssertEqual(error as? StoreError, .storage("injected failure after the insert"))
            }
            XCTAssertEqual(try phone.probeSnapshot().received, 0)

            failing.set(false)
            let receipt = try phone.receive(ping, nowMs: 160)
            XCTAssertEqual(receipt.receiverSequence, 1)
            XCTAssertEqual(receipt.committedAtMs, 160)
        }
        XCTAssertEqual(try open("phone", .phone).probeSnapshot().received, 1)
        XCTAssertEqual(try watch.pendingPings(), [ping], "no receipt reached the watch, so the ping is still pending")
    }

    func testWhenCommitItselfFailsNoReceiptIsReturnedAndNothingIsKept() throws {
        let watch = try open("watch", .watch)
        let ping = try watch.createPing(nowMs: 100)
        let failing = Switch(on: true)
        let phone = try AppDatabase(path: path("phone"), role: .phone, nowMs: 1_000) { db, operation in
            guard operation == "receive", failing.isOn else { return }
            // A deferred foreign key is checked only at COMMIT. The ping's insert has already
            // succeeded and the transaction body returns normally; it is COMMIT that fails.
            try db.execute(sql: """
                CREATE TABLE fault_parent (id INTEGER PRIMARY KEY);
                CREATE TABLE fault_child (
                    parent_id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
                INSERT INTO fault_child (parent_id) VALUES (42);
                """)
        }
        XCTAssertThrowsError(try phone.receive(ping, nowMs: 150), "a failed COMMIT must not produce a receipt")
        XCTAssertEqual(try phone.probeSnapshot().received, 0, "the insert must not survive a failed COMMIT")

        failing.set(false)
        let receipt = try phone.receive(ping, nowMs: 160)
        XCTAssertEqual(receipt.receiverSequence, 1, "the failed attempt left nothing behind")
        XCTAssertEqual(receipt.committedAtMs, 160)
        XCTAssertTrue(try watch.acknowledge(receipt, nowMs: 200))
    }

    func testFailureWhileCreatingAPingLeavesNoPingAndNoGapInTheSequence() throws {
        let failing = Switch(on: true)
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1_000) { _, operation in
            if operation == "createPing", failing.isOn {
                throw StoreError.storage("injected failure")
            }
        }
        let token = UUID()
        XCTAssertThrowsError(try watch.createPing(id: token, nowMs: 100))
        XCTAssertTrue(try watch.pendingPings().isEmpty)
        XCTAssertEqual(try watch.probeSnapshot().sent, 0)

        failing.set(false)
        let ping = try watch.createPing(id: token, nowMs: 110)
        XCTAssertEqual(ping.senderSequence, 1)
        XCTAssertEqual(ping.sentAtMs, 110)
    }

    // MARK: Wire format

    func testWireRoundTripsAndRefusesBadInput() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let ping = try watch.createPing(nowMs: 100)
        let receipt = try phone.receive(ping, nowMs: 150)

        let pingData = try ProbeWire.encode(.ping(ping))
        XCTAssertEqual(try ProbeWire.decode(pingData), .ping(ping))
        let receiptData = try ProbeWire.encode(.receipt(receipt))
        XCTAssertEqual(try ProbeWire.decode(receiptData), .receipt(receipt))
        XCTAssertLessThanOrEqual(receiptData.count, ProbeWire.maximumBytes)

        XCTAssertThrowsError(try ProbeWire.decode(Data("not json".utf8)))
        XCTAssertThrowsError(try ProbeWire.decode(Data(repeating: 0x20, count: ProbeWire.maximumBytes + 1)))
        XCTAssertThrowsError(try ProbeWire.decode(Data(#"{"version":1}"#.utf8)), "neither a ping nor a receipt")

        let text = String(decoding: pingData, as: UTF8.self)
        XCTAssertTrue(text.contains(#""version":1"#))
        let newer = text.replacingOccurrences(of: #""version":1"#, with: #""version":2"#)
        XCTAssertThrowsError(try ProbeWire.decode(Data(newer.utf8))) { error in
            XCTAssertEqual(error as? StoreError, .invalid("message version 2 is not supported"))
        }
    }
}
