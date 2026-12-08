import Foundation
import TrainingStore

/// What the engine needs from a transport. WatchConnectivity provides it on the devices; tests
/// use an in-process fake. Every member may be used from any thread.
public protocol LinkTransport: StateTransport {
    /// False until the underlying session is ready. Nothing is sent before that.
    var isActivated: Bool { get }
    /// True when an immediate message is likely to get through.
    var isReachable: Bool { get }
    /// Payloads handed to `enqueue` that have not been delivered yet.
    var queuedPayloads: [Data] { get }
    /// Immediate delivery. With a `reply`, exactly one of `reply` and `failure` is called, once;
    /// `reply(nil)` means the peer answered but sent nothing back. Without a `reply`, `failure`
    /// is called if the message could not be sent.
    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void)
    /// Queued delivery that survives the peer being out of reach.
    func enqueue(_ payload: Data)
}

public enum LinkEvent: Equatable, Sendable {
    /// This device committed a ping from the peer.
    case committedPing
    /// A matching receipt arrived and one of this device's pings is now acknowledged.
    case acknowledged
    /// The peer answered a ping without a receipt. The ping stays pending.
    case peerDidNotCommit
    /// Incoming data was malformed or contradicted the store. Nothing was written.
    case refused(String)
    /// An immediate message did not get through. The payload was queued instead.
    case transportFailed(String)
    /// This device decided an operation from the peer and is sending back its receipt.
    case ingestedOperation(OperationDisposition)
    /// A matching receipt settled one of this device's operations: acknowledged or blocked.
    case operationSettled(OperationDisposition)
    /// A queued transfer finished with an error. Everything pending was offered again.
    case queuedTransferFailed(String)
    /// F3-02: this watch stored a newer plan from the phone.
    case planStored
    /// F3-02: the watch on the wrist now says it holds a newer plan revision than before.
    case planAcknowledged
    /// F3-02: this device's plan state could not be published. It is tried again.
    case stateNotPublished(String)
    /// F3-07b, the watch: the phone asks to start a workout. Nothing has started: the app passes
    /// it to `WatchSession.beginRequestedStart`, which decides.
    case startRequested(StartRequest)
    /// F3-07b, the phone: the watch's Health access was stored.
    case healthAccessReported
    /// F3-05, the phone: it introduced its restored store, and does so again after a wait
    /// (`LinkEngine.msUntilIntroduction`).
    case introduced
    /// F3-08, the watch: this many operations it had lost came back from the phone and are stored, and how long
    /// writing them took.
    case setsReturned(Int, tookMs: Int64)
}

/// Moves pings, workout operations and their receipts between two stores over a `LinkTransport`.
///
/// The engine never decides that a ping or an operation is acknowledged. Only
/// `AppDatabase.acknowledge` does, and only for a receipt that matches the durable record. A
/// transport callback, a reply without a receipt, or a delivery report changes nothing in the
/// store. Everything here may run more than once: the receiver commits a ping or an operation
/// once and returns the same receipt for a repeat.
public final class LinkEngine: @unchecked Sendable {
    let store: AppDatabase
    private let transport: any LinkTransport
    private let nowMs: @Sendable () -> Int64
    private let monotonicMs: @Sendable () -> Int64
    let onEvent: @Sendable (LinkEvent) -> Void
    let planState: PlanStateLink
    let returnedSets: ReturnedSetsLink
    private let lock = NSLock()
    /// Serialises the "already queued?" check with the enqueue, so concurrent flushes queue once.
    private let queueLock = NSLock()

    /// An immediate offer that has not answered yet: when it started on the monotonic clock, and
    /// which offer it is, so a late answer to an earlier offer cannot act for a later one.
    private struct Offer {
        let startedMs: Int64
        let attempt: UUID
    }

    /// Items with an immediate offer waiting for its answer. An item leaves when that offer
    /// answers or fails, or when the item settles by any path, a queued receipt included.
    private var inFlight: [UUID: Offer] = [:]
    /// F3-07b, the phone: the start request being asked, and when on the monotonic clock. Sent
    /// only live, and only while it is less than 60 s old.
    private var startAsk: (request: StartRequest, askedAtMs: Int64)?
    /// F3-07b, the phone: it told the watch what it takes, since the last activation, reconnection or
    /// finish.
    private var supportSent = false
    /// F3-05, the phone: when it last introduced its restored store, and how long it then waits before it
    /// does so again. Nil while there is nothing to introduce.
    private var introduction: (sentMs: Int64, waitMs: Int64)?
    /// F3-07b, the watch: its Health access as last reported in this process, and whether the
    /// report was handed to the transport's queue.
    private var healthReport: (report: HealthAccessReport, queued: Bool)?

    /// An immediate offer with no answer after this long no longer blocks the item: it is offered
    /// again on the queued path, once per period. Measured on the monotonic clock, so a wall clock
    /// set back cannot make the wait longer.
    public static let replyTimeoutMs: Int64 = 30_000

    /// F3-05: the first wait before a restored store is introduced again. Each later one is twice as long.
    static let introductionWaitMs: Int64 = 30_000

    /// `nowMs` is the wall clock written to the store. `monotonicMs` only measures the wait for an
    /// immediate answer; it must never go backwards.
    public init(
        store: AppDatabase,
        transport: any LinkTransport,
        nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() },
        monotonicMs: @escaping @Sendable () -> Int64 = { MonotonicClock.nowMs() },
        onEvent: @escaping @Sendable (LinkEvent) -> Void = { _ in }
    ) {
        self.store = store
        self.transport = transport
        self.nowMs = nowMs
        self.monotonicMs = monotonicMs
        self.onEvent = onEvent
        planState = PlanStateLink(store: store, transport: transport, nowMs: nowMs, onEvent: onEvent)
        returnedSets = ReturnedSetsLink(
            store: store, transport: transport, nowMs: nowMs, monotonicMs: monotonicMs, onEvent: onEvent)
    }

    /// The number of items with an immediate offer waiting for its answer. For tests and
    /// diagnostics.
    public var waitingOffers: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlight.count
    }

    /// Offers every unacknowledged ping, then every pending operation in sequence order, to the
    /// peer again. Safe to call at any time. An operation the phone deferred is still pending, so
    /// it goes again, after the operations it depends on.
    public func flush() {
        guard transport.isActivated else { return }
        planState.publish(again: false)
        offerStartRequest()
        offerHealthReport()
        offerSupport()
        repeatHoldings()
        let pending: [ProbePing]
        let operations: [OutboxEntry]
        do {
            pending = try store.pendingPings()
            operations = try store.pendingOperations()
        } catch {
            onEvent(.refused(Self.describe(error)))
            return
        }
        for ping in pending {
            guard let payload = try? LinkWire.encode(.ping(ping)) else { continue }
            offer(payload, id: ping.pingID)
        }
        for entry in operations {
            offer(entry.wire, id: entry.operation.operationID)
        }
    }

    /// The transport reports that a queued transfer finished with an error, so the payload was
    /// not delivered. Offers everything pending again, which queues the lost payload anew; the
    /// receiver applies an operation once however often it is offered.
    public func queuedTransferFailed(_ description: String) {
        // It may have been the Health access report or the phone's support: neither has a receipt.
        lock.lock()
        healthReport?.queued = false
        supportSent = false
        lock.unlock()
        onEvent(.queuedTransferFailed(description))
        flush()
    }

    // MARK: F3-07b: the start request, the Health access report and the phone's support

    /// The phone asks the watch to start a workout: sent now if the watch is in reach, and again by
    /// every `flush` (the watch came in reach, say) while less than 60 s have passed on this
    /// phone's monotonic clock. Never queued: a queued copy could not be called back, and would
    /// start a workout whenever it arrived. It replaces an earlier request. Nothing here says that
    /// a workout started; only the watch's start record does.
    public func ask(_ request: StartRequest) {
        let asked = monotonicMs()
        lock.lock()
        startAsk = (request: request, askedAtMs: asked)
        lock.unlock()
        // F3-02: an edit not published yet goes first, so the watch can hold the version asked for.
        planState.publish(again: false)
        offerStartRequest()
    }

    /// The workout started, nobody waits for an answer, or the next watch may be another one: the
    /// request is not offered again.
    public func withdrawStartRequest() {
        lock.lock()
        startAsk = nil
        lock.unlock()
    }

    /// The request being asked while it is fresh.
    private func liveStartRequest() -> StartRequest? {
        let checkedAtMs = monotonicMs()
        lock.lock()
        defer { lock.unlock() }
        if let held = startAsk, checkedAtMs - held.askedAtMs >= StartRequest.freshMs { startAsk = nil }
        return startAsk?.request
    }

    func offerStartRequest() {
        let request = liveStartRequest()
        guard let request, transport.isActivated, transport.isReachable,
              let payload = try? LinkWire.encode(.startRequest(request))
        else { return }
        // The workout was edited or archived since: the watch may still hold the version asked for,
        // and must not start it. A store that cannot be read decides nothing: the next offer reads again.
        guard let isCurrent = try? store.mayAskToStart(request.plannedSessionID) else { return }
        guard isCurrent else {
            withdrawStartRequest(request)
            return
        }
        // Withdrawn during the read: not sent.
        guard liveStartRequest() == request else { return }
        // A message that fails is not queued either: the next flush sends it again in time.
        transport.send(payload, reply: nil, failure: { _ in })
    }

    private func withdrawStartRequest(_ request: StartRequest) {
        lock.lock()
        if startAsk?.request == request { startAsk = nil }
        lock.unlock()
    }

    /// The next flush says again what the phone takes.
    func renewSupport() {
        lock.lock()
        supportSent = false
        lock.unlock()
    }

    /// The phone tells the watch that it takes figures: at the first flush of a process (so after
    /// an update), and after every activation, reconnection and finish it receives (so a watch
    /// updated later hears it too). A copy already in the queue is not queued again.
    private func offerSupport() {
        guard store.identity.role == .phone, transport.isActivated else { return }
        lock.lock()
        let sent = supportSent
        supportSent = true
        lock.unlock()
        guard !sent else { return }
        guard let support = try? store.phoneSupport(), let payload = try? LinkWire.encode(.phoneSupport(support)) else {
            renewSupport()
            return
        }
        deliver(payload)
        offerHoldings()
    }

    /// F3-05: a phone whose store was restored says so as often as it says what it takes, so a watch
    /// that is updated later hears it at the next connection.
    private func offerHoldings() { introduce(thenWaitMs: Self.introductionWaitMs) }

    /// The introduction can be lost, and until it arrives the watch counts none of this phone's receipts. So
    /// it goes again with an operation that arrives, and at a flush, once the wait is over. While the app is in
    /// front, the retry driver flushes then: the watch may have nothing it offers to this phone. Nothing confirms
    /// it, and a watch on build 11 or 12 never could; the wait therefore doubles each time: after one
    /// connection at most 6 more in the first hour and 11 in the first day.
    private func repeatHoldings() {
        let askedMs = monotonicMs()
        lock.lock()
        let last = introduction
        let isDue = last.map { last -> Bool in askedMs - last.sentMs >= last.waitMs } ?? false
        // Taken here, so that two threads do not both send it. If the store cannot be read now, the next one is
        // still due after the wait.
        if isDue, let last { introduction = (sentMs: askedMs, waitMs: last.waitMs * 2) }
        lock.unlock()
        if isDue, let last { introduce(thenWaitMs: last.waitMs * 2) }
    }

    private func introduce(thenWaitMs waitMs: Int64) {
        do {
            guard let holdings = try store.phoneHoldings() else { return }
            let payload = try LinkWire.encode(.phoneHoldings(holdings))
            let sentMs = monotonicMs()
            lock.lock()
            introduction = (sentMs: sentMs, waitMs: waitMs)
            lock.unlock()
            deliver(payload)
            onEvent(.introduced)
        } catch {
            renewSupport()
            onEvent(.refused(Self.describe(error)))
        }
    }

    /// How long until the next introduction is due; 0 when it is. Nil on the watch, on a phone whose store was
    /// never restored, and while nothing can be sent: a new activation introduces it anew.
    public func msUntilIntroduction() -> Int64? {
        guard transport.isActivated else { return nil }
        let askedMs = monotonicMs()
        lock.lock()
        defer { lock.unlock() }
        return introduction.map { last -> Int64 in max(0, last.sentMs + last.waitMs - askedMs) }
    }

    /// The watch tells the phone its Health access: once per process and on every change. Always
    /// queued, never sent at once: a queue keeps the order, so the last one to arrive is the newest.
    public func reportHealthAccess(_ access: ReportedHealthAccess) {
        let report = HealthAccessReport(
            senderInstallationID: store.identity.installationID, access: access, reportedAtMs: nowMs())
        lock.lock()
        let known = healthReport?.report.access == access
        if !known { healthReport = (report: report, queued: false) }
        lock.unlock()
        if !known { offerHealthReport() }
    }

    private func offerHealthReport() {
        guard transport.isActivated else { return }
        lock.lock()
        let waiting = healthReport?.queued == false ? healthReport?.report : nil
        healthReport?.queued = true
        lock.unlock()
        guard let waiting, let payload = try? LinkWire.encode(.healthAccess(waiting)) else { return }
        enqueueOnce(payload)
    }

    /// True when a ping or an operation is still waiting for its receipt. An unreadable store
    /// counts as pending, so the retry timer keeps running rather than give up silently.
    public func hasPendingWork() -> Bool {
        do {
            let pings = try store.pendingPings()
            let operations = try store.pendingOperations()
            if planState.needsPublishing { return true }
            return !pings.isEmpty || !operations.isEmpty
        } catch {
            return true
        }
    }

    /// Handles a payload that arrived with a reply channel. Returns the reply: the receipt for a
    /// ping or an operation that is now committed, or nil when there is nothing to send back.
    public func receiveExpectingReply(_ payload: Data) -> Data? {
        process(payload, canReply: true)
    }

    /// Handles a payload that arrived without a reply channel: a queued transfer, or a message
    /// sent with no reply handler. A receipt produced here is sent back as its own message.
    public func receive(_ payload: Data) {
        guard let receiptPayload = process(payload) else { return }
        deliver(receiptPayload)
    }

    // MARK: Sending

    private func offer(_ payload: Data, id: UUID) {
        guard transport.isReachable else {
            enqueueOnce(payload)
            return
        }
        let attempt: UUID
        switch claim(id) {
        case .waiting:
            return
        case .stale:
            // The immediate offer has not answered for 30 s: it may never answer. Fall back to the
            // queued path; the receiver applies the item once whichever copy arrives.
            enqueueOnce(payload)
            return
        case .claimed(let claimed):
            attempt = claimed
        }
        transport.send(payload, reply: { [weak self] answer in
            guard let self else { return }
            let current = self.finishOffer(id, attempt)
            if let answer {
                // A receipt is checked against the store, so a late one is still safe to apply.
                _ = self.process(answer)
            } else if current {
                // The peer was reached but did not commit. Leave the item pending and give the
                // queued path one copy, so it is retried without waiting for the next flush.
                self.onEvent(.peerDidNotCommit)
                self.enqueueOnce(payload)
            }
        }, failure: { [weak self] error in
            guard let self else { return }
            // A late failure for an item that settled meanwhile, or for an offer already replaced
            // by the queued path, changes nothing: no copy is queued and no error is recorded.
            guard self.finishOffer(id, attempt) else { return }
            self.onEvent(.transportFailed(Self.describe(error)))
            self.enqueueOnce(payload)
        })
    }

    /// A receipt has no reply of its own. If it is lost, the sender offers the ping or operation
    /// again and gets the same receipt.
    private func deliver(_ receiptPayload: Data) {
        guard transport.isActivated else { return }
        guard transport.isReachable else {
            enqueueOnce(receiptPayload)
            return
        }
        transport.send(receiptPayload, reply: nil, failure: { [weak self] error in
            guard let self else { return }
            self.onEvent(.transportFailed(Self.describe(error)))
            self.enqueueOnce(receiptPayload)
        })
    }

    /// Queues a payload unless an identical one is already waiting. The check and the enqueue
    /// are one step, so two flushes on different threads cannot both queue it.
    private func enqueueOnce(_ payload: Data) {
        queueLock.lock()
        defer { queueLock.unlock() }
        if !transport.queuedPayloads.contains(payload) {
            transport.enqueue(payload)
        }
    }

    // MARK: Receiving

    /// Commits whatever arrived. Returns a receipt payload when a ping or an operation was decided. With `canReply`
    /// also the answer to a question (F3-08), which is never a message of its own.
    private func process(_ payload: Data, canReply: Bool = false) -> Data? {
        do {
            let (message, version) = try LinkWire.decodeVersioned(payload)
            switch message {
            case .ping(let ping):
                let receipt = try store.receive(ping, nowMs: nowMs())
                let receiptPayload = try ProbeWire.encode(.receipt(receipt))
                onEvent(.committedPing)
                return receiptPayload
            case .receipt(let receipt):
                let acknowledged = try store.acknowledge(receipt, nowMs: nowMs())
                settled(receipt.ping.pingID)
                if acknowledged {
                    onEvent(.acknowledged)
                }
                return nil
            case .operation(let operation):
                let receipt = try store.ingest(operation, nowMs: nowMs())
                // In the version the operation came in, so a build-5 watch can read it.
                let receiptPayload = try LinkWire.encodeReceipt(receipt, answering: version)
                if operation.kind == .finishWorkout {
                    renewSupport()
                    offerSupport()
                }
                repeatHoldings()
                onEvent(.ingestedOperation(receipt.disposition))
                return receiptPayload
            case .operationReceipt(let receipt):
                let acknowledged = try store.acknowledge(receipt, nowMs: nowMs())
                settled(receipt.operation.operationID)
                if acknowledged {
                    onEvent(.operationSettled(receipt.disposition))
                }
                return nil
            case .startRequest(let request):
                guard store.identity.role == .watch else { throw StoreError.invalid("only the watch starts a workout") }
                onEvent(.startRequested(request))
                // A workout already open, or just started, that the phone has not heard of: its
                // start record is the only answer there is.
                flush()
                return nil
            case .healthAccess(let report):
                try store.recordWatchHealthAccess(report, nowMs: nowMs())
                onEvent(.healthAccessReported)
                return nil
            case .phoneSupport(let support):
                // Figures that waited for this phone have their operations now.
                if try store.recordPhoneSupport(support, nowMs: nowMs()) { flush() }
                returnedSets.heard(support)
                return nil
            case .phoneHoldings(let holdings):
                if try store.adoptPhone(holdings) {
                    // The restored phone's plan may have arrived, and been refused, before this.
                    planState.connected(readingLast: true)
                    flush()
                }
                returnedSets.ask()
                return nil
            case .returnQuestion(let question):
                guard canReply else { return nil }
                return try store.returnAnswer(to: question).map { answer -> Data in
                    try LinkWire.encode(.returnAnswer(answer))
                }
            case .returnAnswer:
                // It counts only as the reply to a question (`ReturnedSetsLink`).
                return nil
            }
        } catch {
            onEvent(.refused(Self.describe(error)))
            return nil
        }
    }

    // MARK: State

    private enum Claim {
        /// No immediate offer is waiting: this caller sends one, as this attempt.
        case claimed(UUID)
        /// An immediate offer is waiting for its answer.
        case waiting
        /// The waiting offer is older than the timeout. It is replaced, and its clock restarts now.
        case stale
    }

    private func claim(_ id: UUID) -> Claim {
        let now = monotonicMs()
        lock.lock()
        defer { lock.unlock() }
        guard let offer = inFlight[id] else {
            let attempt = UUID()
            inFlight[id] = Offer(startedMs: now, attempt: attempt)
            return .claimed(attempt)
        }
        guard now - offer.startedMs >= Self.replyTimeoutMs else { return .waiting }
        inFlight[id] = Offer(startedMs: now, attempt: UUID())
        return .stale
    }

    /// The answer or failure of one immediate offer arrived. True when that offer is still the
    /// waiting one; it then stops waiting.
    private func finishOffer(_ id: UUID, _ attempt: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard inFlight[id]?.attempt == attempt else { return false }
        inFlight[id] = nil
        return true
    }

    /// A receipt for the item arrived by any path: nothing about it is waiting any more.
    private func settled(_ id: UUID) {
        lock.lock()
        inFlight[id] = nil
        lock.unlock()
    }

    static func describe(_ error: any Error) -> String {
        if let storeError = error as? StoreError {
            return "\(storeError)"
        }
        return error.localizedDescription
    }
}

/// Milliseconds on a clock that never goes backwards and keeps counting while the device sleeps,
/// from an arbitrary origin. Only differences between two readings mean anything.
public enum MonotonicClock {
    private static let origin = ContinuousClock.now

    public static func nowMs() -> Int64 {
        let elapsed = ContinuousClock.now - origin
        let parts = elapsed.components
        return parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
    }
}
