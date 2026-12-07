import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-01b fix round 4 (3 December), from Codex's review of `ef154b8`: one buzz per rest, decided
/// with the switch. The app buzzes at its switch when it was in front since before the deadline,
/// and removes the system's request; a notification handed to the app while it is frontmost (wrist
/// down, scene inactive) is presented with sound unless the app already buzzed; coming back after
/// the deadline never buzzes in the app; the record is durable. Also the Diagnostics snapshot (c)
/// and the VoiceOver ordinals (d). Host tests only: the haptic felt and the delegate are the
/// device check's.
final class WatchFixRound4Tests: XCTestCase {
    private let full: Set<ForegroundPresentation> = [.banner, .list, .sound]

    private func makeSession(
        _ store: AppDatabase, _ scheduler: FakeScheduler, permission: NotificationPermission = .granted,
        buzzed: MemoryBuzzedRestStore = MemoryBuzzedRestStore(), nowMs: Int64 = 100
    ) -> WatchSession {
        let session = WatchSession(
            store: store,
            alerts: RestAlerts(scheduler: scheduler, permission: permission, skipped: MemorySkippedRestStore(), buzzed: buzzed),
            nowMs: nowMs)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        return session
    }

    // MARK: a. One buzz per rest

    func testWristDownWithTheAppFrontmostTheSystemPresentsTheNotificationOnce() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(session.screen.rest).key
        XCTAssertFalse(session.tickRest(nowMs: 1_118_000, appIsActive: true))

        // Wrist down a second before zero: the scene goes inactive, the tick stops.
        XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: false, loop: false))
        // watchOS hands the notification to the frontmost app: nothing has buzzed, so it is presented.
        XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_120_000), full)
        XCTAssertEqual(session.screen.restBuzz?.source, .system)
        XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_120_500), [], "once")

        // Wrist up: the entry comes to the front, without an in-app buzz.
        XCTAssertFalse(session.tickRest(nowMs: 1_123_000, appIsActive: true, loop: false))
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(session.screen.restBuzz?.source, .system, "the system's decision is kept")
        XCTAssertFalse(session.takeAppBuzz())
    }

    func testAfterTheAppBuzzedTheNotificationIsPresentedWithNothingAndItsRequestIsRemoved() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(session.screen.rest).key
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_120_000])
        let cancels = scheduler.cancelCalls

        XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_120_000, appIsActive: true), "the app buzzes at its switch")
        XCTAssertTrue(session.takeAppBuzz())
        XCTAssertFalse(session.takeAppBuzz(), "taken once")
        XCTAssertEqual(session.screen.restBuzz?.source, .app)
        XCTAssertEqual(scheduler.alerts, [], "the system's request is removed at once")
        XCTAssertGreaterThan(scheduler.cancelCalls, cancels)

        // A delivery that was already under way: presented with nothing.
        XCTAssertEqual(session.presentation(forSystemAlert: rest, nowMs: 1_120_100), [])
        XCTAssertEqual(session.screen.restBuzz?.source, .app)
        XCTAssertEqual(session.presentation(forSystemAlert: nil, nowMs: 1_120_200), [], "a request that carries no rest")
    }

    func testComingBackToTheFrontAfterTheDeadlineSwitchesWithoutABuzz() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler, permission: .denied)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))
        XCTAssertFalse(session.tickRest(nowMs: 1_110_000, appIsActive: false, loop: false), "left the front")

        // Back after zero, by the scene-phase call or by the rest view's 0:00, in either order.
        XCTAssertFalse(session.restReachedZero(nowMs: 1_129_000), "the view first, before the model hears it")
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertFalse(session.tickRest(nowMs: 1_130_000, appIsActive: true, loop: false))
        XCTAssertFalse(session.tickRest(nowMs: 1_131_000, appIsActive: true))
        XCTAssertFalse(session.takeAppBuzz())
        XCTAssertEqual(session.screen.restBuzz?.source, .notInFront)

        // The next rest, in front throughout: the app buzzes.
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_319_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_320_000, appIsActive: true))
        XCTAssertTrue(session.takeAppBuzz())

        // The last rest: away across zero, then the scene-phase call comes first on the return.
        try logSet(session, store, reps: 8, nowMs: 1_400_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_450_000, appIsActive: false, loop: false))
        XCTAssertFalse(session.tickRest(nowMs: 1_530_000, appIsActive: true, loop: false), "no buzz on the return")
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertFalse(session.takeAppBuzz())
        XCTAssertEqual(session.screen.restBuzz?.source, .notInFront)
    }

    func testARelaunchAfterABuzzNeverBuzzesThatRestAgain() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let buzzed = MemoryBuzzedRestStore()
        let session = makeSession(store, FakeScheduler(), buzzed: buzzed)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(session.screen.rest).key
        XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_120_000, appIsActive: true))

        // Killed and relaunched; a delivery for that rest arrives late.
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = makeSession(reopened, FakeScheduler(), buzzed: buzzed, nowMs: 1_121_000)
        XCTAssertEqual(relaunched.presentation(forSystemAlert: rest, nowMs: 1_121_500), [], "the durable record")

        // Without the record it would have been presented.
        let forgetful = makeSession(reopened, FakeScheduler(), nowMs: 1_121_000)
        XCTAssertEqual(forgetful.presentation(forSystemAlert: rest, nowMs: 1_121_500), full)
    }

    func testAnExtensionCompletingJustBeforeItsDeadlineThenATickAtZeroBuzzesExactlyOnce() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = makeSession(store, scheduler)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))

        // "+30 s" before zero; the old deadline passes while it is held, then it completes just
        // before the new deadline, with no tick in between.
        let extend = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        let outcome = extend.run(on: store, nowMs: 1_110_000)
        // Fix round 5b (3): the extension committed before zero, so the old deadline is no longer
        // live at zero and does not buzz.
        XCTAssertFalse(session.tickRest(nowMs: 1_120_000, appIsActive: true), "the old deadline was replaced")
        XCTAssertFalse(session.takeAppBuzz())
        session.complete(extend, outcome, nowMs: 1_149_500)
        let extended = try XCTUnwrap(session.screen.rest).key
        XCTAssertEqual(extended.deadlineMs, 1_150_000)
        XCTAssertTrue(session.screen.showsRest)

        // The tick at the new zero switches and buzzes; nothing else buzzes for that rest.
        XCTAssertTrue(session.tickRest(nowMs: 1_150_000, appIsActive: true), "the switch decides the buzz")
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertFalse(session.restReachedZero(nowMs: 1_150_200))
        XCTAssertEqual(session.presentation(forSystemAlert: extended, nowMs: 1_150_300), [])
        XCTAssertFalse(session.tickRest(nowMs: 1_151_000, appIsActive: true))
    }

    // MARK: c. Diagnostics keep the state at the moment of each switch and buzz

    func testTheSwitchAndTheBuzzKeepTheTickStateOfTheirMoment() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = makeSession(store, FakeScheduler())
        session.noteScene("active")
        session.noteTickLoop(running: true)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_120_000, appIsActive: true))
        let then = RestTickState(scenePhase: "active", tickRunning: true, lastTickMs: 1_120_000)
        XCTAssertEqual(session.screen.restSwitch?.state, then)
        XCTAssertEqual(session.screen.restBuzz?.state, then)

        // Later the wrist goes down and the loop stops: what was recorded stays as it was.
        session.noteScene("inactive")
        session.noteTickLoop(running: false)
        XCTAssertEqual(session.tickState, RestTickState(scenePhase: "inactive", tickRunning: false, lastTickMs: 1_120_000))
        XCTAssertEqual(session.screen.restSwitch?.state, then)
        XCTAssertEqual(session.screen.restBuzz?.state, then)
        XCTAssertFalse(session.tickRest(nowMs: 1_125_000, appIsActive: false, loop: false))
        XCTAssertEqual(session.tickState.lastTickMs, 1_120_000, "a scene-phase call is not a tick of the loop")
    }

    // MARK: d. VoiceOver tells two extras apart

    func testTwoExtrasWithTheSameValuesAreSpokenWithTheirOrdinals() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try XCTUnwrap(session.screen.exercises.first?.performedExerciseID)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        try logSet(session, store, reps: 8, nowMs: 1_200_000)
        for index in 0..<2 {
            let at = 1_310_000 + Int64(index) * 200_000
            XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: at))
            XCTAssertEqual(session.screen.current?.setLine, "Extra · Dumbbell bench press")
            try logSet(session, store, reps: 12, nowMs: at + 10_000)
        }
        let rows = session.screen.setRows(for: bench)
        XCTAssertEqual(rows.map(\.label), ["Warm-up", "Set 1", "Set 2", "Set 3", "Extra", "Extra"])
        XCTAssertEqual(rows[4].text, "28 kg × 12")
        XCTAssertEqual(rows[5].text, "28 kg × 12", "the same values")
        XCTAssertEqual(rows[4].accessibilityLabel, "Extra 1, 28 kilograms per dumbbell, 12 reps, logged")
        XCTAssertEqual(rows[5].accessibilityLabel, "Extra 2, 28 kilograms per dumbbell, 12 reps, logged")
        XCTAssertTrue(rows[0].accessibilityLabel.hasPrefix("Warm-up 1, "))
        XCTAssertTrue(rows[1].accessibilityLabel.hasPrefix("Set 1, "), "a planned set keeps its number")
    }
}
