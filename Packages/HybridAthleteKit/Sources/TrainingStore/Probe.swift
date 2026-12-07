import Foundation
import GRDB

// The F1 link probe. A ping is a harmless stand-in for a confirmed set: it is written durably on
// the sender, offered to the peer any number of times, committed once by the receiver, and marked
// acknowledged only by a receipt that matches the exact ping and names the receiver's database.
// It carries no training data. F2 replaces it with real operations under the same rules.

public struct ProbePing: Codable, Equatable, Sendable {
    public let pingID: UUID
    public let senderInstallationID: UUID
    public let senderEpoch: UUID
    /// Position in the sender's own sequence. Never derived from a clock.
    public let senderSequence: Int64
    public let sentAtMs: Int64

    public init(pingID: UUID, senderInstallationID: UUID, senderEpoch: UUID, senderSequence: Int64, sentAtMs: Int64) {
        self.pingID = pingID
        self.senderInstallationID = senderInstallationID
        self.senderEpoch = senderEpoch
        self.senderSequence = senderSequence
        self.sentAtMs = sentAtMs
    }
}

/// Issued by the receiver only after its transaction committed.
public struct ProbeReceipt: Codable, Equatable, Sendable {
    public let ping: ProbePing
    public let receiverInstallationID: UUID
    public let receiverEpoch: UUID
    public let receiverSequence: Int64
    public let committedAtMs: Int64

    public init(ping: ProbePing, receiverInstallationID: UUID, receiverEpoch: UUID, receiverSequence: Int64, committedAtMs: Int64) {
        self.ping = ping
        self.receiverInstallationID = receiverInstallationID
        self.receiverEpoch = receiverEpoch
        self.receiverSequence = receiverSequence
        self.committedAtMs = committedAtMs
    }
}

public struct ProbeSnapshot: Equatable, Sendable {
    public let sent: Int
    public let acknowledged: Int
    public let received: Int
    /// Wall-clock time from writing the newest acknowledged ping to recording its receipt.
    public let lastRoundTripMs: Int64?
    /// The database that most recently acknowledged one of this device's pings.
    public let peerInstallationID: UUID?
    public let peerEpoch: UUID?
}

extension AppDatabase {
    /// Writes a ping and returns it. Calling again with the same `id` returns the first ping
    /// unchanged, so a caller that is unsure whether a write succeeded can retry safely.
    public func createPing(id: UUID = UUID(), nowMs: Int64) throws -> ProbePing {
        let me = identity
        return try transaction("createPing") { db -> ProbePing in
            if let row = try Row.fetchOne(
                db, sql: "SELECT sequence, sent_at_ms FROM probe_outbound WHERE ping_id = ?",
                arguments: [id.uuidString])
            {
                return ProbePing(
                    pingID: id, senderInstallationID: me.installationID, senderEpoch: me.databaseEpoch,
                    senderSequence: row["sequence"], sentAtMs: row["sent_at_ms"])
            }
            let sequence = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(sequence), 0) + 1 FROM probe_outbound") ?? 1
            try db.execute(
                sql: "INSERT INTO probe_outbound (ping_id, sequence, sent_at_ms) VALUES (?, ?, ?)",
                arguments: [id.uuidString, sequence, nowMs])
            return ProbePing(
                pingID: id, senderInstallationID: me.installationID, senderEpoch: me.databaseEpoch,
                senderSequence: sequence, sentAtMs: nowMs)
        }
    }

    /// Pings not yet acknowledged, oldest first.
    public func pendingPings() throws -> [ProbePing] {
        let me = identity
        return try dbQueue.read { db -> [ProbePing] in
            try Row.fetchAll(db, sql: """
                SELECT ping_id, sequence, sent_at_ms FROM probe_outbound
                WHERE acked_at_ms IS NULL ORDER BY sequence
                """).map { row in
                ProbePing(
                    pingID: try uuid(row, "ping_id"), senderInstallationID: me.installationID,
                    senderEpoch: me.databaseEpoch, senderSequence: row["sequence"], sentAtMs: row["sent_at_ms"])
            }
        }
    }

    /// Commits a ping from the peer and returns its receipt. A repeat of the same ping returns the
    /// original receipt and writes nothing. A ping that reuses an ID or a sender sequence with
    /// different content is refused.
    public func receive(_ ping: ProbePing, nowMs: Int64) throws -> ProbeReceipt {
        let me = identity
        guard ping.senderSequence > 0 else {
            throw StoreError.invalid("sender sequence must be positive")
        }
        guard ping.senderInstallationID != me.installationID else {
            throw StoreError.invalid("ping came from this installation")
        }
        return try transaction("receive") { db -> ProbeReceipt in
            if let row = try Row.fetchOne(
                db, sql: """
                    SELECT sender_installation_id, sender_epoch, sender_sequence, sent_at_ms,
                           receiver_sequence, committed_at_ms
                    FROM probe_inbound WHERE ping_id = ?
                    """,
                arguments: [ping.pingID.uuidString])
            {
                let stored = ProbePing(
                    pingID: ping.pingID,
                    senderInstallationID: try uuid(row, "sender_installation_id"),
                    senderEpoch: try uuid(row, "sender_epoch"),
                    senderSequence: row["sender_sequence"], sentAtMs: row["sent_at_ms"])
                guard stored == ping else {
                    throw StoreError.conflict("ping ID reused with different content")
                }
                return ProbeReceipt(
                    ping: stored, receiverInstallationID: me.installationID, receiverEpoch: me.databaseEpoch,
                    receiverSequence: row["receiver_sequence"], committedAtMs: row["committed_at_ms"])
            }
            let sequenceTaken = try Bool.fetchOne(
                db, sql: """
                    SELECT EXISTS (SELECT 1 FROM probe_inbound
                        WHERE sender_installation_id = ? AND sender_epoch = ? AND sender_sequence = ?)
                    """,
                arguments: [ping.senderInstallationID.uuidString, ping.senderEpoch.uuidString, ping.senderSequence]) ?? false
            guard !sequenceTaken else {
                throw StoreError.conflict("sender sequence reused by a different ping")
            }
            let receiverSequence = try Int64.fetchOne(
                db, sql: "SELECT COALESCE(MAX(receiver_sequence), 0) + 1 FROM probe_inbound") ?? 1
            try db.execute(
                sql: """
                    INSERT INTO probe_inbound (ping_id, sender_installation_id, sender_epoch,
                        sender_sequence, sent_at_ms, receiver_sequence, committed_at_ms)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    ping.pingID.uuidString, ping.senderInstallationID.uuidString, ping.senderEpoch.uuidString,
                    ping.senderSequence, ping.sentAtMs, receiverSequence, nowMs,
                ])
            return ProbeReceipt(
                ping: ping, receiverInstallationID: me.installationID, receiverEpoch: me.databaseEpoch,
                receiverSequence: receiverSequence, committedAtMs: nowMs)
        }
    }

    /// Marks a ping acknowledged. Returns true the first time, false for a repeat of the same receipt.
    /// Refuses a receipt for an unknown ping, for different ping content, for a ping written by an
    /// earlier database (a different epoch), or from a second receiver once one is recorded.
    @discardableResult
    public func acknowledge(_ receipt: ProbeReceipt, nowMs: Int64) throws -> Bool {
        let me = identity
        guard receipt.receiverInstallationID != me.installationID else {
            throw StoreError.invalid("receipt was issued by this installation")
        }
        return try transaction("acknowledge") { db -> Bool in
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT sequence, sent_at_ms, acked_at_ms, receiver_installation_id,
                           receiver_epoch, receiver_sequence
                    FROM probe_outbound WHERE ping_id = ?
                    """,
                arguments: [receipt.ping.pingID.uuidString])
            else {
                throw StoreError.conflict("receipt is for a ping this database never wrote")
            }
            let stored = ProbePing(
                pingID: receipt.ping.pingID, senderInstallationID: me.installationID,
                senderEpoch: me.databaseEpoch, senderSequence: row["sequence"], sentAtMs: row["sent_at_ms"])
            guard stored == receipt.ping else {
                throw StoreError.conflict("receipt does not match the durable ping")
            }
            let ackedAtMs: Int64? = row["acked_at_ms"]
            if ackedAtMs != nil {
                let installation: String? = row["receiver_installation_id"]
                let epoch: String? = row["receiver_epoch"]
                let sequence: Int64? = row["receiver_sequence"]
                guard installation == receipt.receiverInstallationID.uuidString,
                      epoch == receipt.receiverEpoch.uuidString,
                      sequence == receipt.receiverSequence
                else {
                    throw StoreError.conflict("a different receipt is already recorded for this ping")
                }
                return false
            }
            try db.execute(
                sql: """
                    UPDATE probe_outbound
                    SET acked_at_ms = ?, receiver_installation_id = ?, receiver_epoch = ?, receiver_sequence = ?
                    WHERE ping_id = ?
                    """,
                arguments: [
                    nowMs, receipt.receiverInstallationID.uuidString, receipt.receiverEpoch.uuidString,
                    receipt.receiverSequence, receipt.ping.pingID.uuidString,
                ])
            return true
        }
    }

    public func probeSnapshot() throws -> ProbeSnapshot {
        try dbQueue.read { db -> ProbeSnapshot in
            let latest = try Row.fetchOne(db, sql: """
                SELECT sent_at_ms, acked_at_ms, receiver_installation_id, receiver_epoch
                FROM probe_outbound WHERE acked_at_ms IS NOT NULL ORDER BY sequence DESC LIMIT 1
                """)
            var roundTrip: Int64?
            var peerInstallation: UUID?
            var peerEpoch: UUID?
            if let latest {
                let sent: Int64 = latest["sent_at_ms"]
                let acked: Int64 = latest["acked_at_ms"]
                roundTrip = acked - sent
                peerInstallation = try uuid(latest, "receiver_installation_id")
                peerEpoch = try uuid(latest, "receiver_epoch")
            }
            return ProbeSnapshot(
                sent: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM probe_outbound") ?? 0,
                acknowledged: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM probe_outbound WHERE acked_at_ms IS NOT NULL") ?? 0,
                received: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM probe_inbound") ?? 0,
                lastRoundTripMs: roundTrip,
                peerInstallationID: peerInstallation,
                peerEpoch: peerEpoch)
        }
    }
}

// MARK: Wire format

public enum ProbeMessage: Equatable, Sendable {
    case ping(ProbePing)
    case receipt(ProbeReceipt)
}

/// Versioned, size-limited encoding for the link. Anything malformed, oversized or of an unknown
/// version is refused before it can reach the store.
public enum ProbeWire {
    public static let version = 1
    public static let maximumBytes = 2048

    private struct Envelope: Codable {
        let version: Int
        let ping: ProbePing?
        let receipt: ProbeReceipt?
    }

    public static func encode(_ message: ProbeMessage) throws -> Data {
        let envelope: Envelope
        switch message {
        case .ping(let ping): envelope = Envelope(version: version, ping: ping, receipt: nil)
        case .receipt(let receipt): envelope = Envelope(version: version, ping: nil, receipt: receipt)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    public static func decode(_ data: Data) throws -> ProbeMessage {
        guard data.count <= maximumBytes else {
            throw StoreError.invalid("message is larger than \(maximumBytes) bytes")
        }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw StoreError.invalid("message is malformed")
        }
        guard envelope.version == version else {
            throw StoreError.invalid("message version \(envelope.version) is not supported")
        }
        switch (envelope.ping, envelope.receipt) {
        case (let ping?, nil): return .ping(ping)
        case (nil, let receipt?): return .receipt(receipt)
        default: throw StoreError.invalid("message must carry exactly one ping or one receipt")
        }
    }
}
