import Foundation
import TrainingStore

/// F3-08, the watch: asks the phone for the sets it lost in a restart, holds what comes back until all of it is
/// here, and gives it to the store.
///
/// A question goes out live or not at all: it is never queued, and nothing waits for its answer. Each connection
/// asks anew. The lock is held only to look at the open question, never while something is sent or stored.
final class ReturnedSetsLink: @unchecked Sendable {
    /// The question without an answer yet, where the first one began, and the parts that came since.
    private struct Asked {
        let question: ReturnQuestion
        let start: ReturnPoint
        let held: [WorkoutOperation]
    }

    private let store: AppDatabase
    private let transport: any LinkTransport
    private let nowMs: @Sendable () -> Int64
    private let onEvent: @Sendable (LinkEvent) -> Void
    private let lock = NSLock()
    private var open: Asked?

    init(
        store: AppDatabase, transport: any LinkTransport, nowMs: @escaping @Sendable () -> Int64,
        onEvent: @escaping @Sendable (LinkEvent) -> Void
    ) {
        self.store = store
        self.transport = transport
        self.nowMs = nowMs
        self.onEvent = onEvent
    }

    /// Asks from where the watch's history ends now. An earlier question is dropped, with its parts. A store that
    /// cannot be read asks nothing: the next connection does.
    func ask() {
        guard store.identity.role == .watch, let point = try? store.returnPoint() else { return }
        send(Asked(question: ReturnQuestion(point), start: point, held: []))
    }

    private func send(_ next: Asked) {
        guard transport.isActivated, transport.isReachable,
              let payload = try? LinkWire.encode(.returnQuestion(next.question))
        else { return }
        lock.lock()
        open = next
        lock.unlock()
        transport.send(payload, reply: { [weak self] answer in self?.receive(answer) }, failure: { _ in })
    }

    /// The reply to a question. Anything but the answer to the open one changes nothing.
    private func receive(_ payload: Data?) {
        guard let payload, let message = try? LinkWire.decode(payload), case .returnAnswer(let answer) = message,
              let asked = close(with: answer), !answer.historiesDiffer, let last = answer.operations.last
        else { return }
        let held = asked.held + answer.operations
        if answer.moreFollow {
            send(Asked(question: ReturnQuestion(asked.question.point.moved(to: last)), start: asked.start, held: held))
            return
        }
        do {
            let count = try store.takeReturnedSets(held, at: asked.start, nowMs: nowMs())
            if count > 0 { onEvent(.setsReturned(count)) }
        } catch {
            onEvent(.refused(LinkEngine.describe(error)))
        }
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
