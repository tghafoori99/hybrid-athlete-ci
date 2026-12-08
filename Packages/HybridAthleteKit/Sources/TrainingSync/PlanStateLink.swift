import Foundation
import TrainingStore

// F3-02: the plan's way over the link. Each device publishes one current state (`PlanState`), which
// replaces the one before it. It never enters the queue of sets, finishes and receipts, so it cannot
// hold them up, and a device that does not know it loses nothing.

/// What publishing needs from a transport. The defaults are a transport that cannot publish.
public protocol StateTransport: AnyObject, Sendable {
    /// False while the session is not ready or the other device does not have the app.
    var canPublishState: Bool { get }
    /// The state this device published last, as far as the transport knows.
    var publishedState: Data? { get }
    /// The last state the transport received from the other device.
    var receivedState: Data? { get }
    /// Replaces this device's state. An identical one must be delivered again too. Must not call
    /// back into the engine.
    func publishState(_ payload: Data) throws
}

extension StateTransport {
    public var canPublishState: Bool { false }
    public var publishedState: Data? { nil }
    public var receivedState: Data? { nil }
    public func publishState(_ payload: Data) throws {}
}

/// Publishes this device's state and takes in the other's.
///
/// Reading the state from the store and handing it to the transport are one step under one lock, so
/// two callers can never leave an older revision published over a newer one.
final class PlanStateLink: @unchecked Sendable {
    private let store: AppDatabase
    private let transport: any StateTransport
    private let nowMs: @Sendable () -> Int64
    private let onEvent: @Sendable (LinkEvent) -> Void
    private let publishLock = NSLock()
    private let flagLock = NSLock()
    private var lastPublishFailed = false

    init(
        store: AppDatabase, transport: any StateTransport, nowMs: @escaping @Sendable () -> Int64,
        onEvent: @escaping @Sendable (LinkEvent) -> Void
    ) {
        self.store = store
        self.transport = transport
        self.nowMs = nowMs
        self.onEvent = onEvent
    }

    /// True after a failed publish, until one succeeds. A plan the watch has not acknowledged is not
    /// work for the retry timer: it is published, and publishing it again adds nothing.
    var needsPublishing: Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return lastPublishFailed
    }

    /// Publishes the current state if it is not the one published last. `again` publishes it anyway.
    func publish(again: Bool) {
        if let problem = publishInOrder(again: again) { onEvent(.stateNotPublished(problem)) }
    }

    /// Returns what went wrong, so the event is raised outside the lock.
    private func publishInOrder(again: Bool) -> String? {
        publishLock.lock()
        defer { publishLock.unlock() }
        guard transport.canPublishState else { return nil }
        do {
            if let state = try store.planState(), again || needsPublishing || state != transport.publishedState {
                try transport.publishState(state)
            }
            setFailed(false)
            return nil
        } catch {
            setFailed(true)
            return LinkEngine.describe(error)
        }
    }

    private func setFailed(_ failed: Bool) {
        flagLock.lock()
        lastPublishFailed = failed
        flagLock.unlock()
    }

    /// The link is up: takes in the last state received, if asked, and publishes this device's again.
    func connected(readingLast: Bool) {
        if readingLast, let last = transport.receivedState { _ = take(last) }
        publish(again: true)
    }

    /// A state arrived. This device's own state is published if that changed it, and again when the
    /// phone does not know whose answer it got.
    func receive(_ payload: Data) {
        let unconfirmed = take(payload)
        publish(again: unconfirmed)
    }

    /// Returns true when the phone could not count the state for the watch on the wrist now.
    private func take(_ payload: Data) -> Bool {
        do {
            switch try PlanStateWire.decode(payload) {
            case .phone(let phone):
                let plan = Result { try store.receivePlan(phone.plan, isRestored: phone.isRestored, nowMs: nowMs()) }
                // Also when the plan is refused: the phone then learns that this watch does not hold it.
                try store.hearPhone(
                    phone.pairingID, of: phone.plan.phoneEpoch, installationID: phone.plan.phoneInstallationID,
                    isRestored: phone.isRestored)
                if try plan.get() { onEvent(.planStored) }
                return false
            case .watch(let watch):
                switch try store.noteWatchState(watch) {
                case .current(let acknowledged):
                    if acknowledged != nil { onEvent(.planAcknowledged) }
                    return false
                case .unconfirmed:
                    return true
                }
            }
        } catch {
            onEvent(.refused(LinkEngine.describe(error)))
            return false
        }
    }
}

extension LinkEngine {
    /// The session is active: reads the last state received, publishes this device's state again,
    /// and offers everything pending.
    public func activated() {
        // F3-03: without them the plan still goes; the next connection tries again.
        try? store.addAlternativesToPlan()
        renewSupport()
        planState.connected(readingLast: true)
        flush()
        returnedSets.ask()
    }

    /// The other device came into reach.
    public func reconnected() {
        renewSupport()
        planState.connected(readingLast: false)
        flush()
        returnedSets.ask()
    }

    /// The other device's state arrived.
    public func receiveState(_ payload: Data) {
        planState.receive(payload)
        // F3-07b, the phone: the watch may hold the version asked for now, so the request being
        // asked goes again at once.
        offerStartRequest()
    }

    /// The phone's session with its watch ended; the next one may be another watch. What the last
    /// one held no longer counts, and a start asked of it is not asked of the next (F3-07b). Called
    /// before the session is activated again.
    public func watchMayHaveChanged() {
        withdrawStartRequest()
        do {
            try store.renewPairing()
        } catch {
            onEvent(.refused(Self.describe(error)))
        }
    }
}
