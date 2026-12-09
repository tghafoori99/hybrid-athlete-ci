import Foundation
import TrainingCoach
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// F5-04b: the coach's provider. Each message of the engine is one request, sent once: nothing here retries, since a
// retry would spend money that the meter did not reserve. The key is only in the request's header (CC-T2).

/// Claude, by Anthropic, with the owner's own key.
public final class ClaudeProvider: CoachPaidProvider, @unchecked Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public let info = CoachProviderInfo(id: "anthropic-claude", name: "Claude, by Anthropic")
    /// Claude Opus 5.5 thinks before each reply, and a conversation can take several rounds: three minutes for one,
    /// where the engine's own is one. Every other limit is the engine's.
    public let limits = CoachLimits(time: .seconds(180))
    private let session: URLSession

    /// Nothing is kept on disk: no cache and no cookies.
    public convenience init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.init(session: URLSession(configuration: configuration))
    }

    /// Test seam: a session whose requests a test answers.
    init(session: URLSession) {
        self.session = session
    }

    public func mostCost(of message: CoachOutgoing) -> CoachMoney { ClaudePrices.most(for: message) }

    public func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall {
        let call = ClaudeCall()
        do {
            call.begin(try ClaudeRequest.make(message, key: key), on: session)
        } catch {
            call.finish(.failure(CoachProviderError.noAnswer))
        }
        return call
    }

    public var description: String { info.name }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// One request and its reply.
final class ClaudeCall: CoachPaidCall, @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    typealias Outcome = Result<CoachPaidReply, any Error>

    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var isCancelled = false
    private var hasSent = false
    private var outcome: Outcome?
    private var waiting: CheckedContinuation<Outcome, Never>?

    /// The request was given to the session.
    var isSent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasSent
    }

    /// Sends the request, unless the call was cancelled before. Once at most.
    func begin(_ request: URLRequest, on session: URLSession) {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return }
        guard !hasSent else { return }
        let task = session.dataTask(with: request) {
            (data: Data?, response: URLResponse?, error: (any Error)?) -> Void in
            self.finish(ClaudeAnswer.read(data, response, error))
        }
        self.task = task
        hasSent = true
        task.resume()
    }

    /// The first outcome counts.
    func finish(_ result: Outcome) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        task = nil
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        waiting?.resume(returning: result)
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

    /// From any thread, at any time and more than once: the request stops, or is never sent, and `reply` ends at once.
    func cancel() {
        lock.lock()
        isCancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
        finish(.failure(CancellationError()))
    }

    private func wait(_ waiting: CheckedContinuation<Outcome, Never>) {
        lock.lock()
        if let outcome {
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
