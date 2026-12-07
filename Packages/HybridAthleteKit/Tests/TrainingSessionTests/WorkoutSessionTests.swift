import Foundation
import GRDB
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// Stands in for the watch app's HealthKit adapter. It records every request; the test plays the
/// system's answers back as `WorkoutSessionEvent`s. `live` holds the sessions that exist: started
/// or recovered and not yet reported ended. As on the watch, a session asked to end exists until
/// the test reports `ended` (fix round 1, 6). With `constructionFails`, a start creates no
/// session, as when the session cannot be constructed (fix round 2, N4).
final class FakeSessionDriver: WorkoutSessionDriver {
    var access: HealthAccess
    private(set) var accessRequests = 0
    private(set) var starts: [SessionStart] = []
    private(set) var ends: [(handle: SessionHandle, save: HealthSave?)] = []
    private(set) var builderSaves: [(handle: SessionHandle, save: HealthSave)] = []
    private(set) var plainSaves: [HealthSave] = []
    private(set) var releases: [SessionHandle] = []
    private(set) var forgotten: [SessionHandle] = []
    private(set) var recoveries = 0
    private(set) var live = Set<SessionHandle>()
    private(set) var mostLive = 0
    var constructionFails = false

    init(access: HealthAccess = .allowed) {
        self.access = access
    }

    func currentAccess() -> HealthAccess { access }
    func requestAccess() { accessRequests += 1 }

    func startSession(_ request: SessionStart) {
        starts.append(request)
        if !constructionFails { add(request.handle) }
    }

    func endSession(_ handle: SessionHandle, save: HealthSave?) { ends.append((handle, save)) }
    func saveWithBuilder(_ handle: SessionHandle, _ save: HealthSave) { builderSaves.append((handle, save)) }
    func savePlainWorkout(_ save: HealthSave) { plainSaves.append(save) }
    func releaseBuilder(_ handle: SessionHandle) { releases.append(handle) }
    func forgetBuilder(_ handle: SessionHandle) { forgotten.append(handle) }
    func recoverSession() { recoveries += 1 }

    /// The system holds a session this process did not start (a recovery).
    func add(_ handle: SessionHandle) {
        live.insert(handle)
        mostLive = max(mostLive, live.count)
    }

    /// The session no longer exists (it ended, or its start failed).
    func drop(_ handle: SessionHandle) {
        live.remove(handle)
    }

    /// Every save asked for, in order: ends with a save, builder saves, plain saves.
    var saves: [HealthSave] {
        ends.compactMap { $0.save } + builderSaves.map { $0.save } + plainSaves
    }
}

/// The names of the controller's recovery reads a test makes fail.
final class ReadNames {
    var names = Set<String>()
}

/// One watch: the store, the logging session with a fake notification centre, and the workout
/// session controller with a fake driver, wired as the app wires them. `fault` makes the Health
/// record's writes fail before COMMIT.
final class SessionRig {
    let folder: StoreFolder
    let store: AppDatabase
    let scheduler = FakeScheduler()
    let driver: FakeSessionDriver
    let session: WatchSession
    let controller: WorkoutSessionController
    let fault: Fault
    /// The controller's recovery reads fail while on (fix round 2, N3).
    let readFault: Fault
    /// Only these named recovery reads fail (fix round 3).
    let failingReads: ReadNames
    let unrecorded: MemoryUnrecordedHealthSaves
    /// Every running change the controller reported.
    private(set) var runningChanges: [Bool] = []

    init(
        access: HealthAccess = .allowed, permission: NotificationPermission = .granted, folder: StoreFolder? = nil,
        unrecorded: MemoryUnrecordedHealthSaves = MemoryUnrecordedHealthSaves(), readsFail: Bool = false,
        ownership: MemorySessionOwnership = MemorySessionOwnership(),
        buzzed: MemoryBuzzedRestStore = MemoryBuzzedRestStore(), launchMs: Int64 = 100
    ) throws {
        self.folder = try folder ?? StoreFolder()
        let fault = Fault(on: false)
        self.fault = fault
        store = try AppDatabase(path: self.folder.path("watch"), role: .watch, nowMs: 1) { _, operation in
            if fault.isOn, operation == "prepareHealthWorkout" || operation == "recordHealthSave" {
                throw StoreError.storage("injected failure")
            }
        }
        driver = FakeSessionDriver(access: access)
        session = WatchSession(
            store: store,
            alerts: RestAlerts(
                scheduler: scheduler, permission: permission, skipped: MemorySkippedRestStore(),
                buzzed: buzzed, ownership: ownership),
            nowMs: launchMs)
        let readFault = Fault(on: readsFail)
        self.readFault = readFault
        let failingReads = ReadNames()
        self.failingReads = failingReads
        self.unrecorded = unrecorded
        controller = WorkoutSessionController(
            store: store, driver: driver, unrecordedSaves: unrecorded, nowMs: 100, readsFail: { name in readFault.isOn || failingReads.names.contains(name) })
        let session = self.session
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        controller.onRunningChanged = { [weak self, weak session] running, nowMs in
            self?.runningChanges.append(running)
            session?.noteWorkoutSession(running: running, nowMs: nowMs)
        }
    }

    var workoutID: UUID? { session.screen.workoutID }

    /// Start through the start screen (the store commits at `nowMs`), then the controller.
    @discardableResult
    func start(nowMs: Int64 = 500, file: StaticString = #filePath, line: UInt = #line) throws -> UUID {
        try startWorkout(session, store, nowMs: nowMs)
        let workoutID = try XCTUnwrap(session.screen.workoutID, file: file, line: line)
        controller.workoutStarted(workoutID, nowMs: nowMs + 100)
        return workoutID
    }

    /// Start, and the driver reports the session running at 700.
    @discardableResult
    func startRunning(file: StaticString = #filePath, line: UInt = #line) throws -> (UUID, SessionHandle) {
        let workoutID = try start(file: file, line: line)
        let handle = try XCTUnwrap(driver.starts.last?.handle, "no session was started", file: file, line: line)
        controller.handle(.started(handle), nowMs: 700)
        XCTAssertTrue(controller.status.isRunning, file: file, line: line)
        return (workoutID, handle)
    }

    /// The finish commits at `nowMs` through the Finish screen; then the controller hears of it.
    func finish(nowMs: Int64 = 5_000, file: StaticString = #filePath, line: UInt = #line) throws {
        let workoutID = try XCTUnwrap(session.screen.workoutID, file: file, line: line)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: nowMs, file: file, line: line)
        XCTAssertEqual(session.screen.phase, .summary, file: file, line: line)
        controller.workoutFinished(workoutID, nowMs: nowMs + 100)
    }

    /// The driver reports a session ended: it no longer exists.
    func ended(_ handle: SessionHandle, nowMs: Int64) {
        driver.drop(handle)
        controller.handle(.ended(handle), nowMs: nowMs)
    }

    /// The finish's save is done and the session ended, as the driver reports them.
    func saved(_ workoutID: UUID, _ handle: SessionHandle, metrics: HealthWorkoutMetrics? = nil, nowMs: Int64) {
        controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: .saved(
            metrics ?? HealthWorkoutMetrics(durationSeconds: 4, averageHeartRate: nil, activeKilocalories: nil))), nowMs: nowMs)
        ended(handle, nowMs: nowMs + 10)
    }

    /// The launch's recovery finds nothing.
    func settleRecovery(nowMs: Int64 = 400) {
        controller.beginRecovery()
        controller.handle(.nothingToRecover, nowMs: nowMs)
    }

    /// Ticks once a second in `scene` and counts the in-app buzzes.
    func buzzes(from: Int64, to: Int64, scene: AppScene) -> Int {
        var count = 0
        var now = from
        while now <= to {
            if session.tickRest(nowMs: now, scene: scene) { count += 1 }
            now += 1_000
        }
        return count
    }
}

/// F3-07a host tests: the workout session controller and the rest buzz with a session, through a
/// fake driver. The haptic felt, HealthKit's own behaviour (permission prompt, saving, recovery,
/// dedup by sync identifier) and the app's wiring are the device test's.
final class WorkoutSessionTests: XCTestCase {
    private let full: Set<ForegroundPresentation> = [.banner, .list, .sound]

    private func anotherWorkout() -> SessionError {
        SessionError(domain: "com.apple.healthkit", code: 8, message: "Another workout session started.", isAnotherWorkout: true)
    }

    private func notSaved(_ message: String, kept: Bool) -> HealthSaveResult {
        .notSaved(SessionError(domain: "com.apple.healthkit", code: 6, message: message, isAnotherWorkout: false),
                  builderKept: kept, metrics: nil)
    }

    // MARK: Start, permission, double start, resume

    func testTheFirstStartAsksForHealthOnceThenStartsOneSessionFromTheStoredStart() throws {
        let rig = try SessionRig(access: .notDetermined)
        XCTAssertEqual(rig.controller.status.recovery, .confirmedNone, "no session can exist without access")
        let workoutID = try rig.start()
        XCTAssertEqual(rig.driver.accessRequests, 1, "asked at the first Start")
        XCTAssertEqual(rig.controller.status.phase, .askingAccess(workoutID))
        XCTAssertTrue(rig.driver.starts.isEmpty, "no session before the answer")

        rig.driver.access = .allowed
        rig.controller.handle(.accessAnswered, nowMs: 650)
        let start = try XCTUnwrap(rig.driver.starts.first)
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertEqual(start.startedAtMs, 500, "the store's start, not the session's")
        XCTAssertEqual(start.identity.workoutID, workoutID)
        XCTAssertEqual(start.identity.syncIdentifier, workoutID.uuidString)
        XCTAssertEqual(start.identity.syncVersion, 1)
        XCTAssertEqual(start.identity.externalID, workoutID.uuidString)
        rig.controller.handle(.started(start.handle), nowMs: 700)
        XCTAssertTrue(rig.controller.status.isRunning)
        XCTAssertEqual(rig.runningChanges, [true])
        XCTAssertTrue(rig.session.workoutSessionIsRunning)

        // The same process never asks again: a second workout with access still undecided gets none.
        try rig.finish()
        rig.saved(workoutID, start.handle, nowMs: 5_200)
        rig.session.closeSummary(nowMs: 6_000)
        rig.driver.access = .notDetermined
        try startWorkout(rig.session, rig.store, nowMs: 7_000)
        let second = try XCTUnwrap(rig.workoutID)
        XCTAssertFalse(rig.controller.workoutStarted(second, nowMs: 7_100))
        XCTAssertEqual(rig.driver.accessRequests, 1)
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    func testPermissionRefusedTheWorkoutStillStartsAndLogsAndTheFinishSaysWhy() throws {
        let rig = try SessionRig(access: .notDetermined)
        let workoutID = try rig.start()
        rig.driver.access = .off
        rig.controller.handle(.accessAnswered, nowMs: 650)
        XCTAssertTrue(rig.driver.starts.isEmpty, "no session without Health access")
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.controller.status.todayNotice?.text, WorkoutSessionStatus.healthOffNotice)
        XCTAssertEqual(rig.controller.status.todayNotice?.showsHowToAllow, true)

        // S1: logging works with no session and no permission.
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(rig.session.screen.loggedSets.count, 1)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –")
        XCTAssertEqual(rig.controller.status.restCorner(restNote: rig.session.screen.restNote), .note("Buzz may be late"))

        try rig.finish()
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .notSaved("Health access is off."))
        let line = try XCTUnwrap(HealthLine(rig.controller.healthState(for: workoutID)))
        XCTAssertEqual(line.text, "Not in Health")
        XCTAssertEqual(line.detail, "Health access is off.")
        XCTAssertEqual(line.spoken, "Not saved to Health yet. Health access is off.")
        XCTAssertTrue(line.offersRetry)
        XCTAssertTrue(rig.driver.ends.isEmpty)
        // Fix round 6 (3): while access is off, trying again cannot help: `Health off`, `How to allow`.
        let off = try XCTUnwrap(HealthLine(rig.controller.healthState(for: workoutID), accessOff: true))
        XCTAssertEqual(off.text, "Health off")
        XCTAssertTrue(off.showsHowToAllow)
        XCTAssertFalse(off.offersRetry)
        XCTAssertTrue(off.isCaution)
        XCTAssertEqual(off.spoken, "Not saved to Health. Health access is off.")
        XCTAssertEqual(HealthLine(.notSaved("The save did not finish."), accessOff: true)?.text, "Not in Health",
                       "other failures keep Try again")
        XCTAssertEqual(HealthLine(.notSaved("The save did not finish."), accessOff: true)?.offersRetry, true)
    }

    func testTheAnswerAfterTheAppLeftTheFrontStartsNothingUntilAResume() throws {
        let rig = try SessionRig(access: .notDetermined)
        let workoutID = try rig.start()
        rig.controller.isFrontmost = false
        rig.driver.access = .allowed
        rig.controller.handle(.accessAnswered, nowMs: 650)
        XCTAssertTrue(rig.driver.starts.isEmpty, "watchOS starts a session only from the front")
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 700))
        rig.controller.isFrontmost = true
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 800))
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    func testADoubleStartAndAResumeWhileStartingOrRunningStartNothing() throws {
        let rig = try SessionRig()
        let workoutID = try rig.start()
        XCTAssertEqual(rig.driver.starts.count, 1)
        // A second tap's start, a resume and a recovery while the first is starting.
        XCTAssertFalse(rig.controller.workoutStarted(workoutID, nowMs: 610))
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 620))
        rig.controller.beginRecovery()
        XCTAssertEqual(rig.driver.recoveries, 0)
        XCTAssertEqual(rig.driver.starts.count, 1)

        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.started(handle), nowMs: 700)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 800))
        XCTAssertFalse(rig.controller.workoutStarted(workoutID, nowMs: 810))
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertEqual(rig.driver.mostLive, 1)
        // The start screen refuses a second tap as before.
        XCTAssertNil(rig.session.beginStart())
    }

    func testAStartedReportForASessionNotStartingIsEndedUnsavedAndBlocksStartsUntilItEnds() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        let stray = SessionHandle()
        rig.driver.add(stray)
        rig.controller.handle(.started(stray), nowMs: 800)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, handle))
        XCTAssertEqual(rig.driver.ends.last?.handle, stray)
        XCTAssertNil(rig.driver.ends.last?.save)
        rig.ended(stray, nowMs: 900)
        XCTAssertEqual(rig.driver.live, [handle], "one session")
    }

    func testAfterASessionEndedUnaskedResumeStartsANewOneAndItsBuilderGivesWay() throws {
        let rig = try SessionRig()
        let (workoutID, first) = try rig.startRunning()
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        // The session ended by itself (no error), the workout stays open; no automatic restart.
        rig.ended(first, nowMs: 1_001_000)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.runningChanges, [true, false])
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 1_002_000))
        XCTAssertEqual(rig.driver.starts.count, 2)
        XCTAssertEqual(rig.driver.starts.last?.startedAtMs, 500, "the stored start")
        XCTAssertTrue(rig.driver.releases.isEmpty, "kept until the new session runs (fix round 2, partial 10)")
        let second = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.started(second), nowMs: 1_003_000)
        XCTAssertEqual(rig.driver.releases, [first], "then the old builder gives way to the new session's")
        XCTAssertEqual(rig.driver.accessRequests, 0, "resume never asks")
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testAnotherWorkoutSessionStopsOursTheWorkoutGoesOnAndResumeDoesNotFightIt() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.controller.handle(.metrics(handle, heartRate: 131, activeKilocalories: 40), nowMs: 800)
        rig.controller.handle(.failed(handle, anotherWorkout()), nowMs: 900)
        rig.ended(handle, nowMs: 950)
        XCTAssertEqual(rig.controller.status.phase, .recovering, "F3-07c (R1): recovery is asked once")
        rig.controller.handle(.nothingToRecover, nowMs: 960)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –", "no stale reading (S6)")
        XCTAssertNil(rig.controller.status.heartRate)
        XCTAssertNil(rig.controller.status.activeKilocalories)
        XCTAssertEqual(rig.controller.status.energyText, "– –")
        let notice = try XCTUnwrap(rig.controller.status.workoutNotice(for: workoutID))
        XCTAssertEqual(notice.text, "Restart heart rate", "F3-07c (R2): a button")
        XCTAssertEqual(notice.icon, "arrow.clockwise")
        XCTAssertTrue(notice.restartsHeartRate)
        XCTAssertTrue(notice.spoken.contains("Another workout session started."), notice.spoken)
        XCTAssertTrue(notice.spoken.hasSuffix("Logging goes on."))
        XCTAssertNil(rig.controller.status.workoutNotice(for: UUID()))
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_000))
        XCTAssertEqual(rig.driver.starts.count, 1)
        // S1: logging and finishing work; the taken-over builder is not saved on its own.
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        try rig.finish(nowMs: 2_000_000)
        XCTAssertTrue(rig.driver.builderSaves.isEmpty)
        guard case .notSaved(let reason)? = try rig.store.healthWorkout(workoutID: workoutID)?.saveState else {
            return XCTFail("the save is recorded as not done")
        }
        XCTAssertTrue(reason.contains("Another workout session started."), reason)
        let diagnostics = rig.controller.status.diagnosticsLines(nowMs: 2_000_500).joined(separator: "\n")
        XCTAssertTrue(diagnostics.contains("Session error: session · com.apple.healthkit 8 · another workout"), diagnostics)
        // "Try Health again" saves with the builder the session left.
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 2_100_000))
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [handle])
    }

    func testAStartThatFailsKeepsTheWorkoutRunningAndAResumeTriesAgain() throws {
        let rig = try SessionRig()
        rig.driver.constructionFails = true
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        XCTAssertTrue(rig.driver.live.isEmpty, "no session was created")
        let error = SessionError(domain: "com.apple.healthkit", code: 3, message: "Not authorized.", isAnotherWorkout: false)
        rig.controller.handle(.startFailed(handle, error), nowMs: 700)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.controller.status.workoutNotice(for: workoutID)?.text, "No session")
        XCTAssertEqual(rig.controller.status.workoutNotice(for: workoutID)?.spoken,
                       "The workout session is not running: Not authorized. Logging goes on.")
        XCTAssertEqual(try rig.store.activeWorkoutID(), workoutID)
        try logSet(rig.session, rig.store, reps: 9, nowMs: 1_000_000)
        XCTAssertEqual(rig.session.screen.loggedSets.map(\.reps), [9])
        XCTAssertTrue(rig.runningChanges.isEmpty)
        // Fix round 1, 11: only a takeover blocks the workout; a wrist raise tries again.
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 1_100_000))
        XCTAssertEqual(rig.driver.starts.count, 2)
    }

    // MARK: S1. The store commits first

    func testASessionStartsOnlyForTheWorkoutTheStoreHoldsAsActive() throws {
        let rig = try SessionRig()
        XCTAssertFalse(rig.controller.workoutStarted(UUID(), nowMs: 100), "a start that never committed")
        XCTAssertTrue(rig.driver.starts.isEmpty)
        let workoutID = try rig.start()
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID])

        // A finished workout never gets a session.
        let other = try SessionRig(access: .off)
        let finished = try other.start()
        try other.finish()
        other.driver.access = .allowed
        XCTAssertFalse(other.controller.resume(finished, nowMs: 6_000))
        XCTAssertFalse(other.controller.workoutStarted(finished, nowMs: 6_100))
        XCTAssertTrue(other.driver.starts.isEmpty)
    }

    func testAHealthFailureNeverReopensOrChangesTheLoggedWorkout() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        try logSet(rig.session, rig.store, reps: 9, nowMs: 1_200_000)
        try rig.finish(nowMs: 2_000_000)
        let summary = try rig.store.summary(workoutID: workoutID)
        let operations = try rig.store.pendingOperations()
        let save = try XCTUnwrap(rig.driver.ends.last?.save)
        XCTAssertEqual(rig.driver.ends.last?.handle, handle)
        XCTAssertEqual(save.startedAtMs, 500, "the stored start")
        XCTAssertEqual(save.finishedAtMs, 2_000_000, "the stored finish, not the time Health heard of it")

        rig.controller.handle(.saveFinished(
            workoutID: workoutID, handle: handle, result: notSaved("The operation couldn't be completed.", kept: true)),
            nowMs: 2_001_000)
        rig.ended(handle, nowMs: 2_001_500)
        XCTAssertEqual(try rig.store.summary(workoutID: workoutID), summary)
        XCTAssertEqual(try rig.store.pendingOperations().map(\.operation), operations.map(\.operation), "nothing written for the phone")
        XCTAssertNil(try rig.store.activeWorkoutID(), "still finished")
        XCTAssertEqual(rig.session.screen.phase, .summary)
        rig.session.reload(nowMs: 2_002_000)
        XCTAssertEqual(rig.session.screen.loggedSets.map(\.reps), [10, 9])
    }

    // MARK: Finish, Health failure and retry (S3)

    func testFinishEndsTheSessionAndSavesOnceUnderTheWorkoutsIdentity() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.controller.handle(.metrics(handle, heartRate: 128.4, activeKilocalories: 213.6), nowMs: 800)
        XCTAssertEqual(rig.controller.status.heartRateText, "128")
        XCTAssertEqual(rig.controller.status.energyText, "214")
        try rig.finish()
        XCTAssertEqual(rig.controller.status.phase, .ending(workoutID, handle))
        XCTAssertEqual(rig.runningChanges, [true, false])
        XCTAssertEqual(rig.controller.status.heartRateText, "– –")
        XCTAssertEqual(HealthLine(rig.controller.healthState(for: workoutID))?.text, "Saving…")
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 5_150), "not while the save runs")
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID))

        let metrics = HealthWorkoutMetrics(durationSeconds: 4, averageHeartRate: 121.5, activeKilocalories: 250.2)
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: .saved(metrics)), nowMs: 5_200)
        XCTAssertEqual(rig.controller.status.phase, .ending(workoutID, handle), "until the session reports it ended")
        rig.ended(handle, nowMs: 5_250)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)
        XCTAssertEqual(HealthLine(rig.controller.healthState(for: workoutID))?.text, "In Health")
        XCTAssertEqual(rig.controller.metrics(for: workoutID), metrics)
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 5_300), "never once saved")
        XCTAssertEqual(rig.driver.saves.count, 1)
        XCTAssertEqual(rig.driver.saves.map(\.identity.syncIdentifier), [workoutID.uuidString])

        let block = WorkoutSessionStatus.summaryMetrics(
            rig.controller.metrics(for: workoutID), storedDuration: rig.session.screen.durationText,
            sets: rig.session.screen.workingSetCount)
        XCTAssertEqual(block.map(\.value), ["0:04", "122", "250", "0"])
    }

    func testASaveHealthReportsWithoutTheWorkoutObjectIsSavedAndShowsDashes() throws {
        // Fix round 1, 3: a save while the watch is locked comes back with no workout and no error.
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        try rig.finish()
        rig.saved(workoutID, handle, metrics: HealthWorkoutMetrics(
            durationSeconds: nil, averageHeartRate: nil, activeKilocalories: nil), nowMs: 5_200)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID), "no second save of a saved workout")
        let block = WorkoutSessionStatus.summaryMetrics(
            rig.controller.metrics(for: workoutID), storedDuration: rig.session.screen.durationText, sets: 0)
        XCTAssertEqual(block.map(\.value), ["0:04", "– –", "– –", "0"])
    }

    func testAFinishThatFailsInHealthIsRetriedWithTheBuilderThenPlainAlwaysUnderOneIdentity() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        try rig.finish()
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: notSaved("Health is busy.", kept: true)),
                              nowMs: 5_200)
        rig.ended(handle, nowMs: 5_250)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .notSaved("Health is busy."))
        let line = try XCTUnwrap(HealthLine(rig.controller.healthState(for: workoutID)))
        XCTAssertTrue(line.isCaution)
        XCTAssertTrue(line.offersRetry)
        XCTAssertTrue(rig.controller.canRetryHealthSave(workoutID))

        // Try Health again: the builder still holds the workout.
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 6_000))
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 6_001), "one save at a time")
        XCTAssertEqual(rig.driver.builderSaves.count, 1)
        XCTAssertEqual(rig.driver.builderSaves.first?.handle, handle)
        XCTAssertTrue(rig.driver.plainSaves.isEmpty)
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: notSaved("Still busy.", kept: false)),
                              nowMs: 6_100)

        // The builder is gone: a plain workout from the stored start and finish.
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 7_000))
        let plain = try XCTUnwrap(rig.driver.plainSaves.first)
        XCTAssertEqual(plain.startedAtMs, 500)
        XCTAssertEqual(plain.finishedAtMs, 5_000)
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: nil, result: .saved(
            HealthWorkoutMetrics(durationSeconds: 4, averageHeartRate: nil, activeKilocalories: nil))), nowMs: 7_100)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)

        // A late failure report never undoes the save.
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: notSaved("late", kept: false)),
                              nowMs: 7_200)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)

        XCTAssertEqual(rig.driver.saves.count, 3)
        for save in rig.driver.saves {
            XCTAssertEqual(save.identity, HealthWorkoutIdentity(
                workoutID: workoutID, syncIdentifier: workoutID.uuidString, syncVersion: 1, externalID: workoutID.uuidString))
        }
        let block = WorkoutSessionStatus.summaryMetrics(
            rig.controller.metrics(for: workoutID), storedDuration: "0:04", sets: 0)
        XCTAssertEqual(block.map(\.value), ["0:04", "– –", "– –", "0"], "a plain workout has no samples")
    }

    func testAfterARelaunchTheRetryWaitsForRecoveryThenIsAPlainWorkoutUnderTheSameIdentity() throws {
        let folder = try StoreFolder()
        let workoutID: UUID
        do {
            let rig = try SessionRig(folder: folder)
            workoutID = try rig.startRunning().0
            try rig.finish()
            // The process is killed while Health saves: no report.
        }
        let rig = try SessionRig(folder: folder)
        XCTAssertEqual(rig.session.screen.phase, .start)
        XCTAssertEqual(rig.controller.status.recovery, .unknown, "a session may survive")
        let line = try XCTUnwrap(HealthLine(rig.controller.healthState(for: workoutID)))
        XCTAssertEqual(line.text, "Not in Health")
        XCTAssertEqual(line.detail, "The save did not finish.")
        // Fix round 1, 2: recovery has the first use of a surviving builder.
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID))
        rig.controller.beginRecovery()
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 8_000), "not while recovering")
        rig.controller.handle(.nothingToRecover, nowMs: 8_500)
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 9_000))
        XCTAssertEqual(rig.driver.plainSaves.map(\.identity.syncIdentifier), [workoutID.uuidString])
        XCTAssertEqual(rig.driver.plainSaves.map(\.finishedAtMs), [5_000])
    }

    func testAFinishWhileTheSessionStartsSavesOnceItRunsAndNotBefore() throws {
        let rig = try SessionRig()
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        try rig.finish()
        XCTAssertTrue(rig.driver.ends.isEmpty)
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 5_150), "no second save while it waits")
        rig.controller.handle(.started(handle), nowMs: 5_200)
        XCTAssertEqual(rig.driver.ends.count, 1)
        XCTAssertEqual(rig.driver.ends.first?.save?.finishedAtMs, 5_000)
        XCTAssertEqual(rig.controller.status.phase, .ending(workoutID, handle))
    }

    func testAFinishWhoseHealthRecordCannotBeWrittenStillEndsAndSavesTheSession() throws {
        // Fix round 1, 7.
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.fault.set(true)
        try rig.finish(nowMs: 5_000)
        let end = try XCTUnwrap(rig.driver.ends.last)
        XCTAssertEqual(end.handle, handle, "the sensors stop")
        XCTAssertEqual(end.save?.identity.syncIdentifier, workoutID.uuidString)
        XCTAssertEqual(end.save?.startedAtMs, 500)
        XCTAssertEqual(end.save?.finishedAtMs, 5_000, "the stored finish, read apart")
        XCTAssertTrue(rig.controller.status.recordProblem)
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: notSaved("busy", kept: true)),
                              nowMs: 5_200)
        rig.ended(handle, nowMs: 5_300)
        XCTAssertEqual(rig.controller.healthState(for: workoutID), .notSaved("busy"), "held in memory")
        XCTAssertTrue(rig.controller.status.diagnosticsLines(nowMs: 5_400).contains("Health record: not written"))
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 6_000))
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [handle])
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: .saved(
            HealthWorkoutMetrics(durationSeconds: 4, averageHeartRate: nil, activeKilocalories: nil))), nowMs: 6_100)
        XCTAssertEqual(rig.controller.healthState(for: workoutID), .saved)
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID))
        XCTAssertEqual(rig.unrecorded.load(), [workoutID], "kept apart from the store")
        // Storage back: still no second save of a saved workout, and the next successful store
        // read or write records it (fix round 2, partial 7).
        rig.fault.set(false)
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 7_000))
        rig.controller.reconcile(nowMs: 7_100)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)
        XCTAssertEqual(rig.unrecorded.load(), [])
        XCTAssertFalse(rig.controller.status.recordProblem)
    }

    func testASaveTheStoreCouldNotRecordIsRecordedAfterARelaunch() throws {
        // Fix round 2, partial 7.
        let folder = try StoreFolder()
        let unrecorded = MemoryUnrecordedHealthSaves()
        let workoutID: UUID
        do {
            let rig = try SessionRig(folder: folder, unrecorded: unrecorded)
            let (id, handle) = try rig.startRunning()
            workoutID = id
            rig.fault.set(true)
            try rig.finish()
            rig.saved(workoutID, handle, nowMs: 5_200)
            XCTAssertEqual(rig.controller.healthState(for: workoutID), .saved)
            XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .pending, "not recorded")
            XCTAssertEqual(unrecorded.load(), [workoutID])
        }
        let rig = try SessionRig(folder: folder, unrecorded: unrecorded)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: workoutID)?.saveState, .saved)
        XCTAssertEqual(HealthLine(rig.controller.healthState(for: workoutID))?.text, "In Health")
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID))
        XCTAssertEqual(unrecorded.load(), [])
        XCTAssertEqual(rig.controller.status.recovery, .confirmedNone, "nothing left unreported")
    }

    func testAStartWhileThePreviousWorkoutSavesGetsItsSessionWhenTheOldOneEnds() throws {
        // Fix round 1, 9.
        let rig = try SessionRig()
        let (first, handle) = try rig.startRunning()
        try rig.finish()
        rig.session.closeSummary(nowMs: 5_500)
        try startWorkout(rig.session, rig.store, nowMs: 6_000)
        let second = try XCTUnwrap(rig.workoutID)
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(rig.controller.workoutStarted(second, nowMs: 6_100), "the first session is still ending")
        rig.saved(first, handle, nowMs: 6_500)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [first, second])
        XCTAssertEqual(rig.driver.starts.last?.startedAtMs, 6_000)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testAFinishAfterAnUnaskedEndSavesWithTheBuilderTheSessionLeft() throws {
        // Fix round 1, 10.
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.ended(handle, nowMs: 1_000)
        try rig.finish()
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [handle])
        XCTAssertEqual(rig.driver.builderSaves.first?.save.finishedAtMs, 5_000)
        XCTAssertTrue(rig.driver.plainSaves.isEmpty)
        XCTAssertEqual(rig.controller.healthState(for: workoutID), .saving)
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 5_200))
    }

    func testASessionThatFailsWhileStartingBlocksANewStartUntilItEnded() throws {
        // Fix round 2, N4: the session exists until the driver reports it ended.
        let rig = try SessionRig()
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.failed(handle, SessionError(
            domain: "com.apple.healthkit", code: 3, message: "Collection did not begin.", isAnotherWorkout: false)), nowMs: 700)
        XCTAssertEqual(rig.controller.status.phase, .ending(workoutID, handle))
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 800), "the failed session still exists")
        XCTAssertEqual(rig.driver.starts.count, 1)
        rig.ended(handle, nowMs: 900)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertEqual(rig.driver.starts.count, 1, "no automatic restart after a failure")
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 1_000))
        XCTAssertEqual(rig.driver.mostLive, 1)
        XCTAssertTrue(rig.controller.status.diagnosticsLines(nowMs: 1_100).contains("Session error: start · com.apple.healthkit 3 · 0 s ago"))
    }

    func testAReplacementThatFailsLeavesTheFinishToTheEarlierSessionsBuilder() throws {
        // Fix round 2, partial 10.
        let rig = try SessionRig()
        let (workoutID, first) = try rig.startRunning()
        rig.ended(first, nowMs: 1_000)
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 2_000))
        let second = try XCTUnwrap(rig.driver.starts.last?.handle)
        XCTAssertTrue(rig.driver.releases.isEmpty, "not before the new session runs")
        rig.controller.handle(.failed(second, SessionError(
            domain: "com.apple.healthkit", code: 3, message: "No.", isAnotherWorkout: false)), nowMs: 2_100)
        XCTAssertEqual(rig.driver.releases, [second], "the failed replacement's builder goes")
        rig.ended(second, nowMs: 2_200)
        try rig.finish()
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [first])
        XCTAssertEqual(rig.controller.healthState(for: workoutID), .saving)
    }

    // MARK: Recovery and a process kill (S2, S3)

    func testALaunchWhoseStoreReadFailsLeavesRecoveryToBeAsked() throws {
        // Fix round 2, N3: never "none" on a failed read.
        let rig = try SessionRig(readsFail: true)
        XCTAssertEqual(rig.controller.status.recovery, .unknown)
        let read = try SessionRig()
        XCTAssertEqual(read.controller.status.recovery, .confirmedNone, "the same empty store, read")
    }

    func testARecoveredSessionIsHeldWhileTheStoreCannotBeReadThenAttached() throws {
        // Fix round 2, N3.
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        rig.readFault.set(true)
        let survivor = SessionHandle()
        rig.driver.add(survivor)
        rig.controller.handle(.recovered(survivor, workoutID: workoutID, running: true), nowMs: 2_000)
        XCTAssertEqual(rig.controller.status.phase, .recovering, "held, not discarded")
        XCTAssertEqual(rig.controller.status.recovery, .indeterminate(.storeUnreadable))
        XCTAssertTrue(rig.driver.ends.isEmpty)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 2_100))
        XCTAssertTrue(rig.driver.starts.isEmpty)
        rig.readFault.set(false)
        rig.controller.reconcile(nowMs: 2_200)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, survivor))
        XCTAssertEqual(rig.controller.status.recovery, .recovered)
        XCTAssertTrue(rig.driver.starts.isEmpty)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testAHeldRecoveredSessionOfAFinishedWorkoutAllowsNoPlainSave() throws {
        // Fix round 2, N3.
        let folder = try StoreFolder()
        let first: UUID
        do {
            let rig = try SessionRig(folder: folder)
            first = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.controller.beginRecovery()
        rig.readFault.set(true)
        let survivor = SessionHandle()
        rig.controller.handle(.recovered(survivor, workoutID: first, running: true), nowMs: 2_000)
        XCTAssertFalse(rig.controller.canRetryHealthSave(first))
        XCTAssertFalse(rig.controller.retryHealthSave(first, nowMs: 2_100))
        XCTAssertTrue(rig.driver.plainSaves.isEmpty)
        XCTAssertTrue(rig.driver.ends.isEmpty)
        rig.readFault.set(false)
        rig.controller.reconcile(nowMs: 2_200)
        XCTAssertEqual(rig.driver.ends.last?.handle, survivor)
        XCTAssertEqual(rig.driver.ends.last?.save?.identity.workoutID, first)
        XCTAssertEqual(rig.driver.ends.last?.save?.finishedAtMs, 4_000)
    }

    func testAKillDuringAWorkoutLosesNoSetAndTheRecoveredSessionIsReattachedNotDoubled() throws {
        let folder = try StoreFolder()
        let workoutID: UUID
        let survivor = SessionHandle()
        do {
            let rig = try SessionRig(folder: folder)
            workoutID = try rig.startRunning().0
            try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
            try logSet(rig.session, rig.store, reps: 9, nowMs: 1_200_000)
        }
        // The relaunched process: the store is the truth.
        let rig = try SessionRig(folder: folder)
        XCTAssertEqual(rig.session.screen.phase, .logging)
        XCTAssertEqual(rig.session.screen.loggedSets.map(\.reps), [10, 9])
        XCTAssertEqual(rig.controller.status.recovery, .unknown)
        // A resume before recovery asks for it and starts nothing (S2).
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_250_000))
        XCTAssertEqual(rig.driver.recoveries, 1)
        XCTAssertEqual(rig.controller.status.phase, .recovering)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_300_000), "no new session while recovering")
        rig.driver.add(survivor)
        rig.controller.handle(.recovered(survivor, workoutID: workoutID, running: true), nowMs: 1_300_500)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, survivor))
        XCTAssertTrue(rig.controller.status.recovered)
        XCTAssertEqual(rig.runningChanges, [true])
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_301_000))
        XCTAssertTrue(rig.driver.starts.isEmpty)
        XCTAssertEqual(rig.driver.mostLive, 1)
        XCTAssertTrue(rig.controller.status.diagnosticsLines(nowMs: 1_302_000).first?.contains("recovered yes") ?? false)

        // The recovered session is finished and saved like any other.
        try rig.finish(nowMs: 2_000_000)
        XCTAssertEqual(rig.driver.ends.last?.handle, survivor)
        XCTAssertEqual(rig.driver.ends.last?.save?.identity.syncIdentifier, workoutID.uuidString)
    }

    func testARecoveredSessionThatNamesNoWorkoutIsDiscardedNeverAttached() throws {
        // Fix round 1, 1: a session whose metadata names no workout is never taken for the open one.
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        let survivor = SessionHandle()
        rig.driver.add(survivor)
        rig.controller.handle(.recovered(survivor, workoutID: nil, running: true), nowMs: 2_000)
        rig.controller.handle(.metrics(survivor, heartRate: 150, activeKilocalories: 90), nowMs: 2_050)
        XCTAssertFalse(rig.controller.status.isRunning)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –", "no reading from another workout's session")
        XCTAssertEqual(rig.driver.ends.last?.handle, survivor)
        XCTAssertNil(rig.driver.ends.last?.save)
        XCTAssertTrue(rig.runningChanges.isEmpty)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 2_100), "not while the discarded session exists")
        XCTAssertTrue(rig.driver.starts.isEmpty)
        rig.ended(survivor, nowMs: 2_200)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID], "then the open workout gets its own")
        XCTAssertEqual(rig.driver.mostLive, 1)
        XCTAssertTrue(rig.controller.status.diagnosticsLines(nowMs: 2_300).contains { $0.hasPrefix("System: recovered session named no workout: discarded") })
    }

    func testARecoveredSessionOfAFinishedWorkoutIsSavedUnderItsOwnIdentityNotTheNewWorkouts() throws {
        // Fix round 1, 1: A finished and the process died; B starts before recovery returns.
        let folder = try StoreFolder()
        let first: UUID
        do {
            let rig = try SessionRig(folder: folder)
            first = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.controller.beginRecovery()
        rig.session.closeSummary(nowMs: 8_000)
        try startWorkout(rig.session, rig.store, nowMs: 8_100)
        let second = try XCTUnwrap(rig.workoutID)
        XCTAssertFalse(rig.controller.workoutStarted(second, nowMs: 8_200), "S1: B logs; no session until recovery settles")
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)

        let survivor = SessionHandle()
        rig.driver.add(survivor)
        rig.controller.handle(.recovered(survivor, workoutID: first, running: true), nowMs: 1_000_500)
        XCTAssertEqual(rig.controller.status.phase, .ending(first, survivor))
        let end = try XCTUnwrap(rig.driver.ends.last)
        XCTAssertEqual(end.handle, survivor)
        XCTAssertEqual(end.save?.identity.workoutID, first)
        XCTAssertEqual(end.save?.finishedAtMs, 4_000, "A's stored finish")
        XCTAssertTrue(rig.runningChanges.isEmpty, "never shown as B's session")
        rig.saved(first, survivor, nowMs: 1_001_000)
        XCTAssertEqual(try rig.store.healthWorkout(workoutID: first)?.saveState, .saved)
        // Then B gets its own session.
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [second])
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testARecoveredSessionOfASavedWorkoutIsDiscarded() throws {
        let folder = try StoreFolder()
        let workoutID: UUID
        do {
            let rig = try SessionRig(folder: folder)
            let started = try rig.startRunning()
            workoutID = started.0
            try rig.finish()
            rig.saved(workoutID, started.1, nowMs: 5_200)
        }
        let rig = try SessionRig(folder: folder)
        XCTAssertEqual(rig.controller.status.recovery, .confirmedNone, "nothing open or unsaved")
        rig.controller.beginRecovery()
        let late = SessionHandle()
        rig.controller.handle(.recovered(late, workoutID: workoutID, running: true), nowMs: 10_000)
        XCTAssertEqual(rig.driver.ends.last?.handle, late)
        XCTAssertNil(rig.driver.ends.last?.save)
    }

    func testRetryAndRecoveryNeverSaveOneWorkoutTwiceAtOnce() throws {
        // Fix round 1, 2: a recovered session waits for a plain save in flight.
        let rig = try SessionRig(access: .off)
        let workoutID = try rig.start()
        try rig.finish()
        rig.driver.access = .allowed
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 6_000))
        rig.controller.beginRecovery()
        let survivor = SessionHandle()
        rig.controller.handle(.recovered(survivor, workoutID: workoutID, running: true), nowMs: 6_100)
        XCTAssertTrue(rig.driver.ends.isEmpty, "waits for the save in flight")
        XCTAssertEqual(rig.controller.healthState(for: workoutID), .saving)
        XCTAssertFalse(rig.controller.retryHealthSave(workoutID, nowMs: 6_150))
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: nil, result: notSaved("busy", kept: false)),
                              nowMs: 6_200)
        XCTAssertEqual(rig.driver.ends.last?.handle, survivor)
        XCTAssertEqual(rig.driver.ends.last?.save?.identity.syncIdentifier, workoutID.uuidString, "then the builder saves")
        XCTAssertEqual(rig.driver.plainSaves.count, 1)
    }

    func testARecoveryThatFindsNothingStartsTheOpenWorkoutsSession() throws {
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        rig.controller.handle(.nothingToRecover, nowMs: 2_000)
        XCTAssertEqual(rig.controller.status.recovery, .confirmedNone)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID])
    }

    func testAnUnresolvedRecoveryStartsNoSessionAndLoggingGoesOn() throws {
        // Fix round 1, 6.
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        let error = SessionError(domain: "com.apple.healthkit", code: 6, message: "Database inaccessible.", isAnotherWorkout: false)
        rig.controller.handle(.recoveryFailed(error), nowMs: 2_000)
        XCTAssertEqual(rig.controller.status.recovery, .indeterminate(error))
        XCTAssertTrue(rig.driver.starts.isEmpty)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(rig.session.screen.loggedSets.count, 1)
        XCTAssertEqual(rig.controller.status.restCorner(restNote: rig.session.screen.restNote), .note("Buzz may be late"))
        XCTAssertTrue(rig.controller.status.diagnosticsLines(nowMs: 2_100).contains("Recovery: unresolved · com.apple.healthkit 6"))
        // The next resume asks again, and starts nothing until it is settled.
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_100_000))
        XCTAssertEqual(rig.driver.recoveries, 2)
        XCTAssertTrue(rig.driver.starts.isEmpty)
        rig.controller.handle(.nothingToRecover, nowMs: 1_100_500)
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    func testARecoveredSessionWhileAnotherIsAttachedIsEndedUnsaved() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        let stray = SessionHandle()
        rig.driver.add(stray)
        rig.controller.handle(.recovered(stray, workoutID: workoutID, running: true), nowMs: 900)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, handle))
        XCTAssertEqual(rig.driver.ends.map { $0.handle }, [stray])
        XCTAssertNil(rig.driver.ends.first?.save)
        rig.ended(stray, nowMs: 950)
        XCTAssertEqual(rig.driver.live, [handle])
    }

    // MARK: S4. The rest buzz with a session running

    func testCanPlayBuzz() {
        XCTAssertTrue(WatchSession.canPlayBuzz(scene: .active, sessionRunning: false))
        XCTAssertTrue(WatchSession.canPlayBuzz(scene: .active, sessionRunning: true))
        XCTAssertFalse(WatchSession.canPlayBuzz(scene: .inactive, sessionRunning: false), "build 8 without a session")
        XCTAssertTrue(WatchSession.canPlayBuzz(scene: .inactive, sessionRunning: true), "wrist down with a session")
        XCTAssertTrue(WatchSession.canPlayBuzz(scene: .background, sessionRunning: true), "out of front with a session")
        XCTAssertFalse(WatchSession.canPlayBuzz(scene: .background, sessionRunning: false))
    }

    func testWithASessionTheAppIsTheOnlyBuzzAndNoNotificationIsPending() throws {
        let rig = try SessionRig(permission: .granted)
        try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        XCTAssertEqual(rig.scheduler.alerts, [], "no notification while a session runs")
        XCTAssertEqual(rig.session.restBuzz, .inApp)
        rig.session.returnedToForeground(permission: .granted, pending: rig.scheduler.alerts, nowMs: 1_001_000)
        XCTAssertEqual(rig.scheduler.alerts, [], "a foreground reconcile keeps none")
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .inactive, loop: false)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs - 29_000, to: rest.deadlineMs + 5_000, scene: .inactive), 1)
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.session.screen.restBuzz?.atMs, rest.deadlineMs)
        XCTAssertEqual(rig.scheduler.alerts, [])
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 500), [])
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 6_000, to: rest.deadlineMs + 20_000, scene: .active), 0)
    }

    func testWithASessionAndNotificationsDeniedACrownPressStillGetsOneBuzz() throws {
        let rig = try SessionRig(permission: .denied)
        try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        // The Crown takes the app out of front before zero.
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .background, loop: false)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs - 29_000, to: rest.deadlineMs + 5_000, scene: .background), 1)
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 6_000, to: rest.deadlineMs + 20_000, scene: .active), 0)
    }

    func testWithoutASessionTheWristDownBuzzIsTheNotificationAsInBuild8() throws {
        let rig = try SessionRig(access: .off)
        try rig.start()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .inactive, loop: false)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs - 29_000, to: rest.deadlineMs + 5_000, scene: .inactive), 0)
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(rest: rest)])
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 200), full)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 6_000, to: rest.deadlineMs + 10_000, scene: .active), 0)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 11_000, to: rest.deadlineMs + 12_000, scene: .background), 0)
    }

    func testWhileASessionRunsANotificationInDeliveryPresentsNothingAndTheAppBuzzesOnce() throws {
        // Fix round 2, N2: one still in delivery from before the session is handed over at zero.
        let rig = try SessionRig()
        try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .inactive, loop: false)
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs), [])
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs, to: rest.deadlineMs + 5_000, scene: .inactive), 1)
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 6_000), [])
    }

    func testRestNotificationsArePulledTheMomentASessionStartsOrIsRecovered() throws {
        // Fix round 2, N2: pending and delivered.
        let old = RestKey(attemptID: UUID(), deadlineMs: 2_000_000)
        let rig = try SessionRig()
        rig.scheduler.preload(ScheduledRestAlert(rest: old))
        try rig.startRunning()
        XCTAssertEqual(rig.scheduler.alerts, [])

        let folder = try StoreFolder()
        let workoutID: UUID
        do {
            let first = try SessionRig(folder: folder)
            workoutID = try first.startRunning().0
        }
        let relaunched = try SessionRig(folder: folder)
        relaunched.scheduler.preload(ScheduledRestAlert(rest: old))
        relaunched.controller.beginRecovery()
        relaunched.controller.handle(.recovered(SessionHandle(), workoutID: workoutID, running: true), nowMs: 2_000)
        XCTAssertTrue(relaunched.session.workoutSessionIsRunning)
        XCTAssertEqual(relaunched.scheduler.alerts, [])
    }

    func testASessionThatStopsAtZeroWithTheAppAwayAnnouncesTheRestAtOnceAndOnce() throws {
        // Fix round 2, N1: the stop arrives at zero, before the tick that would have buzzed.
        let rig = try SessionRig()
        let (_, handle) = try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .background, loop: false)
        rig.controller.handle(.failed(handle, anotherWorkout()), nowMs: rest.deadlineMs)
        XCTAssertFalse(rig.session.takeAppBuzz(), "the app is away: not its haptic")
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(
            identifier: RestAlerts.nowIdentifier, fireAtMs: rest.deadlineMs, attemptID: rest.attemptID, immediate: true)])
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .system)
        // Handed to the app (wrist down, frontmost): presented once.
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 100), full)
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 200), [])
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 1_000, to: rest.deadlineMs + 5_000, scene: .background), 0)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 6_000, to: rest.deadlineMs + 9_000, scene: .active), 0)
        // Following the stored rest later never removes the announcement.
        rig.session.returnedToForeground(permission: .granted, pending: rig.scheduler.alerts, nowMs: rest.deadlineMs + 10_000)
        XCTAssertEqual(rig.scheduler.alerts.map(\.identifier), [RestAlerts.nowIdentifier])
    }

    func testASessionThatStopsAfterZeroWithTheAppActiveBuzzesInTheAppAtOnce() throws {
        // Fix round 2, N1: no tick ran since before zero; the session stops 3 s after it.
        let rig = try SessionRig()
        let (_, handle) = try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.controller.handle(.failed(handle, anotherWorkout()), nowMs: rest.deadlineMs + 3_000)
        XCTAssertTrue(rig.session.takeAppBuzz())
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.session.screen.restBuzz?.atMs, rest.deadlineMs + 3_000)
        XCTAssertEqual(rig.scheduler.alerts, [])
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 3_500), [])
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 4_000, to: rest.deadlineMs + 9_000, scene: .active), 0)
    }

    func testASessionStoppedOrPausedByTheSystemHandsTheRestBackAtOnce() throws {
        // Fix round 2, 6.
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        XCTAssertEqual(rig.scheduler.alerts, [])
        rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs - 20_000)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, handle), "still attached")
        XCTAssertFalse(rig.session.workoutSessionIsRunning)
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(rest: rest)])
        rig.controller.handle(.activity(handle, running: true), nowMs: rest.deadlineMs - 10_000)
        XCTAssertTrue(rig.session.workoutSessionIsRunning)
        XCTAssertEqual(rig.scheduler.alerts, [])
        rig.controller.handle(.activity(SessionHandle(), running: false), nowMs: rest.deadlineMs - 5_000)
        XCTAssertTrue(rig.session.workoutSessionIsRunning, "another session's state is ignored")
        XCTAssertEqual(rig.runningChanges, [true, false, true])
    }

    func testASessionThatFailsMidRestSchedulesTheNotificationForThatRestAtOnce() throws {
        let rig = try SessionRig()
        let (_, handle) = try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .inactive, loop: false)
        XCTAssertEqual(rig.scheduler.alerts, [])
        rig.controller.handle(.failed(handle, anotherWorkout()), nowMs: rest.deadlineMs - 20_000)
        XCTAssertFalse(rig.session.workoutSessionIsRunning)
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(rest: rest)], "build 8 again, for the live rest")
        XCTAssertEqual(rig.session.restBuzz, .notification)
        // A store read after the deadline, before any tick, decides nothing for the app.
        rig.session.reload(nowMs: rest.deadlineMs + 100)
        XCTAssertFalse(rig.session.takeAppBuzz())
        XCTAssertNotEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 1_000, to: rest.deadlineMs + 5_000, scene: .inactive), 0)
    }

    func testWithASessionPlus30sBeforeZeroBuzzesOnlyTheNewDeadline() throws {
        let rig = try SessionRig()
        try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let old = try XCTUnwrap(rig.session.screen.rest).key
        try runCommand(rig.session, rig.session.beginExtendRest(rig.session.screen.extendRestKey), on: rig.store,
                       nowMs: old.deadlineMs - 10_000)
        let new = try XCTUnwrap(rig.session.screen.rest).key
        XCTAssertEqual(new.deadlineMs, old.deadlineMs + 30_000)
        XCTAssertEqual(rig.scheduler.alerts, [])
        rig.session.tickRest(nowMs: old.deadlineMs - 9_000, scene: .background, loop: false)
        XCTAssertEqual(rig.buzzes(from: old.deadlineMs - 8_000, to: new.deadlineMs + 5_000, scene: .background), 1)
        XCTAssertEqual(rig.session.screen.restBuzz?.rest, new)
        XCTAssertEqual(rig.session.screen.restBuzz?.atMs, new.deadlineMs)
    }

    func testARestFirstReadWithTheWristDownAfterTheSessionWasRecoveredBuzzesAtItsDeadline() throws {
        let folder = try StoreFolder()
        let workoutID: UUID
        let deadline: Int64
        do {
            let rig = try SessionRig(folder: folder)
            workoutID = try rig.startRunning().0
            try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
            deadline = try XCTUnwrap(rig.session.screen.rest).deadlineMs
        }
        let rig = try SessionRig(folder: folder)
        rig.session.tickRest(nowMs: 1_010_000, scene: .inactive, loop: false)
        XCTAssertEqual(rig.buzzes(from: 1_011_000, to: 1_015_000, scene: .inactive), 0)
        rig.controller.beginRecovery()
        rig.controller.handle(.recovered(SessionHandle(), workoutID: workoutID, running: true), nowMs: 1_016_000)
        XCTAssertTrue(rig.session.workoutSessionIsRunning)
        XCTAssertEqual(rig.scheduler.alerts, [], "the app is the buzz now")
        XCTAssertEqual(rig.buzzes(from: 1_017_000, to: deadline + 5_000, scene: .inactive), 1)
        XCTAssertEqual(rig.session.screen.restBuzz?.atMs, deadline)
    }

    // MARK: Fix round 3: one owner and one announcement per rest

    private func runningRestInBackground(_ rig: SessionRig) throws -> (SessionHandle, RestKey) {
        let handle = try rig.startRunning().1
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .background, loop: false)
        return (handle, rest)
    }

    func testAnAnnouncementNotYetAcceptedIsTakenBackAndBuzzedWhenTheSessionRunsAgain() throws {
        // N1: paused at zero with the app away, running again before the system took it.
        let rig = try SessionRig()
        let (handle, rest) = try runningRestInBackground(rig)
        rig.scheduler.holdReports = true
        rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs)
        XCTAssertEqual(rig.scheduler.alerts.map(\.identifier), [RestAlerts.nowIdentifier])
        XCTAssertFalse(rig.session.takeAppBuzz())
        rig.controller.handle(.activity(handle, running: true), nowMs: rest.deadlineMs + 500)
        XCTAssertTrue(rig.session.takeAppBuzz(), "the app buzzes it now")
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.scheduler.alerts, [], "the announcement is taken back")
        rig.scheduler.deliverHeldReports()
        XCTAssertEqual(rig.session.presentation(forSystemAlert: rest, nowMs: rest.deadlineMs + 600), [])
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 1_000, to: rest.deadlineMs + 5_000, scene: .background), 0)
    }

    func testAnAnnouncementTheSystemRefusesIsTheAppsBuzzAtOnceOnlyIfTheAppCanPlayIt() throws {
        // N1, fix round 4 (2): never claimed by something that cannot announce it now.
        let rig = try SessionRig()
        let (handle, rest) = try runningRestInBackground(rig)
        rig.scheduler.refuseAdds = "Not allowed."
        rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs)
        XCTAssertFalse(rig.session.takeAppBuzz(), "no session and the app away: not claimed")
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .refused)
        XCTAssertEqual(rig.scheduler.alerts, [])
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 1_000, to: rest.deadlineMs + 3_000, scene: .background), 0)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 4_000, to: rest.deadlineMs + 9_000, scene: .active), 1)
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .app)
        XCTAssertEqual(rig.session.screen.restBuzz?.atMs, rest.deadlineMs + 4_000)
    }

    func testARestThatCameDueBeforeTheSessionTookTheBuzzIsNotAnnouncedAgainAtTheNextStop() throws {
        // N2: its notification sounded in the background (no claim); the session ran again after.
        let rig = try SessionRig()
        let (handle, rest) = try runningRestInBackground(rig)
        rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs - 20_000)
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(rest: rest)])
        rig.controller.handle(.activity(handle, running: true), nowMs: rest.deadlineMs + 10_000)
        XCTAssertFalse(rig.session.takeAppBuzz())
        rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs + 20_000)
        XCTAssertFalse(rig.session.takeAppBuzz())
        XCTAssertEqual(rig.scheduler.alerts, [], "no second announcement")
    }

    func testARestReadThatFailsAtTheStopStillHandsTheRestOnScreenOver() throws {
        // N4: fails open, as `isLive` does.
        let rig = try SessionRig()
        let (handle, rest) = try runningRestInBackground(rig)
        rig.session.failRestReads = true
        rig.controller.handle(.failed(handle, anotherWorkout()), nowMs: rest.deadlineMs)
        rig.session.failRestReads = false
        XCTAssertEqual(rig.scheduler.alerts.map(\.identifier), [RestAlerts.nowIdentifier])
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .system)
        XCTAssertEqual(rig.session.screen.restBuzz?.rest, rest)
    }

    // MARK: Fix round 4: a rest is claimed only by something that can announce it now

    /// A workout session runs, a set is logged, and the process is killed before the rest's end
    /// (`pausedFirst`: after the session paused, so the notification had the rest).
    private func restLeftByAKilledProcess(
        _ folder: StoreFolder, _ ownership: MemorySessionOwnership, _ buzzed: MemoryBuzzedRestStore,
        pausedFirst: Bool = false
    ) throws -> (UUID, RestKey) {
        let rig = try SessionRig(folder: folder, ownership: ownership, buzzed: buzzed)
        let (workoutID, handle) = try rig.startRunning()
        rig.session.tickRest(nowMs: 900, scene: .active, loop: false)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(rig.session.screen.rest).key
        rig.session.tickRest(nowMs: rest.deadlineMs - 30_000, scene: .background, loop: false)
        if pausedFirst {
            rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs - 20_000)
            XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(rest: rest)])
        }
        return (workoutID, rest)
    }

    func testARestDueWhileNoProcessOwnedItBuzzesOnceAtRecoveryWithinTwoMinutesOnly() throws {
        for (late, expected) in [(Int64(10_000), true), (300_000, false)] {
            let folder = try StoreFolder()
            let ownership = MemorySessionOwnership()
            let buzzed = MemoryBuzzedRestStore()
            let (workoutID, rest) = try restLeftByAKilledProcess(folder, ownership, buzzed)
            let rig = try SessionRig(folder: folder, ownership: ownership, buzzed: buzzed, launchMs: rest.deadlineMs + late)
            // The first read, out of front, does not hide it.
            rig.session.restReachedZero(nowMs: rest.deadlineMs + late)
            XCTAssertFalse(rig.session.takeAppBuzz())
            rig.controller.beginRecovery()
            rig.controller.handle(.recovered(SessionHandle(), workoutID: workoutID, running: true), nowMs: rest.deadlineMs + late + 500)
            XCTAssertTrue(rig.session.workoutSessionIsRunning)
            XCTAssertEqual(rig.session.takeAppBuzz(), expected, "\(late) ms after zero")
            XCTAssertEqual(rig.session.screen.restBuzz?.source == .app, expected)
            XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + late + 1_000, to: rest.deadlineMs + late + 5_000, scene: .background), 0)
            XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + late + 6_000, to: rest.deadlineMs + late + 8_000, scene: .active), 0)
            XCTAssertEqual(rig.scheduler.alerts, [])
        }
    }

    func testARestDueWhileNoProcessOwnedItIsAnnouncedAtOnceAtALaunchWithoutASession() throws {
        let folder = try StoreFolder()
        let ownership = MemorySessionOwnership()
        let buzzed = MemoryBuzzedRestStore()
        let (_, rest) = try restLeftByAKilledProcess(folder, ownership, buzzed)
        let rig = try SessionRig(folder: folder, ownership: ownership, buzzed: buzzed, launchMs: rest.deadlineMs + 10_000)
        rig.session.returnedToForeground(permission: .granted, pending: rig.scheduler.alerts, nowMs: rest.deadlineMs + 10_500)
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(
            identifier: RestAlerts.nowIdentifier, fireAtMs: rest.deadlineMs, attemptID: rest.attemptID, immediate: true)])
        XCTAssertEqual(rig.session.screen.restBuzz?.source, .system)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 11_000, to: rest.deadlineMs + 14_000, scene: .active), 0)
    }

    func testARestTheNotificationOwnedIsNotAnnouncedAgainAfterARelaunch() throws {
        let folder = try StoreFolder()
        let ownership = MemorySessionOwnership()
        let buzzed = MemoryBuzzedRestStore()
        let (workoutID, rest) = try restLeftByAKilledProcess(folder, ownership, buzzed, pausedFirst: true)
        XCTAssertNil(ownership.load(), "a paused session gave the buzz back")
        let rig = try SessionRig(folder: folder, ownership: ownership, buzzed: buzzed, launchMs: rest.deadlineMs + 10_000)
        rig.session.restReachedZero(nowMs: rest.deadlineMs + 10_000)
        rig.controller.beginRecovery()
        rig.controller.handle(.recovered(SessionHandle(), workoutID: workoutID, running: true), nowMs: rest.deadlineMs + 10_500)
        XCTAssertFalse(rig.session.takeAppBuzz(), "its notification was the announcement")
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 11_000, to: rest.deadlineMs + 14_000, scene: .active), 0)
    }

    func testAStoreFaultBeforeZeroKeepsTheNotificationForTheRestOnScreen() throws {
        let rig = try SessionRig()
        let (handle, rest) = try runningRestInBackground(rig)
        rig.session.failRestReads = true
        rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs - 5_000)
        rig.session.failRestReads = false
        XCTAssertEqual(rig.scheduler.alerts, [ScheduledRestAlert(rest: rest)], "fails open: never withdrawn")
    }

    func testASessionNotRunningWhenItsStartIsReportedDoesNotTakeTheBuzz() throws {
        let rig = try SessionRig()
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.activity(handle, running: false), nowMs: 650)
        rig.controller.handle(.started(handle), nowMs: 700)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, handle))
        XCTAssertTrue(rig.runningChanges.isEmpty, "paused: the notification keeps the buzz")
        XCTAssertFalse(rig.session.workoutSessionIsRunning)
        rig.controller.handle(.activity(handle, running: true), nowMs: 800)
        XCTAssertEqual(rig.runningChanges, [true])

        let again = try SessionRig()
        try again.start()
        let other = try XCTUnwrap(again.driver.starts.last?.handle)
        again.controller.handle(.activity(other, running: false), nowMs: 640)
        again.controller.handle(.activity(other, running: true), nowMs: 660)
        again.controller.handle(.started(other), nowMs: 700)
        XCTAssertEqual(again.runningChanges, [true])
    }

    // MARK: Fix round 5: one session; the session log; a rest waits when nothing can announce it

    func testAfterARestartOneSessionStartsAndNoOtherPathStartsASecondWhileItLives() throws {
        // Build 9 in the gym: a forced restart mid-workout, recovery found none, a new session
        // ran, then "another workout session started" stopped it.
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        rig.controller.handle(.nothingToRecover, nowMs: 1_000)
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.started(handle), nowMs: 1_100)
        XCTAssertTrue(rig.controller.status.isRunning)
        // Every other way to a start or a recovery while it lives.
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_200))
        XCTAssertFalse(rig.controller.workoutStarted(workoutID, nowMs: 1_250))
        rig.controller.reconcile(nowMs: 1_300)
        rig.controller.systemAskedToRecover(nowMs: 1_400)
        rig.controller.beginRecovery()
        rig.controller.handle(.nothingToRecover, nowMs: 1_500)
        rig.controller.handle(.recoveryFailed(.storeUnreadable), nowMs: 1_550)
        rig.controller.handle(.accessAnswered, nowMs: 1_600)
        rig.controller.handle(.activity(handle, running: false), nowMs: 1_700)
        rig.controller.handle(.activity(handle, running: true), nowMs: 1_800)
        rig.controller.handle(.ended(SessionHandle()), nowMs: 1_900)
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertEqual(rig.driver.recoveries, 2, "the system's call is followed (ruling); it found none")
        rig.controller.handle(.failed(handle, anotherWorkout()), nowMs: 2_000)
        rig.ended(handle, nowMs: 2_100)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 2_200))
        XCTAssertEqual(rig.driver.starts.count, 1, "our app started one session")
        let lines = rig.controller.status.diagnosticsLines(nowMs: 3_000)
        XCTAssertEqual(lines.first, "Session: recovering · recovered no · starts 1", "F3-07c (R1): recovery is asked")
        XCTAssertTrue(lines.contains("– system recovery call, followed · 1 s ago"), "\(lines)")
        XCTAssertTrue(lines.contains("#1 failed com.apple.healthkit 8 · 1 s ago"), "\(lines)")
    }

    func testTheSystemsRecoveredSessionReplacesOursQuietlyAndTheWorkoutSavesOnce() throws {
        // The coordinator's ruling on the gym sequence: recovery finds none at launch, a new
        // session runs, then the system's call brings back the old session naming the open
        // workout. Either order of that and our session's error 8.
        for failedFirst in [false, true] {
            let folder = try StoreFolder()
            do {
                let rig = try SessionRig(folder: folder)
                try rig.startRunning()
            }
            let rig = try SessionRig(folder: folder)
            let workoutID = try XCTUnwrap(rig.workoutID)
            rig.controller.beginRecovery()
            rig.controller.handle(.nothingToRecover, nowMs: 1_000)
            let ours = try XCTUnwrap(rig.driver.starts.first?.handle)
            rig.controller.handle(.started(ours), nowMs: 1_100)
            try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
            let old = SessionHandle()
            rig.driver.add(old)
            rig.controller.systemAskedToRecover(nowMs: 1_100_000)
            XCTAssertEqual(rig.driver.recoveries, 2)
            if failedFirst {
                rig.controller.handle(.failed(ours, anotherWorkout()), nowMs: 1_100_100)
                rig.ended(ours, nowMs: 1_100_150)
                XCTAssertEqual(rig.driver.starts.count, 1, "no new start while the system's session comes back")
            }
            rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 1_100_200)
            XCTAssertEqual(rig.controller.status.phase, .running(workoutID, old), "failedFirst \(failedFirst)")
            if failedFirst {
                XCTAssertEqual(rig.driver.releases, [ours], "its builder released, never saved")
            } else {
                XCTAssertEqual(rig.driver.ends.map(\.handle), [ours])
                XCTAssertNil(rig.driver.ends.first?.save, "ended quietly, no Health save")
                rig.controller.handle(.failed(ours, .ownNewerSession), nowMs: 1_100_300)
                rig.ended(ours, nowMs: 1_100_400)
            }
            XCTAssertEqual(rig.controller.status.phase, .running(workoutID, old), "one session attached")
            XCTAssertNil(rig.controller.status.workoutNotice(for: workoutID), "no failure notice")
            XCTAssertNil(rig.controller.status.lastError)
            XCTAssertEqual(rig.driver.starts.count, 1)
            XCTAssertTrue(rig.session.workoutSessionIsRunning, "the buzz follows the attached session")
            XCTAssertTrue(rig.controller.status.diagnosticsLines(nowMs: 1_101_000)
                .contains { line -> Bool in line.hasPrefix("#1 replaced by recovered") })
            try rig.finish(nowMs: 2_000_000)
            XCTAssertEqual(rig.driver.saves.count, 1, "one Health workout")
            XCTAssertEqual(rig.driver.ends.last?.handle, old)
            XCTAssertEqual(rig.driver.ends.last?.save?.identity.workoutID, workoutID)
            XCTAssertTrue(rig.driver.builderSaves.isEmpty)
        }
    }

    func testTheSystemsRecoveredSessionOfNoOrAFinishedWorkoutLeavesOursRunning() throws {
        let folder = try StoreFolder()
        let first: UUID
        do {
            let rig = try SessionRig(folder: folder)
            first = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.settleRecovery(nowMs: 7_000)
        rig.session.closeSummary(nowMs: 8_000)
        try startWorkout(rig.session, rig.store, nowMs: 8_100)
        let second = try XCTUnwrap(rig.workoutID)
        XCTAssertTrue(rig.controller.workoutStarted(second, nowMs: 8_200))
        let ours = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.started(ours), nowMs: 8_300)
        let nameless = SessionHandle()
        rig.controller.systemAskedToRecover(nowMs: 9_000)
        rig.controller.handle(.recovered(nameless, workoutID: nil, running: true), nowMs: 9_100)
        XCTAssertEqual(rig.controller.status.phase, .running(second, ours))
        XCTAssertEqual(rig.driver.ends.map(\.handle), [nameless])
        let old = SessionHandle()
        rig.controller.systemAskedToRecover(nowMs: 9_200)
        rig.controller.handle(.recovered(old, workoutID: first, running: true), nowMs: 9_300)
        XCTAssertEqual(rig.controller.status.phase, .running(second, ours), "ours goes on")
        XCTAssertEqual(rig.driver.ends.last?.handle, old)
        XCTAssertEqual(rig.driver.ends.last?.save?.identity.workoutID, first, "saved under its own workout")
        XCTAssertEqual(rig.driver.ends.last?.save?.finishedAtMs, 4_000)
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    func testARecoveredSessionWaitingForASaveIsEndedWhenOurStartFailsInstead() throws {
        // Fix round 6 (1), Codex's sequence: Finish while our replacement session is starting;
        // the system's session for that (now finished) workout waits for the save; ours then
        // fails with error 8 and the finish records no save. The recovered session is ended and
        // saved under the workout, never left collecting.
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.settleRecovery(nowMs: 1_000)
        let ours = try XCTUnwrap(rig.driver.starts.first?.handle)
        try rig.finish(nowMs: 2_000)
        XCTAssertTrue(rig.driver.ends.isEmpty, "the save waits for our session to run")
        let old = SessionHandle()
        rig.driver.add(old)
        rig.controller.systemAskedToRecover(nowMs: 2_200)
        XCTAssertEqual(rig.driver.recoveries, 2)
        rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 2_300)
        XCTAssertEqual(rig.controller.status.phase, .starting(workoutID, ours))
        XCTAssertEqual(HealthLine(rig.controller.healthState(for: workoutID))?.text, "Saving…")

        rig.controller.handle(.failed(ours, anotherWorkout()), nowMs: 2_400)
        XCTAssertEqual(rig.driver.ends.map(\.handle), [old], "the waiting session is ended now")
        XCTAssertEqual(rig.driver.ends.first?.save?.identity.workoutID, workoutID, "saved under its workout")
        XCTAssertEqual(HealthLine(rig.controller.healthState(for: workoutID))?.text, "Saving…")
        XCTAssertFalse(rig.controller.canRetryHealthSave(workoutID), "no second save while it saves")
        rig.ended(ours, nowMs: 2_500)
        rig.saved(workoutID, old, nowMs: 2_600)
        XCTAssertEqual(HealthLine(rig.controller.healthState(for: workoutID))?.text, "In Health")
        XCTAssertEqual(rig.driver.saves.count, 1, "one Health workout")
        XCTAssertEqual(rig.driver.releases, [ours], "ours left a builder: released once the workout saved")
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertTrue(rig.driver.live.isEmpty, "no session left collecting")
    }

    func testASystemCallDuringTheLaunchRecoveryAsksOnceMoreBeforeAnyStart() throws {
        // Fix round 6 (2): the launch lookup already has "none" queued when the system's call
        // arrives. Nothing starts until a fresh lookup answers.
        for comesBack in [true, false] {
            let folder = try StoreFolder()
            do {
                let rig = try SessionRig(folder: folder)
                try rig.startRunning()
            }
            let rig = try SessionRig(folder: folder)
            let workoutID = try XCTUnwrap(rig.workoutID)
            rig.controller.beginRecovery()
            rig.controller.systemAskedToRecover(nowMs: 900)
            rig.controller.handle(.nothingToRecover, nowMs: 1_000)
            XCTAssertEqual(rig.driver.recoveries, 2, "one fresh lookup")
            XCTAssertEqual(rig.controller.status.phase, .recovering)
            XCTAssertTrue(rig.driver.starts.isEmpty, "no start before it answers")
            XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 1_050))
            if comesBack {
                let old = SessionHandle()
                rig.driver.add(old)
                rig.controller.handle(.recovered(old, workoutID: workoutID, running: true), nowMs: 1_100)
                XCTAssertEqual(rig.controller.status.phase, .running(workoutID, old))
                XCTAssertTrue(rig.driver.starts.isEmpty)
            } else {
                rig.controller.handle(.nothingToRecover, nowMs: 1_100)
                XCTAssertEqual(rig.driver.recoveries, 2, "once only")
                XCTAssertEqual(rig.driver.starts.count, 1)
            }
            XCTAssertLessThanOrEqual(rig.driver.mostLive, 1)
        }
    }

    func testTheAdaptersRuleHoldsOneSessionAtATime() {
        var rule = OneSessionRule()
        let first = SessionHandle()
        let second = SessionHandle()
        let recovered = SessionHandle()
        XCTAssertTrue(rule.mayRecover)
        XCTAssertTrue(rule.admit(first))
        XCTAssertFalse(rule.admit(second), "no start while one is held")
        XCTAssertFalse(rule.mayRecover, "no recovery while one is held")
        rule.release(first)
        XCTAssertTrue(rule.admit(second))
        rule.hold(recovered)
        XCTAssertEqual(rule.reported(anotherWorkout(), on: second), .ownNewerSession, "our own newer session")
        XCTAssertEqual(rule.reported(anotherWorkout(), on: recovered), anotherWorkout())
        XCTAssertEqual(rule.reported(.failedWithoutError, on: second), .failedWithoutError)
        rule.release(second)
        rule.release(recovered)
        XCTAssertTrue(rule.mayRecover)
    }

    func testTheSessionLogKeepsTheLastTwelveEventsAndWhyEachStartWasAsked() throws {
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.controller.handle(.failed(handle, SessionError(
            domain: "com.apple.healthkit", code: 3, message: "", isAnotherWorkout: false)), nowMs: 800)
        rig.ended(handle, nowMs: 900)
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 1_000))
        let lines = rig.controller.status.diagnosticsLines(nowMs: 2_000)
        XCTAssertEqual(lines.first, "Session: starting · recovered no · starts 2")
        XCTAssertEqual(Array(lines.suffix(5)), [
            "#1 start (tap) · 1 s ago", "#1 started · 1 s ago", "#1 failed com.apple.healthkit 3 · 1 s ago",
            "#1 ended · 1 s ago", "#2 start (resume) · 1 s ago",
        ])
        for index in 0..<10 {
            rig.controller.handle(.ended(SessionHandle()), nowMs: 3_000 + Int64(index))
        }
        XCTAssertEqual(WorkoutSessionStatus.logLimit, 12)
        XCTAssertEqual(rig.controller.status.sessionLog.count, WorkoutSessionStatus.logLimit)
        XCTAssertEqual(rig.controller.status.sessionLog.last?.atMs, 3_009, "the newest kept, oldest first")
    }

    func testWithNotificationsOffAStopInTheBackgroundLeavesTheRestForTheNextMomentWithinTwoMinutes() throws {
        for (back, expected) in [(Int64(30_000), 1), (130_000, 0)] {
            let rig = try SessionRig(permission: .denied)
            let (handle, rest) = try runningRestInBackground(rig)
            rig.controller.handle(.activity(handle, running: false), nowMs: rest.deadlineMs + 1_000)
            XCTAssertFalse(rig.session.takeAppBuzz(), "the session stopped: the app cannot play it")
            XCTAssertEqual(rig.session.screen.restBuzz?.source, .waiting)
            XCTAssertEqual(
                rig.buzzes(from: rest.deadlineMs + back, to: rest.deadlineMs + back + 3_000, scene: .active), expected,
                "\(back) ms after zero")
        }
    }

    func testARestWaitingToBeAnnouncedSurvivesARelaunch() throws {
        let folder = try StoreFolder()
        let ownership = MemorySessionOwnership()
        let buzzed = MemoryBuzzedRestStore()
        let rest: RestKey
        do {
            let rig = try SessionRig(folder: folder, ownership: ownership, buzzed: buzzed)
            let (handle, due) = try runningRestInBackground(rig)
            rest = due
            rig.scheduler.refuseAdds = "Not allowed."
            rig.controller.handle(.activity(handle, running: false), nowMs: due.deadlineMs)
            XCTAssertEqual(rig.session.screen.restBuzz?.source, .refused)
        }
        XCTAssertEqual(ownership.loadUnowned(), rest)
        let rig = try SessionRig(folder: folder, ownership: ownership, buzzed: buzzed, launchMs: rest.deadlineMs + 30_000)
        rig.session.restReachedZero(nowMs: rest.deadlineMs + 30_000)
        XCTAssertEqual(rig.buzzes(from: rest.deadlineMs + 31_000, to: rest.deadlineMs + 34_000, scene: .active), 1)
        XCTAssertNil(ownership.loadUnowned())
    }

    func testOnlyARunningRecoveredSessionOwnsTheBuzzAlsoAfterAHeldRecovery() throws {
        // N3, partial 6.
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
        }
        let rig = try SessionRig(folder: folder)
        let workoutID = try XCTUnwrap(rig.workoutID)
        rig.controller.beginRecovery()
        let paused = SessionHandle()
        rig.controller.handle(.recovered(paused, workoutID: workoutID, running: false), nowMs: 2_000)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, paused))
        XCTAssertTrue(rig.runningChanges.isEmpty, "a paused survivor never owns the buzz")
        XCTAssertFalse(rig.session.workoutSessionIsRunning)
        rig.controller.handle(.activity(paused, running: true), nowMs: 2_500)
        XCTAssertEqual(rig.runningChanges, [true])

        let again = try SessionRig(folder: folder)
        again.controller.beginRecovery()
        again.readFault.set(true)
        let held = SessionHandle()
        again.controller.handle(.recovered(held, workoutID: workoutID, running: true), nowMs: 3_000)
        again.controller.handle(.activity(held, running: false), nowMs: 3_100)
        again.readFault.set(false)
        again.controller.reconcile(nowMs: 3_200)
        XCTAssertEqual(again.controller.status.phase, .running(workoutID, held))
        XCTAssertTrue(again.runningChanges.isEmpty, "paused while held: the activity is applied")
        XCTAssertFalse(again.session.workoutSessionIsRunning)
    }

    func testAFailedSessionThatReportsStartedLateStillOpensTheGateWhenItEnds() throws {
        // N5.
        let rig = try SessionRig()
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.failed(handle, SessionError(
            domain: "com.apple.healthkit", code: 3, message: "Collection did not begin.", isAnotherWorkout: false)), nowMs: 700)
        rig.controller.handle(.started(handle), nowMs: 750)
        XCTAssertEqual(rig.controller.status.phase, .ending(workoutID, handle))
        XCTAssertTrue(rig.driver.ends.isEmpty, "not discarded: it is ending already")
        XCTAssertTrue(rig.runningChanges.isEmpty)
        rig.ended(handle, nowMs: 900)
        XCTAssertEqual(rig.controller.status.phase, .idle)
        XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 1_000))
    }

    func testAHeldSessionThatEndsKeepsItsSaveForTheNextReadAndTheOpenWorkoutGetsASession() throws {
        // N6.
        let folder = try StoreFolder()
        let first: UUID
        do {
            let rig = try SessionRig(folder: folder)
            first = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.controller.beginRecovery()
        rig.session.closeSummary(nowMs: 8_000)
        try startWorkout(rig.session, rig.store, nowMs: 8_100)
        let second = try XCTUnwrap(rig.workoutID)
        XCTAssertFalse(rig.controller.workoutStarted(second, nowMs: 8_200))
        rig.readFault.set(true)
        let survivor = SessionHandle()
        rig.driver.add(survivor)
        rig.controller.handle(.recovered(survivor, workoutID: first, running: true), nowMs: 9_000)
        XCTAssertEqual(rig.controller.status.phase, .recovering)
        rig.ended(survivor, nowMs: 9_100)
        XCTAssertTrue(rig.driver.starts.isEmpty, "its own store read fails too: no start yet")
        XCTAssertFalse(rig.controller.canRetryHealthSave(first), "recovery has the first use of the builder")
        rig.readFault.set(false)
        rig.controller.reconcile(nowMs: 9_200)
        // Fix round 4 (5): the reconcile that resolves it checks the open workout's start again.
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [second], "the open workout gets its session")
        XCTAssertEqual(rig.driver.builderSaves.map { $0.handle }, [survivor])
        XCTAssertEqual(rig.driver.builderSaves.first?.save.identity.workoutID, first)
        XCTAssertEqual(rig.driver.builderSaves.first?.save.finishedAtMs, 4_000)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testAHeldSessionThatEndsLetsTheOpenWorkoutStartAtOnceWhenItCanBeRead() throws {
        // N6 (H65): held because only its workout's record could not be read; the open workout
        // can be read, so its session starts when the held one ends, not at the next reconcile.
        let folder = try StoreFolder()
        let first: UUID
        do {
            let rig = try SessionRig(folder: folder)
            first = try rig.startRunning().0
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.controller.beginRecovery()
        rig.session.closeSummary(nowMs: 8_000)
        try startWorkout(rig.session, rig.store, nowMs: 8_100)
        let second = try XCTUnwrap(rig.workoutID)
        XCTAssertFalse(rig.controller.workoutStarted(second, nowMs: 8_200))
        rig.failingReads.names = ["record"]
        let survivor = SessionHandle()
        rig.driver.add(survivor)
        rig.controller.handle(.recovered(survivor, workoutID: first, running: true), nowMs: 9_000)
        XCTAssertEqual(rig.controller.status.phase, .recovering, "held")
        XCTAssertTrue(rig.driver.starts.isEmpty)
        rig.ended(survivor, nowMs: 9_100)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [second], "started when the held one ended")
        XCTAssertTrue(rig.driver.builderSaves.isEmpty, "its save waits for the record to read")
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    func testARecoveredSessionWhoseSaveStateCannotBeReadIsHeldNeverSavedAgain() throws {
        // Partial N3.
        let folder = try StoreFolder()
        let workoutID: UUID
        do {
            let rig = try SessionRig(folder: folder)
            let started = try rig.startRunning()
            workoutID = started.0
            try rig.finish()
            rig.saved(workoutID, started.1, nowMs: 5_200)
        }
        let rig = try SessionRig(folder: folder)
        rig.controller.beginRecovery()
        rig.failingReads.names = ["record"]
        let survivor = SessionHandle()
        rig.controller.handle(.recovered(survivor, workoutID: workoutID, running: true), nowMs: 10_000)
        XCTAssertEqual(rig.controller.status.phase, .recovering)
        XCTAssertTrue(rig.driver.ends.isEmpty, "no second save")
        rig.failingReads.names = []
        rig.controller.reconcile(nowMs: 10_100)
        XCTAssertEqual(rig.driver.ends.last?.handle, survivor)
        XCTAssertNil(rig.driver.ends.last?.save)
    }

    // MARK: S5, S6. What the screens and Diagnostics show

    func testReadingsShowOnlyFromTheRunningSessionAndDiagnosticsNeverCarryThem() throws {
        let rig = try SessionRig()
        let workoutID = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –", "before the session runs")
        rig.controller.handle(.metrics(handle, heartRate: 173, activeKilocalories: 389), nowMs: 650)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –", "not from a session still starting")
        rig.controller.handle(.started(handle), nowMs: 700)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –", "before the first reading")
        XCTAssertEqual(rig.controller.status.energyText, "– –")
        XCTAssertEqual(rig.controller.status.restCorner(restNote: "Buzz may be late"), .heartRate("– –"))
        rig.controller.handle(.metrics(handle, heartRate: nil, activeKilocalories: 389), nowMs: 750)
        XCTAssertEqual(rig.controller.status.heartRateText, "– –")
        XCTAssertEqual(rig.controller.status.energyText, "389")
        rig.controller.handle(.metrics(handle, heartRate: 173, activeKilocalories: nil), nowMs: 800)
        XCTAssertEqual(rig.controller.status.heartRateText, "173")
        XCTAssertEqual(rig.controller.status.energyText, "389", "kept until a newer reading")
        XCTAssertEqual(rig.controller.status.heartRateAccessibilityLabel, "Heart rate 173 beats per minute")
        XCTAssertEqual(rig.controller.status.restCorner(restNote: "Buzz may be late"), .heartRate("173"))
        rig.controller.handle(.metrics(SessionHandle(), heartRate: 90, activeKilocalories: 1), nowMs: 850)
        XCTAssertEqual(rig.controller.status.heartRateText, "173", "another session's readings are ignored")
        for line in rig.controller.status.diagnosticsLines(nowMs: 860) {
            XCTAssertFalse(line.contains("173"), line)
            XCTAssertFalse(line.contains("389"), line)
        }
        rig.controller.handle(.systemEvent(handle, "paused"), nowMs: 900)

        try logSet(rig.session, rig.store, reps: 10, nowMs: 1_000_000)
        try rig.finish(nowMs: 2_000_000)
        rig.saved(workoutID, handle, metrics: HealthWorkoutMetrics(
            durationSeconds: 1_999, averageHeartRate: 173, activeKilocalories: 389), nowMs: 2_100_000)
        let lines = rig.controller.status.diagnosticsLines(nowMs: 2_200_000)
        XCTAssertEqual(lines.first, "Session: none · recovered no · starts 1")
        XCTAssertTrue(lines.contains("Recovery: none found"), "\(lines)")
        XCTAssertTrue(lines.contains("System: paused · 2199 s ago"), "\(lines)")
        XCTAssertTrue(lines.contains("Health access: allowed"))
        XCTAssertTrue(lines.contains("Health save: saved"))
        for line in lines {
            XCTAssertFalse(line.contains("173"), line)
            XCTAssertFalse(line.contains("389"), line)
        }
        // Nothing of the session goes to the phone: only the workout's own operations wait.
        let kinds = try rig.store.pendingOperations().map(\.operation.kind)
        XCTAssertEqual(kinds, [.startWorkout, .confirmSet, .finishWorkout])
    }

    func testDiagnosticsShowNoPlatformTextEvenWhenItCarriesReadings() throws {
        // Fix round 1, 12: an error whose text holds heart-rate and energy figures.
        let carrying = "Heart rate 173 bpm, 389 kcal at 12:00"
        let rig = try SessionRig()
        let (workoutID, handle) = try rig.startRunning()
        rig.controller.handle(.operationFailed(handle, operation: "metadata", SessionError(
            domain: "com.apple.healthkit", code: 3, message: carrying, isAnotherWorkout: false)), nowMs: 750)
        rig.controller.handle(.failed(handle, SessionError(
            domain: "com.apple.healthkit", code: 6, message: carrying, isAnotherWorkout: false)), nowMs: 800)
        try rig.finish()
        rig.ended(handle, nowMs: 5_150)
        XCTAssertTrue(rig.controller.retryHealthSave(workoutID, nowMs: 5_200))
        rig.controller.handle(.saveFinished(workoutID: workoutID, handle: handle, result: .notSaved(SessionError(
            domain: "com.apple.healthkit", code: 7, message: carrying, isAnotherWorkout: false), builderKept: true, metrics: nil)),
            nowMs: 5_300)
        rig.controller.beginRecovery()
        rig.controller.handle(.recoveryFailed(SessionError(
            domain: "com.apple.healthkit", code: 11, message: carrying, isAnotherWorkout: false)), nowMs: 5_400)
        let lines = rig.controller.status.diagnosticsLines(nowMs: 5_500)
        XCTAssertTrue(lines.contains("Session error: session · com.apple.healthkit 6 · 4 s ago"), "\(lines)")
        XCTAssertTrue(lines.contains("Health step failed: metadata · com.apple.healthkit 3 · 4 s ago"), "\(lines)")
        XCTAssertTrue(lines.contains("Health save: not saved · com.apple.healthkit 7"), "\(lines)")
        XCTAssertTrue(lines.contains("Recovery: unresolved · com.apple.healthkit 11"), "\(lines)")
        for line in lines {
            XCTAssertFalse(line.contains("173"), line)
            XCTAssertFalse(line.contains("389"), line)
            XCTAssertFalse(line.contains("kcal"), line)
        }
    }

    func testTheSummaryShowsADashWhereNoFigureExists() {
        let none = WorkoutSessionStatus.summaryMetrics(nil, storedDuration: "47:12", sets: 14)
        XCTAssertEqual(none.map(\.value), ["47:12", "– –", "– –", "14"])
        XCTAssertEqual(none[1].accessibilityLabel, "Average heart rate, none")
        let some = WorkoutSessionStatus.summaryMetrics(
            HealthWorkoutMetrics(durationSeconds: nil, averageHeartRate: nil, activeKilocalories: 12.4),
            storedDuration: "– –", sets: 0)
        XCTAssertEqual(some.map(\.value), ["– –", "– –", "12", "0"])
        XCTAssertNil(HealthLine(nil))
        XCTAssertNil(HealthLine(.notSaved(""))?.detail)
    }

    func testAReadingIsNeverShownWithoutARunningSession() {
        var status = WorkoutSessionStatus()
        status.heartRate = 120
        status.activeKilocalories = 30
        for phase in [SessionPhase.idle, .recovering, .starting(UUID(), SessionHandle()), .ending(UUID(), SessionHandle())] {
            status.phase = phase
            XCTAssertEqual(status.heartRateText, "– –", "\(phase)")
            XCTAssertEqual(status.energyText, "– –", "\(phase)")
            XCTAssertEqual(status.heartRateAccessibilityLabel, "Heart rate, no reading")
        }
        status.phase = .running(UUID(), SessionHandle())
        XCTAssertEqual(status.heartRateText, "120")
        XCTAssertEqual(status.energyAccessibilityLabel, "30 active kilocalories")
    }

    func testTheTodayNoticeIsOnlyForHealthOff() throws {
        var status = WorkoutSessionStatus()
        XCTAssertNil(status.todayNotice)
        status.access = .allowed
        XCTAssertNil(status.todayNotice)
        status.access = .off
        XCTAssertEqual(status.todayNotice, SessionNotice(
            text: "Health off", showsHowToAllow: true, icon: "heart.slash",
            spoken: "Health access is off. No heart rate, and the rest buzz can be late."))
        // Fix round 5 (5): W3's rest notes, a few words; the sentence is spoken.
        XCTAssertEqual(SessionNotice.rest("Buzz may be late").text, "May be late")
        XCTAssertEqual(SessionNotice.rest(RestAlerts.deniedHint).text, "Notifications off")
        XCTAssertEqual(SessionNotice.rest(RestAlerts.deniedHint).icon, "bell.slash")
        XCTAssertEqual(SessionNotice.rest(RestAlerts.deniedHint).spoken, RestAlerts.deniedHint)
        XCTAssertEqual(SessionNotice.rest("The end-of-rest buzz could not be scheduled: busy").text, "Buzz not set")
        XCTAssertEqual(HealthLine(.saved)?.text, "In Health")
        XCTAssertEqual(HealthLine(.saved)?.spoken, "Saved to Health")
    }
}
