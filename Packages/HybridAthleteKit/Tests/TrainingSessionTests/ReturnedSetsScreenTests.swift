import Foundation
import XCTest
import TrainingSession
@testable import TrainingSync
@testable import TrainingStore

/// F3-08: the watch's screen when sets it had lost come back from the phone. Synthetic data; no device.
final class ReturnedSetsScreenTests: XCTestCase {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func add(_ more: Int) {
            lock.lock()
            value += more
            lock.unlock()
        }

        var total: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private struct Setup {
        let folder: StoreFolder
        let watch: AppDatabase
        let phone: AppDatabase
        let session: WatchSession
    }

    /// The three-exercise workout, running, with its start on the phone.
    private func begin() throws -> Setup {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        try watch.recordPhoneSupport(try phone.phoneSupport(), nowMs: 1)
        let session = WatchSession(store: watch, plan: .gymA, nowMs: 0)
        try startWorkout(session, watch)
        try sync(watch, phone)
        return Setup(folder: folder, watch: watch, phone: phone, session: session)
    }

    private func copy(_ setup: Setup) throws -> AppDatabase {
        try AppDatabase.copy(setup.watch.dbQueue, to: URL(fileURLWithPath: setup.folder.path("lost")))
        return try setup.folder.open("lost", .watch)
    }

    private func logNext(_ session: WatchSession, _ store: AppDatabase, nowMs: Int64) throws {
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: nowMs)
    }

    private func relaunch(_ store: AppDatabase, _ scheduler: FakeScheduler, nowMs: Int64) -> WatchSession {
        let session = WatchSession(
            store: store, plan: .gymA, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: nowMs)
        session.returnedToForeground(permission: .granted, pending: scheduler.alerts, nowMs: nowMs)
        return session
    }

    /// The link comes up, and the app tells the session as it does for the engine's event.
    private func connect(_ lost: AppDatabase, _ phone: AppDatabase, _ session: WatchSession, nowMs: Int64) -> Int {
        let count = Count()
        let toPhone = FakeTransport()
        let toWatch = FakeTransport()
        let watchEngine = LinkEngine(store: lost, transport: toPhone, nowMs: { nowMs }, onEvent: { event in
            if case .setsReturned(let returned) = event { count.add(returned) }
        })
        let phoneEngine = LinkEngine(store: phone, transport: toWatch, nowMs: { nowMs })
        toPhone.peer = phoneEngine
        toWatch.peer = watchEngine
        withExtendedLifetime(phoneEngine) { watchEngine.activated() }
        if count.total > 0 { session.setsReturned(nowMs: nowMs) }
        return count.total
    }

    /// The returned sets complete the first exercise: the screen goes on to the next one. The rest that runs stays,
    /// with its notification, and nothing buzzes.
    func testTheSetsAppearTheNextSetIsTheRightOneAndTheRestGoesOn() throws {
        let setup = try begin()
        try logNext(setup.session, setup.watch, nowMs: 10_000)
        try sync(setup.watch, setup.phone)
        let lost = try copy(setup)
        for index in 1...3 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)

        let scheduler = FakeScheduler()
        let session = relaunch(lost, scheduler, nowMs: 15_000)
        var committed = 0
        session.onCommitted = { committed += 1 }
        let before = session.screen
        XCTAssertEqual(before.loggedSets.count, 1)
        XCTAssertNotNil(before.rest)
        XCTAssertEqual(scheduler.alerts.count, 1)
        let alerts = scheduler.alerts

        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 16_000), 3)
        let expected = WatchSession(store: setup.watch, plan: .gymA, nowMs: 16_000).screen
        XCTAssertNotEqual(before.exerciseID, expected.exerciseID)
        XCTAssertEqual(session.screen.exerciseID, expected.exerciseID)
        XCTAssertEqual(session.screen.current?.occurrenceID, expected.current?.occurrenceID)
        XCTAssertEqual(session.screen.current?.entry.values, expected.current?.entry.values)
        XCTAssertEqual(session.screen.loggedSets, expected.loggedSets)
        XCTAssertEqual(session.screen.exercises, expected.exercises)

        XCTAssertEqual(session.screen.rest, before.rest)
        XCTAssertEqual(session.screen.showsRest, before.showsRest)
        XCTAssertEqual(session.screen.status, before.status)
        XCTAssertEqual(scheduler.alerts, alerts)
        XCTAssertFalse(session.takeAppBuzz())
        XCTAssertEqual(committed, 0)

        // The next set goes on from there, and the phone takes it.
        try logNext(session, lost, nowMs: 20_000)
        try sync(lost, setup.phone)
        XCTAssertEqual(session.screen.loggedSets.count, 5)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
    }

    /// An extra set was chosen and not logged yet: it stays in front, and its Log works.
    func testAnExtraSetAlreadyChosenStaysInFront() throws {
        let setup = try begin()
        let lost = try copy(setup)
        for index in 1...4 { try logNext(setup.session, setup.watch, nowMs: Int64(10_000 + index * 1_000)) }
        try sync(setup.watch, setup.phone)

        let session = relaunch(lost, FakeScheduler(), nowMs: 15_000)
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 15_100))
        let shown = session.screen
        XCTAssertNotNil(shown.pendingAdd)
        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 16_000), 4)
        XCTAssertEqual(session.screen.pendingAdd, shown.pendingAdd)
        XCTAssertEqual(session.screen.exerciseID, shown.exerciseID)
        XCTAssertEqual(session.screen.current?.occurrenceID, shown.current?.occurrenceID)
        XCTAssertEqual(session.screen.loggedSets.count, 4)
        try logNext(session, lost, nowMs: 20_000)
        XCTAssertEqual(session.screen.loggedSets.count, 5)
    }

    /// The set whose rest runs had been removed: its rest goes, and so does its notification.
    func testTheRestOfASetThatHadBeenRemovedEndsWithItsNotification() throws {
        let setup = try begin()
        try logNext(setup.session, setup.watch, nowMs: 10_000)
        try sync(setup.watch, setup.phone)
        let lost = try copy(setup)
        let logged = try loggedSet(setup.session, 0)
        _ = try setup.watch.voidSet(
            token: UUID(), attemptID: logged.attemptID, expectedRevision: logged.revision, nowMs: 11_000)
        try sync(setup.watch, setup.phone)

        let scheduler = FakeScheduler()
        let session = relaunch(lost, scheduler, nowMs: 12_000)
        XCTAssertNotNil(session.screen.rest)
        XCTAssertEqual(scheduler.alerts.count, 1)
        XCTAssertEqual(connect(lost, setup.phone, session, nowMs: 13_000), 1)
        XCTAssertNil(session.screen.rest)
        XCTAssertEqual(session.screen.loggedSets.count, 0)
        XCTAssertEqual(scheduler.alerts.count, 0)
        XCTAssertFalse(session.takeAppBuzz())
    }
}
