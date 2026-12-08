import Foundation
import GRDB
import TrainingSync
import XCTest
@testable import TrainingStore

/// Keeps what the phone sends at once; nothing answers.
private final class OfferTransport: LinkTransport, @unchecked Sendable {
    var isActivated = true
    var isReachable = true
    private(set) var queuedPayloads: [Data] = []
    private(set) var sent: [Data] = []

    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
        sent.append(payload)
    }

    func enqueue(_ payload: Data) { queuedPayloads.append(payload) }

    /// The start requests among everything handed over, sent or queued.
    var requests: [StartRequest] {
        (sent + queuedPayloads).compactMap { payload -> StartRequest? in
            guard case .startRequest(let request)? = try? LinkWire.decode(payload) else { return nil }
            return request
        }
    }
}

/// F3-07b host tests for the store: the session's figures, the answered start requests and the
/// watch's Health access. Synthetic numbers. Linux and macOS; no device.
final class PhoneStartStoreTests: XCTestCase {
    private var dir: URL!
    private let figures = SessionFigures(durationSeconds: 2_820, averageHeartRate: 131.6, activeKilocalories: 214.2)
    private let trainingRows = ["workout", "set_occurrence", "set_attempt", "store_state"]

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-start-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func path(_ name: String) -> String {
        dir.appendingPathComponent("\(name).sqlite").path
    }

    private func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1)
    }

    private func dump(_ store: AppDatabase, _ tables: [String]) throws -> [String: [Row]] {
        try store.dbQueue.read { db -> [String: [Row]] in
            var rows: [String: [Row]] = [:]
            for table in tables {
                rows[table] = try Row.fetchAll(db, sql: "SELECT rowid AS _rowid, * FROM \"\(table)\" ORDER BY rowid")
            }
            return rows
        }
    }

    private func deliver(_ watch: AppDatabase, _ phone: AppDatabase) throws {
        for entry in try watch.pendingOperations() {
            try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
        }
    }

    /// The phone told this watch that it takes figures.
    private func takesFigures(_ watch: AppDatabase) throws {
        try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: UUID()), nowMs: 5)
    }

    /// A workout with one set, finished at 10 s, on the watch.
    private func finished(_ watch: AppDatabase) throws -> WatchWorkout {
        let workout = try WatchWorkout.start(watch)
        try workout.confirm(0, reps: 10)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 10_000)
        return workout
    }

    // MARK: Figures

    func testFiguresAreStoredOncePerWorkoutWithTheirOperation() throws {
        let watch = try open("watch", .watch)
        try takesFigures(watch)
        let workout = try finished(watch)
        let before = try dump(watch, trainingRows)
        XCTAssertTrue(try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 11_000))
        XCTAssertEqual(try watch.sessionFigures(workoutID: workout.workoutID), figures)
        let sent = try workout.pending()
        XCTAssertEqual(sent.map(\.kind), [.startWorkout, .confirmSet, .finishWorkout, .sessionFigures])
        XCTAssertEqual(sent.map(\.sequence), [1, 2, 3, 4])

        // B4: again, also with other numbers: nothing is written and nothing more is sent.
        let other = SessionFigures(durationSeconds: 1, averageHeartRate: 90, activeKilocalories: 1)
        XCTAssertFalse(try watch.recordSessionFigures(workoutID: workout.workoutID, other, nowMs: 12_000))
        XCTAssertEqual(try watch.sessionFigures(workoutID: workout.workoutID), figures)
        XCTAssertEqual(try workout.pending(), sent)
        // B5: the workout, its sets and its revisions are as the finish left them.
        XCTAssertEqual(try dump(watch, trainingRows), before)
        // W9's "waiting" counts the workout's own three operations.
        XCTAssertEqual(try watch.watchWorkoutFacts(workoutID: workout.workoutID).pendingOperationCount, 3)

        XCTAssertThrowsError(try watch.rawWrite("UPDATE session_figures SET duration_seconds = 1"))
        XCTAssertThrowsError(try watch.rawWrite("DELETE FROM session_figures"))
    }

    // B6: without the phone's word there is no operation and no sequence number, so no gap for what
    // follows; with it, each stored row gets one, once.
    func testFiguresGetTheirOperationsOnlyOnceThePhoneTakesThem() throws {
        let first: UUID
        do {
            let watch = try open("watch", .watch)
            first = try finished(watch).workoutID
            XCTAssertTrue(try watch.recordSessionFigures(workoutID: first, figures, nowMs: 11_000))
            let other = PhoneSupport(senderInstallationID: UUID(), kinds: ["somethingLater"])
            XCTAssertFalse(try watch.recordPhoneSupport(other, nowMs: 11_500))
        }
        let watch = try open("watch", .watch)
        XCTAssertEqual(try watch.sessionFigures(workoutID: first), figures, "kept, whatever the phone reads")
        let second = try watch.startWorkout(token: UUID(), plannedSessionID: try plan(watch), nowMs: 12_000).workoutID
        _ = try watch.finishWorkout(token: UUID(), workoutID: second, nowMs: 13_000)
        XCTAssertTrue(try watch.recordSessionFigures(workoutID: second, figures, nowMs: 14_000))
        func pending() throws -> [WorkoutOperation] {
            try watch.pendingOperations().map { entry -> WorkoutOperation in entry.operation }
        }
        XCTAssertEqual(try pending().map(\.kind), [.startWorkout, .confirmSet, .finishWorkout, .startWorkout, .finishWorkout])
        XCTAssertEqual(try pending().map(\.sequence), [1, 2, 3, 4, 5])

        let support = PhoneSupport(senderInstallationID: UUID())
        XCTAssertTrue(try watch.recordPhoneSupport(support, nowMs: 15_000))
        XCTAssertEqual(try pending().suffix(2).map(\.kind), [.sessionFigures, .sessionFigures])
        XCTAssertEqual(try pending().suffix(2).map(\.workoutID), [first, second])
        XCTAssertEqual(try pending().map(\.sequence), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertFalse(try watch.recordPhoneSupport(support, nowMs: 16_000), "said again: nothing more to send")
        XCTAssertEqual(try pending().count, 7)

        let phone = try open("phone", .phone)
        XCTAssertThrowsError(try phone.recordPhoneSupport(support, nowMs: 1), "only the watch sends figures")
    }

    func testFiguresNeedAFinishedWorkoutOnTheWatchAndAtLeastOneValue() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try WatchWorkout.start(watch)
        XCTAssertThrowsError(try watch.recordSessionFigures(workoutID: workout.workoutID, figures)) {
            XCTAssertEqual($0 as? StoreError, .conflict("the workout is not finished"))
        }
        XCTAssertThrowsError(try watch.recordSessionFigures(workoutID: UUID(), figures))
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 9_000)
        let none = SessionFigures(durationSeconds: nil, averageHeartRate: nil, activeKilocalories: nil)
        XCTAssertTrue(none.isEmpty)
        XCTAssertThrowsError(try watch.recordSessionFigures(workoutID: workout.workoutID, none))
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM session_figures"), 0)
        XCTAssertThrowsError(try phone.recordSessionFigures(workoutID: workout.workoutID, figures))
    }

    // B4: what is no reading is left out, and stays missing through the store and the link.
    func testAMissingFigureIsNeverZero() throws {
        let noReading = SessionFigures(durationSeconds: 60, averageHeartRate: 0, activeKilocalories: .nan)
        XCTAssertNil(noReading.averageHeartRate, "a heart rate of 0 is no reading")
        XCTAssertNil(noReading.activeKilocalories)
        XCTAssertTrue(SessionFigures(durationSeconds: -1, averageHeartRate: .infinity, activeKilocalories: -1).isEmpty)
        XCTAssertEqual(
            SessionFigures(durationSeconds: nil, averageHeartRate: nil, activeKilocalories: 0).activeKilocalories, 0,
            "a measured 0 kcal is a value")

        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        try takesFigures(watch)
        let workout = try finished(watch)
        try watch.recordSessionFigures(workoutID: workout.workoutID, noReading, nowMs: 11_000)
        try deliver(watch, phone)
        let received = try XCTUnwrap(try phone.sessionFigures(workoutID: workout.workoutID))
        XCTAssertEqual(received.durationSeconds, 60)
        XCTAssertNil(received.averageHeartRate)
        XCTAssertNil(received.activeKilocalories)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_figures WHERE average_heart_rate IS NULL"), 1)
    }

    func testThePhoneStoresFiguresOnceAndARepeatChangesNothing() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        try takesFigures(watch)
        let workout = try finished(watch)
        try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 11_000)
        let operations = try workout.pending()
        let sent = try XCTUnwrap(operations.last)

        // Before the workout: it waits, and nothing is invented.
        XCTAssertEqual(try phone.ingest(sent, nowMs: 20).reason, .missingWorkout)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_figures"), 0)
        for operation in operations.dropLast() {
            XCTAssertEqual(try phone.ingest(operation, nowMs: 30).reason, .committed)
        }
        let before = try dump(phone, trainingRows)
        let receipt = try phone.ingest(sent, nowMs: 40)
        XCTAssertEqual(receipt.reason, .committed)
        XCTAssertEqual(try phone.sessionFigures(workoutID: workout.workoutID), figures)

        // B4: the same one again, and another one for the same workout.
        XCTAssertEqual(try phone.ingest(sent, nowMs: 50), receipt)
        let other = SessionFigures(durationSeconds: 1, averageHeartRate: nil, activeKilocalories: nil)
        let second = forge(sent, operationID: UUID(), sequence: 5, body: try encoded(other))
        XCTAssertEqual(try phone.ingest(second, nowMs: 60).reason, .staleOrCompeting)
        XCTAssertEqual(try phone.sessionFigures(workoutID: workout.workoutID), figures)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_figures"), 1)
        // B5: no set, finish or revision changed, and the workout shows nothing refused.
        XCTAssertEqual(try dump(phone, trainingRows), before)
        let read = try XCTUnwrap(try phone.phoneStoreRead().workouts.first)
        XCTAssertEqual(read.figures, figures)
        XCTAssertEqual(read.refusedCount, 0)
        XCTAssertTrue(try watch.acknowledge(receipt, nowMs: 70))
    }

    func testThePhoneRefusesFiguresOutOfRangeEmptyOrFromAnotherWriter() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let workout = try finished(watch)
        let operations = try workout.pending()
        for operation in operations { _ = try phone.ingest(operation, nowMs: 30) }
        let finish = try XCTUnwrap(operations.last)
        func send(_ json: String, sequence: Int64, sender: UUID? = nil) throws -> ReceiptReason {
            let operation = forge(
                finish, operationID: UUID(), sender: sender, sequence: sequence, kind: .sessionFigures, body: Data(json.utf8))
            return try phone.ingest(operation, nowMs: 40).reason
        }
        XCTAssertEqual(try send(#"{"averageHeartRate":0}"#, sequence: 4), .invalid, "never a zero for a missing one")
        XCTAssertEqual(try send(#"{"durationSeconds":-5}"#, sequence: 5), .invalid)
        XCTAssertEqual(try send("{}", sequence: 6), .invalid)
        XCTAssertEqual(try send("nonsense", sequence: 7), .invalid)
        XCTAssertEqual(try send(#"{"durationSeconds":60}"#, sequence: 1, sender: UUID()), .wrongWriter)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM session_figures"), 0)
        XCTAssertEqual(try send(#"{"durationSeconds":60}"#, sequence: 8), .committed, "a refused one does not block a good one")
    }

    // B5: a figures write that fails leaves the finished workout and its outbox as they were.
    func testAFiguresWriteThatFailsChangesNothing() throws {
        let fault = FaultSwitch(on: true)
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1) { _, operation in
            if operation == "recordSessionFigures", fault.isOn { throw StoreError.storage("injected failure") }
        }
        let workout = try finished(watch)
        let before = try dump(watch, trainingRows + ["operation_outbox"])
        XCTAssertThrowsError(try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 11_000))
        XCTAssertEqual(try dump(watch, trainingRows + ["operation_outbox"]), before)
        fault.set(false)
        XCTAssertTrue(try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 12_000))
    }

    // MARK: Start requests

    private func plan(_ watch: AppDatabase) throws -> UUID {
        try watch.seedSyntheticPlan(token: UUID(), plan: .gymA).plannedSessionID
    }

    private func started(_ answer: StartAnswer, file: StaticString = #filePath, line: UInt = #line) throws -> StartedWorkout {
        guard case .started(let workout) = answer else {
            XCTFail("\(answer)", file: file, line: line)
            throw StoreError.invalid("not started")
        }
        return workout
    }

    func testAFreshRequestStartsThatWorkoutOnceAlsoAfterARelaunch() throws {
        let request: StartRequest
        do {
            let watch = try open("watch", .watch)
            request = StartRequest(plannedSessionID: try plan(watch), madeAtMs: 100_000)
            let workout = try started(try watch.answerStartRequest(request, nowMs: 103_000))
            XCTAssertEqual(try watch.activeWorkoutID(), workout.workoutID)
            XCTAssertEqual(try watch.workoutTimes(workoutID: workout.workoutID)?.startedAtMs, 103_000, "the watch's time")
            let sent = try watch.pendingOperations().map(\.operation)
            XCTAssertEqual(sent.map(\.kind), [.startWorkout])
            XCTAssertEqual(sent.map(\.operationID), [request.requestID], "the phone can tell this start")
            XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 103_500), .refused(.repeated))
            _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 104_000)
        }
        // B2: delivered again in a new process, with that workout finished and the request fresh.
        let watch = try open("watch", .watch)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 105_000), .refused(.repeated))
        XCTAssertNil(try watch.activeWorkoutID())
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 1)
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM start_request"), 1, "the first answer stays")
    }

    // B2: 60 s is the limit; a request from a clock far ahead is no fresher than an old one.
    func testALateRequestStartsNothingThenOrLater() throws {
        let watch = try open("watch", .watch)
        let planned = try plan(watch)
        let late = StartRequest(plannedSessionID: planned, madeAtMs: 100_000)
        XCTAssertEqual(try watch.answerStartRequest(late, nowMs: 160_001), .refused(.stale))
        XCTAssertEqual(try watch.answerStartRequest(late, nowMs: 100_500), .refused(.repeated), "refused once, refused for good")
        let ahead = StartRequest(plannedSessionID: planned, madeAtMs: 260_001)
        XCTAssertEqual(try watch.answerStartRequest(ahead, nowMs: 200_000), .refused(.stale))
        XCTAssertFalse(StartRequest(plannedSessionID: planned, madeAtMs: .min).isFresh(nowMs: 1), "any number may arrive")
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 0)
        let justInTime = StartRequest(plannedSessionID: planned, madeAtMs: 200_000)
        _ = try started(try watch.answerStartRequest(justInTime, nowMs: 260_000))
    }

    // B3: every row of the open workout, its outbox included, stays as it is.
    func testARequestNeverTouchesAnOpenWorkout() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch, nowMs: 90_000)
        try workout.confirm(0, reps: 10, nowMs: 95_000)
        let request = StartRequest(plannedSessionID: try plan(watch), madeAtMs: 100_000)
        let before = try dump(watch, trainingRows + ["operation_outbox"])
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 101_000), .refused(.workoutOpen))
        XCTAssertEqual(try dump(watch, trainingRows + ["operation_outbox"]), before)
        XCTAssertEqual(try watch.activeWorkoutID(), workout.workoutID)
        // Finished since: the refused request still starts nothing.
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 102_000)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 103_000), .refused(.repeated))
    }

    // B2: a tap and its Try again are one wish, in either order of arrival.
    func testOneWishStartsOneWorkoutHoweverItsRequestsArrive() throws {
        let watch = try open("watch", .watch)
        let planned = try plan(watch)
        let first = StartRequest(plannedSessionID: planned, madeAtMs: 100_000)
        let again = StartRequest(askID: first.askID, plannedSessionID: planned, madeAtMs: 111_000)
        XCTAssertNotEqual(first.requestID, again.requestID)
        // The first arrives late, starts, and that workout is finished before the second is made:
        // only the wish ties them.
        let workout = try started(try watch.answerStartRequest(first, nowMs: 110_500))
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 110_800)
        XCTAssertEqual(try watch.answerStartRequest(again, nowMs: 113_000), .refused(.superseded))

        // The second arrives first.
        let one = StartRequest(plannedSessionID: planned, madeAtMs: 300_000)
        let two = StartRequest(askID: one.askID, plannedSessionID: planned, madeAtMs: 311_000)
        let next = try started(try watch.answerStartRequest(two, nowMs: 312_000))
        _ = try watch.finishWorkout(token: UUID(), workoutID: next.workoutID, nowMs: 313_000)
        XCTAssertEqual(try watch.answerStartRequest(one, nowMs: 314_000), .refused(.superseded))
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 2)
    }

    func testAStartPressedOnTheWatchSinceAnswersTheRequest() throws {
        let watch = try open("watch", .watch)
        let planned = try plan(watch)
        let request = StartRequest(plannedSessionID: planned, madeAtMs: 100_000)
        let own = try watch.startWorkout(token: UUID(), plannedSessionID: planned, nowMs: 105_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: own.workoutID, nowMs: 110_000)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 111_000), .refused(.superseded))
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 1)
    }

    // MARK: The plan (merge into build 12)

    /// The version of "Day 1" the phone shows and asks for.
    private func shown(_ phone: AppDatabase) throws -> UUID {
        try XCTUnwrap(try phone.phoneStoreRead().plans.first).plannedSessionID
    }

    // An edit that has not arrived: nothing starts, nothing is recorded, and once the plan is here the
    // same request starts the edited version. The version it replaced never starts.
    func testTheWatchStartsOnlyAVersionOfThePlanItHoldsNow() throws {
        let folder = try PlanFolder()
        let (phone, workout) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        try deliverPlan(phone, watch)
        let before = try shown(phone)
        var edited = workout
        edited.lines = [WorkoutLine(PlanSample.pull)]
        try phone.saveWorkout(edited)
        let after = try shown(phone)
        XCTAssertNotEqual(after, before)

        let request = try phone.makeStartRequest(plannedSessionID: after, nowMs: 100_000)
        XCTAssertEqual(try watch.declineStartRequest(request, busy: false, nowMs: 101_000), .unknownWorkout)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 101_000), .refused(.unknownWorkout))
        XCTAssertNil(try watch.activeWorkoutID())
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM start_request"), 0, "not answered yet")

        try deliverPlan(phone, watch)
        let replaced = StartRequest(plannedSessionID: before, madeAtMs: 102_000)
        XCTAssertEqual(try watch.answerStartRequest(replaced, nowMs: 102_500), .refused(.unknownWorkout))
        let begun = try started(try watch.answerStartRequest(request, nowMs: 103_000))
        XCTAssertEqual(try watch.workoutState(workoutID: begun.workoutID).exercises.map(\.exerciseName), ["Pull"])
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 104_000), .refused(.repeated))
        _ = try watch.finishWorkout(token: UUID(), workoutID: begun.workoutID, nowMs: 105_000)

        // The plan arrives after 60 s: too late for the request.
        edited.lines = [WorkoutLine(PlanSample.squat)]
        try phone.saveWorkout(edited)
        let late = StartRequest(plannedSessionID: try shown(phone), madeAtMs: 200_000)
        XCTAssertEqual(try watch.answerStartRequest(late, nowMs: 201_000), .refused(.unknownWorkout))
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.answerStartRequest(late, nowMs: 260_001), .refused(.stale))
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 1)
    }

    // Build 12 fix round 1, 4: a set was open for editing. Closing it and receiving the plan start
    // nothing; `Try again` does.
    func testABusyWatchRefusesForGoodAlsoAVersionItDoesNotHoldYet() throws {
        let folder = try PlanFolder()
        let (phone, _) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        let request = try phone.makeStartRequest(plannedSessionID: try shown(phone), nowMs: 100_000)
        XCTAssertEqual(try watch.declineStartRequest(request, busy: true, nowMs: 101_000), .busy)
        try deliverPlan(phone, watch)
        XCTAssertEqual(try watch.declineStartRequest(request, busy: false, nowMs: 102_000), .repeated)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 102_000), .refused(.repeated))
        XCTAssertNil(try watch.activeWorkoutID())

        let again = try phone.makeStartRequest(plannedSessionID: request.plannedSessionID, nowMs: 103_000)
        XCTAssertEqual(again.askID, request.askID)
        // The other refusals stay before `busy`.
        XCTAssertEqual(try watch.declineStartRequest(request, busy: true, nowMs: 103_500), .repeated)
        let old = StartRequest(plannedSessionID: request.plannedSessionID, madeAtMs: 1)
        XCTAssertEqual(try watch.declineStartRequest(old, busy: true, nowMs: 103_500), .stale)
        _ = try started(try watch.answerStartRequest(again, nowMs: 104_000))
        let open = StartRequest(plannedSessionID: request.plannedSessionID, madeAtMs: 105_000)
        XCTAssertEqual(try watch.declineStartRequest(open, busy: true, nowMs: 105_000), .workoutOpen)
    }

    // MARK: What the phone still offers (build 12 fix round 1, 2 and 3)

    private func engine(_ phone: AppDatabase, _ transport: OfferTransport) -> LinkEngine {
        LinkEngine(store: phone, transport: transport, nowMs: { 100_000 }, monotonicMs: { 0 })
    }

    // Asked of one watch, never sent to the next one, also when the new pairing cannot be stored.
    func testAChangeOfWatchWithdrawsTheRequest() throws {
        for fails in [false, true] {
            let folder = try PlanFolder()
            let fault = FaultSwitch(on: false)
            let phone = try folder.failing("phone", .phone, command: "renewPairing", fault: fault)
            try phone.saveExercise(PlanSample.press, nowMs: 10)
            try phone.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]), nowMs: 11)
            let transport = OfferTransport()
            let link = engine(phone, transport)
            let request = try phone.makeStartRequest(plannedSessionID: try shown(phone), nowMs: 100_000)
            link.ask(request)
            XCTAssertEqual(transport.requests, [request])

            transport.isActivated = false
            fault.set(fails)
            link.watchMayHaveChanged()
            transport.isActivated = true
            link.activated()
            link.reconnected()
            link.receiveState(Data("a state".utf8))
            link.flush()
            XCTAssertEqual(transport.requests, [request], "the pairing could not be stored: \(fails)")

            // An explicit new tap is asked of the watch that is there now (accepted limit).
            let again = try phone.makeStartRequest(plannedSessionID: request.plannedSessionID, nowMs: 100_500)
            link.ask(again)
            XCTAssertEqual(transport.requests, [request, again])
        }
    }

    // Out of reach, then edited or archived: the version asked for is never sent.
    func testAVersionThatLeftThePlanIsNotOfferedAndNotAgainLater() throws {
        for archives in [false, true] {
            let folder = try PlanFolder()
            let (phone, workout) = try folder.phoneWithPlan()
            let transport = OfferTransport()
            transport.isReachable = false
            let link = engine(phone, transport)
            let request = try phone.makeStartRequest(plannedSessionID: try shown(phone), nowMs: 100_000)
            link.ask(request)
            if archives {
                try phone.setWorkoutArchived(workout.id, true)
            } else {
                var edited = workout
                edited.name = "Day 1 edited"
                try phone.saveWorkout(edited)
            }
            transport.isReachable = true
            link.flush()
            link.receiveState(Data("a state".utf8))
            XCTAssertEqual(transport.requests, [], "archived: \(archives)")
            if archives {
                try phone.setWorkoutArchived(workout.id, false)
                XCTAssertEqual(try shown(phone), request.plannedSessionID, "the same version again")
                link.flush()
                XCTAssertEqual(transport.requests, [], "withdrawn, not waiting")
            }
        }
    }

    // Another workout's edit leaves the request alone. A read that fails sends nothing and keeps it.
    func testAnotherEditKeepsTheRequestAndAFailedReadOffersNothingThisTime() throws {
        let folder = try PlanFolder()
        let (phone, _) = try folder.phoneWithPlan()
        let transport = OfferTransport()
        transport.isReachable = false
        let link = engine(phone, transport)
        let request = try phone.makeStartRequest(plannedSessionID: try shown(phone), nowMs: 100_000)
        link.ask(request)
        try phone.saveWorkout(WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.squat)]))
        let plan = try XCTUnwrap(try phone.dbQueue.read { db -> Data? in
            try Data.fetchOne(db, sql: "SELECT body FROM plan_outgoing")
        })
        try phone.rawWrite("UPDATE plan_outgoing SET revision = revision + 1, body = x'00'")
        XCTAssertThrowsError(try phone.mayAskToStart(request.plannedSessionID))
        transport.isReachable = true
        link.flush()
        XCTAssertEqual(transport.requests, [])
        try phone.rawWrite("UPDATE plan_outgoing SET revision = revision + 1, body = ?", [plan])
        link.flush()
        XCTAssertEqual(transport.requests, [request])
    }

    func testBeforeAnyPlanOnlyTheNewestBuiltInVersionStarts() throws {
        let watch = try open("watch", .watch)
        let first = try watch.seedSyntheticPlan(token: UUID()).plannedSessionID
        let newest = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA).plannedSessionID
        let old = StartRequest(plannedSessionID: first, madeAtMs: 100_000)
        XCTAssertEqual(try watch.answerStartRequest(old, nowMs: 101_000), .refused(.unknownWorkout))
        _ = try started(try watch.answerStartRequest(StartRequest(plannedSessionID: newest, madeAtMs: 102_000), nowMs: 103_000))
    }

    // B2: the first tap's workout started and finished, and the phone has heard of neither. An edit
    // makes a new version, not a new wish.
    func testAnEditBetweenTwoTapsStartsNoSecondWorkout() throws {
        let folder = try PlanFolder()
        let (phone, workout) = try folder.phoneWithPlan()
        let watch = try folder.open("watch", .watch)
        try deliverPlan(phone, watch)
        let first = try phone.makeStartRequest(plannedSessionID: try shown(phone), nowMs: 100_000)
        let begun = try started(try watch.answerStartRequest(first, nowMs: 101_000))
        _ = try watch.finishWorkout(token: UUID(), workoutID: begun.workoutID, nowMs: 110_000)

        var edited = workout
        edited.name = "Day 1 edited"
        try phone.saveWorkout(edited)
        try deliverPlan(phone, watch)
        let second = try phone.makeStartRequest(plannedSessionID: try shown(phone), nowMs: 120_000)
        XCTAssertNotEqual(second.plannedSessionID, first.plannedSessionID)
        XCTAssertEqual(second.askID, first.askID)
        XCTAssertEqual(try watch.answerStartRequest(second, nowMs: 121_000), .refused(.superseded))

        // Another workout of the library is another wish.
        let other = WorkoutDetails(name: "Day 2", lines: [WorkoutLine(PlanSample.squat)])
        try phone.saveWorkout(other)
        try deliverPlan(phone, watch)
        let plans = try phone.phoneStoreRead().plans
        let day2 = try XCTUnwrap(plans.first { plan -> Bool in plan.name == "Day 2" }).plannedSessionID
        let third = try phone.makeStartRequest(plannedSessionID: day2, nowMs: 130_000)
        XCTAssertEqual(third.askID, third.requestID)
        _ = try started(try watch.answerStartRequest(third, nowMs: 131_000))
    }

    // Diagnostics name a refused or blocked figures update by its kind, number, reason and time alone.
    func testDiagnosticsShowNoFigure() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        try takesFigures(watch)
        let workout = try finished(watch)
        try deliver(watch, phone)
        try watch.recordSessionFigures(workoutID: workout.workoutID, figures, nowMs: 11_000)
        let sent = try XCTUnwrap(try watch.pendingOperations().first).operation
        let competing = forge(sent, operationID: UUID(), sequence: sent.sequence + 1)
        XCTAssertEqual(try phone.ingest(competing, nowMs: 12_000).disposition, .applied)
        try watch.acknowledge(try phone.ingest(sent, nowMs: 13_000), nowMs: 14_000)
        let time = { (ms: Int64) -> String in "t\(ms)" }
        XCTAssertEqual(
            try phone.lastRefusedUpdates().map { item -> String in item.line(time: time) },
            ["sessionFigures #4 · staleOrCompeting · received t13000"])
        XCTAssertEqual(
            try watch.lastBlockedOperations().map { item -> String in item.line(time: time) },
            ["sessionFigures #4 · staleOrCompeting · created t11000"])
    }

    // Fix round 1, 5: started at 0 s, asked at 10 s, finished at 20 s, delivered at 30 s.
    func testAWorkoutThatWasOpenWhenThePhoneAskedAnswersTheRequestAlsoOnceFinished() throws {
        let watch = try open("watch", .watch)
        let workout = try WatchWorkout.start(watch, nowMs: 0)
        let planned = workout.plan.plannedSessionID
        let request = StartRequest(plannedSessionID: planned, madeAtMs: 10_000)
        _ = try watch.finishWorkout(token: UUID(), workoutID: workout.workoutID, nowMs: 20_000)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 30_000), .refused(.superseded))
        XCTAssertNil(try watch.activeWorkoutID())
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM workout"), 1)
        // Asked after the finish: it starts.
        _ = try started(try watch.answerStartRequest(StartRequest(plannedSessionID: planned, madeAtMs: 31_000), nowMs: 32_000))
    }

    func testDecliningRecordsOnlyARefusal() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let request = StartRequest(plannedSessionID: try plan(watch), madeAtMs: 100_000)
        XCTAssertNil(try watch.declineStartRequest(request, busy: false, nowMs: 101_000), "it may start")
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM start_request"), 0)
        XCTAssertEqual(try watch.declineStartRequest(request, busy: true, nowMs: 101_000), .busy)
        XCTAssertEqual(try watch.answerStartRequest(request, nowMs: 102_000), .refused(.repeated))
        XCTAssertThrowsError(try phone.answerStartRequest(request, nowMs: 102_000))
    }

    // B2: the answer and the start are one transaction, so a failure leaves neither.
    func testAStartThatDoesNotCommitLeavesTheRequestUnanswered() throws {
        let fault = FaultSwitch(on: true)
        let watch = try AppDatabase(path: path("watch"), role: .watch, nowMs: 1) { _, operation in
            if operation == "answerStartRequest", fault.isOn { throw StoreError.storage("injected failure") }
        }
        let request = StartRequest(plannedSessionID: try plan(watch), madeAtMs: 100_000)
        XCTAssertThrowsError(try watch.answerStartRequest(request, nowMs: 101_000))
        XCTAssertNil(try watch.activeWorkoutID())
        XCTAssertEqual(try watch.rawCount("SELECT COUNT(*) FROM start_request"), 0)
        fault.set(false)
        _ = try started(try watch.answerStartRequest(request, nowMs: 102_000))
    }

    // MARK: The phone

    // B1: only the watch's own start record, applied here, counts.
    func testACommittedStartIsTheWatchsRecordInThePhonesStore() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let request = try phone.makeStartRequest(plannedSessionID: try plan(watch), nowMs: 100_000)
        _ = try started(try watch.answerStartRequest(request, nowMs: 101_000))
        XCTAssertFalse(try phone.hasCommittedStart(askID: request.askID), "started on the watch, not heard of here")
        try deliver(watch, phone)
        XCTAssertTrue(try phone.hasCommittedStart(askID: request.askID))
        XCTAssertFalse(try phone.hasCommittedStart(askID: UUID()))
    }

    // Fix round 1, 1: every request is in the store before it can be sent, and never changes.
    func testAWishContinuesUntilAnotherWorkoutIsAskedFor() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        let one = UUID()
        let two = UUID()
        let first = try phone.makeStartRequest(plannedSessionID: one, nowMs: 100)
        let again = try phone.makeStartRequest(plannedSessionID: one, nowMs: 9_000_000)
        XCTAssertNotEqual(again.requestID, first.requestID)
        XCTAssertEqual(again.askID, first.askID, "however much later")
        let other = try phone.makeStartRequest(plannedSessionID: two, nowMs: 9_000_100)
        XCTAssertEqual(other.askID, other.requestID, "another workout is another wish")
        let back = try phone.makeStartRequest(plannedSessionID: one, nowMs: 9_000_200)
        XCTAssertEqual(back.askID, back.requestID, "and it ended the first one")
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM start_wish_request"), 4)
        XCTAssertThrowsError(try phone.rawWrite("UPDATE start_wish_request SET made_at_ms = 1"))
        XCTAssertThrowsError(try phone.rawWrite("DELETE FROM start_wish_request"))
        XCTAssertThrowsError(try watch.makeStartRequest(plannedSessionID: one, nowMs: 1), "only the phone asks")
    }

    func testThePhoneKeepsTheHealthAccessReportedLast() throws {
        let watch = try open("watch", .watch)
        let phone = try open("phone", .phone)
        XCTAssertNil(try phone.phoneStoreRead().watchHealthAccess)
        let sender = watch.identity.installationID
        let off = HealthAccessReport(senderInstallationID: sender, access: .off, reportedAtMs: 10)
        let allowed = HealthAccessReport(senderInstallationID: sender, access: .allowed, reportedAtMs: 30)
        try phone.recordWatchHealthAccess(off, nowMs: 20)
        XCTAssertEqual(try phone.phoneStoreRead().watchHealthAccess, .off)
        try phone.recordWatchHealthAccess(allowed, nowMs: 40)
        XCTAssertEqual(try phone.phoneStoreRead().watchHealthAccess, .allowed)
        XCTAssertEqual(try phone.rawCount("SELECT COUNT(*) FROM watch_health_access"), 1)
        XCTAssertThrowsError(try watch.recordWatchHealthAccess(off, nowMs: 50), "the phone keeps it, not the watch")
    }

    // MARK: The wire

    func testTheNewMessagesTravelInVersionTwoOnlyAndAlone() throws {
        let request = StartRequest(plannedSessionID: UUID(), madeAtMs: 100_000)
        let report = HealthAccessReport(senderInstallationID: UUID(), access: .off, reportedAtMs: 10)
        let support = PhoneSupport(senderInstallationID: UUID())
        XCTAssertEqual(support.kinds, ["sessionFigures", "changeWorkout", "returnedSets"])
        let messages: [LinkMessage] = [.startRequest(request), .healthAccess(report), .phoneSupport(support)]
        for message in messages {
            let (read, version) = try LinkWire.decodeVersioned(try LinkWire.encode(message))
            XCTAssertEqual(read, message)
            XCTAssertEqual(version, 2)
            XCTAssertThrowsError(try LinkWire.encode(message, version: 1))
        }
        // Two items in one envelope are refused whole.
        let watch = try open("watch", .watch)
        let ping = LinkMessage.ping(try watch.createPing(nowMs: 1))
        let first = String(decoding: try LinkWire.encode(.startRequest(request)), as: UTF8.self)
        let others: [LinkMessage] = [.healthAccess(report), .phoneSupport(support), ping]
        for other in others {
            let text = String(decoding: try LinkWire.encode(other), as: UTF8.self)
            let item = try XCTUnwrap(text.components(separatedBy: #","version":"#).first)
            let both = item + "," + String(first.dropFirst())
            XCTAssertThrowsError(try LinkWire.decode(Data(both.utf8))) {
                XCTAssertEqual($0 as? StoreError, .invalid("message must carry exactly one item"))
            }
        }
        XCTAssertThrowsError(try LinkWire.decode(Data(#"{"version":2}"#.utf8)))
    }
}
