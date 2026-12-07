import Foundation
import GRDB

// F3-07c (R5): why an update was refused, for Diagnostics. Only the columns that say what kind it
// was, its number, the reason and the times are read: never a body, so no weight or rep. These
// columns are in the store since F2, so rows an earlier build wrote are listed too.

/// An update the phone refused.
public struct RefusedUpdate: Equatable, Sendable {
    /// The update that already had the number.
    public struct Holder: Equatable, Sendable {
        public let kind: String
        public let receivedAtMs: Int64
    }

    public let kind: String
    public let sequence: Int64
    public let reason: String
    public let receivedAtMs: Int64
    /// Only for `sequenceReused`.
    public let holder: Holder?

    public func line(time: (Int64) -> String) -> String {
        let refused = "\(kind) #\(sequence) · \(reason) · received \(time(receivedAtMs))"
        guard let holder else { return refused }
        return refused + " · #\(sequence) already \(holder.kind), received \(time(holder.receivedAtMs))"
    }
}

/// An operation of this watch that the phone refused.
public struct BlockedOperation: Equatable, Sendable {
    public let kind: String
    public let sequence: Int64
    public let reason: String
    public let createdAtMs: Int64

    public func line(time: (Int64) -> String) -> String {
        "\(kind) #\(sequence) · \(reason) · created \(time(createdAtMs))"
    }
}

extension AppDatabase {
    /// The flushes since this store opened (R4).
    public var flushStatus: StoreFlushStatus { flushes.status }

    /// The updates this phone refused last, the newest first. An update refused because its ID was
    /// already used for other content has no row of its own, so it is not listed.
    public func lastRefusedUpdates(limit: Int = 5) throws -> [RefusedUpdate] {
        try dbQueue.read { db -> [RefusedUpdate] in
            // At most one holder: an index allows one row for each sender and number, apart from
            // `sequenceReused` itself.
            try Row.fetchAll(
                db, sql: """
                    SELECT i.kind, i.sequence, i.reason, i.received_at_ms,
                           h.kind AS holder_kind, h.received_at_ms AS holder_received_at_ms
                    FROM operation_inbox i
                    LEFT JOIN operation_inbox h ON i.reason = 'sequenceReused'
                        AND h.sender_installation_id = i.sender_installation_id
                        AND h.sender_epoch = i.sender_epoch
                        AND h.sequence = i.sequence
                        AND h.reason <> 'sequenceReused'
                    WHERE i.disposition = 'refused'
                    ORDER BY i.decided_at_ms DESC, i.rowid DESC
                    LIMIT ?
                    """,
                arguments: [limit]
            ).map { row -> RefusedUpdate in
                let holderKind: String? = row["holder_kind"]
                let holderReceivedAtMs: Int64? = row["holder_received_at_ms"]
                var holder: RefusedUpdate.Holder?
                if let holderKind, let holderReceivedAtMs {
                    holder = RefusedUpdate.Holder(kind: holderKind, receivedAtMs: holderReceivedAtMs)
                }
                return RefusedUpdate(
                    kind: row["kind"], sequence: row["sequence"], reason: row["reason"],
                    receivedAtMs: row["received_at_ms"], holder: holder)
            }
        }
    }

    /// This watch's operations the phone refused, the one blocked last first.
    public func lastBlockedOperations(limit: Int = 5) throws -> [BlockedOperation] {
        try dbQueue.read { db -> [BlockedOperation] in
            try Row.fetchAll(
                db, sql: """
                    SELECT kind, sequence, receipt_reason, created_at_ms FROM operation_outbox
                    WHERE status = 'blocked' ORDER BY settled_at_ms DESC, sequence DESC LIMIT ?
                    """,
                arguments: [limit]
            ).map { row -> BlockedOperation in
                BlockedOperation(
                    kind: row["kind"], sequence: row["sequence"], reason: row["receipt_reason"],
                    createdAtMs: row["created_at_ms"])
            }
        }
    }
}
