import Foundation
import GRDB
import XCTest
@testable import TrainingStore
@testable import TrainingSync

/// F3-08, L4 to L6: what the phone answers, that it only reads, whom the watch asks, and what older builds see.
final class ReturnAnswerTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    // MARK: L4, the answer

    func testThePhoneReturnsOnlyWhatFollowsWithoutAGapAndWasApplied() throws {
        let pair = try ReturnPair(dir)
        let question = ReturnQuestion(try XCTUnwrap(try pair.watch.returnPoint()))
        XCTAssertEqual(question.point.highestSequence, 1)
        try pair.log(0..<4, on: pair.watch)
        let sets = try pair.watch.pendingOperations().map(\.operation)
        let refused = forge(sets[2], body: Data("{}".utf8))
        let cases: [(name: String, arrived: [WorkoutOperation], returned: [Int64])] = [
            ("nothing more", [], []),
            ("all", sets, [2, 3, 4, 5]),
            ("a gap", [sets[0], sets[1], sets[3]], [2, 3]),
            ("a refused one", [sets[0], sets[1], refused, sets[3]], [2, 3]),
        ]
        for item in cases {
            let phone = try copyStore(pair.phone, dir, item.name, .phone)
            for operation in item.arrived { _ = try phone.ingest(operation, nowMs: 50) }
            let answer = try XCTUnwrap(try phone.returnAnswer(to: question), item.name)
            XCTAssertEqual(answer.operations.map(\.sequence), item.returned, item.name)
            XCTAssertFalse(answer.moreFollow || answer.historiesDiffer, item.name)
        }

        // A number used twice: what came first is returned, the refused one is passed over.
        for operation in sets { _ = try pair.phone.ingest(operation, nowMs: 50) }
        let reused = try pair.phone.ingest(forge(sets[1], operationID: UUID()), nowMs: 51)
        XCTAssertEqual(reused.reason, .sequenceReused)
        let answer = try XCTUnwrap(try pair.phone.returnAnswer(to: question))
        XCTAssertEqual(answer.operations, sets, "unchanged and in order")
        XCTAssertEqual(answer.questionID, question.questionID)
        XCTAssertEqual(answer.phoneInstallationID, pair.phone.identity.installationID)
        XCTAssertEqual(answer.phoneEpoch, pair.phone.identity.databaseEpoch)
    }

    func testThePhoneAnswersOnlyAboutTheHistoryItShares() throws {
        let pair = try ReturnPair(dir)
        let point = try XCTUnwrap(try pair.watch.returnPoint())
        try pair.log(0..<2, on: pair.watch)
        try syncOperations(pair.watch, pair.phone)
        func asked(
            watch: UUID? = nil, watchEpoch: UUID? = nil, phone: UUID? = nil, phoneEpoch: UUID? = nil, workout: UUID? = nil,
            sequence: Int64? = nil, operation: UUID? = nil
        ) throws -> ReturnAnswer? {
            let other = ReturnPoint(
                watchInstallationID: watch ?? point.watchInstallationID, watchEpoch: watchEpoch ?? point.watchEpoch,
                phoneInstallationID: phone ?? point.phoneInstallationID, phoneEpoch: phoneEpoch ?? point.phoneEpoch,
                workoutID: workout ?? point.workoutID, highestSequence: sequence ?? point.highestSequence,
                highestOperationID: operation ?? point.highestOperationID)
            return try pair.phone.returnAnswer(to: ReturnQuestion(other))
        }
        XCTAssertEqual(try asked()?.operations.count, 2)
        XCTAssertNil(try asked(phone: UUID()), "another phone was asked")
        XCTAssertNil(try asked(phoneEpoch: UUID()), "another store was asked")
        XCTAssertNil(try pair.watch.returnAnswer(to: ReturnQuestion(point)), "a watch answers nothing")
        let differ: [(name: String, answer: ReturnAnswer?)] = [
            ("another watch", try asked(watch: UUID())), ("another epoch", try asked(watchEpoch: UUID())),
            ("another operation", try asked(operation: UUID())), ("a number not here", try asked(sequence: 9)),
            ("a number before the first", try asked(sequence: 0)),
        ]
        for item in differ {
            XCTAssertEqual(item.answer?.historiesDiffer, true, item.name)
            XCTAssertEqual(item.answer?.operations.count, 0, item.name)
        }
        let other = try asked(workout: UUID())
        XCTAssertEqual(other?.historiesDiffer, false)
        XCTAssertEqual(other?.operations.count, 0, "another workout is open")
    }

    /// A finish was lost too: the sets before it come back, and the finish and what follows stay as today.
    func testTheReturnStopsBeforeAFinish() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in
            try pair.log(0..<3, on: watch)
            _ = try watch.finishWorkout(token: UUID(), workoutID: pair.workoutID, nowMs: 60_000)
            // A forgotten set, logged after the finish.
            _ = try watch.confirmSet(token: UUID(), occurrenceID: pair.slots[3], values: lift(4), nowMs: 61_000)
        }
        let question = ReturnQuestion(try XCTUnwrap(try lost.returnPoint()))
        XCTAssertEqual(try pair.phone.returnAnswer(to: question)?.operations.map(\.sequence), [2, 3, 4])
        XCTAssertEqual(ReturnLink(lost, pair.phone).activateWatch(), [3])
        XCTAssertEqual(try lost.activeWorkoutID(), pair.workoutID)
        XCTAssertEqual(try lost.rawCount("SELECT MAX(sequence) FROM operation_outbox"), 4)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
    }

    // MARK: L5

    func testNoQuestionChangesAByteOfThePhonesStore() throws {
        let pair = try ReturnPair(dir)
        let point = try XCTUnwrap(try pair.watch.returnPoint())
        try pair.logExtra(40, on: pair.watch)
        try syncOperations(pair.watch, pair.phone)
        let path = dir.path("phone one")
        func files() throws -> [Data] {
            try ["", "-wal"].map { end -> Data in try Data(contentsOf: URL(fileURLWithPath: path + end)) }
        }
        let before = try files()
        XCTAssertFalse(before[1].isEmpty)
        let rows = try dumpAll(pair.phone)
        let link = ReturnLink(pair.watch, pair.phone)
        let first = try XCTUnwrap(try pair.phone.returnAnswer(to: ReturnQuestion(point)))
        XCTAssertTrue(first.moreFollow)
        let last = try XCTUnwrap(first.operations.last)
        let points = [
            point, point.moved(to: last), point.moved(to: forge(last, operationID: UUID())),
            try XCTUnwrap(try pair.watch.returnPoint()),
        ]
        for point in points {
            let question = try LinkWire.encode(.returnQuestion(ReturnQuestion(point)))
            XCTAssertNotNil(link.phone.receiveExpectingReply(question))
        }
        XCTAssertEqual(try files(), before)
        XCTAssertEqual(try dumpAll(pair.phone), rows)
        XCTAssertEqual(link.phoneEvents.all, [])
    }

    // MARK: L6

    /// What builds 11 to 14 read of a message, all of them together.
    private struct OlderEnvelope: Decodable {
        struct Support: Decodable {
            let senderInstallationID: UUID
            let kinds: [String]
        }

        let version: Int
        let ping: ProbePing?
        let receipt: ProbeReceipt?
        let operation: WorkoutOperation?
        let operationReceipt: OperationReceipt?
        let startRequest: StartRequest?
        let healthAccess: HealthAccessReport?
        let phoneSupport: Support?
        let phoneHoldings: PhoneHoldings?
    }

    /// A phone on build 11 to 14 does not say that it answers, so the watch asks nothing, and all goes on as before.
    func testAnOlderPhoneIsNeverAsked() throws {
        for kinds in [["sessionFigures"], ["sessionFigures", "changeWorkout"]] {
            let name = "\(kinds.count)"
            let pair = try ReturnPair(dir, name)
            let lost = try pair.lose(dir, "lost \(name)") { watch in try pair.log(0..<3, on: watch) }
            try lost.rawWrite("DELETE FROM phone_support")
            let link = ReturnLink(lost, pair.phone)
            let support = PhoneSupport(senderInstallationID: pair.phone.identity.installationID, kinds: kinds)
            link.watch.receive(try LinkWire.encode(.phoneSupport(support)))
            link.watch.activated()
            link.watch.reconnected()
            XCTAssertNil(try lost.returnPoint(), name)
            XCTAssertEqual(link.toPhone.questions.count, 0, name)
            XCTAssertEqual(link.toPhone.queuedPayloads.count, 0, name)
            XCTAssertEqual(link.watchEvents.refusals + link.phoneEvents.refusals, 0, name)
            XCTAssertEqual(try lost.rawCount("SELECT COUNT(*) FROM operation_outbox"), 1, name)
        }
    }

    /// The word of an earlier phone does not count once the watch heard another one.
    func testTheWordOfAnEarlierPhoneEndsWithTheNextOne() throws {
        let pair = try ReturnPair(dir)
        XCTAssertNotNil(try pair.watch.returnPoint())
        let older = PhoneSupport(senderInstallationID: UUID(), kinds: ["sessionFigures", "changeWorkout"])
        try pair.watch.recordPhoneSupport(older, nowMs: 6)
        XCTAssertNil(try pair.watch.returnPoint())
    }

    /// A watch on build 11 to 14: the phone says one word more in a message that watch knows, and sends nothing new.
    func testAnOlderWatchReadsEverythingTheNewPhoneSays() throws {
        let pair = try ReturnPair(dir)
        let link = ReturnLink(pair.watch, pair.phone)
        link.toWatch.isReachable = false
        link.phone.activated()
        link.phone.reconnected()
        XCTAssertEqual(link.toWatch.queuedPayloads.count, 1)
        for payload in link.toWatch.queuedPayloads {
            let read = try JSONDecoder().decode(OlderEnvelope.self, from: payload)
            XCTAssertEqual(read.version, 2)
            XCTAssertEqual(read.phoneSupport?.kinds, ["sessionFigures", "changeWorkout", "returnedSets"])
        }
        // Why an older phone is never asked: it would find no item it knows.
        let question = ReturnQuestion(try XCTUnwrap(try pair.watch.returnPoint()))
        let read = try JSONDecoder().decode(OlderEnvelope.self, from: try LinkWire.encode(.returnQuestion(question)))
        XCTAssertTrue(read.ping == nil && read.receipt == nil && read.operation == nil && read.operationReceipt == nil)
        XCTAssertTrue(read.startRequest == nil && read.healthAccess == nil)
        XCTAssertTrue(read.phoneSupport == nil && read.phoneHoldings == nil)
    }

    func testTheNewMessagesTravelInVersionTwoOnlyAndAlone() throws {
        let pair = try ReturnPair(dir)
        let question = ReturnQuestion(try XCTUnwrap(try pair.watch.returnPoint()))
        let answer = try XCTUnwrap(try pair.phone.returnAnswer(to: question))
        let messages: [LinkMessage] = [.returnQuestion(question), .returnAnswer(answer)]
        var both: [String: Any] = [:]
        for message in messages {
            let data = try LinkWire.encode(message)
            let (read, version) = try LinkWire.decodeVersioned(data)
            XCTAssertEqual(read, message)
            XCTAssertEqual(version, 2)
            XCTAssertThrowsError(try LinkWire.encode(message, version: 1))
            let items = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            for (key, value) in items { both[key] = value }
        }
        XCTAssertEqual(both.count, 3)
        XCTAssertThrowsError(try LinkWire.decode(try JSONSerialization.data(withJSONObject: both)))
    }

    /// Which store the watch asks, before it has a receipt of any: the one whose plan it has.
    func testTheWatchKnowsThePhonesStoreFromItsPlanToo() throws {
        let phone = try dir.phoneWithPlan().store
        let watch = try dir.open("watch", .watch)
        try watch.recordPhoneSupport(try phone.phoneSupport(), nowMs: 5)
        XCTAssertNil(try watch.returnPoint(), "no workout")
        try deliverPlan(phone, watch)
        let started = try startNext(watch)
        let point = try XCTUnwrap(try watch.returnPoint())
        XCTAssertEqual(point.phoneEpoch, phone.identity.databaseEpoch)
        XCTAssertEqual(point.workoutID, started.workoutID)
        XCTAssertEqual(point.highestOperationID, started.operationID)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: 900)
        XCTAssertNil(try watch.returnPoint(), "no open workout")

        let alone = try dir.open("alone", .watch)
        try alone.recordPhoneSupport(try phone.phoneSupport(), nowMs: 5)
        _ = try WatchWorkout.start(alone)
        XCTAssertNil(try alone.returnPoint(), "neither a receipt nor a plan")
    }
}
