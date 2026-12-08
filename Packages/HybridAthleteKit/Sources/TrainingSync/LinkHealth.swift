import Foundation

// F2 brief A: when to offer pending items again, and what the diagnostic screen says about the
// link. Plain values with an explicit clock, so every rule is checked on a host. The apps only
// sleep until `RetryTimer.dueAtMs` and show `LinkErrorLog`.

extension LinkEvent {
    /// Something did not get through. The retry timer starts or keeps its back-off.
    public var isFailure: Bool {
        switch self {
        case .transportFailed, .queuedTransferFailed, .peerDidNotCommit:
            return true
        case .stateNotPublished:
            return true
        case .planStored, .planAcknowledged:
            return false
        case .committedPing, .acknowledged, .refused, .ingestedOperation, .operationSettled:
            return false
        case .startRequested, .healthAccessReported, .introduced, .setsReturned:
            return false
        }
    }

    /// A ping was acknowledged or an operation applied: the link works. A refused operation is
    /// settled too, but it is not a success, so it neither clears the last error nor resets the
    /// back-off.
    public var isAcknowledgement: Bool {
        switch self {
        case .acknowledged:
            return true
        case .operationSettled(let disposition):
            return disposition == .applied
        case .planAcknowledged:
            return true
        case .planStored, .stateNotPublished:
            return false
        case .committedPing, .peerDidNotCommit, .refused, .transportFailed, .ingestedOperation, .queuedTransferFailed:
            return false
        case .startRequested, .healthAccessReported, .introduced, .setsReturned:
            return false
        }
    }
}

/// Flushes on a timer while the app is active and something is pending: 5 s after a failure,
/// doubling to at most 60 s, back to 5 s after an acknowledgement. Stopped when nothing is
/// pending or the app is not active. It decides only when to offer again; offering is always
/// safe because the receiver commits an item once and answers a repeat with the same receipt.
public struct RetryTimer: Equatable, Sendable {
    public static let firstDelayMs: Int64 = 5_000
    public static let maximumDelayMs: Int64 = 60_000

    public private(set) var isActive = false
    public private(set) var hasPending = false
    /// The wait before the next timed flush.
    public private(set) var delayMs: Int64 = RetryTimer.firstDelayMs
    /// When the next timed flush is due. Nil while the timer is stopped.
    public private(set) var dueAtMs: Int64?

    public init() {}

    /// Starts the timer when the app is active and something is pending; stops it otherwise.
    public mutating func update(isActive: Bool, hasPending: Bool, nowMs: Int64) {
        self.isActive = isActive
        self.hasPending = hasPending
        guard isActive, hasPending else {
            dueAtMs = nil
            return
        }
        if dueAtMs == nil {
            dueAtMs = nowMs + delayMs
        }
    }

    /// A transfer failed: offer again after the current delay.
    public mutating func failed(nowMs: Int64) {
        guard isActive, hasPending else { return }
        dueAtMs = nowMs + delayMs
    }

    /// A receipt arrived: the back-off starts again from the first delay.
    public mutating func acknowledged(nowMs: Int64) {
        delayMs = Self.firstDelayMs
        guard isActive, hasPending else { return }
        dueAtMs = nowMs + delayMs
    }

    /// True when a flush is due now. The next one is then scheduled after twice the delay, at most
    /// the maximum, until an acknowledgement resets it.
    public mutating func fire(nowMs: Int64) -> Bool {
        guard isActive, hasPending, let due = dueAtMs, nowMs >= due else { return false }
        delayMs = min(delayMs * 2, Self.maximumDelayMs)
        dueAtMs = nowMs + delayMs
        return true
    }
}

/// The diagnostic screen's "Last link error": what went wrong and when. Cleared when a later
/// ping is acknowledged or a later operation applied; a refused operation is recorded as an error.
public struct LinkErrorLog: Equatable, Sendable {
    public private(set) var message: String?
    public private(set) var atMs: Int64?

    public init() {}

    public mutating func record(_ event: LinkEvent, nowMs: Int64) {
        switch event {
        case .planAcknowledged:
            self = LinkErrorLog()
        case .planStored:
            break
        case .stateNotPublished(let reason):
            note("plan not published, tried again: \(reason)", nowMs: nowMs)
        case .acknowledged, .operationSettled(.applied):
            message = nil
            atMs = nil
        case .operationSettled(.refused):
            note("refused by the peer: shown as blocked", nowMs: nowMs)
        case .operationSettled(.deferred), .committedPing, .ingestedOperation:
            break
        case .startRequested, .healthAccessReported, .introduced, .setsReturned:
            break
        case .peerDidNotCommit:
            note("peer answered without committing", nowMs: nowMs)
        case .refused(let reason):
            note("refused: \(reason)", nowMs: nowMs)
        case .transportFailed(let reason):
            note("message failed, queued instead: \(reason)", nowMs: nowMs)
        case .queuedTransferFailed(let reason):
            note("queued transfer failed, offered again: \(reason)", nowMs: nowMs)
        }
    }

    /// An error the transport reports outside an engine event, such as a failed activation.
    public mutating func note(_ message: String, nowMs: Int64) {
        self.message = message
        atMs = nowMs
    }
}

/// The retry timer with its flush wired in. The app only sleeps until `dueAtMs` and then calls
/// `fire`; everything else, including that a due timer flushes, is here and tested on a host.
///
/// F3-05: it also wakes for the next introduction of a restored phone, with nothing pending too. The
/// engine decides when that is and how often; such a wake leaves the back-off as it is.
public final class RetryDriver {
    public private(set) var timer = RetryTimer()
    private let flush: () -> Void
    private let hasPending: () -> Bool
    private let msUntilIntroduction: () -> Int64?
    private var introductionAtMs: Int64?

    public init(
        flush: @escaping () -> Void, hasPending: @escaping () -> Bool,
        msUntilIntroduction: @escaping () -> Int64? = { nil }
    ) {
        self.flush = flush
        self.hasPending = hasPending
        self.msUntilIntroduction = msUntilIntroduction
    }

    /// When the app should call `fire` next. Nil while there is nothing to wait for.
    public var dueAtMs: Int64? {
        guard let introductionAtMs else { return timer.dueAtMs }
        return min(introductionAtMs, timer.dueAtMs ?? introductionAtMs)
    }

    private func update(isActive: Bool, nowMs: Int64) {
        timer.update(isActive: isActive, hasPending: hasPending(), nowMs: nowMs)
        introductionAtMs = isActive ? msUntilIntroduction().map { wait -> Int64 in nowMs + wait } : nil
    }

    public func setActive(_ isActive: Bool, nowMs: Int64) { update(isActive: isActive, nowMs: nowMs) }

    public func pendingMayHaveChanged(nowMs: Int64) { update(isActive: timer.isActive, nowMs: nowMs) }

    public func note(_ event: LinkEvent, nowMs: Int64) {
        timer.update(isActive: timer.isActive, hasPending: hasPending(), nowMs: nowMs)
        if event.isAcknowledgement {
            timer.acknowledged(nowMs: nowMs)
        } else if event.isFailure {
            timer.failed(nowMs: nowMs)
        }
        update(isActive: timer.isActive, nowMs: nowMs)
    }

    /// The wait for `dueAtMs` ended: flushes if the timer or an introduction is due, then schedules the next one.
    public func fire(nowMs: Int64) {
        let isIntroductionDue = introductionAtMs.map { dueAtMs -> Bool in nowMs >= dueAtMs } ?? false
        if timer.fire(nowMs: nowMs) || isIntroductionDue {
            flush()
        }
        update(isActive: timer.isActive, nowMs: nowMs)
    }
}
