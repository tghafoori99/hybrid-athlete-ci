import Foundation
import XCTest
import TrainingSync

/// A6 and watch item 7: when pending items are offered again on a timer, and what the diagnostic
/// screen says about the last link error.
final class LinkHealthTests: XCTestCase {
    func testRetryWaitsFiveSecondsAfterAFailureDoublesToSixtyAndResetsOnAcknowledgement() throws {
        var timer = RetryTimer()
        timer.update(isActive: true, hasPending: false, nowMs: 0)
        XCTAssertNil(timer.dueAtMs, "nothing pending, no timer")
        timer.update(isActive: true, hasPending: true, nowMs: 0)
        XCTAssertEqual(timer.dueAtMs, 5_000)
        timer.failed(nowMs: 1_000)
        XCTAssertEqual(timer.dueAtMs, 6_000, "5 s after the failure")
        XCTAssertFalse(timer.fire(nowMs: 5_999))

        var now: Int64 = 6_000
        var waits: [Int64] = []
        for _ in 0..<6 {
            XCTAssertTrue(timer.fire(nowMs: now))
            let due = try XCTUnwrap(timer.dueAtMs)
            waits.append(due - now)
            now = due
        }
        XCTAssertEqual(waits, [10_000, 20_000, 40_000, 60_000, 60_000, 60_000])

        timer.failed(nowMs: now)
        XCTAssertEqual(timer.dueAtMs, now + 60_000, "still backed off while nothing is acknowledged")
        timer.acknowledged(nowMs: now)
        XCTAssertEqual(timer.delayMs, 5_000)
        XCTAssertEqual(timer.dueAtMs, now + 5_000)

        timer.update(isActive: true, hasPending: false, nowMs: now)
        XCTAssertNil(timer.dueAtMs, "stopped when nothing is pending")
        XCTAssertFalse(timer.fire(nowMs: now + 100_000))

        timer.update(isActive: false, hasPending: true, nowMs: now)
        XCTAssertNil(timer.dueAtMs, "stopped while the app is not active")
        timer.failed(nowMs: now)
        XCTAssertNil(timer.dueAtMs)
        XCTAssertFalse(timer.fire(nowMs: now + 100_000))
        timer.update(isActive: true, hasPending: true, nowMs: now)
        XCTAssertEqual(timer.dueAtMs, now + 5_000)
    }

    func testEventsAreSortedIntoFailuresAndAcknowledgements() {
        let failures: [LinkEvent] = [.transportFailed("x"), .queuedTransferFailed("y"), .peerDidNotCommit]
        let acknowledgements: [LinkEvent] = [.acknowledged, .operationSettled(.applied)]
        // A refused operation is settled, but it is no sign that the link works.
        let neither: [LinkEvent] = [
            .committedPing, .refused("z"), .ingestedOperation(.applied), .operationSettled(.refused),
            .operationSettled(.deferred), .setsReturned(3, tookMs: 40),
        ]
        XCTAssertTrue(failures.allSatisfy { $0.isFailure && !$0.isAcknowledgement })
        XCTAssertTrue(acknowledgements.allSatisfy { $0.isAcknowledgement && !$0.isFailure })
        XCTAssertTrue(neither.allSatisfy { !$0.isAcknowledgement && !$0.isFailure })
    }

    func testLastLinkErrorKeepsItsTimeAndIsClearedByALaterAcknowledgement() {
        var log = LinkErrorLog()
        XCTAssertNil(log.message)
        log.record(.transportFailed("timed out"), nowMs: 1_000)
        XCTAssertEqual(log.message, "message failed, queued instead: timed out")
        XCTAssertEqual(log.atMs, 1_000)
        log.record(.committedPing, nowMs: 2_000)
        log.record(.ingestedOperation(.applied), nowMs: 2_500)
        log.record(.setsReturned(3, tookMs: 40), nowMs: 2_600)
        XCTAssertEqual(log.atMs, 1_000, "a received item does not clear it")
        log.record(.queuedTransferFailed("couldn't communicate with a helper application"), nowMs: 3_000)
        XCTAssertEqual(log.message, "queued transfer failed, offered again: couldn't communicate with a helper application")
        XCTAssertEqual(log.atMs, 3_000)
        log.record(.operationSettled(.refused), nowMs: 3_500)
        XCTAssertEqual(log.message, "refused by the peer: shown as blocked", "a refusal is not a success")
        XCTAssertEqual(log.atMs, 3_500)
        log.record(.operationSettled(.deferred), nowMs: 3_600)
        XCTAssertEqual(log.atMs, 3_500)
        log.record(.operationSettled(.applied), nowMs: 4_000)
        XCTAssertNil(log.message)
        XCTAssertNil(log.atMs)
        log.note("activation failed", nowMs: 5_000)
        XCTAssertEqual(log.atMs, 5_000)
        log.record(.acknowledged, nowMs: 6_000)
        XCTAssertNil(log.message)
        XCTAssertNil(log.atMs)
    }

    func testARefusedOperationDoesNotResetTheBackOff() {
        var pending = true
        let driver = RetryDriver(flush: {}, hasPending: { pending })
        driver.setActive(true, nowMs: 0)
        driver.note(.transportFailed("x"), nowMs: 0)
        driver.fire(nowMs: 5_000)
        XCTAssertEqual(driver.timer.delayMs, 10_000)
        driver.note(.operationSettled(.refused), nowMs: 6_000)
        XCTAssertEqual(driver.timer.delayMs, 10_000, "still backed off")
        driver.note(.operationSettled(.applied), nowMs: 7_000)
        XCTAssertEqual(driver.timer.delayMs, 5_000, "an applied operation resets it")
        pending = false
        driver.pendingMayHaveChanged(nowMs: 8_000)
        XCTAssertNil(driver.dueAtMs)
    }

    /// The app sleeps until `dueAtMs` and calls `fire`; a due timer must flush.
    func testTheRetryDriverFlushesWhenTheTimerIsDueAndNotBefore() {
        var flushes: [Int64] = []
        var now: Int64 = 0
        let driver = RetryDriver(flush: { flushes.append(now) }, hasPending: { true })
        driver.setActive(true, nowMs: 0)
        XCTAssertEqual(driver.dueAtMs, 5_000)
        now = 4_000
        driver.fire(nowMs: now)
        XCTAssertEqual(flushes, [], "not due yet")
        XCTAssertEqual(driver.dueAtMs, 5_000)
        now = 5_000
        driver.fire(nowMs: now)
        XCTAssertEqual(flushes, [5_000])
        XCTAssertEqual(driver.dueAtMs, 15_000)
        now = 15_000
        driver.fire(nowMs: now)
        XCTAssertEqual(flushes, [5_000, 15_000])
        driver.setActive(false, nowMs: 16_000)
        XCTAssertNil(driver.dueAtMs, "stopped in the background")
        driver.fire(nowMs: 100_000)
        XCTAssertEqual(flushes, [5_000, 15_000])
    }
}
