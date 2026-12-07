import Foundation
import GRDB

// F3-02: the two states the devices publish to each other about the plan. Each side keeps one
// current state, and only the newest counts, so it travels as the link's application context and
// never in the queue that carries sets, finishes and receipts.
//
// The phone publishes its whole plan and its pairing ID. The watch publishes who it is, the plan it
// has committed, and the last pairing ID it read: that is the acknowledgement. The phone makes a new
// pairing ID whenever the watch may be another one, so a state written before that can never mark
// the watch on the wrist now as up to date, however late it arrives.

/// What the phone publishes.
public struct PhonePlanState: Codable, Equatable, Sendable {
    public let pairingID: UUID
    public let plan: PlanSnapshot
    /// F3-05: true from a restored store. Nil, and then not in the state, from any other.
    public let isRestored: Bool?
}

/// What the watch publishes.
public struct WatchPlanState: Codable, Equatable, Sendable {
    /// The plan the watch has committed, and whose it is.
    public struct Held: Codable, Equatable, Sendable {
        public let phoneInstallationID: UUID
        public let phoneEpoch: UUID
        public let revision: Int64
    }

    public let watchInstallationID: UUID
    public let watchEpoch: UUID
    /// The last pairing ID read from a phone. Nil until a phone's state arrived.
    public let heardPairingID: UUID?
    /// Nil while the watch holds no plan.
    public let held: Held?
}

public enum PlanState: Equatable, Sendable {
    case phone(PhonePlanState)
    case watch(WatchPlanState)
}

/// The states' own versioned, size-limited envelope, apart from `LinkWire`.
public enum PlanStateWire {
    public static let version = 1
    /// Apple documents that too large a context is refused, and no number. This is the size every
    /// other message of this link keeps to.
    public static let maximumBytes = 32_768
    /// F3-05: a restored store says so, and its plan has a higher revision. The largest plan must still fit.
    static let restoredBytes = 64

    private struct Envelope: Codable {
        let version: Int
        var phone: PhonePlanState?
        var watch: WatchPlanState?
    }

    /// The same state always gives the same bytes.
    public static func encode(_ state: PlanState) throws -> Data {
        var envelope = Envelope(version: version)
        var limit = maximumBytes
        switch state {
        case .phone(let phone):
            envelope.phone = phone
            if phone.isRestored == true { limit += restoredBytes }
        case .watch(let watch): envelope.watch = watch
        }
        let data = try BodyCoding.encode(envelope)
        guard data.count <= limit else { throw StoreError.invalid("the plan is too large to send") }
        return data
    }

    public static func decode(_ data: Data) throws -> PlanState {
        guard data.count <= maximumBytes + restoredBytes else { throw StoreError.invalid("the plan state is too large") }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw StoreError.invalid("the plan state is not readable")
        }
        guard envelope.version == version else {
            throw StoreError.invalid("plan state version \(envelope.version) is not supported")
        }
        switch (envelope.phone, envelope.watch) {
        case (let phone?, nil): return .phone(phone)
        case (nil, let watch?): return .watch(watch)
        default: throw StoreError.invalid("a plan state is one device's")
        }
    }
}

/// What a watch's state meant to the phone.
public enum WatchStateOutcome: Equatable, Sendable {
    /// From the watch on the wrist now. The revision is set when it newly acknowledged one.
    case current(acknowledged: Int64?)
    /// Not known to be from the watch on the wrist now: nothing is counted for it. Publishing the
    /// phone's state again lets the right watch answer.
    case unconfirmed
}

extension AppDatabase {
    /// The state this device publishes now. Nil on a phone that has made no plan.
    public func planState() throws -> Data? {
        let me = identity
        return try dbQueue.read { db -> Data? in
            switch me.role {
            case .phone:
                guard let plan = try PlanPublishing.current(db),
                      let row = try Row.fetchOne(db, sql: "SELECT pairing_id FROM plan_watch WHERE id = 1")
                else { return nil }
                return try PlanStateWire.encode(.phone(PhonePlanState(
                    pairingID: try uuid(row, "pairing_id"), plan: plan, isRestored: try Self.isRestored(db))))
            case .watch:
                return try PlanStateWire.encode(.watch(try Self.watchPlanState(db, me)))
            }
        }
    }

    static func watchPlanState(_ db: Database, _ me: InstallationIdentity) throws -> WatchPlanState {
        var heard: UUID?
        if let row = try Row.fetchOne(db, sql: "SELECT pairing_id FROM heard_phone WHERE id = 1") {
            heard = try uuid(row, "pairing_id")
        }
        var held: WatchPlanState.Held?
        if let row = try Row.fetchOne(
            db, sql: "SELECT phone_installation_id, phone_epoch, revision FROM received_plan WHERE id = 1")
        {
            let revision: Int64 = row["revision"]
            held = WatchPlanState.Held(
                phoneInstallationID: try uuid(row, "phone_installation_id"), phoneEpoch: try uuid(row, "phone_epoch"),
                revision: revision)
        }
        return WatchPlanState(
            watchInstallationID: me.installationID, watchEpoch: me.databaseEpoch, heardPairingID: heard, held: held)
    }

    // MARK: The watch

    /// Records the pairing ID of the phone's state just read, whether or not its plan is taken. Only of
    /// a phone that counts (`requirePhoneInUse`, F3-05).
    public func hearPhone(_ pairingID: UUID, of phoneEpoch: UUID, isRestored: Bool? = nil) throws {
        try requireWatch()
        try transaction("hearPhone") { db -> Void in
            try Self.requirePhoneInUse(db, phoneEpoch, isRestored: isRestored)
            try db.execute(
                sql: """
                    INSERT INTO heard_phone (id, pairing_id) VALUES (1, ?)
                    ON CONFLICT (id) DO UPDATE SET pairing_id = excluded.pairing_id
                    """,
                arguments: [pairingID.uuidString])
        }
    }

    // MARK: The phone

    /// The watch may be another one from now on (the system ended the session with the last one):
    /// nothing counts as acknowledged until a watch answers the new pairing ID.
    public func renewPairing() throws {
        try requirePhone()
        try transaction("renewPairing") { db -> Void in try Self.renewPairing(db) }
    }

    static func renewPairing(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO plan_watch (id, pairing_id, revision) VALUES (1, ?, 0)
                ON CONFLICT (id) DO UPDATE SET pairing_id = excluded.pairing_id, watch_installation_id = NULL,
                    watch_epoch = NULL, revision = 0
                """,
            arguments: [UUID().uuidString])
    }

    /// Records what a watch says it has committed. It counts only when the watch answers the
    /// current pairing ID and is the one already known under it.
    public func noteWatchState(_ state: WatchPlanState) throws -> WatchStateOutcome {
        try requirePhone()
        let me = identity
        return try transaction("noteWatchState") { db -> WatchStateOutcome in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT pairing_id, watch_installation_id, watch_epoch, revision FROM plan_watch WHERE id = 1")
            else { return .unconfirmed }
            let pairingID = try uuid(row, "pairing_id")
            let installation: String? = row["watch_installation_id"]
            let epoch: String? = row["watch_epoch"]
            let known: Int64 = row["revision"]
            let isKnownWatch = installation == state.watchInstallationID.uuidString && epoch == state.watchEpoch.uuidString
            guard installation == nil || isKnownWatch else {
                // Another watch than the one known: it was changed or its app reinstalled, or this
                // is a late state of an earlier one. Which of the two is on the wrist is not known
                // until one answers a new ID, so until then nothing counts as acknowledged.
                try Self.renewPairing(db)
                return .unconfirmed
            }
            guard state.heardPairingID == pairingID else { return .unconfirmed }
            let newest = try Int64.fetchOne(db, sql: "SELECT revision FROM plan_outgoing WHERE id = 1") ?? 0
            var revision: Int64 = 0
            if let held = state.held, held.phoneInstallationID == me.installationID, held.phoneEpoch == me.databaseEpoch,
               held.revision > 0, held.revision <= newest
            {
                revision = held.revision
            }
            // A committed plan is never un-committed, so an older state of the same watch is late.
            guard !isKnownWatch || revision > known else { return .current(acknowledged: nil) }
            try db.execute(
                sql: "UPDATE plan_watch SET watch_installation_id = ?, watch_epoch = ?, revision = ? WHERE id = 1",
                arguments: [state.watchInstallationID.uuidString, state.watchEpoch.uuidString, revision])
            return .current(acknowledged: revision > 0 ? revision : nil)
        }
    }
}
