import Foundation
import TrainingStore

/// F3-08, the watch: asks the phone for the sets it lost in a restart, holds what comes back until all of it is
/// here, and gives it to the store.
///
/// A question goes out live or not at all: it is never queued, and nothing waits for its answer. Each connection
/// asks anew, and what an earlier one still had to ask ends with that. The lock is held only to look at the open
/// question, never while something is sent or stored.
final class ReturnedSetsLink: @unchecked Sendable {
    /// The question without an answer yet, where the first one began, and the parts that came since.
    private struct Asked {
        let question: ReturnQuestion
        let start: ReturnPoint
        let held: [WorkoutOperation]
        /// The return it belongs to.
        let generation: Int
    }

    private let store: AppDatabase
    private let transport: any LinkTransport
    private let nowMs: @Sendable () -> Int64
    private let monotonicMs: @Sendable () -> Int64
    private let onEvent: @Sendable (LinkEvent) -> Void
    private let lock = NSLock()
    private var open: Asked?
    /// The newest return. Only its questions go out.
    private var generation = 0
    /// The phone's store that answered a question with nothing. Not asked again until it says once more that it
    /// answers, or the app is opened anew. Kept here only: nothing is written for it.
    private var silentEpoch: UUID?
    /// For tests: runs after `ask` has read the store.
    var onPointRead: (() -> Void)?

    init(
        store: AppDatabase, transport: any LinkTransport, nowMs: @escaping @Sendable () -> Int64,
        monotonicMs: @escaping @Sendable () -> Int64, onEvent: @escaping @Sendable (LinkEvent) -> Void
    ) {
        self.store = store
        self.transport = transport
        self.nowMs = nowMs
        self.monotonicMs = monotonicMs
        self.onEvent = onEvent
    }

    /// Asks from where the watch's history ends now. An earlier question is dropped, with its parts. A store that
    /// cannot be read asks nothing: the next connection does.
    func ask() {
        guard store.identity.role == .watch else { return }
        // Before the store is read: a call that read it earlier than this one can then not take its place.
        lock.lock()
        generation += 1
        let mine = generation
        open = nil
        lock.unlock()
        let point = try? store.returnPoint()
        onPointRead?()
        guard let point, !isSilent(point.phoneEpoch) else { return }
        send(Asked(question: ReturnQuestion(point), start: point, held: [], generation: mine))
    }

    /// The phone said what it takes.
    func heard(_ support: PhoneSupport) {
        if support.kinds.contains(PhoneSupport.returnedSets) {
            lock.lock()
            silentEpoch = nil
            lock.unlock()
        }
        ask()
    }

    private func isSilent(_ epoch: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return silentEpoch == epoch
    }

    private func send(_ next: Asked) {
        guard transport.isActivated, transport.isReachable,
              let payload = try? LinkWire.encode(.returnQuestion(next.question))
        else { return }
        lock.lock()
        let isCurrent = next.generation == generation
        if isCurrent { open = next }
        lock.unlock()
        guard isCurrent else { return }
        transport.send(payload, reply: { [weak self] answer in self?.receive(answer, to: next) }, failure: { _ in })
    }

    /// The reply to a question. Anything but the answer to the open one changes nothing.
    private func receive(_ payload: Data?, to sent: Asked) {
        guard let payload else {
            // A build that does not know the question, or not the store that was asked.
            silence(sent)
            return
        }
        guard let message = try? LinkWire.decode(payload), case .returnAnswer(let answer) = message,
              let asked = close(with: answer), !answer.historiesDiffer, let last = answer.operations.last
        else { return }
        let held = asked.held + answer.operations
        if answer.moreFollow {
            send(Asked(
                question: ReturnQuestion(asked.question.point.moved(to: last)), start: asked.start, held: held,
                generation: asked.generation))
            return
        }
        do {
            let beganMs = monotonicMs()
            let count = try store.takeReturnedSets(held, at: asked.start, nowMs: nowMs())
            if count > 0 { onEvent(.setsReturned(count, tookMs: monotonicMs() - beganMs)) }
        } catch {
            onEvent(.refused(LinkEngine.describe(error)))
        }
    }

    private func silence(_ sent: Asked) {
        lock.lock()
        defer { lock.unlock() }
        guard open?.question == sent.question else { return }
        open = nil
        silentEpoch = sent.start.phoneEpoch
    }

    /// The open question, if this is its answer, from the phone that was asked. It is then answered.
    private func close(with answer: ReturnAnswer) -> Asked? {
        lock.lock()
        defer { lock.unlock() }
        guard let asked = open, asked.question.questionID == answer.questionID,
              asked.start.phoneInstallationID == answer.phoneInstallationID, asked.start.phoneEpoch == answer.phoneEpoch
        else { return nil }
        open = nil
        return asked
    }
}
