import Foundation
import XCTest
import TrainingSession
import TrainingSync
@testable import TrainingStore

/// A7: the device test for after the release, run end to end on two stores. The watch's screen
/// state drives the commands, every committed command flushes the link engine as the app does, and
/// an in-process transport stands in for WatchConnectivity. It shows the logic, not the devices.
final class DeviceSequenceTests: XCTestCase {
    private struct Devices {
        let folder: StoreFolder
        let watch: AppDatabase
        let phone: AppDatabase
        let session: WatchSession
        let watchLink: LinkEngine
        let phoneLink: LinkEngine
        let toPhone: FakeTransport
        let toWatch: FakeTransport
    }

    private func makeDevices() throws -> Devices {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let toPhone = FakeTransport()
        let toWatch = FakeTransport()
        let watchLink = LinkEngine(store: watch, transport: toPhone, nowMs: { 700 })
        let phoneLink = LinkEngine(store: phone, transport: toWatch, nowMs: { 800 })
        toPhone.peer = phoneLink
        toWatch.peer = watchLink
        let session = WatchSession(store: watch, nowMs: 100)
        session.onCommitted = { watchLink.flush() }
        return Devices(
            folder: folder, watch: watch, phone: phone, session: session, watchLink: watchLink, phoneLink: phoneLink,
            toPhone: toPhone, toWatch: toWatch)
    }

    private func phoneCard(_ devices: Devices, file: StaticString = #filePath, line: UInt = #line) throws -> PhoneWorkoutCard {
        guard case .workout(let card) = PhoneWorkoutDisplay.make(try devices.phone.latestWorkoutRead()) else {
            XCTFail("the phone shows no workout", file: file, line: line)
            throw StoreError.invalid("no workout")
        }
        return card
    }

    /// Both devices show the same numbers, from their own stores.
    private func assertBothShow(
        _ devices: Devices, volume: String, reps: [Int64], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let workoutID = try XCTUnwrap(devices.session.screen.workoutID, file: file, line: line)
        XCTAssertTrue(try devices.watch.pendingOperations().isEmpty, "everything acknowledged", file: file, line: line)
        XCTAssertEqual(try devices.phone.summary(workoutID: workoutID), try devices.watch.summary(workoutID: workoutID),
                       file: file, line: line)
        let card = try phoneCard(devices, file: file, line: line)
        XCTAssertEqual(card.volumeText, volume, file: file, line: line)
        XCTAssertEqual(card.sets.map(\.reps), reps, file: file, line: line)
        XCTAssertEqual(card.completeness, .complete, file: file, line: line)
        XCTAssertEqual(devices.session.screen.volumeGramReps.map(DisplayText.volume), volume, file: file, line: line)
        XCTAssertEqual(devices.session.screen.loggedSets.map(\.reps), reps, file: file, line: line)
    }

    func testDeviceSequenceGivesTheSameVolumeOnBothDevicesAtEveryStep() throws {
        let devices = try makeDevices()
        let session = devices.session
        XCTAssertEqual(PhoneWorkoutDisplay.make(try devices.phone.latestWorkoutRead()), .waitingForWatch(updatesWaiting: 0))

        try startWorkout(session, devices.watch, nowMs: 1_000)
        try logSet(session, devices.watch, reps: 10, nowMs: 10_000)

        // The phone app is closed for the second set: the operation waits in the queue.
        devices.toPhone.reachable = false
        devices.toWatch.reachable = false
        try logSet(session, devices.watch, reps: 9, nowMs: 200_000)
        XCTAssertEqual(session.screen.status, .saved, "saved on the watch, whatever the phone does")
        XCTAssertEqual(devices.toPhone.queuedPayloads.count, 1)
        XCTAssertEqual(try phoneCard(devices).sets.map(\.reps), [10], "the phone shows only what it holds")
        XCTAssertEqual(try devices.watch.pendingOperations().count, 1)

        // The phone app opens: the queue is delivered and the receipt comes back.
        devices.toPhone.reachable = true
        devices.toWatch.reachable = true
        devices.toPhone.deliverQueued()
        devices.toWatch.deliverQueued()

        try logSet(session, devices.watch, reps: 8, nowMs: 400_000)
        try assertBothShow(devices, volume: "1,512 kg·reps", reps: [10, 9, 8])

        // Correct the third set to 7.
        let third = try loggedSet(session, 2)
        session.openEditor(attemptID: third.attemptID)
        session.focus(.reps)
        session.setCrownValue(7)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: devices.watch, nowMs: 500_000)
        try assertBothShow(devices, volume: "1,456 kg·reps", reps: [10, 9, 7])

        // Undo it: remove the third set.
        session.openEditor(attemptID: third.attemptID)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: devices.watch, nowMs: 600_000)
        try assertBothShow(devices, volume: "1,064 kg·reps", reps: [10, 9])
        XCTAssertEqual(session.screen.progression, ["INCOMPLETE_SESSION"])

        // Finish, and read both screens.
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: devices.watch, nowMs: 700_000)
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertTrue(try devices.watch.pendingOperations().isEmpty)
        let card = try phoneCard(devices)
        XCTAssertEqual(session.screen.summary, try devices.phone.summary(workoutID: workoutID))
        XCTAssertTrue(card.isFinished)
        XCTAssertEqual(card.volumeText, "1,064 kg·reps")
        XCTAssertEqual(card.totalReps, 19)
        XCTAssertEqual(card.progressionNote, DisplayText.progression("INCOMPLETE_SESSION"))
        XCTAssertEqual(card.completeness, .complete)
        XCTAssertEqual(try devices.phone.syncStatus().refusedCount, 0)
    }

    /// A6 with the screen in the loop: a set saved while its queued transfer fails reaches the
    /// phone without anyone touching the watch, and is applied once.
    func testASetWhoseQueuedTransferFailedIsOfferedAgainAndAppliedOnce() throws {
        let devices = try makeDevices()
        let session = devices.session
        devices.toPhone.reachable = false
        devices.toWatch.reachable = false
        try startWorkout(session, devices.watch, nowMs: 1_000)
        try logSet(session, devices.watch, reps: 10, nowMs: 10_000)
        XCTAssertEqual(devices.toPhone.queuedPayloads.count, 2)

        // Both transfers are delivered, but the system reports them as failed anyway.
        devices.toPhone.deliverQueued()
        devices.watchLink.queuedTransferFailed("couldn't communicate with a helper application")
        XCTAssertEqual(devices.toPhone.queuedPayloads.count, 2, "offered again without user action")

        // On the retry timer the queue is delivered again; the phone applies nothing twice.
        var timer = RetryTimer()
        timer.update(isActive: true, hasPending: devices.watchLink.hasPendingWork(), nowMs: 20_000)
        timer.failed(nowMs: 20_000)
        XCTAssertFalse(timer.fire(nowMs: 24_999))
        XCTAssertTrue(timer.fire(nowMs: 25_000))
        devices.watchLink.flush()
        devices.toPhone.deliverQueued()
        devices.toWatch.deliverQueued()
        XCTAssertFalse(devices.watchLink.hasPendingWork())
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        XCTAssertEqual(try devices.phone.summary(workoutID: workoutID).dataRevision, 2, "start and set, each applied once")
        XCTAssertEqual(try devices.phone.summary(workoutID: workoutID), try devices.watch.summary(workoutID: workoutID))
        timer.update(isActive: true, hasPending: devices.watchLink.hasPendingWork(), nowMs: 30_000)
        XCTAssertNil(timer.dueAtMs, "the timer stops when nothing is pending")
    }
}
