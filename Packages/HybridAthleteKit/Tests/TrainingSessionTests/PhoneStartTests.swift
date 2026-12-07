import Foundation
import GRDB
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F3-07b host tests for the decisions: the phone's `Start on watch`, the watch's answer on its
/// screen, which figures are sent and when, and what P1, P2 and P6 show of them. Synthetic
/// numbers. Opening the watch app, the session's start and real figures are the device test's.
final class PhoneStartTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    private var folder: StoreFolder!

    override func setUpWithError() throws {
        folder = try StoreFolder()
    }

    override func tearDown() {
        folder = nil
    }

    private func seeded(_ store: AppDatabase) throws -> UUID {
        try store.seedSyntheticPlan(token: UUID(), plan: .gymA).plannedSessionID
    }

    /// The phone told this watch that it takes figures.
    private func takesFigures(_ watch: AppDatabase) throws {
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: UUID()), nowMs: 5)
    }

    // MARK: The phone asks

    // B1: nothing but the watch's start record in the phone's store makes it started.
    func testStartedIsShownOnlyOnceTheStartRecordIsOnThePhone() throws {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let planned = try seeded(watch)
        var ask = PhoneStartAsk()
        XCTAssertEqual(ask.phase, .ready)
        let request = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_000, monotonicMs: 5_000))
        XCTAssertEqual(request.plannedSessionID, planned)
        XCTAssertEqual(request.madeAtMs, 100_000)
        XCTAssertEqual(ask.phase, .asking)
        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .asking)

        guard case .started(let workout) = try watch.answerStartRequest(request, nowMs: 102_000) else {
            return XCTFail("the request was refused")
        }
        XCTAssertFalse(try ask.settle(with: phone), "started on the watch; the record is not here yet")
        XCTAssertEqual(ask.phase, .asking)
        try sync(watch, phone)
        XCTAssertTrue(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .started)
        XCTAssertFalse(try ask.settle(with: phone), "seen once")
        XCTAssertNil(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 103_000, monotonicMs: 8_000), "not while it runs")

        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 110_000)
        try sync(watch, phone)
        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .ready, "the next workout can be started")
    }

    // B2: a double tap makes one request; Try again makes a new one for the same wish.
    func testTapsWhileAskingMakeNoRequestAndTryAgainKeepsTheWish() throws {
        let phone = try folder.open("phone", .phone)
        let planned = UUID()
        var ask = PhoneStartAsk()
        let first = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_000, monotonicMs: 5_000))
        XCTAssertNil(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_200, monotonicMs: 5_200))
        XCTAssertFalse(ask.checkAnswer(monotonicMs: 14_999))
        XCTAssertEqual(ask.phase, .asking)
        XCTAssertTrue(ask.checkAnswer(monotonicMs: 15_000), "10 s without a start record")
        XCTAssertEqual(ask.phase, .noAnswer)
        XCTAssertFalse(ask.checkAnswer(monotonicMs: 16_000), "said once")

        let again = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 112_000, monotonicMs: 17_000))
        XCTAssertNotEqual(again.requestID, first.requestID)
        XCTAssertEqual(again.askID, first.requestID)
        XCTAssertEqual(ask.phase, .asking)
        XCTAssertFalse(ask.checkAnswer(monotonicMs: 26_999), "the wait starts again")
    }

    func testAStartThatArrivesAfterNoAnswerStillCounts() throws {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let planned = try seeded(watch)
        var ask = PhoneStartAsk()
        let first = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_000, monotonicMs: 0))
        XCTAssertTrue(ask.checkAnswer(monotonicMs: 10_000))
        _ = try ask.begin(plannedSessionID: planned, store: phone, wallMs: 111_000, monotonicMs: 11_000)
        // The first request got there; that workout is already finished when the phone hears of it.
        guard case .started(let workout) = try watch.answerStartRequest(first, nowMs: 112_000) else {
            return XCTFail("the request was refused")
        }
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 113_000)
        try sync(watch, phone)
        XCTAssertTrue(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .ready, "Today shows the finished workout")
    }

    // Build 12 fix round 1, 5: the number of the watch's start was already used, as on 7 December, so
    // the phone refuses the record for good. It never says started, and the next tap is a new wish.
    func testAStartThePhoneRefusedIsNotShownAsStartedAndTheNextTapCanStartAgain() throws {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let planned = try seeded(watch)
        var ask = PhoneStartAsk()
        let first = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_000, monotonicMs: 0))
        guard case .started(let workout) = try watch.answerStartRequest(first, nowMs: 101_000) else {
            return XCTFail("the request was refused")
        }
        let start = try XCTUnwrap(try watch.pendingOperations().first).operation
        let holder = WorkoutOperation(
            operationID: UUID(), senderInstallationID: start.senderInstallationID, senderEpoch: start.senderEpoch,
            sequence: start.sequence, writerGeneration: start.writerGeneration, workoutID: start.workoutID,
            kind: .confirmSet, body: Data("x".utf8))
        XCTAssertEqual(try phone.ingest(holder, nowMs: 102_000).disposition, .refused)
        let receipt = try phone.ingest(start, nowMs: 103_000)
        XCTAssertEqual(receipt.reason, .sequenceReused)
        try watch.acknowledge(receipt, nowMs: 104_000)

        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .asking)
        XCTAssertTrue(ask.checkAnswer(monotonicMs: 10_000))
        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .noAnswer, "as any request without an answer")

        // While that workout is open a new wish changes nothing on the watch (B3).
        let second = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 111_000, monotonicMs: 11_000))
        XCTAssertEqual(second.askID, second.requestID, "a new wish")
        XCTAssertEqual(try watch.answerStartRequest(second, nowMs: 112_000), .refused(.workoutOpen))
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 113_000)
        try sync(watch, phone)
        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertTrue(ask.checkAnswer(monotonicMs: 21_000))

        let third = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 122_000, monotonicMs: 22_000))
        XCTAssertEqual(third.askID, second.askID, "no start record for this wish yet, so it goes on")
        guard case .started = try watch.answerStartRequest(third, nowMs: 123_000) else {
            return XCTFail("the new wish was refused")
        }
        try sync(watch, phone)
        XCTAssertTrue(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .started)
    }

    /// The phone app asks at 100 s and is gone: its store is closed with the request in it.
    private func askThenQuit(_ planned: UUID) throws -> StartRequest {
        let phone = try folder.open("phone", .phone)
        var ask = PhoneStartAsk()
        return try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_000, monotonicMs: 0))
    }

    // Fix round 1, 1: the phone restarts after the first workout started and finished on the watch,
    // with both records still on their way. The next tap starts nothing more.
    func testAWishOutlivesAPhoneRestartWhileItsRecordsAreWithheld() throws {
        let watch = try folder.open("watch", .watch)
        let planned = try seeded(watch)
        let first = try askThenQuit(planned)
        guard case .started(let workout) = try watch.answerStartRequest(first, nowMs: 102_000) else {
            return XCTFail("the request was refused")
        }
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 105_000)

        let phone = try folder.open("phone", .phone)
        var ask = PhoneStartAsk()
        let next = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 500_000, monotonicMs: 0))
        XCTAssertEqual(try watch.answerStartRequest(next, nowMs: 501_000), .refused(.superseded))
        XCTAssertNil(try watch.activeWorkoutID())
        XCTAssertEqual(try watch.rawOperations().count, 2, "one start, one finish")

        // The records arrive: the wish has ended, and the next tap is a new one.
        try sync(watch, phone)
        XCTAssertTrue(try ask.settle(with: phone), "the start of a request made before the restart counts")
        XCTAssertEqual(ask.phase, .ready)
        let fresh = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 600_000, monotonicMs: 100_000))
        guard case .started = try watch.answerStartRequest(fresh, nowMs: 601_000) else {
            return XCTFail("a new wish was refused")
        }
    }

    func testAWishThatNeverStartedAnythingCanStillStartAfterARestart() throws {
        let watch = try folder.open("watch", .watch)
        let planned = try seeded(watch)
        let first = try askThenQuit(planned)
        // It arrived too late and was refused.
        XCTAssertEqual(try watch.answerStartRequest(first, nowMs: 200_000), .refused(.stale))
        let phone = try folder.open("phone", .phone)
        var ask = PhoneStartAsk()
        let next = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 500_000, monotonicMs: 0))
        XCTAssertEqual(next.askID, first.askID)
        guard case .started = try watch.answerStartRequest(next, nowMs: 501_000) else {
            return XCTFail("the request was refused")
        }
        try sync(watch, phone)
        XCTAssertTrue(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .started)
    }

    // A request that cannot be stored is not made, so none is sent, and the button stays as it was.
    func testARequestThatCannotBeStoredIsNotMade() throws {
        let fault = Fault(on: true)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "makeStartRequest", fault: fault)
        var ask = PhoneStartAsk()
        XCTAssertThrowsError(try ask.begin(plannedSessionID: UUID(), store: phone, wallMs: 100_000, monotonicMs: 0))
        XCTAssertEqual(ask.phase, .ready)
        fault.set(false)
        XCTAssertNotNil(try ask.begin(plannedSessionID: UUID(), store: phone, wallMs: 101_000, monotonicMs: 1_000))
    }

    func testAnOldNoAnswerIsGoneWhenTheAppComesBackAndTheWishStays() throws {
        let phone = try folder.open("phone", .phone)
        let planned = UUID()
        var ask = PhoneStartAsk()
        let first = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 100_000, monotonicMs: 0))
        XCTAssertTrue(ask.checkAnswer(monotonicMs: 10_000))
        ask.cameToFront(monotonicMs: 60_000)
        XCTAssertEqual(ask.phase, .noAnswer, "the request may still be answered")
        ask.cameToFront(monotonicMs: 60_001)
        XCTAssertEqual(ask.phase, .ready)
        let later = try XCTUnwrap(try ask.begin(plannedSessionID: planned, store: phone, wallMs: 900_000, monotonicMs: 800_000))
        XCTAssertEqual(later.askID, first.askID)
    }

    func testTheButtonAndBannerOfEachState() throws {
        let phone = try folder.open("phone", .phone)
        var ask = PhoneStartAsk()
        var button = PhoneStartButton.make(ask, link: .notInReach, workoutName: "Gym B")
        XCTAssertEqual(button.title, "Start on watch")
        XCTAssertTrue(button.isEnabled, "the system can open the watch app")
        XCTAssertTrue(button.isProminent)
        XCTAssertNil(button.banner)
        XCTAssertFalse(PhoneStartButton.make(ask, link: .noWatchApp, workoutName: "Gym B").isEnabled)

        _ = try ask.begin(plannedSessionID: UUID(), store: phone, wallMs: 1, monotonicMs: 0)
        button = PhoneStartButton.make(ask, link: .connected, workoutName: "Gym B")
        XCTAssertEqual(button.title, "Starting on watch…")
        XCTAssertTrue(button.isAsking)
        XCTAssertFalse(button.isEnabled)

        _ = ask.checkAnswer(monotonicMs: 10_000)
        button = PhoneStartButton.make(ask, link: .notInReach, workoutName: "Gym B")
        XCTAssertEqual(button.title, "Try again")
        XCTAssertTrue(button.isEnabled)
        XCTAssertFalse(button.isProminent)
        XCTAssertEqual(button.banner?.title, "No answer from the watch")
        XCTAssertEqual(
            button.banner?.detail, "Choose Gym B on the watch, or try again.", "the watch may have another one ready")
        // F3-02: the watch does not hold the plan as it is now, so `Start` there is no advice.
        let waiting = PhoneStartButton.make(ask, link: .notInReach, planWaiting: true, workoutName: "Gym B")
        XCTAssertEqual(waiting.banner?.title, "Plan not on the watch yet")
        XCTAssertEqual(waiting.banner?.detail, "Open the watch app, then try again.")
        XCTAssertEqual(waiting.title, "Try again")
        XCTAssertNil(PhoneStartButton.make(PhoneStartAsk(), link: .connected, planWaiting: true, workoutName: "Gym B").banner)
        XCTAssertTrue(PhoneHaptic.noAnswer.isWarning)
    }

    // MARK: The watch answers

    private func watchSession(_ store: AppDatabase) -> WatchSession {
        WatchSession(store: store, plan: .gymA, nowMs: 100)
    }

    func testARequestStartsLikeATapOnStart() throws {
        let store = try folder.open("watch", .watch)
        let request = StartRequest(plannedSessionID: try seeded(store), madeAtMs: 100_000)
        let session = watchSession(store)
        var committed = 0
        session.onCommitted = { committed += 1 }
        let command = try XCTUnwrap(session.beginRequestedStart(request, nowMs: 101_000))
        XCTAssertTrue(session.screen.isBusy)
        XCTAssertNil(session.beginStart(), "one start at a time")
        let outcome = command.run(on: store, nowMs: 101_000)
        let feedback = session.complete(command, outcome, nowMs: 101_000)
        guard case .started(let workoutID) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(session.screen.phase, .logging)
        XCTAssertEqual(session.screen.workoutID, workoutID)
        XCTAssertEqual(feedback.event(after: command), .start)
        XCTAssertEqual(committed, 1, "offered to the phone at once")

        // B2, B3: again, and another request: nothing changes on screen or in the store.
        let screen = session.screen
        XCTAssertNil(session.beginRequestedStart(request, nowMs: 102_000))
        XCTAssertNil(session.beginRequestedStart(
            StartRequest(plannedSessionID: request.plannedSessionID, madeAtMs: 102_000), nowMs: 102_500))
        XCTAssertEqual(session.screen, screen)
        XCTAssertEqual(try store.activeWorkoutID(), workoutID)
        XCTAssertEqual(try store.rawOperations().count, 1)
    }

    // Fix round 1, 4: the second copy arrives before the first one's command has run.
    func testTwoCopiesBeforeTheCommandRunsStartExactlyOne() throws {
        let store = try folder.open("watch", .watch)
        let request = StartRequest(plannedSessionID: try seeded(store), madeAtMs: 100_000)
        let session = watchSession(store)
        let command = try XCTUnwrap(session.beginRequestedStart(request, nowMs: 101_000))
        XCTAssertNil(session.beginRequestedStart(request, nowMs: 101_100))
        let outcome = command.run(on: store, nowMs: 101_200)
        guard case .started(let workoutID) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertNil(session.beginRequestedStart(request, nowMs: 101_250), "run, and not yet on screen")
        _ = session.complete(command, outcome, nowMs: 101_300)
        XCTAssertEqual(session.screen.workoutID, workoutID)
        XCTAssertEqual(try store.activeWorkoutID(), workoutID)
        XCTAssertEqual(try store.rawOperations().count, 1)
    }

    func testARefusedRequestLeavesTheStartScreenAsItWas() throws {
        let store = try folder.open("watch", .watch)
        let planned = try seeded(store)
        let session = watchSession(store)
        let screen = session.screen
        XCTAssertNil(session.beginRequestedStart(StartRequest(plannedSessionID: planned, madeAtMs: 1_000), nowMs: 100_000))
        XCTAssertEqual(session.screen, screen)
        XCTAssertNil(try store.activeWorkoutID())

        // Refused between the check and the write: the screen is idle again, with no buzz.
        let request = StartRequest(plannedSessionID: planned, madeAtMs: 100_000)
        let command = try XCTUnwrap(session.beginRequestedStart(request, nowMs: 100_500))
        let outcome = command.run(on: store, nowMs: 170_000)
        XCTAssertEqual(outcome, .notStarted(.stale))
        let feedback = session.complete(command, outcome, nowMs: 170_000)
        XCTAssertNil(feedback.event(after: command))
        XCTAssertEqual(session.screen.status, .idle)
        XCTAssertFalse(session.screen.isBusy)
        XCTAssertEqual(session.screen.phase, .start)
    }

    func testARequestWhileTheScreenIsSavingStartsNothing() throws {
        let store = try folder.open("watch", .watch)
        let request = StartRequest(plannedSessionID: try seeded(store), madeAtMs: 100_000)
        let session = watchSession(store)
        let tap = try XCTUnwrap(session.beginStart())
        XCTAssertNil(session.beginRequestedStart(request, nowMs: 100_500))
        try runCommand(session, tap, on: store, nowMs: 101_000)
        XCTAssertEqual(session.screen.phase, .logging, "the tap started the workout")
        XCTAssertEqual(try store.answerStartRequest(request, nowMs: 101_500), .refused(.repeated))
    }

    func testFromAnEarlierSummaryTheNewWorkoutOpensUnlessASetIsBeingEdited() throws {
        let rig = try SessionRig()
        try rig.start(nowMs: 10_000)
        try logSet(rig.session, rig.store, reps: 10, nowMs: 20_000)
        try rig.finish(nowMs: 30_000)
        let planned = try XCTUnwrap(try rig.store.newestPlannedSessionID())
        rig.session.openEditor(attemptID: try loggedSet(rig.session, 0).attemptID)
        XCTAssertNotNil(rig.session.screen.editor)
        XCTAssertNil(rig.session.beginRequestedStart(StartRequest(plannedSessionID: planned, madeAtMs: 40_000), nowMs: 41_000))
        XCTAssertNotNil(rig.session.screen.editor, "the edit stays")
        rig.session.closeEditor()

        let request = StartRequest(plannedSessionID: planned, madeAtMs: 50_000)
        try runCommand(rig.session, rig.session.beginRequestedStart(request, nowMs: 51_000), on: rig.store, nowMs: 51_000)
        XCTAssertEqual(rig.session.screen.phase, .logging)
        XCTAssertEqual(rig.session.screen.workoutID, try rig.store.activeWorkoutID())
        XCTAssertNil(rig.session.screen.summary)
        XCTAssertTrue(rig.session.screen.loggedSets.isEmpty, "nothing of the earlier workout")
    }

    // MARK: The session of a phone start (F3-07c)

    private let another = SessionError(
        domain: "com.apple.healthkit", code: 8, message: "Another workout session started.", isAnotherWorkout: true)

    /// The phone's request starts a workout at `nowMs`, and the controller hears of it as in the app.
    /// Returns whether a session was asked for.
    private func phoneStart(_ rig: SessionRig, nowMs: Int64) throws -> (workoutID: UUID, asked: Bool) {
        let planned = try seeded(rig.store)
        let request = StartRequest(plannedSessionID: planned, madeAtMs: nowMs - 100)
        try runCommand(rig.session, rig.session.beginRequestedStart(request, nowMs: nowMs), on: rig.store, nowMs: nowMs)
        let workoutID = try XCTUnwrap(rig.session.screen.workoutID)
        return (workoutID, rig.controller.workoutStarted(workoutID, fromPhone: true, nowMs: nowMs + 100))
    }

    private func sessionLog(_ rig: SessionRig) -> [String] {
        rig.controller.status.sessionLog.map { entry -> String in "\(entry.number) \(entry.event)" }
    }

    // It was not open when the process began: only the button brings its heart rate back.
    func testAPhoneStartNamesItsReasonAndDoesNotRestartByItself() throws {
        let rig = try SessionRig()
        let (workoutID, asked) = try phoneStart(rig, nowMs: 10_000)
        XCTAssertTrue(asked)
        let first = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.started(first), nowMs: 10_200)
        XCTAssertEqual(sessionLog(rig), ["1 start (phone)", "1 started"])
        rig.controller.handle(.failed(first, another), nowMs: 20_000)
        rig.ended(first, nowMs: 21_000)
        rig.controller.handle(.nothingToRecover, nowMs: 22_000)
        XCTAssertFalse(rig.controller.resume(workoutID, nowMs: 23_000))
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))

        XCTAssertTrue(rig.controller.restartHeartRate(workoutID, nowMs: 30_000))
        rig.controller.handle(.nothingToRecover, nowMs: 31_000)
        XCTAssertEqual(rig.driver.starts.count, 2)
        let second = try XCTUnwrap(rig.driver.starts.last?.handle)
        rig.controller.handle(.started(second), nowMs: 32_000)
        XCTAssertEqual(sessionLog(rig).suffix(2), ["2 start (restart tap)", "2 started"])
        try rig.finish(nowMs: 40_000)
        rig.saved(workoutID, second, nowMs: 41_000)
        XCTAssertEqual(rig.driver.saves.count, 1, "one Health workout")
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    // The phone had the system launch the app behind the watch face: the session waits for the front.
    // The workout was not open at that launch, so this process never restarts it by itself; the next
    // process may, once.
    func testAPhoneStartThatLaunchedTheAppWaitsForTheFrontAndRestartsOnlyAfterARelaunch() throws {
        let folder = try StoreFolder()
        let workoutID: UUID
        do {
            let rig = try SessionRig(folder: folder)
            rig.controller.isFrontmost = false
            let start = try phoneStart(rig, nowMs: 10_000)
            workoutID = start.workoutID
            XCTAssertFalse(start.asked)
            XCTAssertTrue(rig.driver.starts.isEmpty)
            rig.controller.isFrontmost = true
            XCTAssertTrue(rig.controller.resume(workoutID, nowMs: 15_000))
            let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
            rig.controller.handle(.started(handle), nowMs: 15_200)
            XCTAssertEqual(sessionLog(rig), ["1 start (resume)", "1 started"])
            rig.controller.handle(.failed(handle, another), nowMs: 16_000)
            rig.ended(handle, nowMs: 17_000)
            rig.controller.handle(.nothingToRecover, nowMs: 18_000)
            XCTAssertEqual(rig.driver.starts.count, 1)
            XCTAssertTrue(rig.controller.status.offersRestart(for: workoutID))
        }
        let rig = try SessionRig(folder: folder)
        XCTAssertEqual(rig.workoutID, workoutID)
        rig.settleRecovery(nowMs: 20_000)
        let first = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.started(first), nowMs: 20_100)
        rig.controller.handle(.failed(first, another), nowMs: 21_000)
        rig.ended(first, nowMs: 22_000)
        rig.controller.handle(.nothingToRecover, nowMs: 23_000)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID, workoutID])
        XCTAssertEqual(sessionLog(rig).last, "2 start (automatic restart)")
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    // The launch's recovery is still asking for an earlier workout's session, and the system calls too.
    func testAPhoneStartDuringARecoveryGetsOneSessionAfterIt() throws {
        let folder = try StoreFolder()
        do {
            let rig = try SessionRig(folder: folder)
            try rig.startRunning()
            try runCommand(rig.session, rig.session.beginFinish(openedFinishKey(rig.session)), on: rig.store, nowMs: 4_000)
        }
        let rig = try SessionRig(folder: folder)
        rig.controller.beginRecovery()
        XCTAssertEqual(rig.controller.status.phase, .recovering)
        let (workoutID, asked) = try phoneStart(rig, nowMs: 10_000)
        XCTAssertFalse(asked, "not before the answer")
        rig.controller.systemAskedToRecover(nowMs: 10_200)
        rig.controller.handle(.nothingToRecover, nowMs: 10_300)
        XCTAssertTrue(rig.driver.starts.isEmpty, "the system's call asks once more")
        rig.controller.handle(.nothingToRecover, nowMs: 10_400)
        XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [workoutID])
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        rig.controller.handle(.started(handle), nowMs: 10_500)

        // Called again while it runs: followed, nothing found, ours goes on.
        rig.controller.systemAskedToRecover(nowMs: 11_000)
        rig.controller.handle(.nothingToRecover, nowMs: 11_100)
        XCTAssertEqual(rig.controller.status.phase, .running(workoutID, handle))
        XCTAssertEqual(rig.driver.starts.count, 1)
        XCTAssertEqual(rig.driver.mostLive, 1)
    }

    private enum StartEnd: CaseIterable {
        case startFailed, takenOver, ended
    }

    private func report(_ end: StartEnd, _ handle: SessionHandle, on rig: SessionRig, nowMs: Int64) {
        let error = SessionError(domain: "com.apple.healthkit", code: 3, message: "No session.", isAnotherWorkout: false)
        switch end {
        case .startFailed, .takenOver:
            rig.driver.drop(handle)
            rig.controller.handle(.startFailed(handle, end == .takenOver ? another : error), nowMs: nowMs)
        case .ended:
            rig.ended(handle, nowMs: nowMs)
        }
    }

    /// The first workout is finished while its session still starts, and the next one is started.
    private func finishedWhileStarting(
        thenFromPhone fromPhone: Bool
    ) throws -> (rig: SessionRig, first: UUID, handle: SessionHandle, second: UUID) {
        let rig = try SessionRig()
        let first = try rig.start()
        let handle = try XCTUnwrap(rig.driver.starts.first?.handle)
        try rig.finish(nowMs: 5_000)
        let second: UUID
        if fromPhone {
            second = try phoneStart(rig, nowMs: 10_000).workoutID
        } else {
            rig.session.closeSummary(nowMs: 9_000)
            second = try rig.start(nowMs: 10_000)
        }
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(rig.driver.starts.count, 1, "one session at a time")
        return (rig, first, handle, second)
    }

    // Build 12 fix round 1, 1: the first workout's session never ran. The open one gets its own.
    func testAWorkoutStartedWhileTheLastSessionStillStartsGetsItsSessionWhenThatOneNeverRuns() throws {
        for fromPhone in [false, true] {
            for end in StartEnd.allCases {
                let name = "\(end), from the phone: \(fromPhone)"
                let (rig, first, handle, second) = try finishedWhileStarting(thenFromPhone: fromPhone)
                report(end, handle, on: rig, nowMs: 11_000)
                XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [first, second], name)
                XCTAssertEqual(sessionLog(rig).last, "2 start (recheck)", name)
                XCTAssertTrue(rig.driver.saves.isEmpty, "the first one had no session to save: \(name)")
                let next = try XCTUnwrap(rig.driver.starts.last?.handle)
                rig.controller.handle(.started(next), nowMs: 12_000)
                XCTAssertEqual(rig.controller.status.phase, .running(second, next), name)
                try rig.finish(nowMs: 20_000)
                rig.saved(second, next, nowMs: 21_000)
                XCTAssertEqual(rig.driver.saves.map(\.identity.workoutID), [second], name)
                XCTAssertEqual(rig.driver.starts.count, 2, name)
                XCTAssertEqual(rig.driver.mostLive, 1, name)
            }
        }
    }

    func testAWorkoutStartedWhileTheLastSessionStillStartsGetsItsSessionAfterThatOnesSave() throws {
        for fromPhone in [false, true] {
            let (rig, first, handle, second) = try finishedWhileStarting(thenFromPhone: fromPhone)
            rig.controller.handle(.started(handle), nowMs: 11_000)
            XCTAssertEqual(rig.controller.status.phase, .ending(first, handle), "its finish waited")
            XCTAssertEqual(rig.driver.starts.count, 1)
            rig.saved(first, handle, nowMs: 12_000)
            XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [first, second])
            XCTAssertEqual(rig.driver.saves.map(\.identity.workoutID), [first])
            XCTAssertEqual(rig.driver.mostLive, 1)
        }
    }

    func testASessionThatNeverRanStartsNothingBehindTheWatchFaceAndNeverItsOwnWorkoutAgain() throws {
        for end in StartEnd.allCases {
            let (rig, first, handle, second) = try finishedWhileStarting(thenFromPhone: true)
            rig.controller.isFrontmost = false
            report(end, handle, on: rig, nowMs: 11_000)
            XCTAssertEqual(rig.driver.starts.count, 1, "\(end)")
            rig.controller.isFrontmost = true
            XCTAssertTrue(rig.controller.resume(second, nowMs: 12_000), "\(end)")
            XCTAssertEqual(rig.driver.starts.map(\.identity.workoutID), [first, second], "\(end)")

            // Finished or still open, a workout whose session did not run starts none by itself.
            for isFinished in [true, false] {
                let alone = try SessionRig()
                try alone.start()
                let only = try XCTUnwrap(alone.driver.starts.first?.handle)
                if isFinished { try alone.finish(nowMs: 5_000) }
                report(end, only, on: alone, nowMs: 6_000)
                XCTAssertEqual(alone.driver.starts.count, 1, "\(end), finished: \(isFinished)")
            }
        }
    }

    func testTheHealthAnswerAfterAPhoneStartKeepsItsReason() throws {
        let rig = try SessionRig(access: .notDetermined)
        let (_, asked) = try phoneStart(rig, nowMs: 10_000)
        XCTAssertTrue(asked)
        XCTAssertEqual(rig.driver.accessRequests, 1)
        rig.driver.access = .allowed
        rig.controller.handle(.accessAnswered, nowMs: 12_000)
        XCTAssertEqual(sessionLog(rig).last, "1 start (phone)")
        XCTAssertEqual(rig.driver.starts.count, 1)
    }

    // MARK: Which figures, and when

    private func metrics(_ seconds: Int64?, _ heart: Double?, _ energy: Double?) -> HealthWorkoutMetrics {
        HealthWorkoutMetrics(durationSeconds: seconds, averageHeartRate: heart, activeKilocalories: energy)
    }

    func testTheFiguresGoOnceTheSaveEndedAndMatchTheSummary() throws {
        let rig = try SessionRig()
        rig.settleRecovery()
        let reporter = SessionFiguresReporter(store: rig.store)
        let (workoutID, handle) = try rig.startRunning()
        try rig.finish()
        reporter.workoutFinished(workoutID)
        XCTAssertFalse(reporter.report(rig.controller, nowMs: 5_200), "the save still runs")
        XCTAssertNil(try rig.store.sessionFigures(workoutID: workoutID))
        rig.saved(workoutID, handle, metrics: metrics(4, 131.6, 12.4), nowMs: 5_300)
        XCTAssertTrue(reporter.report(rig.controller, nowMs: 5_400))
        XCTAssertFalse(reporter.report(rig.controller, nowMs: 5_500), "once")
        let figures = try XCTUnwrap(try rig.store.sessionFigures(workoutID: workoutID))
        XCTAssertEqual(figures, SessionFigures(durationSeconds: 4, averageHeartRate: 131.6, activeKilocalories: 12.4))

        // W9 and the phone show the same numbers.
        let phone = try folder.open("phone", .phone)
        try takesFigures(rig.store)
        try sync(rig.store, phone)
        let shown = WorkoutSessionStatus.summaryMetrics(rig.controller.metrics(for: workoutID), storedDuration: "x", sets: 0)
        let read = try XCTUnwrap(try phone.phoneStoreRead().workouts.first)
        let received = PhoneWorkoutDetail.make(read, clock: utc).metrics.map(\.value)
        XCTAssertEqual(received, [shown[0].value, shown[1].value + " bpm", shown[2].value + " kcal"])
        XCTAssertEqual(received, ["0:04", "132 bpm", "12 kcal"])
    }

    // Fix round 1, 6: after a relaunch only the last workout is looked at, until an older one's save
    // ends.
    func testAnOlderWorkoutSavedLaterSendsItsFiguresToo() throws {
        let rig = try SessionRig()
        rig.settleRecovery()
        let (older, handle) = try rig.startRunning()
        try rig.finish()
        let busy = SessionError(domain: "test", code: 6, message: "Health is busy.", isAnotherWorkout: false)
        rig.controller.handle(
            .saveFinished(workoutID: older, handle: handle, result: .notSaved(busy, builderKept: true, metrics: nil)), nowMs: 5_200)
        rig.ended(handle, nowMs: 5_250)
        let planned = try XCTUnwrap(try rig.store.newestPlannedSessionID())
        let newer = try rig.store.startWorkout(token: UUID(), plannedSessionID: planned, nowMs: 10_000)
        _ = try rig.store.finishWorkout(token: UUID(), workoutID: newer.workoutID, nowMs: 20_000)

        let reporter = SessionFiguresReporter(store: rig.store)
        XCTAssertTrue(rig.controller.retryHealthSave(older, nowMs: 21_000))
        let event = WorkoutSessionEvent.saveFinished(workoutID: older, handle: handle, result: .saved(metrics(4, 131.6, 12.4)))
        rig.controller.handle(event, nowMs: 22_000)
        XCTAssertFalse(reporter.report(rig.controller, nowMs: 22_100), "it looks at the newer one only")
        XCTAssertFalse(reporter.sessionEvent(.nothingToRecover, rig.controller, nowMs: 22_150))
        XCTAssertTrue(reporter.sessionEvent(event, rig.controller, nowMs: 22_200))
        XCTAssertEqual(
            try rig.store.sessionFigures(workoutID: older),
            SessionFigures(durationSeconds: 4, averageHeartRate: 131.6, activeKilocalories: 12.4))
        XCTAssertFalse(reporter.sessionEvent(event, rig.controller, nowMs: 22_300), "once")
        XCTAssertNil(try rig.store.sessionFigures(workoutID: newer.workoutID))
    }

    func testHealthOffSendsTheDurationAlone() throws {
        let rig = try SessionRig(access: .off)
        let reporter = SessionFiguresReporter(store: rig.store)
        let workoutID = try rig.start(nowMs: 500)
        try rig.finish(nowMs: 60_500)
        reporter.workoutFinished(workoutID)
        XCTAssertTrue(reporter.report(rig.controller, nowMs: 61_000))
        XCTAssertEqual(
            try rig.store.sessionFigures(workoutID: workoutID),
            SessionFigures(durationSeconds: 60, averageHeartRate: nil, activeKilocalories: nil))
    }

    func testTheRuleForEachStateOfTheSave() {
        func figures(_ health: HealthLineState?, _ metrics: HealthWorkoutMetrics?, canRetry: Bool = true) -> SessionFigures? {
            SessionFiguresReporter.figures(health: health, metrics: metrics, storedSeconds: 90, canRetry: canRetry)
        }
        let duration = SessionFigures(durationSeconds: 90, averageHeartRate: nil, activeKilocalories: nil)
        let measured = metrics(88, 120, nil)
        let sent = SessionFigures(durationSeconds: 88, averageHeartRate: 120, activeKilocalories: nil)
        XCTAssertNil(figures(nil, measured))
        XCTAssertNil(figures(.saving, measured))
        XCTAssertEqual(figures(.saved, measured), sent)
        XCTAssertEqual(figures(.saved, nil), duration, "saved before a relaunch: the stored duration")
        XCTAssertEqual(figures(.notSaved("busy"), measured), sent, "the Health save does not decide the figures")
        XCTAssertNil(figures(.notSaved("busy"), nil), "trying again may still bring a heart rate")
        XCTAssertEqual(figures(.notSaved(SessionError.noSession.message), nil), duration)
        XCTAssertNil(figures(.notSaved(SessionError.noSession.message), nil, canRetry: false), "recovery has not settled")
    }

    // B5: figures that cannot be stored leave the finish and the Health save alone, and go later.
    func testAFiguresWriteThatFailsTouchesNothingElseAndIsTriedAgain() throws {
        let fault = Fault(on: true)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "recordSessionFigures", fault: fault)
        let driver = FakeSessionDriver(access: .allowed)
        let controller = WorkoutSessionController(
            store: store, driver: driver, unrecordedSaves: MemoryUnrecordedHealthSaves(), nowMs: 100)
        controller.beginRecovery()
        controller.handle(.nothingToRecover, nowMs: 200)
        let workout = try store.startWorkout(token: UUID(), plannedSessionID: try seeded(store), nowMs: 500)
        controller.workoutStarted(workout.workoutID, nowMs: 600)
        let handle = try XCTUnwrap(driver.starts.last?.handle)
        controller.handle(.started(handle), nowMs: 700)
        _ = try store.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 5_500)
        controller.workoutFinished(workout.workoutID, nowMs: 5_600)
        controller.handle(
            .saveFinished(workoutID: workout.workoutID, handle: handle, result: .saved(metrics(5, 120, 3))), nowMs: 5_700)

        let operations = try store.rawOperations()
        // Made after the finish, as after a relaunch: the last finished workout is looked at.
        let reporter = SessionFiguresReporter(store: store)
        XCTAssertFalse(reporter.report(controller, nowMs: 5_800))
        XCTAssertEqual(try store.rawOperations(), operations)
        XCTAssertEqual(controller.healthState(for: workout.workoutID), .saved)
        XCTAssertEqual(try store.workoutTimes(workoutID: workout.workoutID)?.finishedAtMs, 5_500)
        fault.set(false)
        XCTAssertTrue(reporter.report(controller, nowMs: 5_900))
        XCTAssertEqual(try store.sessionFigures(workoutID: workout.workoutID)?.averageHeartRate, 120)
    }

    // MARK: P1, P2 and P6

    func testThePhoneShowsEachFigureOnceItArrivedAndADashForAMissingOne() throws {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        try takesFigures(watch)
        let start: Int64 = 1_796_212_920_000
        let workout = try watch.startWorkout(token: UUID(), plannedSessionID: try seeded(watch), nowMs: start)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: start + 3_725_000)
        let beforeFigures = try watch.pendingOperations().map(\.operation)
        try watch.recordSessionFigures(
            workoutID: workout.workoutID, SessionFigures(durationSeconds: 3_725, averageHeartRate: nil, activeKilocalories: 214.4),
            nowMs: start + 3_726_000)
        let sent = try XCTUnwrap(try watch.pendingOperations().last).operation

        func shown() throws -> [[String]] {
            let read = try phone.phoneStoreRead()
            let detail = PhoneWorkoutDetail.make(try XCTUnwrap(read.workouts.first), clock: utc)
            let today = PhoneToday.make(read, link: .connected, nowMs: start + 3_800_000, clock: utc)
            guard case .finishedToday(let card) = today.main else { return [detail.metrics.map(\.value)] }
            return [detail.metrics.map(\.value), card.metrics.map(\.value)]
        }
        // The figures overtake the finish: nothing is shown for a workout that runs.
        _ = try phone.ingest(beforeFigures[0], nowMs: start)
        _ = try phone.ingest(sent, nowMs: start)
        XCTAssertEqual(try shown(), [["–", "–", "–"]])
        _ = try phone.ingest(beforeFigures[1], nowMs: start)
        let values = ["1:02:05", "–", "214 kcal"]
        XCTAssertEqual(try shown(), [values, values])
    }

    func testTheHealthRowSaysWhatTheWatchReportedLast() throws {
        let phone = try folder.open("phone", .phone)
        func row() throws -> String {
            PhoneWatchFacts.make(try phone.phoneStoreRead(), link: .connected, clock: utc).healthAccess
        }
        XCTAssertEqual(try row(), "Not known")
        let watchID = UUID()
        let allowed = try XCTUnwrap(ReportedHealthAccess(HealthAccess.allowed))
        try phone.recordWatchHealthAccess(HealthAccessReport(senderInstallationID: watchID, access: allowed, reportedAtMs: 1), nowMs: 2)
        XCTAssertEqual(try row(), "Allowed")
        let off = try XCTUnwrap(ReportedHealthAccess(HealthAccess.off))
        try phone.recordWatchHealthAccess(HealthAccessReport(senderInstallationID: watchID, access: off, reportedAtMs: 3), nowMs: 4)
        XCTAssertEqual(try row(), "Off")
        XCTAssertNil(ReportedHealthAccess(HealthAccess.notDetermined), "not asked yet: nothing to report")
    }
}

private extension AppDatabase {
    /// Every operation's bytes in the outbox, whatever its status.
    func rawOperations() throws -> [Data] {
        try dbQueue.read { db -> [Data] in
            try Data.fetchAll(db, sql: "SELECT wire FROM operation_outbox ORDER BY sequence")
        }
    }
}
