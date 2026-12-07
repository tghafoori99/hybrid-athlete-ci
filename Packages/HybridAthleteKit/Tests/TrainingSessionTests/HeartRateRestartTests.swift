import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F3-07c, R1 to R3: what the controller does after "another workout session started" (error 8),
/// through the fake driver. Which session stopped ours, and what HealthKit answers, only a watch
/// can show.
final class HeartRateRestartTests: XCTestCase {
    private let another = SessionError(
        domain: "com.apple.healthkit", code: 8, message: "Another workout session started.", isAnotherWorkout: true)

    /// A process that began with a workout open: recovery found none, and its session, asked for at
    /// 1 000, runs.
    private func relaunched(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> (rig: SessionRig, workoutID: UUID, handle: SessionHandle) {
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID, file: file, line: line)
        rig.controller.beginRecovery()
        rig.controller.handle(.nothingToRecover, nowMs: 1_000)
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle, file: file, line: line)
        rig.controller.handle(.started(handle), nowMs: 1_100)
        XCTAssertEqual(rig.driver.recoveries, 1, file: file, line: line)
        return (rig, workoutID, handle)
    }

    /// Another workout session stops `handle`, which then ends.
    private func stop(_ rig: SessionRig, _ handle: SessionHandle, atMs: Int64) {
        rig.controller.handle(.failed(handle, another), nowMs: atMs)
        rig.ended(handle, nowMs: atMs + 17_000)
    }

    private func logged(_ rig: SessionRig) -> [String] {
        rig.controller.status.sessionLog.map { entry -> String in "\(entry.number) \(entry.event)" }
    }

    // MARK: R1. By itself, once

    func testAfterARelaunchTheHeartRateComesBackByItselfOnce() throws {
        let (rig, workoutID, first) = try relaunched()
        rig.controller.handle(.failed(first, another), nowMs: 34_000)
        XCTAssertTrue(rig.controller.status.isRestarting)
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID), "no notice while it runs")
        XCTAssertFalse(rig.controller.restartHeartRate(workoutID, nowMs: 34_100))
        XCTAssertEqual(rig.driver.recoveries, 1, "not before the stopped session has ended")
        rig.ended(first, nowMs: 51_000)
        XCTAssertEqual(rig.driver.recoveries, 2)
        XCTAssertEqual(rig.controller.status.phase, .recovering)
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID))
        XCTAssertEqual(rig.driver.starts.count, 1, "nothing before the answer")
        try logSet(rig.session, rig.store, reps: 10, nowMs: 51_500)
        XCTAssertEqual(rig.session.screen.loggedSets.count, 1, "logging does not wait")

        rig.controller.handle(.nothingToRecover, nowMs: 52_000)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID, workoutID])
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID), "nor while it starts")
        XCTAssertTrue(rig.driver.releases.isEmpty, "the stopped session's builder stays until the new one runs")
        let second = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.started(second), nowMs: 53_000)
        rig.controller.handle(.metrics(second, heartRate: 120, activeKilocalories: nil), nowMs: 54_000)
        XCTAssertEqual(rig.controller.status.heartRateText, "120")
        XCTAssertFalse(rig.controller.status.isRestarting)
        XCTAssertEqual(rig.runningChanges, [true, false, true])
        XCTAssertEqual(rig.driver.mostLive, 1)
        XCTAssertEqual(logged(rig), [
            "0 recovery: none", "1 start (recovery)", "1 started", "1 failed com.apple.healthkit 8", "1 ended",
            "0 recovery asked", "0 recovery: none", "2 start (automatic restart)", "2 started",
        ])

        // A second failure, also within 120 s: the one automatic restart is used.
        rig.controller.handle(.failed(second, another), nowMs: 60_000)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID), "the button, at once")
        rig.ended(second, nowMs: 61_000)
        XCTAssertEqual(rig.driver.recoveries, 3, "recovery is asked after each")
        rig.controller.handle(.nothingToRecover, nowMs: 62_000)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 63_000))
        XCTAssertEqual(rig.driver.starts.count, 2)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
    }

    func testOnlyAFailureWithin120SecondsOfTheStartRestartsByItself() throws {
        let cases: [(Int64, Int)] = [(0, 2), (120_000, 2), (120_001, 1), (420_000, 1), (-1, 1)]
        for (elapsed, starts) in cases {
            let (rig, workoutID, first) = try relaunched()
            stop(rig, first, atMs: 1_000 + elapsed)
            XCTAssertEqual(rig.driver.recoveries, 2, "asked in every case")
            rig.controller.handle(.nothingToRecover, nowMs: 600_000)
            XCTAssertEqual(rig.driver.starts.count, starts, "\(elapsed) ms")
            XCTAssertEqual(rig.controller.status.offersRestart(for: workoutID), starts == 1, "\(elapsed) ms")
        }
    }

    func testAWorkoutStartedByTheTapInThisProcessNeverRestartsByItself() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        stop(rig, handle, atMs: 10_000)
        XCTAssertEqual(rig.driver.recoveries, 1)
        rig.controller.handle(.nothingToRecover, nowMs: 30_000)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 31_000))
        rig.controller.reconcile(nowMs: 32_000)
        XCTAssertEqual(rig.driver.starts.count, 1, "the person may have started a workout elsewhere")
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
    }

    func testInTheBackgroundTheAutomaticRestartWaitsForTheFront() throws {
        let (rig, workoutID, first) = try relaunched()
        rig.controller.isFrontmost = false
        stop(rig, first, atMs: 34_000)
        XCTAssertEqual(rig.driver.recoveries, 2)
        rig.controller.handle(.nothingToRecover, nowMs: 52_000)
        rig.controller.reconcile(nowMs: 53_000)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 54_000))
        XCTAssertEqual(rig.driver.starts.count, 1)
        rig.controller.isFrontmost = true
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 90_000))
        XCTAssertEqual(rig.driver.starts.count, 2)
        XCTAssertEqual(rig.driver.recoveries, 2)
    }

    func testARecoveredSessionOfTheOpenWorkoutIsAdoptedAndNothingStarts() throws {
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        let old = SessionHandle()
        rig.driver.add(old)
        rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 52_000)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, old))
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertEqual(rig.driver.releases, [first], "recovery has the first use of the samples")
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID))
        XCTAssertTrue(rig.session.workoutSessionIsRunning)
        // The takeover is over: an end without an error is a resume's again.
        rig.ended(old, nowMs: 60_000)
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID), "the old error is not shown again")
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 61_000))
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testARecoveredSessionOfAnotherWorkoutIsHandledAsBeforeAndNothingStartsByItself() throws {
        for namesFinished in [true, false] {
            let folder = try StoreFolder()
            let finished: UUID
            do {
                let rig = try SessionRig(folder: folder)
                finished = try rig.startRunning().0
                try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
                rig.session.closeSummary(nowMs: 5_000)
                try startWorkout(rig.session, rig.store, nowMs: 6_000)
            }
            let rig = try SessionRig(folder: folder)
            let workoutID = try XCTUnwrap(rig.workoutID)
            XCTAssertNotEqual(workoutID, finished)
            rig.settleRecovery(nowMs: 7_000)
            let first = try XCTUnwrap(rig.driver.starts.first?.handle)
            rig.controller.handle(.started(first), nowMs: 7_100)
            stop(rig, first, atMs: 10_000)
            let other = SessionHandle()
            rig.driver.add(other)
            rig.controller.handle(.recovered(other, workoutID: namesFinished ? finished : nil, running: true), nowMs: 28_000)
            XCTAssertEqual(rig.driver.ends.map(\.handle), [other])
            XCTAssertEqual(rig.driver.ends.first?.save?.identity.workoutID, namesFinished ? finished : nil)
            if namesFinished {
                rig.saved(finished, other, nowMs: 29_000)
            } else {
                rig.ended(other, nowMs: 29_000)
            }
            XCTAssertEqual(rig.driver.starts.count, 1, "only none lets one start by itself")
            XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
            // R2 brings it back.
            XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 30_000))
            rig.controller.handle(.nothingToRecover, nowMs: 31_000)
            XCTAssertEqual(rig.driver.starts.count, 2)
            XCTAssertEqual(rig.driver.mostLive, 1)
        }
    }

    func testARecoveryErrorStartsNothingAndTheNextReturnToTheFrontAsksAgain() throws {
        // Fix round 1 (6) of F3-07a holds: only a confirmed none allows a new session.
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        let error = SessionError(domain: "com.apple.healthkit", code: 6, message: "Inaccessible.", isAnotherWorkout: false)
        rig.controller.handle(.recoveryFailed(error), nowMs: 52_000)
        rig.controller.reconcile(nowMs: 52_500)
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertEqual(rig.driver.recoveries, 2)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 60_000))
        XCTAssertEqual(rig.driver.recoveries, 3)
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID))
        rig.controller.handle(.nothingToRecover, nowMs: 61_000)
        XCTAssertEqual(rig.driver.starts.count, 2)
    }

    func testAFailureWhileTheSystemsSessionWasAwaitedRestartsOnceThatBroughtNothing() throws {
        let (rig, workoutID, first) = try relaunched()
        rig.controller.systemAskedToRecover(nowMs: 10_000)
        stop(rig, first, atMs: 11_000)
        XCTAssertEqual(rig.driver.recoveries, 2, "the system's answer comes first")
        XCTAssertEqual(rig.driver.starts.count, 1)
        rig.controller.handle(.nothingToRecover, nowMs: 300_000)
        XCTAssertEqual(rig.driver.recoveries, 3, "then the question after the failure")
        rig.controller.handle(.nothingToRecover, nowMs: 301_000)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID, workoutID], "failed within 120 s")
    }

    func testAStartRefusedForAnotherWorkoutAsksForRecoveryToo() throws {
        let rig = try SessionRig()
        rig.driver.constructionFails = true
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.startFailed(handle, another), nowMs: 700)
        XCTAssertEqual(rig.driver.recoveries, 1)
        rig.controller.handle(.nothingToRecover, nowMs: 800)
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
    }

    // MARK: R2. One tap

    func testOneTapAsksForRecoveryThenStartsOneSessionAndASecondTapDoesNothing() throws {
        let rig = try SessionRig()
        let (workoutID, first) = try rig.startRunning()
        XCTAssertFalse(rig.controller.restartHeartRate(workoutID, nowMs: 900), "no notice, no button")
        stop(rig, first, atMs: 500_000)
        rig.controller.handle(.nothingToRecover, nowMs: 518_000)
        XCTAssertFalse(rig.controller.restartHeartRate(UUID(), nowMs: 519_000))

        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 520_000))
        XCTAssertEqual(rig.driver.recoveries, 2)
        XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID))
        XCTAssertFalse(rig.controller.restartHeartRate(workoutID, nowMs: 520_100))
        rig.controller.handle(.nothingToRecover, nowMs: 521_000)
        XCTAssertFalse(rig.controller.restartHeartRate(workoutID, nowMs: 521_100))
        XCTAssertEqual(rig.driver.recoveries, 2)
        XCTAssertEqual(rig.driver.starts.count, 2)
        XCTAssertEqual(Array(logged(rig).suffix(4)), [
            "0 restart tapped", "0 recovery asked", "0 recovery: none", "2 start (restart tap)",
        ])
        let second = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.started(second), nowMs: 522_000)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, second))
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testATapWhileTheStoppedSessionEndsWaitsForItThenAsksOnce() throws {
        let rig = try SessionRig()
        let (workoutID, first) = try rig.startRunning()
        rig.controller.handle(.failed(first, another), nowMs: 500_000)
        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 501_000))
        XCTAssertFalse(rig.controller.restartHeartRate(workoutID, nowMs: 502_000))
        XCTAssertEqual(rig.driver.recoveries, 0)
        rig.ended(first, nowMs: 517_000)
        XCTAssertEqual(rig.driver.recoveries, 1)
        XCTAssertEqual(rig.driver.starts.count, 1)
        rig.controller.handle(.nothingToRecover, nowMs: 518_000)
        XCTAssertEqual(rig.driver.starts.count, 2)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testATapThatFindsTheWorkoutsSessionAdoptsItAndOneThatFailsCanBeTappedAgain() throws {
        let rig = try SessionRig()
        let (workoutID, first) = try rig.startRunning()
        stop(rig, first, atMs: 500_000)
        rig.controller.handle(.nothingToRecover, nowMs: 518_000)
        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 520_000))
        rig.controller.handle(.recoveryFailed(.failedWithoutError), nowMs: 521_000)
        XCTAssertEqual(rig.driver.starts.count, 1, "an error is not none")
        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 522_000), "the button is back")
        XCTAssertEqual(rig.driver.recoveries, 3)
        let old = SessionHandle()
        rig.driver.add(old)
        rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 523_000)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, old))
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    func testATapThatFindsAnotherSessionStartsOursOnceThatOneEnded() throws {
        let rig = try SessionRig()
        let (workoutID, first) = try rig.startRunning()
        stop(rig, first, atMs: 500_000)
        rig.controller.handle(.nothingToRecover, nowMs: 518_000)
        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 520_000))
        let stray = SessionHandle()
        rig.driver.add(stray)
        rig.controller.handle(.recovered(stray, workoutID: nil, running: true), nowMs: 521_000)
        XCTAssertEqual(rig.driver.starts.count, 1, "not while it exists")
        rig.ended(stray, nowMs: 522_000)
        XCTAssertEqual(rig.driver.starts.count, 2)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    // MARK: R3. One session, one Health workout

    /// The finish left the workout unsaved for the takeover; `Try again` saves it once, with the
    /// stopped session's samples.
    private func assertTryAgainSavesOnce(
        _ rig: SessionRig, _ workoutID: UUID, with handle: SessionHandle, _ state: String, line: UInt = #line
    ) throws {
        guard case .notSaved(let reason)? = try rig.store.healthWorkout(workoutID: workoutID)?.saveState else {
            return XCTFail("\(state): recorded as not saved", line: line)
        }
        XCTAssertTrue(reason.contains("Another workout session started."), "\(state): \(reason)", line: line)
        XCTAssertTrue(rig.driver.saves.isEmpty, state, line: line)
        XCTAssertFalse(rig.driver.releases.contains(handle), state, line: line)
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 900_000), state, line: line)
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [handle], state, line: line)
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: .saved(
            HealthWorkoutMetrics(durationSeconds: 1, averageHeartRate: nil, activeKilocalories: nil))), nowMs: 901_000)
        XCTAssertEqual(rig.driver.saves.count, 1, state, line: line)
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID), state, line: line)
    }

    func testAFinishWhileTheStoppedSessionEndsAsksAndStartsNothing() throws {
        let (rig, workoutID, first) = try relaunched()
        rig.controller.handle(.failed(first, another), nowMs: 34_000)
        try rig.finish(nowMs: 40_000)
        rig.ended(first, nowMs: 51_000)
        XCTAssertEqual(rig.driver.recoveries, 1)
        XCTAssertEqual(rig.driver.starts.count, 1)
        try assertTryAgainSavesOnce(rig, workoutID, with: first, "ending")
    }

    func testAFinishWhileRecoveryIsAskedIsSettledByItsAnswer() throws {
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        try rig.finish(nowMs: 51_500)
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID), "recovery has the first use")
        rig.controller.handle(.nothingToRecover, nowMs: 52_000)
        XCTAssertEqual(rig.driver.starts.count, 1)
        try assertTryAgainSavesOnce(rig, workoutID, with: first, "asking, none")

        let (other, otherID, stopped) = try relaunched()
        stop(other, stopped, atMs: 34_000)
        try other.finish(nowMs: 51_500)
        let old = SessionHandle()
        other.driver.add(old)
        other.controller.handle(.recovered(old, workoutID: otherID, running: true), nowMs: 52_000)
        other.saved(otherID, old, nowMs: 53_000)
        XCTAssertEqual(other.driver.saves.count, 1, "the recovered session saves it")
        XCTAssertEqual(other.driver.ends.last?.save?.finishedAtMs, 51_500)
        XCTAssertEqual(other.driver.releases, [stopped])
        XCTAssertEqual(try other.store.healthWorkout(workoutID: otherID)?.saveState, .saved)
        XCTAssertEqual(other.driver.starts.count, 1)
        XCTAssertTrue(other.driver.live.isEmpty)
    }

    func testAFinishWhileTheRestartWaitsForTheFrontStartsNothingLater() throws {
        let (rig, workoutID, first) = try relaunched()
        rig.controller.isFrontmost = false
        stop(rig, first, atMs: 34_000)
        rig.controller.handle(.nothingToRecover, nowMs: 52_000)
        try rig.finish(nowMs: 60_000)
        rig.controller.isFrontmost = true
        rig.controller.reconcile(nowMs: 61_000)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 62_000))
        XCTAssertEqual(rig.driver.starts.count, 1)
        try assertTryAgainSavesOnce(rig, workoutID, with: first, "waiting")
    }

    func testAFinishWhileTheNewSessionStartsSavesOnceWhetherItRunsOrFails() throws {
        for runs in [true, false] {
            let (rig, workoutID, first) = try relaunched()
            stop(rig, first, atMs: 34_000)
            rig.controller.handle(.nothingToRecover, nowMs: 52_000)
            let second = try XCTUnwrap(rig.driver.starts.last?.handle)
            XCTAssertNotEqual(second, first)
            try rig.finish(nowMs: 52_500)
            if runs {
                rig.controller.handle(.started(second), nowMs: 53_000)
                rig.saved(workoutID, second, nowMs: 54_000)
                XCTAssertEqual(rig.driver.saves.count, 1)
                XCTAssertEqual(rig.driver.releases, [first])
                XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)
            } else {
                stop(rig, second, atMs: 53_000)
                XCTAssertEqual(rig.driver.recoveries, 2, "not asked for a finished workout")
                XCTAssertEqual(rig.driver.releases, [second], "the stopped session's samples are the ones kept")
                try assertTryAgainSavesOnce(rig, workoutID, with: first, "starting, failed")
            }
            XCTAssertEqual(rig.driver.starts.count, 2)
            XCTAssertEqual(rig.driver.mostLive, 1)
        }
    }

    func testARecoveredSessionThatEndsWhileHeldReplacesTheStoppedSessionsBuilder() throws {
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        rig.readFault.set(true)
        let old = SessionHandle()
        rig.driver.add(old)
        rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 52_000)
        XCTAssertEqual(rig.controller.status.phase, .recovering, "held")
        rig.ended(old, nowMs: 53_000)
        rig.readFault.set(false)
        rig.controller.reconcile(nowMs: 54_000)
        XCTAssertEqual(rig.driver.releases, [first], "never left behind")
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
        try rig.finish(nowMs: 60_000)
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [old])
        XCTAssertEqual(rig.driver.saves.count, 1)
    }

    // MARK: Fix round 1

    func testAReplacementThatEndsBeforeItRanSettlesTheWaitingFinish() throws {
        // (1): Finish waits for the starting session, which then reports only `ended`.
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        rig.controller.handle(.nothingToRecover, nowMs: 52_000)
        let second = try XCTUnwrap(rig.driver.starts.last?.handle)
        try rig.finish(nowMs: 52_500)
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID), "the save waits")
        rig.ended(second, nowMs: 53_000)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.driver.releases, [second])
        // Later reports of that session.
        rig.controller.handle(.started(second), nowMs: 53_100)
        rig.controller.handle(.failed(second, another), nowMs: 53_200)
        rig.ended(second, nowMs: 53_300)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertTrue(rig.driver.ends.isEmpty)
        try assertTryAgainSavesOnce(rig, workoutID, with: first, "ended while starting")
        XCTAssertEqual(rig.driver.starts.count, 2)
    }

    func testAnOpenWorkoutsReplacementThatEndsBeforeItRanLeavesTheButton() throws {
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        rig.controller.handle(.nothingToRecover, nowMs: 52_000)
        rig.ended(try XCTUnwrap(rig.driver.starts.last?.handle), nowMs: 53_000)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 54_000), "the automatic restart is used")
        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 55_000))
        rig.controller.handle(.nothingToRecover, nowMs: 56_000)
        XCTAssertEqual(rig.driver.starts.count, 3)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testAFirstSessionThatEndsBeforeItRanIsTriedAgainByAResume() throws {
        let rig = try SessionRig()
        let workoutID = try rig.start()
        rig.ended(try XCTUnwrap(rig.driver.starts.first?.handle), nowMs: 700)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.driver.starts.count, 1, "not by itself")
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 800))
        XCTAssertEqual(rig.driver.starts.count, 2)
    }

    func testAnAdoptedSessionThatFailedIsNotAttachedAgainOnceItEnded() throws {
        // (2): adopted, stopped by error 8, ended, then returned by recovery as ended.
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        let old = SessionHandle()
        rig.driver.add(old)
        rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 52_000)
        stop(rig, old, atMs: 60_000)
        XCTAssertEqual(rig.driver.recoveries, 3)
        let again = SessionHandle()
        rig.controller.handle(.recoveredEnded(again, workoutID: workoutID), nowMs: 78_000)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID), "the button stays")
        XCTAssertEqual(rig.driver.starts.count, 1, "this process did not start the session that failed")
        XCTAssertEqual(rig.driver.forgotten, [again], "it may be the kept one seen again: not discarded")
        XCTAssertEqual(rig.driver.releases, [first])
        try rig.finish(nowMs: 80_000)
        try assertTryAgainSavesOnce(rig, workoutID, with: old, "returned as ended")
    }

    func testOurStoppedSessionReturnedAsEndedCountsAsNone() throws {
        let (rig, workoutID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        rig.controller.handle(.recoveredEnded(SessionHandle(), workoutID: workoutID), nowMs: 52_000)
        XCTAssertEqual(rig.driver.starts.count, 2, "the one automatic restart")
        XCTAssertTrue(rig.driver.releases.isEmpty)
    }

    func testAnEndedSessionOfNoWorkoutIsGoneAtOnceAndOnlyATapStartsOurs() throws {
        // (2): no second end is waited for.
        for tapped in [false, true] {
            let (rig, workoutID, first) = try relaunched()
            rig.controller.handle(.failed(first, another), nowMs: tapped ? 300_000 : 34_000)
            if tapped { XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 301_000)) }
            rig.ended(first, nowMs: 320_000)
            rig.controller.handle(.recoveredEnded(SessionHandle(), workoutID: nil), nowMs: 321_000)
            XCTAssertTrue(rig.driver.ends.isEmpty)
            XCTAssertEqual(rig.driver.starts.count, tapped ? 2 : 1)
            XCTAssertEqual(rig.controller.status.offersRestart(for: workoutID), !tapped)
        }
    }

    func testAnEndedSessionOfAFinishedWorkoutStillSavesItOnce() throws {
        // At launch: its own builder.
        let folder = try StoreFolder()
        let workoutID: UUID
        do {
            let rig = try SessionRig(folder: folder)
            workoutID = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        for unreadable in [true, false] {
            let rig = try SessionRig(folder: folder)
            rig.controller.beginRecovery()
            let old = SessionHandle()
            rig.readFault.set(unreadable)
            rig.controller.handle(.recoveredEnded(old, workoutID: workoutID), nowMs: 5_000)
            XCTAssertEqual(rig.controller.status.phase, .idle, "no end is waited for")
            if unreadable {
                XCTAssertTrue(rig.driver.saves.isEmpty, "the next read decides")
                rig.readFault.set(false)
                rig.controller.reconcile(nowMs: 5_500)
            }
            XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [old])
            XCTAssertEqual(rig.driver.builderSaves.first?.save.finishedAtMs, 4_000)
            XCTAssertEqual(rig.driver.saves.count, 1)
            XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID), "it saves")
        }

        // Finished while recovery is asked: the builder kept here, which holds its samples.
        let (rig, stoppedID, first) = try relaunched()
        stop(rig, first, atMs: 34_000)
        try rig.finish(nowMs: 51_500)
        rig.controller.handle(.recoveredEnded(SessionHandle(), workoutID: stoppedID), nowMs: 52_000)
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [first])
        rig.controller.handle(.saveFinished(workoutID: stoppedID, handle: first, result: .saved(
            HealthWorkoutMetrics(durationSeconds: 1, averageHeartRate: nil, activeKilocalories: nil))), nowMs: 53_000)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: stoppedID)?.saveState, .saved)
        XCTAssertEqual(rig.driver.saves.count, 1)
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    func testAnEndedSessionOfTheOpenWorkoutAtLaunchLeavesItsBuilderUntilANewSessionRuns() throws {
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        let old = SessionHandle()
        rig.controller.handle(.recoveredEnded(old, workoutID: workoutID), nowMs: 1_000)
        let new = try XCTUnwrap(rig.driver.starts.first?.handle)
        XCTAssertEqual(rig.controller.status.phase, .starting(workoutID, new))
        XCTAssertTrue(rig.driver.releases.isEmpty)
        rig.controller.handle(.started(new), nowMs: 1_100)
        XCTAssertEqual(rig.driver.releases, [old])
    }

    func testASystemAnswerThatDoesNotReplaceOursLeavesItsFailureStanding() throws {
        // (3): a tap start, the system's call, error 8 and the end, then an answer that is not
        // the open workout's running session.
        for ended in [false, true] {
            let rig = try SessionRig()
            let (workoutID, ours) = try rig.startRunning()
            rig.controller.systemAskedToRecover(nowMs: 2_000)
            rig.controller.handle(.failed(ours, another), nowMs: 2_100)
            rig.ended(ours, nowMs: 2_200)
            let nameless = SessionHandle()
            if ended {
                rig.controller.handle(.recoveredEnded(nameless, workoutID: nil), nowMs: 2_300)
            } else {
                rig.driver.add(nameless)
                rig.controller.handle(.recovered(nameless, workoutID: nil, running: true), nowMs: 2_300)
                XCTAssertEqual(rig.driver.recoveries, 1, "not while it exists")
                rig.ended(nameless, nowMs: 2_400)
            }
            XCTAssertEqual(rig.driver.recoveries, 2, "R1 asks once")
            rig.controller.handle(.nothingToRecover, nowMs: 2_500)
            XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 2_600))
            XCTAssertEqual(rig.driver.starts.count, 1, "a tap start never restarts by itself")
            XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
        }
    }

    func testASystemSessionOfAFinishedWorkoutEndsBeforeOursIsLookedFor() throws {
        // (3), with the session the system brought back still saving.
        let folder = try StoreFolder()
        let finished: UUID
        do {
            let rig = try SessionRig(folder: folder)
            finished = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.settleRecovery(nowMs: 6_000)
        rig.session.closeSummary(nowMs: 6_500)
        let workoutID = try rig.start(nowMs: 7_000)
        let ours = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.started(ours), nowMs: 7_200)
        rig.controller.systemAskedToRecover(nowMs: 8_000)
        rig.controller.handle(.failed(ours, another), nowMs: 8_100)
        rig.ended(ours, nowMs: 8_200)
        let old = SessionHandle()
        rig.driver.add(old)
        rig.controller.handle(.recovered(old, workoutID: finished, running: true), nowMs: 8_300)
        XCTAssertEqual(rig.driver.ends.last?.save?.identity.workoutID, finished)
        XCTAssertEqual(rig.driver.recoveries, 2, "the launch's and the system's")
        rig.saved(finished, old, nowMs: 8_400)
        XCTAssertEqual(rig.driver.recoveries, 3)
        rig.controller.handle(.nothingToRecover, nowMs: 8_500)
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testAReadThatFailsAtTheFailureDoesNotCancelTheRestart() throws {
        // (4): readable again at `ended`, or only at a later reconcile.
        for atReconcile in [false, true] {
            let (rig, _, first) = try relaunched()
            rig.failingReads.names = ["active"]
            rig.controller.handle(.failed(first, another), nowMs: 34_000)
            if !atReconcile { rig.failingReads.names = [] }
            rig.ended(first, nowMs: 51_000)
            if atReconcile {
                XCTAssertEqual(rig.driver.recoveries, 1, "not known to be open")
                rig.failingReads.names = []
                rig.controller.reconcile(nowMs: 51_500)
            }
            XCTAssertEqual(rig.driver.recoveries, 2)
            rig.controller.handle(.nothingToRecover, nowMs: 52_000)
            XCTAssertEqual(rig.driver.starts.count, 2)
        }

        // Finished by the time the store reads again.
        let (rig, workoutID, first) = try relaunched()
        rig.failingReads.names = ["active"]
        rig.controller.handle(.failed(first, another), nowMs: 34_000)
        try rig.finish(nowMs: 40_000)
        rig.failingReads.names = []
        rig.ended(first, nowMs: 51_000)
        rig.controller.reconcile(nowMs: 51_500)
        XCTAssertEqual(rig.driver.recoveries, 1)
        try assertTryAgainSavesOnce(rig, workoutID, with: first, "unreadable at the failure")
    }
}
