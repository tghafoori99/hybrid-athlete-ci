import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-07c, R5: why an update was refused, from the rows an earlier build stored. Synthetic rows.
final class SyncDiagnosticsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-why-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func path(_ name: String) -> String {
        dir.appendingPathComponent("\(name).sqlite").path
    }

    private func time(_ ms: Int64) -> String { "t\(ms)" }

    private struct InboxRow {
        let epoch: String
        let sequence: Int64
        let kind: String
        let disposition: String
        let reason: String
        let receivedAtMs: Int64
        let decidedAtMs: Int64

        init(
            _ epoch: String, _ sequence: Int64, _ kind: String, _ disposition: String, _ reason: String,
            _ receivedAtMs: Int64, decided: Int64? = nil
        ) {
            self.epoch = epoch
            self.sequence = sequence
            self.kind = kind
            self.disposition = disposition
            self.reason = reason
            self.receivedAtMs = receivedAtMs
            decidedAtMs = decided ?? receivedAtMs
        }
    }

    /// A phone with the schema up to v5, its rows written as SQL, then opened by this build.
    func testThePhoneSaysWhyFromRowsAnEarlierBuildStored() throws {
        let now = "7B0F4C52-6C0B-4C5E-9B1B-0D6E0A3A1101"
        let earlier = "7B0F4C52-6C0B-4C5E-9B1B-0D6E0A3A1102"
        let rows = [
            InboxRow(now, 1, "startWorkout", "applied", "committed", 1_000),
            InboxRow(now, 2, "confirmSet", "applied", "committed", 2_000),
            InboxRow(earlier, 2, "finishWorkout", "applied", "committed", 2_100),
            InboxRow(now, 3, "addSet", "refused", "invalid", 2_200),
            InboxRow(now, 4, "voidSet", "refused", "voidedSet", 2_300, decided: 6_000),
            InboxRow(now, 5, "correctSet", "refused", "staleOrCompeting", 3_000),
            InboxRow(now, 2, "confirmSet", "refused", "sequenceReused", 4_000),
            InboxRow(now, 2, "correctSet", "refused", "sequenceReused", 5_000),
            InboxRow(now, 6, "finishWorkout", "refused", "parentRefused", 5_500),
            InboxRow(now, 7, "confirmSet", "deferred", "missingAttempt", 7_000),
        ]
        do {
            let queue = try DatabaseQueue(path: path("phone"))
            try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
            try queue.write { db -> Void in
                for row in rows {
                    let values: [(any DatabaseValueConvertible)?] = [
                        UUID().uuidString, "7B0F4C52-6C0B-4C5E-9B1B-0D6E0A3A1103", row.epoch, row.sequence, Int64(1),
                        "7B0F4C52-6C0B-4C5E-9B1B-0D6E0A3A1104", row.kind,
                        Data(#"{"weightGrams":24500,"reps":11}"#.utf8), row.disposition, row.reason,
                        row.receivedAtMs, row.decidedAtMs,
                    ]
                    try db.execute(
                        sql: """
                            INSERT INTO operation_inbox (operation_id, sender_installation_id, sender_epoch, sequence,
                                writer_generation, workout_id, kind, body, disposition, reason, received_at_ms,
                                decided_at_ms)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: StatementArguments(values))
                }
            }
        }
        let phone = try AppDatabase(path: path("phone"), role: .phone, nowMs: 8_000)
        let refused = try phone.lastRefusedUpdates()
        XCTAssertEqual(refused.map { update -> String in update.line(time: time) }, [
            "voidSet #4 · voidedSet · received t2300",
            "finishWorkout #6 · parentRefused · received t5500",
            "correctSet #2 · sequenceReused · received t5000 · #2 already confirmSet, received t2000",
            "confirmSet #2 · sequenceReused · received t4000 · #2 already confirmSet, received t2000",
            "correctSet #5 · staleOrCompeting · received t3000",
        ], "the five decided last, with no weight or reps")
        XCTAssertEqual(try phone.lastBlockedOperations(), [])
    }

    func testTheWatchSaysWhyItsOperationsAreBlocked() throws {
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1)
        let workout = try WatchWorkout.start(watch, nowMs: 500)
        try workout.confirm(0, reps: 11, nowMs: 1_000)
        try workout.confirm(1, reps: 11, nowMs: 2_000)
        try workout.confirm(2, reps: 11, nowMs: 3_000)
        XCTAssertEqual(try watch.lastBlockedOperations(), [])
        let operations = try workout.pending()
        XCTAssertEqual(operations.map(\.sequence), [1, 2, 3, 4])
        let phone = UUID()
        let epoch = UUID()
        // Out of order (fix round 1, 8): #3 is blocked first, then #2 and #4 at the same time.
        let receipts: [(Int, ReceiptReason, Int64)] = [
            (0, .committed, 4_000), (2, .staleOrCompeting, 4_100), (1, .sequenceReused, 4_200), (3, .parentRefused, 4_200),
        ]
        for (index, reason, settledAtMs) in receipts {
            try watch.acknowledge(
                OperationReceipt(
                    operation: operations[index], disposition: reason.disposition, reason: reason,
                    receiverInstallationID: phone, receiverEpoch: epoch),
                nowMs: settledAtMs)
        }
        XCTAssertEqual(try watch.lastBlockedOperations().map { operation -> String in operation.line(time: time) }, [
            "confirmSet #4 · parentRefused · created t3000",
            "confirmSet #2 · sequenceReused · created t1000",
            "confirmSet #3 · staleOrCompeting · created t2000",
        ])
        XCTAssertEqual(try watch.lastBlockedOperations(limit: 2).map(\.sequence), [4, 2])
        XCTAssertEqual(try watch.lastRefusedUpdates(), [])
    }
}
