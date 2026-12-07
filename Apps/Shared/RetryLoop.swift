import Foundation
import TrainingStore
import TrainingSync

/// Sleeps until `RetryDriver.dueAtMs` and calls `fire`. When to flush, and that a due timer
/// flushes, are decided by `RetryDriver`, which is tested on a host; this class only waits. It
/// runs while the app is in front and something is pending or a restored phone is to introduce itself again,
/// never in the background.
@MainActor
final class RetryLoop {
    private let driver: RetryDriver
    private var task: Task<Void, Never>?

    init(
        flush: @escaping () -> Void, hasPending: @escaping () -> Bool, msUntilIntroduction: @escaping () -> Int64?
    ) {
        driver = RetryDriver(flush: flush, hasPending: hasPending, msUntilIntroduction: msUntilIntroduction)
    }

    func setActive(_ isActive: Bool) {
        driver.setActive(isActive, nowMs: WallClock.nowMs())
        schedule()
    }

    func pendingMayHaveChanged() {
        driver.pendingMayHaveChanged(nowMs: WallClock.nowMs())
        schedule()
    }

    func note(_ event: LinkEvent) {
        driver.note(event, nowMs: WallClock.nowMs())
        schedule()
    }

    private func schedule() {
        task?.cancel()
        task = nil
        guard let due = driver.dueAtMs else { return }
        let waitMs = max(0, due - WallClock.nowMs())
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            self?.fired()
        }
    }

    private func fired() {
        driver.fire(nowMs: WallClock.nowMs())
        schedule()
    }
}
