import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// A8 (amendment of 2 December; fix round 2 of 2 December; F3-01b fix round 3 of 3 December):
/// the end of a rest is announced once. With the app in front the app plays the haptic at zero,
/// whatever the setting, and removes the system's request (fix round 4: one buzz per rest). Allowed:
/// the scheduled notification is also the buzz when the app is not in front. Not allowed: no
/// notification. The notification is withdrawn before a log, void or finish starts and put back
/// from the store when it completes; a skipped rest is never announced. The notification centre
/// and the durable skip record are fakes here: host tests only, no device.
final class RestAlertTests: XCTestCase {
    private func expectedAlert(_ session: WatchSession, file: StaticString = #filePath, line: UInt = #line) throws -> ScheduledRestAlert {
        let rest = try XCTUnwrap(session.screen.rest, "no rest on screen", file: file, line: line)
        return ScheduledRestAlert(rest: rest.key)
    }

    /// A session whose scheduler reports back the way the app's adapter does.
    private func makeSession(
        _ store: AppDatabase, _ scheduler: FakeScheduler, permission: NotificationPermission = .granted,
        skipped: MemorySkippedRestStore = MemorySkippedRestStore(), nowMs: Int64 = 100
    ) -> WatchSession {
        let session = WatchSession(
            store: store, alerts: RestAlerts(scheduler: scheduler, permission: permission, skipped: skipped), nowMs: nowMs)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        return session
    }

    /// Ticks once a second from `from` to `to` with the app active and counts the in-app haptics.
    private func haptics(_ session: WatchSession, from: Int64, to: Int64) -> Int {
        var count = 0
        var now = from
        while now <= to {
            if session.tickRest(nowMs: now, appIsActive: true) { count += 1 }
            now += 1_000
        }
        return count
    }

    // MARK: Scheduling follows the store

    func testTheAlertFollowsTheStoreOnConfirmReplaceVoidAndFinish() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        XCTAssertEqual(scheduler.alerts, [], "no rest yet")

        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(scheduler.alerts, [try expectedAlert(session)], "scheduled when the set commits")
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_120_000])

        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertEqual(scheduler.alerts, [try expectedAlert(session)], "the next set replaces it; never two")
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_320_000])

        // Removing an earlier set leaves the running rest and its alert in place.
        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: store, nowMs: 1_210_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_320_000])

        // Logging the open slot and undoing it: the void clears its rest and the alert goes.
        try logSet(session, store, reps: 8, nowMs: 1_400_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_520_000])
        try runCommand(session, session.beginUndo(armedUndoKey(session), nowMs: 0), on: store, nowMs: 1_410_000)
        XCTAssertEqual(scheduler.alerts, [], "cancelled with the void of its set")

        // Finishing clears the rest and the alert.
        try logSet(session, store, reps: 8, nowMs: 1_600_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_720_000])
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 1_610_000)
        XCTAssertEqual(scheduler.alerts, [], "cancelled by finishing")
    }

    func testReconcileAfterARelaunchLeavesExactlyTheAlertForTheStoredRest() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let first = makeSession(store, FakeScheduler())
        try startWorkout(first, store)
        try logSet(first, store, reps: 10, nowMs: 1_000_000)
        let wanted = try expectedAlert(first)

        // Relaunched 50 s later; the system holds nothing (it lost the alert).
        let scheduler = FakeScheduler()
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = makeSession(reopened, scheduler, nowMs: 1_050_000)
        relaunched.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_050_000)
        XCTAssertEqual(scheduler.alerts, [wanted], "a future rest gets its alert back")
        let calls = scheduler.scheduleCalls
        relaunched.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_051_000)
        XCTAssertEqual(scheduler.scheduleCalls, calls, "the right alert is left alone")

        // A leftover for another time, for no rest, or under another identifier is removed.
        scheduler.preload(ScheduledRestAlert(identifier: RestAlerts.identifier, fireAtMs: 5))
        scheduler.preload(ScheduledRestAlert(identifier: "hybrid.rest-over.old", fireAtMs: 1_120_000))
        relaunched.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_052_000)
        XCTAssertEqual(scheduler.alerts, [wanted])

        // A past deadline: none.
        relaunched.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_120_000)
        XCTAssertEqual(scheduler.alerts, [])

        // No deadline at all: a store with no workout leaves nothing pending.
        let emptyScheduler = FakeScheduler()
        emptyScheduler.preload(ScheduledRestAlert(identifier: RestAlerts.identifier, fireAtMs: 9_000_000))
        let empty = try folder.open("other-watch", .watch)
        let fresh = makeSession(empty, emptyScheduler)
        fresh.returnedToForeground(permission: .granted, pending: emptyScheduler.alerts, nowMs: 100)
        XCTAssertEqual(emptyScheduler.alerts, [])
    }

    // MARK: One mechanism, chosen by the setting

    func testWithNotificationsAllowedTheAppBuzzesInFrontAndTheNotificationStaysScheduled() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        XCTAssertEqual(session.restBuzz, .notification)
        try startWorkout(session, store)

        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(scheduler.requests.map(\.alert), [try expectedAlert(session)], "one request for the rest")
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_060_000)
        XCTAssertEqual(scheduler.alerts.count, 1, "the notification stays scheduled while in front")
        XCTAssertEqual(haptics(session, from: 1_110_000, to: 1_125_000), 1, "fix round 3, a: the app buzzes in front")
        XCTAssertEqual(scheduler.alerts, [], "fix round 4, a: the app's buzz removes the system request")

        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertEqual(scheduler.scheduleCalls, 2, "exactly one request per rest")
        XCTAssertEqual(scheduler.alerts.count, 1)
        XCTAssertEqual(haptics(session, from: 1_310_000, to: 1_325_000), 1)
    }

    func testWithoutNotificationsTheInAppHapticIsTheOnlyBuzz() throws {
        for permission in [NotificationPermission.denied, .notDetermined] {
            let folder = try StoreFolder()
            let store = try folder.open("watch", .watch)
            let scheduler = FakeScheduler()
            let session = makeSession(store, scheduler, permission: permission)
            XCTAssertEqual(session.restBuzz, .inApp)
            try startWorkout(session, store)
            try logSet(session, store, reps: 10, nowMs: 1_000_000)
            XCTAssertEqual(haptics(session, from: 1_110_000, to: 1_125_000), 1, "one haptic at zero")
            try logSet(session, store, reps: 9, nowMs: 1_200_000)
            XCTAssertEqual(haptics(session, from: 1_310_000, to: 1_325_000), 1)
            session.returnedToForeground(permission: permission, pending: scheduler.alerts, nowMs: 1_330_000)
            XCTAssertEqual(scheduler.scheduleCalls, 0, "no notification exists in this mode")
            XCTAssertEqual(scheduler.alerts, [])
        }
    }

    func testDeniedPermissionShowsTheHint() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler(), permission: .denied)
        XCTAssertEqual(session.screen.restAlertHint, "Turn on notifications to be buzzed when rest ends")
        let started = try runCommand(session, session.beginStart(), on: store, nowMs: 500)
        XCTAssertFalse(started.askForNotificationPermission, "the person already answered")
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(session.screen.restAlertHint, RestAlerts.deniedHint)
    }

    func testAPermissionChangeDuringARestConvergesOnTheOtherMechanismAtTheNextReturn() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler, permission: .denied)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(scheduler.alerts, [])

        // Notifications turned on in Settings during the rest: the notification is scheduled; in
        // front the app still buzzes (fix round 3, a).
        XCTAssertFalse(session.tickRest(nowMs: 1_029_000, appIsActive: true))
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_030_000)
        XCTAssertEqual(scheduler.alerts, [try expectedAlert(session)])
        XCTAssertNil(session.screen.restAlertHint)
        XCTAssertEqual(haptics(session, from: 1_031_000, to: 1_125_000), 1)

        // And off again during the next rest: the notification goes, the haptic takes over.
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertEqual(scheduler.alerts.count, 1)
        session.returnedToForeground(permission: .denied, pending: scheduler.alerts, nowMs: 1_240_000)
        XCTAssertEqual(scheduler.alerts, [])
        XCTAssertEqual(session.screen.restAlertHint, RestAlerts.deniedHint)
        XCTAssertEqual(haptics(session, from: 1_241_000, to: 1_325_000), 1)
    }

    func testAnOlderPermissionReadNeverOverwritesANewerOne() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler, permission: .denied)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)

        // Two returns to the foreground; the second read answers first.
        let older = session.beginNotificationRead()
        let newer = session.beginNotificationRead()
        session.notificationsRead(newer, permission: .granted, pending: scheduler.alerts, nowMs: 1_010_000)
        XCTAssertEqual(scheduler.alerts.count, 1)
        session.notificationsRead(older, permission: .denied, pending: scheduler.alerts, nowMs: 1_011_000)
        XCTAssertEqual(session.restBuzz, .notification, "the older answer is ignored")
        XCTAssertEqual(scheduler.alerts.count, 1)
        XCTAssertNil(session.screen.restAlertHint)
    }

    func testARefusedAlertIsShownOnTheRestScreenAndHandedOverAgainAtTheNextReconcile() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        scheduler.refuseAdds = "too many pending requests"
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(scheduler.alerts, [])
        XCTAssertEqual(
            session.screen.restAlertHint, "The end-of-rest buzz could not be scheduled: too many pending requests")
        XCTAssertEqual(session.screen.status, .saved, "the set itself is saved")

        scheduler.refuseAdds = nil
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_010_000)
        XCTAssertEqual(scheduler.alerts, [try expectedAlert(session)], "handed over again")
        XCTAssertNil(session.screen.restAlertHint)
    }

    func testALateReportForAnEarlierHandOverIsIgnored() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)

        // The first rest's add is refused, but the report is slow.
        scheduler.holdReports = true
        scheduler.refuseAdds = "busy"
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        // The next set's add is accepted at once.
        scheduler.holdReports = false
        scheduler.refuseAdds = nil
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertNil(session.screen.restAlertHint)

        scheduler.deliverHeldReports()
        XCTAssertNil(session.screen.restAlertHint, "a failure for an earlier hand-over changes nothing")
    }

    func testPermissionIsAskedOnceWhenTheFirstWorkoutStartsAndAGrantCoversTheRunningRest() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler, permission: .notDetermined)
        XCTAssertNil(session.screen.restAlertHint, "nothing is asked or shown at launch")
        let first = try runCommand(session, session.beginStart(), on: store, nowMs: 500)
        XCTAssertTrue(first.askForNotificationPermission)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(scheduler.alerts, [], "not allowed yet")

        // The app reads the setting again after the person answered.
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_010_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_120_000], "the running rest is covered once allowed")
        XCTAssertNil(session.screen.restAlertHint)

        session.returnedToForeground(permission: .notDetermined, pending: scheduler.alerts, nowMs: 1_020_000)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 1_030_000)
        session.closeSummary(nowMs: 1_040_000)
        let second = try runCommand(session, session.beginStart(), on: store, nowMs: 1_050_000)
        XCTAssertFalse(second.askForNotificationPermission, "asked once only")

        session.returnedToForeground(permission: .denied, pending: scheduler.alerts, nowMs: 1_060_000)
        XCTAssertEqual(session.screen.restAlertHint, RestAlerts.deniedHint)
    }

    // MARK: Cancel first, put back from the store

    func testALogRemovesTheAlertBeforeItRunsAndAFailurePutsTheSameOneBackOnce() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "confirmSet", fault: fault)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let first = try expectedAlert(session)
        let calls = scheduler.scheduleCalls

        fault.set(true)
        let log = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(scheduler.alerts, [], "removed before the command runs")
        session.complete(log, log.run(on: store, nowMs: 1_100_000), nowMs: 1_100_100)
        XCTAssertEqual(scheduler.alerts, [first], "nothing committed: the stored rest's alert is back")
        XCTAssertEqual(scheduler.scheduleCalls, calls + 1, "once")

        fault.set(false)
        let retry = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(scheduler.alerts, [])
        session.complete(retry, retry.run(on: store, nowMs: 1_110_000), nowMs: 1_110_100)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_230_000], "a committed log: the new rest's alert")
        XCTAssertNotEqual(scheduler.alerts.first?.attemptID, first.attemptID)
    }

    func testAVoidRemovesTheAlertBeforeItRunsAndPutsBackOnlyARestThatSurvives() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        let running = try expectedAlert(session)

        // Removing set 1 does not touch the rest of set 2: removed first, then put back.
        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        let remove = try XCTUnwrap(session.beginRemove(session.screen.editor?.key))
        XCTAssertEqual(scheduler.alerts, [])
        session.complete(remove, remove.run(on: store, nowMs: 1_210_000), nowMs: 1_210_100)
        XCTAssertEqual(scheduler.alerts, [running])

        // Undoing set 2 clears its rest: removed first, nothing put back.
        try logSet(session, store, reps: 10, nowMs: 1_220_000)
        let undo = try XCTUnwrap(session.beginUndo(armedUndoKey(session), nowMs: 0))
        XCTAssertEqual(scheduler.alerts, [])
        session.complete(undo, undo.run(on: store, nowMs: 1_230_000), nowMs: 1_230_100)
        XCTAssertEqual(scheduler.alerts, [])
    }

    // MARK: Skip

    func testSkipRestSilencesThatRestAlsoAfterARelaunch() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let skipped = MemorySkippedRestStore()
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler, skipped: skipped)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let workoutID = try XCTUnwrap(session.screen.workoutID)

        session.skipRest(session.screen.skipKey)
        XCTAssertTrue(session.screen.restSkipped)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(scheduler.alerts, [], "its notification is removed")
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_120_000, "the stored deadline stays")

        let relaunchScheduler = FakeScheduler()
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = makeSession(reopened, relaunchScheduler, skipped: skipped, nowMs: 1_050_000)
        relaunched.returnedToForeground(permission: .granted, pending: [], nowMs: 1_050_000)
        XCTAssertTrue(relaunched.screen.restSkipped)
        XCTAssertFalse(relaunched.screen.showsRest, "a skipped rest does not come back to the front")
        XCTAssertEqual(relaunchScheduler.alerts, [], "reconcile honours the skip")

        // The next rest is announced as usual.
        try logSet(relaunched, reopened, reps: 9, nowMs: 1_200_000)
        XCTAssertFalse(relaunched.screen.restSkipped)
        XCTAssertEqual(relaunchScheduler.alerts.map(\.fireAtMs), [1_320_000])
    }

    func testSkipRestSilencesTheInAppHapticToo() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler(), permission: .denied)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_010_000, appIsActive: true))
        session.skipRest(session.screen.skipKey)
        XCTAssertEqual(haptics(session, from: 1_110_000, to: 1_125_000), 0)
    }

    func testASkipTapDrawnForAnEarlierRestIsRefused() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let drawn = session.screen.skipKey
        XCTAssertNotNil(drawn)

        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        session.skipRest(drawn)
        XCTAssertFalse(session.screen.restSkipped, "the tap was for the rest that is gone")
        XCTAssertEqual(scheduler.alerts, [try expectedAlert(session)], "the new rest keeps its alert")
    }

    func testARelogAfterAVoidIsANewRestAndDoesNotInheritTheSkip() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let skippedRest = try XCTUnwrap(session.screen.rest)
        session.skipRest(session.screen.skipKey)
        XCTAssertTrue(session.screen.restSkipped)

        // The set is undone and logged again on the same slot within the same millisecond, so the
        // new rest has the same slot and the same deadline: only its logged set tells it apart.
        try runCommand(session, session.beginUndo(armedUndoKey(session), nowMs: 0), on: store, nowMs: 1_000_000)
        XCTAssertNil(session.screen.rest)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let relogged = try XCTUnwrap(session.screen.rest)
        XCTAssertEqual(relogged.occurrenceID, skippedRest.occurrenceID, "the same slot")
        XCTAssertEqual(relogged.deadlineMs, skippedRest.deadlineMs, "the same deadline")
        XCTAssertNotEqual(relogged.attemptID, skippedRest.attemptID, "a new set, so a new rest")
        XCTAssertFalse(session.screen.restSkipped)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertEqual(scheduler.alerts, [try expectedAlert(session)])
    }

    func testAPastRestDoesNotComeBackToTheFrontAfterARelaunch() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler())
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertTrue(session.screen.showsRest)

        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = makeSession(reopened, FakeScheduler(), nowMs: 1_130_000)
        XCTAssertNotNil(relaunched.screen.rest, "the rest is still stored")
        XCTAssertFalse(relaunched.screen.showsRest, "but it is over, so the set entry is in front")
    }

    func testDesiredAlertIsOneAtAFutureDeadlineOnlyWhenAllowedAndNotSkipped() {
        let rest = RestKey(attemptID: UUID(), deadlineMs: 2_000)
        let alert = ScheduledRestAlert(rest: rest)
        XCTAssertEqual(alert.identifier, RestAlerts.identifier)
        XCTAssertEqual(alert.rest, rest)
        XCTAssertEqual(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .granted, skipped: nil), alert)
        XCTAssertNil(RestAlerts.desired(rest: rest, nowMs: 2_000, permission: .granted, skipped: nil))
        XCTAssertNil(RestAlerts.desired(rest: nil, nowMs: 1_000, permission: .granted, skipped: nil))
        XCTAssertNil(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .denied, skipped: nil))
        XCTAssertNil(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .notDetermined, skipped: nil))
        XCTAssertNil(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .granted, skipped: rest))
        let other = RestKey(attemptID: UUID(), deadlineMs: 2_000)
        XCTAssertEqual(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .granted, skipped: other), alert)
    }
}
