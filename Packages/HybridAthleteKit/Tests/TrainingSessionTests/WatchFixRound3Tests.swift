import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-01b fix round 3 (3 December), from the owner's device test of build 7: the buzz at zero
/// with the app in front (a), the switch at zero on two routes (b), the Next card as a preview
/// (c), labels that say what an added set belongs to (d), and "+30 s" completing after zero (e).
/// Host tests only: the haptic felt and the rest view's countdown are the device check's.
final class WatchFixRound3Tests: XCTestCase {
    private func exerciseID(_ session: WatchSession, _ position: Int) throws -> UUID {
        let exercises = session.screen.exercises
        guard exercises.indices.contains(position - 1) else {
            XCTFail("there is no exercise \(position)")
            throw StoreError.invalid("no such exercise")
        }
        return exercises[position - 1].performedExerciseID
    }

    // MARK: a. In front, the app buzzes at zero whatever the permission

    func testWithTheAppInFrontTheAppBuzzesOnceAtZeroWhateverThePermission() throws {
        for permission in NotificationPermission.allCases {
            let folder = try StoreFolder()
            let store = try folder.open("watch", .watch)
            let scheduler = FakeScheduler()
            let session = WatchSession(
                store: store,
                alerts: RestAlerts(scheduler: scheduler, permission: permission, skipped: MemorySkippedRestStore()),
                nowMs: 100)
            scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
            try startWorkout(session, store)
            try logSet(session, store, reps: 10, nowMs: 1_000_000)
            if permission == .granted {
                XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_120_000], "the notification stays scheduled in front")
            }
            XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: true))
            XCTAssertTrue(session.tickRest(nowMs: 1_120_000, appIsActive: true), "\(permission): the buzz at zero")
            XCTAssertFalse(session.tickRest(nowMs: 1_121_000, appIsActive: true), "\(permission): once")
        }
    }

    // MARK: b. The switch at zero does not hang on one timer

    func testTheRestViewsZeroSwitchesAndBothRoutesActOncePerRest() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let first = try XCTUnwrap(session.screen.rest)
        XCTAssertNil(session.screen.restSwitch)

        // The view's countdown first: it switches and buzzes; the tick a moment later adds nothing.
        XCTAssertFalse(session.tickRest(nowMs: 1_118_000, appIsActive: true))
        XCTAssertFalse(session.restReachedZero(nowMs: 1_119_000), "not before zero")
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertFalse(session.tickRest(nowMs: 1_119_500, appIsActive: true))
        XCTAssertTrue(session.restReachedZero(nowMs: 1_120_000), "the buzz")
        XCTAssertFalse(session.screen.showsRest, "the entry is in front")
        XCTAssertEqual(session.screen.restEndedKey, first.key)
        XCTAssertEqual(session.screen.restSwitch?.route, .zero)
        XCTAssertEqual(session.screen.restSwitch?.atMs, 1_120_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_120_300, appIsActive: true), "no second buzz from the tick")
        XCTAssertFalse(session.restReachedZero(nowMs: 1_120_500))
        XCTAssertEqual(session.screen.restSwitch?.route, .zero)

        // The tick first: the view's zero a moment later adds nothing.
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertFalse(session.tickRest(nowMs: 1_319_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_320_000, appIsActive: true))
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(session.screen.restSwitch?.route, .tick)
        XCTAssertEqual(session.screen.restSwitch?.atMs, 1_320_000)
        XCTAssertFalse(session.restReachedZero(nowMs: 1_320_100), "no second buzz from the view")

        // Noticed late (the app was away past zero): it switches, and the notification was the buzz.
        try logSet(session, store, reps: 8, nowMs: 1_400_000)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertFalse(session.tickRest(nowMs: 1_500_000, appIsActive: false))
        XCTAssertFalse(session.restReachedZero(nowMs: 1_524_000), "no in-app buzz: not in front at zero")
        XCTAssertEqual(session.screen.restBuzz?.source, .notInFront)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(session.screen.restSwitch?.route, .zero)
    }

    func testTheDiagnosticsLinesSayWhetherTheTickRunsAndWhichRouteSwitched() {
        let idle = RestTickState(scenePhase: "not reported", tickRunning: false, lastTickMs: nil)
        let none = RestTickReport(now: idle, lastSwitch: nil, lastBuzz: nil)
        XCTAssertEqual(none.line(nowMs: 5_000), "Now: scene not reported · tick stopped · no tick yet\nSwitch: none yet\nBuzz: none yet")
        let then = RestTickState(scenePhase: "active", tickRunning: true, lastTickMs: 9_400)
        let now = RestTickState(scenePhase: "inactive", tickRunning: false, lastTickMs: 11_000)
        let rest = RestKey(attemptID: UUID(), deadlineMs: 10_000)
        let report = RestTickReport(
            now: now, lastSwitch: RestSwitch(route: .zero, atMs: 10_400, state: then),
            lastBuzz: RestBuzzDecision(rest: rest, source: .app, atMs: 10_400, state: then))
        XCTAssertEqual(report.line(nowMs: 22_500), """
            Now: scene inactive · tick stopped · last tick 11 s ago
            Switch: zero, 12 s ago; then scene active · tick running · last tick 1 s before
            Buzz: app, 12 s ago; then scene active · tick running · last tick 1 s before
            """)
    }

    // MARK: d. Extras and warm-ups say what they belong to

    func testExtrasAndWarmUpsSayWhatTheyBelongTo() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        XCTAssertEqual(session.screen.addSetLabel, "+ Set · Dumbbell bench press")
        XCTAssertEqual(session.screen.addWarmupLabel, "Add warm-up · Dumbbell bench press")
        XCTAssertEqual(session.screen.addSetAccessibilityLabel, "Add a set to Dumbbell bench press")
        XCTAssertEqual(session.screen.addWarmupAccessibilityLabel, "Add a warm-up to Dumbbell bench press")

        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        try logSet(session, store, reps: 8, nowMs: 1_200_000)

        // An added warm-up names its exercise on the entry; cancelled, nothing is written.
        XCTAssertTrue(session.addPendingSet(session.screen.addWarmupKey, kind: .warmup, nowMs: 1_300_000))
        XCTAssertEqual(session.screen.current?.setLine, "Warm-up · Dumbbell bench press")
        XCTAssertTrue(session.cancelPendingSet(session.screen.pendingAdd?.cancelKey, nowMs: 1_301_000))

        // An extra set: named on the entry, labelled Extra in the rows, counted on the list.
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 1_310_000))
        XCTAssertEqual(session.screen.current?.setLine, "Extra · Dumbbell bench press")
        try logSet(session, store, reps: 12, nowMs: 1_320_000)
        XCTAssertEqual(session.screen.exerciseID, bench)
        XCTAssertEqual(session.screen.addSetLabel, "+ Set · Dumbbell bench press")

        let rows = session.screen.setRows(for: bench)
        XCTAssertEqual(rows.map(\.label), ["Warm-up", "Set 1", "Set 2", "Set 3", "Extra"])
        let extra = try XCTUnwrap(rows.last)
        XCTAssertEqual(extra.text, "28 kg × 12")
        XCTAssertEqual(extra.accessibilityLabel, "Extra 1, 28 kilograms per dumbbell, 12 reps, logged")
        XCTAssertEqual(rows.first?.accessibilityLabel, "Warm-up 1, 14 kilograms per dumbbell, 10 reps, logged")

        XCTAssertEqual(session.screen.exerciseRows[0].detail, "1 of 3 · +1 extra · 1 warm-up")
        XCTAssertEqual(
            session.screen.exerciseRows[0].accessibilityLabel, "Dumbbell bench press, now, 1 of 3 sets, 1 extra, 1 warm-up")
    }

    // MARK: e. "+30 s" that completes after zero

    func testAnExtensionThatCompletesAfterZeroShowsTheRestAgainAndItsNewDeadlineBuzzes() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_120_000)
        XCTAssertFalse(session.tickRest(nowMs: 1_100_000, appIsActive: true))

        // "+30 s" tapped before zero; it commits only after zero (fix round 5b: an extension that
        // commits before zero replaces the old deadline, which then never buzzes).
        let extend = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_120_000, appIsActive: true), "the buzz at the old deadline")
        XCTAssertFalse(session.screen.showsRest, "the old deadline closed W3")
        let outcome = extend.run(on: store, nowMs: 1_120_500)

        // It completes: the future deadline brings W3 back, with its keys.
        session.complete(extend, outcome, nowMs: 1_121_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_150_500)
        XCTAssertTrue(session.screen.showsRest, "W3 again, with the new deadline")
        XCTAssertNotNil(session.screen.skipKey)
        XCTAssertNotNil(session.screen.extendRestKey)

        // The new deadline buzzes again, and switches again, once.
        XCTAssertFalse(session.tickRest(nowMs: 1_149_500, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_150_500, appIsActive: true), "the new deadline buzzes again")
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(session.screen.restSwitch?.route, .tick)
        XCTAssertEqual(session.screen.restSwitch?.atMs, 1_150_500)
        XCTAssertFalse(session.tickRest(nowMs: 1_151_500, appIsActive: true))
        XCTAssertFalse(session.restReachedZero(nowMs: 1_152_000))
    }
}
