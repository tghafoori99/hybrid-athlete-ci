import Foundation
import TrainingCoach
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// F5-04b: the coach's provider. Each message of the engine is one request, sent once: nothing here retries or follows
// a redirect, since either would spend money that the meter did not reserve, or send the key elsewhere. The key is
// only in the request's header (CC-T2), and the signed request exists only inside `ClaudeCall.begin` and the session.

/// Claude, by Anthropic, with the owner's own key.
public final class ClaudeProvider: CoachPaidProvider, @unchecked Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public let info = CoachProviderInfo(id: "anthropic-claude", name: "Claude, by Anthropic")
    /// Claude Opus 5.5 thinks before each reply, and a conversation can take several rounds: three minutes for one,
    /// where the engine's own is one. Every other limit is the engine's.
    public let limits = CoachLimits(time: .seconds(180))
    let session: URLSession
    let transport: ClaudeTransport

    /// Nothing is kept on disk: no cache, no cookies and no credentials. The transport refuses every redirect.
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = ClaudeRequest.timeout
        return configuration
    }

    public convenience init() {
        self.init(configuration: Self.configuration())
    }

    /// Test seam: the app's configuration, with a protocol class that answers for the network.
    init(configuration: URLSessionConfiguration) {
        let transport = ClaudeTransport()
        self.transport = transport
        session = URLSession(configuration: configuration, delegate: transport, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public func mostCost(of message: CoachOutgoing) -> CoachMoney { ClaudePrices.most(for: message) }

    public func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall {
        let call = ClaudeCall()
        call.begin(message, key: key, on: transport, in: session)
        return call
    }

    public var description: String { info.name }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The session's delegate. It gathers each reply for its call, and refuses every redirect: a redirect could send the
/// request and its key to another host, or send it twice.
final class ClaudeTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var open: [Int: (call: ClaudeCall, data: Data)] = [:]

    func add(_ task: URLSessionTask, for call: ClaudeCall) {
        lock.lock()
        defer { lock.unlock() }
        open[task.taskIdentifier] = (call: call, data: Data())
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        open[dataTask.taskIdentifier]?.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let done = open.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let done else { return }
        done.call.end(ClaudeAnswer.read(done.data, task.response, error))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    override var description: String { "Claude's transport" }
    override var debugDescription: String { description }
}

/// One request and its reply.
final class ClaudeCall: CoachPaidCall, @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    typealias Outcome = Result<CoachPaidReply, any Error>

    private enum State {
        case ready
        case sent(URLSessionDataTask)
        case ended(Outcome)
    }

    private let lock = NSLock()
    private var state = State.ready
    private var hasSent = false
    private var endings = 0
    private var waiting: CheckedContinuation<Outcome, Never>?

    /// The request was given to the session.
    var isSent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasSent
    }

    /// How often the call ended: never more than once.
    var endCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return endings
    }

    /// Signs the request and gives it to the session, unless the call has ended. Once at most. The signed request is
    /// kept nowhere but in the session's task.
    func begin(_ message: CoachOutgoing, key: CoachKey, on transport: ClaudeTransport, in session: URLSession) {
        lock.lock()
        guard case .ready = state else {
            lock.unlock()
            return
        }
        guard let request = try? ClaudeRequest.make(message, key: key) else {
            lock.unlock()
            end(.failure(CoachProviderError.noAnswer))
            return
        }
        let task = session.dataTask(with: request)
        transport.add(task, for: self)
        state = .sent(task)
        hasSent = true
        task.resume()
        lock.unlock()
    }

    /// The first ending counts, decided under the lock: a reply, a failure, or a cancel.
    func end(_ outcome: Outcome) {
        lock.lock()
        if case .ended = state {
            lock.unlock()
            return
        }
        state = .ended(outcome)
        endings += 1
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        waiting?.resume(returning: outcome)
    }

    func reply() async throws -> CoachPaidReply {
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (waiting: CheckedContinuation<Outcome, Never>) -> Void in
                self.wait(waiting)
            }
        } onCancel: {
            self.cancel()
        }
        return try result.get()
    }

    /// From any thread, at any time and more than once: the call ends at once, and the request stops or is never
    /// sent. A request never sent cost nothing.
    func cancel() {
        lock.lock()
        let task: URLSessionDataTask?
        let outcome: Outcome
        switch state {
        case .ended:
            lock.unlock()
            return
        case .ready:
            task = nil
            outcome = .failure(CoachUncharged(CancellationError()))
        case .sent(let sent):
            task = sent
            outcome = .failure(CancellationError())
        }
        state = .ended(outcome)
        endings += 1
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        task?.cancel()
        waiting?.resume(returning: outcome)
    }

    private func wait(_ waiting: CheckedContinuation<Outcome, Never>) {
        lock.lock()
        if case .ended(let outcome) = state {
            lock.unlock()
            waiting.resume(returning: outcome)
            return
        }
        guard self.waiting == nil else {
            // Asked for twice: the first one waits for the reply.
            lock.unlock()
            waiting.resume(returning: .failure(CoachProviderError.noAnswer))
            return
        }
        self.waiting = waiting
        lock.unlock()
    }

    var description: String { "A call to Claude" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}
