import Foundation
import GRDB
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-01b fix round 5 (3 December), from Codex's review of `98f2d6a`: the buzz is decoupled from
/// the screen. The app's buzz follows the active workout's stored rest, also while W3 is hidden
/// by an added set's entry or another exercise; the switch to the entry is a separate UI step.
/// A notification handed to the app is presented only for the live, unclaimed, unskipped rest;
/// claims are a durable set of the newest 32; reconcile never schedules a claimed rest; with no
/// session the delegate reads the durable records. Host tests only: the haptic felt, the delegate
/// and Apple's removal timing are the device check's.
final class WatchFixRound5Tests: XCTestCase {
    private let full: Set<ForegroundPresentation> = [.banner, .list, .sound]

    private func makeSession(
        _ store: AppDatabase, _ scheduler: FakeScheduler, permission: NotificationPermission = .granted,
        buzzed: MemoryBuzzedRestStore = MemoryBuzzedRestStore(), plan: SyntheticPlan = .benchPress
    ) -> WatchSession {
        let session = WatchSession(
            store: store, plan: plan,
            alerts: RestAlerts(scheduler: scheduler, permission: permission, skipped: MemorySkippedRestStore(), buzzed: buzzed),
            nowMs: 100)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        return session
    }

    /// Ticks once a second with the app active and counts the in-app buzzes.
    private func buzzes(_ session: WatchSession, from: Int64, to: Int64) -> Int {
        var count = 0
        var now = from
        while now <= to {
            if session.tickRest(nowMs: now, appIsActive: true) { count += 1 }
            now += 1_000
        }
        return count
    }

    // MARK: a. The buzz follows the stored rest, not the screen

    func testAnAddedSetsEntryOpenDuringTheRestStillGetsExactlyOneBuzz() throws {
        for permission in [NotificationPermission.denied, .granted] {
            let folder = try StoreFolder()
            let store = try folder.open("watch", .watch)
            let scheduler = FakeScheduler()
            let session = makeSession(store, scheduler, permission: permission)
            try startWorkout(session, store)
            try logSet(session, store, reps: 10, nowMs: 1_000_000)
            let rest = try XCTUnwrap(session.screen.rest).key
            XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))

            // Actions → "+ Set": the draft is left unlogged, W3 is hidden, the rest still runs.
            XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 1_105_000))
            XCTAssertFalse(session.screen.showsRest)
            XCTAssertEqual(session.screen.rest?.key, rest)

            XCTAssertEqual(buzzes(session, from: 1_106_000, to: 1_130_000), 1, "\(permission): one buzz at the deadline")
            XCTAssertEqual(session.screen.restBuzz?.source, .app)
            XCTAssertEqual(session.screen.restBuzz?.atMs, 1_120_000)
            XCTAssertNil(session.screen.restSwitch, "no switch: W3 was not showing")
            XCTAssertEqual(scheduler.alerts, [], "\(permission): no system request left")
            XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_130_500), [])
        }
    }

    func testDoNowOnAnotherExerciseDuringTheRestStillGetsExactlyOneBuzz() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        // Gym A: three exercises (fix round 5b, 1: the bench-only plan has one).
        let session = makeSession(store, FakeScheduler(), permission: .denied, plan: .gymA)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let deadline = try XCTUnwrap(session.screen.rest).deadlineMs
        XCTAssertFalse(session.tickRest(nowMs: 1_001_000, appIsActive: true))
        let other = try XCTUnwrap(session.screen.exercises.last?.performedExerciseID)
        XCTAssertNotEqual(other, session.screen.exerciseID)
        XCTAssertTrue(session.selectExercise(other, from: session.screen.exerciseID, nowMs: 1_002_000))
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(buzzes(session, from: 1_003_000, to: deadline + 10_000), 1)
        XCTAssertEqual(session.screen.restBuzz?.atMs, deadline)
    }

    func testAnExtensionCompletingAtOrAfterItsNewDeadlineWristUpBuzzesExactlyOnce() throws {
        for completedAt in [Int64(1_150_000), 1_152_000] {
            let folder = try StoreFolder()
            let store = try folder.open("watch", .watch)
            let session = makeSession(store, FakeScheduler())
            try startWorkout(session, store)
            try logSet(session, store, reps: 10, nowMs: 1_000_000)
            XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))
            let extend = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
            let outcome = extend.run(on: store, nowMs: 1_110_000)
            // Fix round 5b (3): committed before zero, so the old deadline is not live at zero.
            XCTAssertEqual(buzzes(session, from: 1_111_000, to: 1_125_000), 0, "the old deadline was replaced")
            XCTAssertFalse(session.takeAppBuzz())

            session.complete(extend, outcome, nowMs: completedAt)
            let extended = try XCTUnwrap(session.screen.rest).key
            XCTAssertEqual(extended.deadlineMs, 1_150_000)
            XCTAssertTrue(session.takeAppBuzz(), "completed at \(completedAt): the read decides the buzz")
            XCTAssertEqual(session.screen.restBuzz?.rest, extended)
            XCTAssertEqual(buzzes(session, from: completedAt + 1_000, to: completedAt + 10_000), 0, "exactly once")
            XCTAssertFalse(session.restReachedZero(nowMs: completedAt + 10_500))
            XCTAssertEqual(session.presentation(forSystemAlert: extended, nowMs: completedAt + 11_000), [])
            XCTAssertFalse(session.takeAppBuzz())
        }
    }

    func testARestFirstSeenWhileInFrontBuzzesEvenAfterItsDeadline() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler(), permission: .denied)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))
        let extend = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        let outcome = extend.run(on: store, nowMs: 1_110_000)

        // Away across both deadlines; back in front before "+30 s" completes.
        XCTAssertFalse(session.tickRest(nowMs: 1_115_000, appIsActive: false, loop: false))
        XCTAssertFalse(session.tickRest(nowMs: 1_160_000, appIsActive: true, loop: false), "the old rest was seen before")
        XCTAssertEqual(session.screen.restBuzz?.source, .notInFront)
        XCTAssertFalse(session.takeAppBuzz())

        // The extended rest is first seen now, with the app in front: it buzzes once.
        session.complete(extend, outcome, nowMs: 1_161_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_150_000)
        XCTAssertTrue(session.takeAppBuzz())
        XCTAssertEqual(session.screen.restBuzz?.source, .app)
        XCTAssertEqual(buzzes(session, from: 1_162_000, to: 1_165_000), 0)
    }

    // MARK: b. A notification is presented only for the live rest

    func testADelayedNotificationForAnUndoneRestIsPresentedWithNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler())
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let old = try XCTUnwrap(session.screen.rest).key
        XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))

        // Undo near zero; the void commits before the delegate's decision.
        XCTAssertTrue(session.armUndo(session.screen.undoKey, nowMs: 1_119_000))
        try runCommand(session, session.beginUndo(session.screen.undoConfirmKey, nowMs: 1_119_400), on: store, nowMs: 1_119_500)
        XCTAssertNotEqual(session.screen.rest?.key, old)
        XCTAssertEqual(session.presentation(forSystemAlert: old, nowMs: 1_120_100), [], "an undone rest")
        XCTAssertNil(session.screen.restBuzz)
    }

    func testADelayedNotificationForTheOldDeadlineAfterPlus30sIsPresentedWithNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler())
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let old = try XCTUnwrap(session.screen.rest).key
        let extend = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        session.complete(extend, extend.run(on: store, nowMs: 1_110_000), nowMs: 1_111_000)
        let extended = try XCTUnwrap(session.screen.rest).key
        XCTAssertNotEqual(extended, old)

        XCTAssertEqual(session.presentation(forSystemAlert: old, nowMs: 1_120_000), [], "superseded by +30 s")
        XCTAssertEqual(session.presentation(forSystemAlert: extended, nowMs: 1_150_000), full, "the live rest")
        XCTAssertEqual(session.presentation(forSystemAlert: extended, nowMs: 1_150_100), [], "once")
    }

    func testADelayedCallbackForAnOlderAnnouncedRestIsPresentedWithNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler())
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let first = try XCTUnwrap(session.screen.rest).key
        XCTAssertEqual(buzzes(session, from: 1_110_000, to: 1_125_000), 1, "A buzzed")
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertEqual(buzzes(session, from: 1_310_000, to: 1_325_000), 1, "B buzzed")
        XCTAssertEqual(session.presentation(forSystemAlert: first, nowMs: 1_326_000), [], "A's late callback")
    }

    // MARK: Fix round 5b

    func testAnUnreadableStoreFailsOpenForTheNotification() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let buzzed = MemoryBuzzedRestStore()
        let session = makeSession(store, FakeScheduler(), buzzed: buzzed)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(session.screen.rest).key
        let announced = RestKey(attemptID: UUID(), deadlineMs: 900_000)
        XCTAssertTrue(RestAlerts(scheduler: FakeScheduler(), permission: .granted, buzzed: buzzed).claimBuzz(announced))

        // The workout table can no longer be read.
        try store.dbQueue.write { db in try db.execute(sql: "ALTER TABLE workout RENAME TO workout_unreadable") }
        XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_120_000), full, "unclaimed: presented")
        XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_120_100), [], "then claimed")
        XCTAssertEqual(session.presentation(forSystemAlert: announced, nowMs: 1_120_200), [], "claimed before")
    }

    // MARK: c. Claims are a durable set

    func testANewerClaimIsNeverPushedOutByAnOlderOne() {
        let claims = MemoryBuzzedRestStore()
        let alerts = RestAlerts(scheduler: FakeScheduler(), permission: .granted, skipped: MemorySkippedRestStore(), buzzed: claims)
        let restA = RestKey(attemptID: UUID(), deadlineMs: 1_120_000)
        let restB = RestKey(attemptID: UUID(), deadlineMs: 1_320_000)
        XCTAssertTrue(alerts.claimBuzz(restA))
        XCTAssertTrue(alerts.claimBuzz(restB))
        XCTAssertFalse(alerts.claimBuzz(restA), "A stays claimed after B")
        XCTAssertFalse(alerts.claimBuzz(restB))
        XCTAssertEqual(claims.load(), [restA, restB])

        // The newest 32 are kept.
        let more = (0..<RestAlerts.claimLimit).map { index -> RestKey in
            RestKey(attemptID: UUID(), deadlineMs: 2_000_000 + Int64(index))
        }
        for rest in more { XCTAssertTrue(alerts.claimBuzz(rest)) }
        XCTAssertEqual(claims.load(), more)
        XCTAssertFalse(alerts.claimBuzz(more[0]))
        XCTAssertTrue(alerts.hasBuzzed(more[31]))
    }

    func testWithoutASessionTheDurableRecordsDecide() {
        let claimed = RestKey(attemptID: UUID(), deadlineMs: 1_120_000)
        let fresh = RestKey(attemptID: UUID(), deadlineMs: 1_320_000)
        let skipped = RestKey(attemptID: UUID(), deadlineMs: 1_520_000)
        let claims = MemoryBuzzedRestStore([claimed])
        let skip = MemorySkippedRestStore(skipped)
        XCTAssertEqual(RestAlerts.presentationWithoutSession(claimed, skipped: skip, buzzed: claims), [], "claimed")
        XCTAssertEqual(RestAlerts.presentationWithoutSession(skipped, skipped: skip, buzzed: claims), [], "skipped")
        XCTAssertEqual(RestAlerts.presentationWithoutSession(nil, skipped: skip, buzzed: claims), [], "unreadable")
        XCTAssertEqual(RestAlerts.presentationWithoutSession(fresh, skipped: skip, buzzed: claims), full)
        XCTAssertEqual(RestAlerts.presentationWithoutSession(fresh, skipped: skip, buzzed: claims), [], "claimed by that")
        XCTAssertEqual(claims.load(), [claimed, fresh])
    }

    // MARK: d. Reconcile never schedules a claimed rest

    func testReconcileAfterAClaimSchedulesNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(session.screen.rest).key
        XCTAssertEqual(scheduler.alerts.count, 1)
        let scheduled = scheduler.scheduleCalls

        // The system's callback arrives a moment before the wall-clock deadline and claims it.
        XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_119_990), full)
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: 1_119_995)
        XCTAssertEqual(scheduler.alerts, [], "a claimed rest is not kept pending")
        XCTAssertEqual(scheduler.scheduleCalls, scheduled, "nor scheduled again")

        let alert = ScheduledRestAlert(rest: rest)
        XCTAssertEqual(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .granted, skipped: nil), alert)
        XCTAssertNil(RestAlerts.desired(rest: rest, nowMs: 1_000, permission: .granted, skipped: nil, claimed: [rest]))
    }
}
