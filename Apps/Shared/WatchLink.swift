import Foundation
import TrainingStore
import TrainingSync
import WatchConnectivity

/// WatchConnectivity as a `LinkTransport`. This class only moves bytes and reports the session's
/// state. What to send, when to retry and what counts as acknowledged are decided by
/// `LinkEngine` and the store, which are tested on a host; this adapter can only be verified on
/// a paired iPhone and Apple Watch.
final class WatchLink: NSObject, WCSessionDelegate, LinkTransport, @unchecked Sendable {
    struct Status: Equatable {
        var supported = false
        var activation = "not started"
        var reachable = false
        var counterpart = "unknown"
        var lastError: String?
        /// When the last error happened. Cleared, with the error, by a later acknowledgement.
        var lastErrorAtMs: Int64?
    }

    private static let payloadKey = "probe"
    /// F3-02: the plan state in an application context, and a value that differs every time, because
    /// Apple does not document whether a context equal to the last one is delivered.
    private static let stateKey = "planState"
    private static let stateChangeKey = "change"

    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var currentStatus = Status()
    private var errors = LinkErrorLog()
    private var engine: LinkEngine?

    /// `onChange` may be called on any thread.
    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        super.init()
    }

    var status: Status {
        lock.lock()
        defer { lock.unlock() }
        return currentStatus
    }

    /// Connects the engine that handles incoming payloads, then activates the session.
    func start(engine: LinkEngine) {
        lock.lock()
        self.engine = engine
        lock.unlock()
        guard WCSession.isSupported() else {
            update { $0.activation = "not supported on this device" }
            return
        }
        update {
            $0.supported = true
            $0.activation = "activating"
        }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    /// Shows an engine event on the diagnostic screen: an error with its time, cleared when a
    /// later ping or operation is acknowledged.
    func record(_ event: LinkEvent) {
        let now = WallClock.nowMs()
        update { status in
            self.errors.record(event, nowMs: now)
            status.lastError = self.errors.message
            status.lastErrorAtMs = self.errors.atMs
        }
    }

    private func noteError(_ message: String) {
        let now = WallClock.nowMs()
        update { status in
            self.errors.note(message, nowMs: now)
            status.lastError = self.errors.message
            status.lastErrorAtMs = self.errors.atMs
        }
    }

    /// Keeps a background wake alive until the session has handed over what it was woken for.
    func waitForPendingContent() async {
        guard WCSession.isSupported() else { return }
        for _ in 0..<40 {
            if !WCSession.default.hasContentPending { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    // MARK: LinkTransport

    var isActivated: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated
    }

    var isReachable: Bool {
        WCSession.default.isReachable
    }

    var queuedPayloads: [Data] {
        WCSession.default.outstandingUserInfoTransfers.compactMap { $0.userInfo[Self.payloadKey] as? Data }
    }

    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
        let message: [String: Any] = [Self.payloadKey: payload]
        if let reply {
            WCSession.default.sendMessage(message, replyHandler: { answer in
                reply(answer[Self.payloadKey] as? Data)
            }, errorHandler: { error in
                failure(error)
            })
        } else {
            WCSession.default.sendMessage(message, replyHandler: nil, errorHandler: { error in
                failure(error)
            })
        }
    }

    func enqueue(_ payload: Data) {
        _ = WCSession.default.transferUserInfo([Self.payloadKey: payload])
    }

    // MARK: StateTransport

    var canPublishState: Bool {
        guard isActivated else { return false }
        #if os(iOS)
        return WCSession.default.isPaired && WCSession.default.isWatchAppInstalled
        #else
        return WCSession.default.isCompanionAppInstalled
        #endif
    }

    var publishedState: Data? {
        WCSession.default.applicationContext[Self.stateKey] as? Data
    }

    var receivedState: Data? {
        WCSession.default.receivedApplicationContext[Self.stateKey] as? Data
    }

    func publishState(_ payload: Data) throws {
        try WCSession.default.updateApplicationContext([
            Self.stateKey: payload, Self.stateChangeKey: UUID().uuidString,
        ])
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let description = Self.describe(activationState)
        let reachable = session.isReachable
        let counterpart = Self.counterpart(session)
        let problem = error?.localizedDescription
        update {
            $0.activation = description
            $0.reachable = reachable
            $0.counterpart = counterpart
        }
        if let problem { noteError("activation: \(problem)") }
        if activationState == .activated {
            currentEngine?.activated()
            onChange()
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        let counterpart = Self.counterpart(session)
        update {
            $0.reachable = reachable
            $0.counterpart = counterpart
        }
        if reachable { currentEngine?.reconnected() }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        var answer: [String: Any] = [:]
        if let payload = message[Self.payloadKey] as? Data,
           let receipt = currentEngine?.receiveExpectingReply(payload) {
            answer[Self.payloadKey] = receipt
        }
        replyHandler(answer)
        onChange()
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        if let payload = message[Self.payloadKey] as? Data {
            currentEngine?.receive(payload)
        }
        onChange()
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let payload = userInfo[Self.payloadKey] as? Data {
            currentEngine?.receive(payload)
        }
        onChange()
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let payload = applicationContext[Self.stateKey] as? Data {
            currentEngine?.receiveState(payload)
        }
        onChange()
    }

    /// A queued transfer that finished with an error was not delivered. The engine offers
    /// everything pending again, which queues it anew; the phone applies it once however often
    /// it arrives.
    func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        if let error {
            currentEngine?.queuedTransferFailed(error.localizedDescription)
        }
    }

    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {
        update { $0.activation = "inactive" }
    }

    func sessionDidDeactivate(_ session: WCSession) {
        update { $0.activation = "deactivated" }
        currentEngine?.watchMayHaveChanged()
        session.activate()
    }

    /// The watch was paired or unpaired, or its app installed or removed.
    func sessionWatchStateDidChange(_ session: WCSession) {
        let counterpart = Self.counterpart(session)
        update { $0.counterpart = counterpart }
        if session.activationState == .activated { currentEngine?.flush() }
    }
    #endif

    // MARK: State

    private var currentEngine: LinkEngine? {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }

    private func update(_ change: (inout Status) -> Void) {
        lock.lock()
        change(&currentStatus)
        lock.unlock()
        onChange()
    }

    private static func describe(_ state: WCSessionActivationState) -> String {
        switch state {
        case .activated: return "activated"
        case .inactive: return "inactive"
        case .notActivated: return "not activated"
        @unknown default: return "unknown"
        }
    }

    private static func counterpart(_ session: WCSession) -> String {
        #if os(iOS)
        guard session.isPaired else { return "no watch paired" }
        return session.isWatchAppInstalled ? "watch app installed" : "watch app not installed"
        #else
        return session.isCompanionAppInstalled ? "phone app installed" : "phone app not installed"
        #endif
    }
}
