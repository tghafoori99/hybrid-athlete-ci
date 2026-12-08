import Foundation
import GRDB
import XCTest
@testable import TrainingStore
@testable import TrainingSync

/// F3-08, L1 to L4 on the watch and L7, L8: sets that the watch lost in a restart come back from the phone. Both real
/// engines and stores, synthetic data, no device.
final class ReturnedSetsTests: XCTestCase {
    private var dir: PlanFolder!

    override func setUpWithError() throws { dir = try PlanFolder() }
    override func tearDownWithError() throws { dir = nil }

    private func operationCount(_ store: AppDatabase) throws -> Int {
        try store.rawCount("SELECT COUNT(*) FROM operation_outbox")
    }

    private func assertSame(
        _ store: AppDatabase, _ other: AppDatabase, _ workoutID: UUID, _ name: String, line: UInt = #line
    ) throws {
        XCTAssertEqual(try returnHistory(store), try returnHistory(other), name, line: line)
        let state = try store.workoutState(workoutID: workoutID)
        let expected = try other.workoutState(workoutID: workoutID)
        XCTAssertEqual(state.exercises, expected.exercises, name, line: line)
        XCTAssertEqual(state.summary, expected.summary, name, line: line)
        let shown = try store.currentExerciseID(workoutID: workoutID)
        XCTAssertEqual(shown, try other.currentExerciseID(workoutID: workoutID), name, line: line)
        let undo = try store.undoableChange(workoutID: workoutID)
        XCTAssertEqual(undo, try other.undoableChange(workoutID: workoutID), name, line: line)
    }

    // MARK: L1

    /// One commit of every kind a running workout has, in turn. The last swap is not undone.
    private func work(_ pair: ReturnPair, step: Int) throws {
        let watch = pair.watch
        let nowMs = Int64(10_000 + step * 1_000)
        let state = try watch.workoutState(workoutID: pair.workoutID)
        let exercise = state.exercises[0]
        let shown = exercise.performedExerciseID
        func change(_ request: WorkoutChangeRequest) throws {
            _ = try watch.changeWorkout(
                token: UUID(), workoutID: pair.workoutID, request, shownExerciseID: shown, nowMs: nowMs)
        }
        func confirm(_ slot: SlotState?) throws {
            let slotID = try XCTUnwrap(slot).occurrenceID
            _ = try watch.confirmSet(
                token: UUID(), occurrenceID: slotID, values: lift(Int64(step % 20 + 1)), nowMs: nowMs)
        }
        func addAndConfirm(_ kind: SlotKind) throws {
            _ = try watch.addAndConfirmSet(
                addToken: UUID(), confirmToken: UUID(), performedExerciseID: shown, kind: kind, values: lift(6),
                nowMs: nowMs)
        }
        func lastLive() throws -> SummarySet {
            try XCTUnwrap(exercise.slots.last { slot -> Bool in slot.live != nil }?.live)
        }
        if step == 57 { return try confirm(state.exercises[1].slots.first) }
        if step == 58 { return try change(.later(exerciseID: state.exercises[1].performedExerciseID)) }
        switch step % 10 {
        case 0:
            _ = try watch.addSet(token: UUID(), performedExerciseID: shown, kind: .working, nowMs: nowMs)
        case 1, 5:
            try confirm(exercise.slots.last { slot -> Bool in slot.live == nil })
        case 2:
            let logged = try lastLive()
            _ = try watch.correctSet(
                token: UUID(), attemptID: logged.attemptID, expectedRevision: logged.revision, values: lift(12, rir: 0),
                nowMs: nowMs)
        case 3:
            try addAndConfirm(.working)
        case 4:
            let logged = try lastLive()
            _ = try watch.voidSet(
                token: UUID(), attemptID: logged.attemptID, expectedRevision: logged.revision, nowMs: nowMs)
        case 6:
            let option = SwapOption(
                id: "other-\(step)", name: "Other \(step)", equipmentKey: "stack-machine", loadConvention: .machineStack,
                loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)
            try change(.swap(exerciseID: shown, option: option))
        case 7:
            let last = try XCTUnwrap(try watch.undoableChange(workoutID: pair.workoutID))
            try change(.undo(number: last.number))
        case 8:
            try change(.later(exerciseID: shown))
        default:
            try addAndConfirm(.warmup)
        }
    }

    /// The receipt of the last commit that is left was lost too, as in a restart.
    func testEveryLossOfOneToSixtyCommitsComesBackAsIfNothingWasLost() throws {
        let pair = try ReturnPair(dir)
        var older: [AppDatabase] = []
        for step in 0..<60 {
            older.append(try copyStore(pair.watch, dir, "before \(step)"))
            try syncOperations(pair.watch, pair.phone)
            try work(pair, step: step)
        }
        try syncOperations(pair.watch, pair.phone)
        let all = try operationCount(pair.watch)
        for (step, lost) in older.enumerated() {
            let name = "\(60 - step) commits lost"
            let left = try operationCount(lost)
            XCTAssertLessThan(left, all, name)
            let link = ReturnLink(lost, pair.phone)
            XCTAssertEqual(link.activateWatch(), [all - left], name)
            try assertSame(lost, pair.watch, pair.workoutID, name)
            XCTAssertEqual(link.watchEvents.refusals + link.phoneEvents.refusals, 0, name)
            // Nothing is missing any more.
            XCTAssertEqual(link.activateWatch(), [all - left], name)
        }
        // The next set has the next number, and the phone takes it.
        let lost = older[0]
        let slots = try lost.workoutState(workoutID: pair.workoutID).exercises
            .flatMap { exercise -> [SlotState] in exercise.slots }
        let open = try XCTUnwrap(slots.first { slot -> Bool in slot.live == nil })
        let next = try lost.confirmSet(token: UUID(), occurrenceID: open.occurrenceID, values: lift(9), nowMs: 200_000)
        XCTAssertEqual(next.sequence, Int64(all + 1))
        try syncOperations(lost, pair.phone)
        XCTAssertEqual(try lost.summary(workoutID: pair.workoutID), try pair.phone.summary(workoutID: pair.workoutID))
    }

    /// A long loss needs several messages. Each is within the limit, and nothing is stored before the last.
    func testALongReturnIsTakenOnlyWhenEveryPartIsHere() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.logExtra(80, on: watch) }
        let before = try dumpAll(lost)
        let link = ReturnLink(lost, pair.phone)
        var parts: [Int] = []
        link.toPhone.onAnswer = { number, answer, reply in
            XCTAssertLessThanOrEqual(answer?.count ?? 0, LinkWire.maximumBytes)
            XCTAssertEqual(try? dumpAll(lost), before, "before part \(number)")
            if let answer, case .returnAnswer(let read)? = try? LinkWire.decode(answer) {
                parts.append(read.operations.count)
            }
            reply(answer)
        }
        XCTAssertEqual(link.activateWatch(), [160])
        XCTAssertGreaterThanOrEqual(parts.count, 3)
        XCTAssertEqual(parts.reduce(0, +), 160)
        try assertSame(lost, pair.watch, pair.workoutID, "in parts")
    }

    /// When its session is active, when the phone comes in reach, and when it hears what the phone takes.
    func testTheWatchAsksAtEachOfItsThreeMoments() throws {
        for name in ["activated", "reconnected", "support"] {
            let pair = try ReturnPair(dir, name)
            let lost = try pair.lose(dir, "lost \(name)") { watch in try pair.log(0..<3, on: watch) }
            if name == "support" { try lost.rawWrite("DELETE FROM phone_support") }
            let link = ReturnLink(lost, pair.phone)
            switch name {
            case "activated": link.watch.activated()
            case "reconnected": link.watch.reconnected()
            default: link.phone.reconnected()
            }
            XCTAssertEqual(link.watchEvents.returned, [3], name)
            XCTAssertEqual(link.toPhone.questions.count, 1, name)
            try assertSame(lost, pair.watch, pair.workoutID, name)
        }
    }

    // MARK: Taking them

    /// The same tokens and values again: the first results, and nothing written. The rest that was stored before the
    /// loss is still the stored one.
    func testARepeatedCommandGivesItsOriginalResultAndNoRestStarts() throws {
        let pair = try ReturnPair(dir)
        try pair.log(0..<1, on: pair.watch)
        try syncOperations(pair.watch, pair.phone)
        let tokens = [UUID(), UUID(), UUID(), UUID()]
        func commands(_ store: AppDatabase) throws -> [SetRecord] {
            let first = try store.confirmSet(
                token: tokens[0], occurrenceID: pair.slots[1], values: lift(8), nowMs: 20_000)
            let corrected = try store.correctSet(
                token: tokens[1], attemptID: first.attemptID, expectedRevision: 1, values: lift(9), nowMs: 21_000)
            let added = try store.addSet(
                token: tokens[2], performedExerciseID: pair.exercises[1].performedExerciseID, kind: .warmup, nowMs: 22_000)
            let warmup = try store.confirmSet(
                token: tokens[3], occurrenceID: added.occurrenceID, values: lift(5), nowMs: 23_000)
            return [first, corrected, warmup]
        }
        var results: [SetRecord] = []
        let lost = try pair.lose(dir, "lost") { watch in results = try commands(watch) }
        let rest = try XCTUnwrap(try lost.restTimer(workoutID: pair.workoutID))
        XCTAssertEqual(rest.occurrenceID, pair.slots[0])
        XCTAssertEqual(ReturnLink(lost, pair.phone).activateWatch(), [4])
        XCTAssertEqual(try lost.restTimer(workoutID: pair.workoutID), rest)
        let after = try dumpAll(lost)
        XCTAssertEqual(try commands(lost), results)
        XCTAssertEqual(try dumpAll(lost), after)
    }

    /// The set whose rest runs was removed before the restart: its rest ends with it. Another one's does not.
    func testAReturnedRemovalEndsTheRestOfItsOwnSetOnly() throws {
        for removed in [0, 1] {
            let pair = try ReturnPair(dir, "\(removed)")
            let sets = try [0, 1].map { index -> SetRecord in
                try pair.watch.confirmSet(
                    token: UUID(), occurrenceID: pair.slots[index], values: lift(8), nowMs: Int64(10_000 + index))
            }
            let lost = try pair.lose(dir, "lost \(removed)") { watch in
                _ = try watch.voidSet(
                    token: UUID(), attemptID: sets[removed].attemptID, expectedRevision: 1, nowMs: 12_000)
            }
            XCTAssertEqual(try lost.restTimer(workoutID: pair.workoutID)?.occurrenceID, pair.slots[1])
            XCTAssertEqual(ReturnLink(lost, pair.phone).activateWatch(), [1])
            let expected: UUID? = removed == 1 ? nil : pair.slots[1]
            XCTAssertEqual(try lost.restTimer(workoutID: pair.workoutID)?.occurrenceID, expected)
            try assertSame(lost, pair.watch, pair.workoutID, "\(removed)")
        }
    }

    // MARK: L2

    func testASecondLossAlsoOfTheReturnItselfComesBackAgain() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.log(0..<4, on: watch) }
        let again = try copyStore(lost, dir, "the return was lost")
        let later = try copyStore(lost, dir, "the return and more was lost")
        for store in [lost, again] {
            XCTAssertEqual(ReturnLink(store, pair.phone).activateWatch(), [4])
            try assertSame(store, pair.watch, pair.workoutID, "the first four")
        }
        // It goes on from what came back.
        let half = try copyStore(again, dir, "after the return")
        try pair.log(4..<7, on: again)
        try syncOperations(again, pair.phone)
        XCTAssertEqual(ReturnLink(half, pair.phone).activateWatch(), [3])
        try assertSame(half, again, pair.workoutID, "only the new sets")
        XCTAssertEqual(ReturnLink(later, pair.phone).activateWatch(), [7])
        try assertSame(later, again, pair.workoutID, "the new sets and the return")
    }

    // MARK: L3

    /// Before the question (0), between the question and the answer (1), and between two parts (2). The set is kept and
    /// offered as without this item: the phone refuses its number, and both sets stay where they are.
    func testASetLoggedFirstGoesFirstAndTheReturnChangesNothing() throws {
        for moment in 0...2 {
            let name = "moment \(moment)"
            let pair = try ReturnPair(dir, name)
            let lost = try pair.lose(dir, "lost \(name)") { watch in try pair.logExtra(40, on: watch) }
            let token = UUID()
            func logNew() throws {
                _ = try lost.confirmSet(token: token, occurrenceID: pair.slots[4], values: lift(7), nowMs: 90_000)
            }
            if moment == 0 { try logNew() }
            let link = ReturnLink(lost, pair.phone)
            var kept: [String: [DumpRow]] = [:]
            link.toPhone.onAnswer = { number, answer, reply in
                if number == moment {
                    do {
                        try logNew()
                        kept = try dumpAll(lost)
                    } catch {
                        XCTFail("\(name): \(error)")
                    }
                }
                reply(answer)
            }
            XCTAssertEqual(link.activateWatch(), [], name)
            XCTAssertEqual(link.toPhone.questions.count, moment == 0 ? 1 : 2, name)
            XCTAssertEqual(link.watchEvents.refusals, 0, name)
            if moment > 0 { XCTAssertEqual(try dumpAll(lost), kept, name) }

            link.watch.flush()
            let blocked = try lost.blockedOperations()
            XCTAssertEqual(blocked.map(\.operation.operationID), [token], name)
            XCTAssertEqual(blocked.first?.reason, .sequenceReused, name)
            XCTAssertEqual(try lost.summary(workoutID: pair.workoutID).totalReps, 7, name)
            let onPhone = try pair.phone.summary(workoutID: pair.workoutID)
            XCTAssertEqual(onPhone, try pair.watch.summary(workoutID: pair.workoutID), name)
            // And it stays so.
            let before = try dumpAll(lost)
            XCTAssertEqual(link.activateWatch(), [], name)
            XCTAssertEqual(try dumpAll(lost), before, name)
        }
    }

    // MARK: L4

    private func elsewhere(_ operation: WorkoutOperation) -> WorkoutOperation {
        WorkoutOperation(
            operationID: operation.operationID, senderInstallationID: operation.senderInstallationID,
            senderEpoch: operation.senderEpoch, sequence: operation.sequence,
            writerGeneration: operation.writerGeneration, workoutID: UUID(), kind: operation.kind, body: operation.body)
    }

    /// Each list has something that does not fit, most of them after operations that do. None of them is kept.
    func testWhatDoesNotFitExactlyChangesNothing() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.log(0..<4, on: watch) }
        let point = try XCTUnwrap(try lost.returnPoint())
        let right = try XCTUnwrap(try pair.phone.returnAnswer(to: ReturnQuestion(point))).operations
        XCTAssertEqual(right.count, 4)
        guard right.count == 4 else { return }
        let last = right[3]
        let logged = try XCTUnwrap(BodyCoding.decode(ConfirmSetBody.self, last))
        func confirm(_ slot: UUID, _ values: SetValues) throws -> WorkoutOperation {
            forge(last, body: try encoded(ConfirmSetBody(
                attemptID: logged.attemptID, occurrenceID: slot, priorAttemptID: nil, values: values, confirmedAtMs: 1)))
        }
        let before = try dumpAll(lost)
        let finish = try encoded(FinishWorkoutBody(finishedAtMs: 1))
        // In place of the fourth.
        let others: [(name: String, operation: WorkoutOperation)] = [
            ("the third again", right[2]),
            ("another watch", forge(last, sender: UUID())),
            ("another epoch", forge(last, epoch: UUID())),
            ("another writer", forge(last, generation: 2)),
            ("another workout", elsewhere(last)),
            ("a used ID", forge(last, operationID: point.highestOperationID)),
            ("a later number", forge(last, sequence: last.sequence + 1)),
            ("no body", forge(last, body: Data("{}".utf8))),
            ("another kind", forge(last, kind: .voidSet)),
            ("values out of range", try confirm(logged.occurrenceID, lift(-1))),
            ("an unknown slot", try confirm(UUID(), lift(5))),
            ("a slot that has a set", try confirm(pair.slots[0], lift(5))),
            ("a finish", forge(last, kind: .finishWorkout, body: finish)),
        ]
        var wrong = others.map { item -> (name: String, list: [WorkoutOperation]) in
            (name: item.name, list: Array(right.prefix(3)) + [item.operation])
        }
        wrong.append((name: "the first is missing", list: Array(right.dropFirst())))
        wrong.append((name: "a gap", list: [right[0], right[1], last]))
        wrong.append((name: "another order", list: [right[0], right[1], last, right[2]]))
        for item in wrong {
            XCTAssertThrowsError(try lost.takeReturnedSets(item.list, at: point, nowMs: 1), item.name)
            XCTAssertEqual(try dumpAll(lost), before, item.name)
        }

        // The point is not where this watch is, or not the phone it follows.
        let points = [
            ReturnPoint(
                watchInstallationID: point.watchInstallationID, watchEpoch: point.watchEpoch, phoneInstallationID: UUID(),
                phoneEpoch: point.phoneEpoch, workoutID: point.workoutID, highestSequence: point.highestSequence,
                highestOperationID: point.highestOperationID),
            ReturnPoint(
                watchInstallationID: point.watchInstallationID, watchEpoch: point.watchEpoch,
                phoneInstallationID: point.phoneInstallationID, phoneEpoch: UUID(), workoutID: point.workoutID,
                highestSequence: point.highestSequence, highestOperationID: point.highestOperationID),
            point.moved(to: right[0]),
        ]
        for other in points {
            XCTAssertEqual(try lost.takeReturnedSets(right, at: other, nowMs: 1), 0)
            XCTAssertEqual(try dumpAll(lost), before)
        }
        XCTAssertThrowsError(try pair.phone.takeReturnedSets(right, at: point, nowMs: 1), "only the watch")
        XCTAssertEqual(try lost.takeReturnedSets(right, at: point, nowMs: 1), 4)
        try assertSame(lost, pair.watch, pair.workoutID, "the right ones")
    }

    /// The same body with one thing changed. Still valid, and the phone's rules would take it.
    private func edited(_ operation: WorkoutOperation, _ edit: (inout [String: Any]) -> Void) throws -> WorkoutOperation {
        var body = try XCTUnwrap(try JSONSerialization.jsonObject(with: operation.body) as? [String: Any])
        edit(&body)
        return forge(operation, body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
    }

    /// A phone may take operations in another order than they were made in. The watch made them one after the other.
    func testWhatThisWatchCouldNotHaveWrittenNextIsNotTaken() throws {
        let pair = try ReturnPair(dir)
        let first = pair.exercises[0].performedExerciseID
        let option = SwapOption(
            id: "other", name: "Other", equipmentKey: "stack-machine", loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)
        let requests: [WorkoutChangeRequest] = [
            .swap(exerciseID: first, option: option), .later(exerciseID: pair.exercises[1].performedExerciseID),
            .undo(number: 2),
        ]
        let lost = try pair.lose(dir, "lost") { watch in
            _ = try watch.addSet(token: UUID(), performedExerciseID: first, kind: .working, nowMs: 10_000)
            for request in requests {
                _ = try watch.changeWorkout(
                    token: UUID(), workoutID: pair.workoutID, request, shownExerciseID: first, nowMs: 11_000)
            }
        }
        let point = try XCTUnwrap(try lost.returnPoint())
        let right = try XCTUnwrap(try pair.phone.returnAnswer(to: ReturnQuestion(point))).operations
        XCTAssertEqual(right.map(\.kind), [.addSet, .changeWorkout, .changeWorkout, .changeWorkout])
        guard right.count == 4 else { return }
        let before = try dumpAll(lost)
        let slot = try edited(right[0]) { body -> Void in body["ordinal"] = 150 }
        let place = try edited(right[1]) { body -> Void in
            var swap = body["swap"] as? [String: Any] ?? [:]
            var exercise = swap["exercise"] as? [String: Any] ?? [:]
            exercise["position"] = 9
            swap["exercise"] = exercise
            body["swap"] = swap
        }
        let number = try edited(right[2]) { body -> Void in body["number"] = 7 }
        let undo = try edited(right[3]) { body -> Void in body["undoes"] = 1 }
        let wrong: [(name: String, count: Int, last: WorkoutOperation)] = [
            ("the last slot there can be", 0, slot), ("a later place for the exercise", 1, place),
            ("a later change", 2, number), ("the undo of an earlier change", 3, undo),
        ]
        for item in wrong {
            let fits = Array(right.prefix(item.count))
            let copy = try copyStore(lost, dir, item.name)
            XCTAssertEqual(try copy.takeReturnedSets(fits, at: point, nowMs: 1), item.count)
            let reason = try copy.dbQueue.read { db -> ReceiptReason in try AppDatabase.decide(db, item.last) }
            XCTAssertEqual(reason, .committed, "the phone's rules take it: \(item.name)")
            XCTAssertThrowsError(try lost.takeReturnedSets(fits + [item.last], at: point, nowMs: 1), item.name)
            XCTAssertEqual(try dumpAll(lost), before, item.name)
        }
        XCTAssertEqual(try lost.takeReturnedSets(right, at: point, nowMs: 1), 4)
        try assertSame(lost, pair.watch, pair.workoutID, "the right ones")
    }

    /// One set never reached the phone, the one after it did. What is before the gap comes back, and the next set
    /// takes the free number: the phone accepts it.
    func testAReturnEndsBeforeAGapAndTheNextSetIsAccepted() throws {
        let pair = try ReturnPair(dir)
        let lost = try copyStore(pair.watch, dir, "lost")
        let two = try copyStore(pair.watch, dir, "two sets")
        try pair.log(0..<4, on: pair.watch)
        let sets = try pair.watch.pendingOperations().map(\.operation)
        for index in [0, 1, 3] {
            XCTAssertEqual(try pair.phone.ingest(sets[index], nowMs: 50).reason, .committed)
        }
        XCTAssertEqual(ReturnLink(lost, pair.phone).activateWatch(), [2])
        let stored = try lost.outbox(.acknowledged).map(\.operation)
        XCTAssertEqual(Array(stored.dropFirst()), Array(sets.prefix(2)), "and nothing after the gap")
        let point = try XCTUnwrap(try two.returnPoint())
        XCTAssertEqual(try two.takeReturnedSets(Array(sets.prefix(2)), at: point, nowMs: 900_000), 2)
        try assertSame(lost, two, pair.workoutID, "two sets")

        let next = try lost.confirmSet(token: UUID(), occurrenceID: pair.slots[2], values: lift(11), nowMs: 90_000)
        XCTAssertEqual(next.sequence, sets[2].sequence)
        try syncOperations(lost, pair.phone)
        XCTAssertEqual(try lost.pendingOperations().count, 0)
        XCTAssertEqual(try lost.blockedOperations().count, 0)
        let onPhone = try pair.phone.workoutState(workoutID: pair.workoutID).exercises[0].slots
        XCTAssertEqual(onPhone.map { slot -> Int64? in slot.live?.reps }, [1, 2, 11, 4])
    }

    private func altered(
        _ answer: ReturnAnswer, question: UUID? = nil, phone: UUID? = nil, epoch: UUID? = nil,
        operations: [WorkoutOperation]? = nil, differ: Bool = false
    ) throws -> Data {
        try LinkWire.encode(.returnAnswer(ReturnAnswer(
            questionID: question ?? answer.questionID, phoneInstallationID: phone ?? answer.phoneInstallationID,
            phoneEpoch: epoch ?? answer.phoneEpoch, operations: operations ?? answer.operations, moreFollow: false,
            historiesDiffer: differ)))
    }

    /// What arrives is not the answer of the phone that was asked to the question that was asked.
    func testOnlyTheAnswerOfThePhoneThatWasAskedCounts() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.log(0..<4, on: watch) }
        let before = try dumpAll(lost)
        let support = try LinkWire.encode(.phoneSupport(try pair.phone.phoneSupport()))
        typealias Change = (ReturnAnswer) throws -> Data?
        let cases: [(name: String, refusals: Int, change: Change)] = [
            ("nothing", 0, { _ in nil }),
            ("no message", 0, { _ in Data("?".utf8) }),
            ("another message", 0, { _ in support }),
            ("another question", 0, { answer in try self.altered(answer, question: UUID()) }),
            ("another phone", 0, { answer in try self.altered(answer, phone: UUID()) }),
            ("another store", 0, { answer in try self.altered(answer, epoch: UUID()) }),
            ("other histories", 0, { answer in try self.altered(answer, differ: true) }),
            ("no operation", 0, { answer in try self.altered(answer, operations: []) }),
            ("a gap", 1, { answer in try self.altered(answer, operations: Array(answer.operations.dropFirst())) }),
        ]
        for item in cases {
            let link = ReturnLink(lost, pair.phone)
            link.toPhone.onAnswer = { _, answer, reply in
                do {
                    guard case .returnAnswer(let read) = try LinkWire.decode(try XCTUnwrap(answer)) else {
                        return XCTFail("no answer: \(item.name)")
                    }
                    reply(try item.change(read))
                } catch {
                    XCTFail("\(item.name): \(error)")
                }
            }
            XCTAssertEqual(link.activateWatch(), [], item.name)
            XCTAssertEqual(link.toPhone.questions.count, 1, item.name)
            XCTAssertEqual(link.watchEvents.refusals, item.refusals, item.name)
            XCTAssertEqual(try dumpAll(lost), before, item.name)
        }
    }

    /// An old answer, while the next question is open and after it.
    func testAnOldAnswerChangesNothing() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.log(0..<4, on: watch) }
        let before = try dumpAll(lost)
        let link = ReturnLink(lost, pair.phone)
        var held: [(answer: Data, reply: @Sendable (Data?) -> Void)] = []
        link.toPhone.onAnswer = { _, answer, reply in held.append((answer: answer ?? Data(), reply: reply)) }
        XCTAssertEqual(link.activateWatch(), [])
        XCTAssertEqual(link.activateWatch(), [])
        XCTAssertEqual(held.count, 2)
        guard held.count == 2 else { return }
        held[0].reply(held[0].answer)
        // Nor does the right answer count when it comes as a message of its own.
        for item in held { link.watch.receive(item.answer) }
        XCTAssertEqual(link.watchEvents.all, [])
        XCTAssertEqual(try dumpAll(lost), before)
        held[1].reply(held[1].answer)
        XCTAssertEqual(link.watchEvents.returned, [4])
        let after = try dumpAll(lost)
        for item in held { item.reply(item.answer) }
        XCTAssertEqual(link.watchEvents.all, [.setsReturned(4, tookMs: 0)])
        XCTAssertEqual(try dumpAll(lost), after)
    }

    /// A new connection asks while the last one is about to ask for its second part. Only the new one goes on.
    func testAnEarlierReturnDoesNotTakeThePlaceOfANewerOne() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.logExtra(40, on: watch) }
        let link = ReturnLink(lost, pair.phone)
        let toPhone = link.toPhone
        let watch = link.watch
        var held: [(answer: Data?, reply: @Sendable (Data?) -> Void)] = []
        toPhone.onAnswer = { [weak toPhone, weak watch] number, answer, reply in
            if number > 1 {
                held.append((answer: answer, reply: reply))
                return
            }
            toPhone?.onNextLook = { watch?.reconnected() }
            reply(answer)
        }
        XCTAssertEqual(link.activateWatch(), [])
        XCTAssertEqual(toPhone.questions.count, 2, "the first one, and the one of the new connection")
        XCTAssertEqual(held.count, 1)
        toPhone.onAnswer = { _, answer, reply in reply(answer) }
        withExtendedLifetime(link) {
            for item in held { item.reply(item.answer) }
        }
        XCTAssertEqual(link.watchEvents.returned, [80])
        try assertSame(lost, pair.watch, pair.workoutID, "the newer one")
    }

    /// One connection has read whom to ask and pauses. Meanwhile the phone introduces its restored store, and the watch
    /// asks that one. The first goes on and asks nothing, and the answer to the second counts.
    func testAnEarlierFirstQuestionDoesNotTakeThePlaceOfANewerOne() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        try syncOperations(watch, phone.store)
        let lost = try copyStore(watch, dir, "lost")
        let state = try watch.workoutState(workoutID: history.openID)
        let open = try XCTUnwrap(state.exercises[0].slots.first { slot -> Bool in slot.live == nil })
        _ = try watch.confirmSet(token: UUID(), occurrenceID: open.occurrenceID, values: lift(5), nowMs: 8_000)
        try syncOperations(watch, phone.store)
        try phone.restore(try phone.backup())
        XCTAssertNotEqual(try lost.returnPoint()?.phoneEpoch, phone.store.identity.databaseEpoch)

        let link = ReturnLink(lost, phone.store)
        var held: [(answer: Data?, reply: @Sendable (Data?) -> Void)] = []
        link.toPhone.onAnswer = { _, answer, reply in held.append((answer: answer, reply: reply)) }
        let toOther = link.phone
        let asks = link.watch.returnedSets
        asks.onPointRead = { [weak asks, weak toOther] in
            asks?.onPointRead = nil
            toOther?.activated()
        }
        link.watch.reconnected()
        XCTAssertFalse(held.isEmpty)
        for payload in link.toPhone.questions {
            guard case .returnQuestion(let question) = try LinkWire.decode(payload) else { return XCTFail("no question") }
            XCTAssertEqual(question.point.phoneEpoch, phone.store.identity.databaseEpoch)
        }
        withExtendedLifetime(link) {
            for item in held { item.reply(item.answer) }
        }
        XCTAssertEqual(link.watchEvents.returned, [1])
        let returned = try lost.workoutState(workoutID: history.openID).exercises
        XCTAssertEqual(returned, try watch.workoutState(workoutID: history.openID).exercises)
    }

    /// The phone was restored: until the watch follows the new store, that one answers nothing. Then it does.
    func testAReplacedStoreReturnsNothingAndTheOneInItsPlaceDoes() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        try syncOperations(watch, phone.store)
        let lost = try copyStore(watch, dir, "lost")
        var count = 0
        for slot in try watch.workoutState(workoutID: history.openID).exercises[0].slots where slot.live == nil {
            _ = try watch.confirmSet(token: UUID(), occurrenceID: slot.occurrenceID, values: lift(5), nowMs: 8_000)
            count += 1
        }
        XCTAssertGreaterThan(count, 0)
        try syncOperations(watch, phone.store)
        let old = try XCTUnwrap(try lost.returnPoint())
        try phone.restore(try phone.backup())
        XCTAssertNil(try phone.store.returnAnswer(to: ReturnQuestion(old)))
        let link = ReturnLink(lost, phone.store)
        XCTAssertEqual(link.activateWatch(), [])
        XCTAssertEqual(link.toPhone.questions.count, 1)
        link.phone.activated()
        XCTAssertEqual(try lost.returnPoint()?.phoneEpoch, phone.store.identity.databaseEpoch)
        XCTAssertEqual(link.watchEvents.returned, [count], "asked when it heard the restored store")
        XCTAssertEqual(try lost.summary(workoutID: history.openID), try watch.summary(workoutID: history.openID))
        XCTAssertEqual(try lost.blockedOperations().count, 0)
    }

    /// The watch's first workout: it has no finish to offer again, after which the phone would say once more what it
    /// takes. What it said before the watch followed it did not count, so the introduction alone makes the watch ask.
    func testTheIntroductionOfARestoredPhoneIsEnoughToAsk() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        try phone.store.saveExercise(PlanSample.press, nowMs: 10)
        try phone.store.saveWorkout(WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)]), nowMs: 11)
        try deliverPlan(phone.store, watch)
        try watch.recordPhoneSupport(try phone.store.phoneSupport(), nowMs: 12)
        let started = try startNext(watch, nowMs: 1_000)
        try syncOperations(watch, phone.store)
        let lost = try copyStore(watch, dir, "lost")
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(5), nowMs: 2_000)
        try syncOperations(watch, phone.store)
        try phone.restore(try phone.backup())

        let link = ReturnLink(lost, phone.store)
        link.phone.activated()
        XCTAssertEqual(try lost.returnPoint()?.phoneEpoch, phone.store.identity.databaseEpoch)
        XCTAssertEqual(link.watchEvents.returned, [1])
        let returned = try lost.workoutState(workoutID: started.workoutID).exercises
        XCTAssertEqual(returned, try watch.workoutState(workoutID: started.workoutID).exercises)
    }

    /// The watch follows a restored phone that held all it had, so its receipts are still those of the replaced store.
    func testAfterARestoreTheWatchAsksTheStoreItFollows() throws {
        let phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        let watch = try dir.open("watch", .watch)
        let history = try fillPhone(phone.store, watch)
        try syncOperations(watch, phone.store)
        try phone.restore(try phone.backup())
        let first = ReturnLink(watch, phone.store)
        first.phone.activated()
        XCTAssertEqual(first.watchEvents.returned, [])
        let lost = try copyStore(watch, dir, "lost")
        let state = try watch.workoutState(workoutID: history.openID)
        let open = try XCTUnwrap(state.exercises[0].slots.first { slot -> Bool in slot.live == nil })
        _ = try watch.confirmSet(token: UUID(), occurrenceID: open.occurrenceID, values: lift(5), nowMs: 8_000)
        try syncOperations(watch, phone.store)
        XCTAssertEqual(try lost.returnPoint()?.phoneEpoch, phone.store.identity.databaseEpoch)
        XCTAssertEqual(ReturnLink(lost, phone.store).activateWatch(), [1])
        try assertSame(lost, watch, history.openID, "after a restore")
    }

    // MARK: L7

    /// A failure at each kind of write of the last operation, and at the commit.
    func testAnInterruptionAtAnyStepLeavesTheWatchAsItWasAndTheNextTryCompletesIt() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.log(0..<4, on: watch) }
        let last = try XCTUnwrap(try pair.watch.outbox(.acknowledged).last).operation
        let revision = try pair.watch.rawCount("SELECT revision FROM workout")
        let steps = [
            "INSERT ON set_attempt WHEN NEW.reps = 4",
            "UPDATE ON workout WHEN NEW.revision = \(revision)",
            "INSERT ON operation_outbox WHEN NEW.sequence = \(last.sequence)",
            "UPDATE ON operation_outbox WHEN NEW.sequence = \(last.sequence)",
            "INSERT ON confirm_rest WHEN NEW.operation_id = '\(last.operationID.uuidString)'",
        ]
        let before = try dumpAll(lost)
        for (index, step) in steps.enumerated() {
            let store = try copyStore(lost, dir, "step \(index)")
            try store.rawWrite("CREATE TRIGGER interruption BEFORE \(step) BEGIN SELECT RAISE(ABORT, 'interrupted'); END")
            let link = ReturnLink(store, pair.phone)
            XCTAssertEqual(link.activateWatch(), [], step)
            XCTAssertEqual(link.watchEvents.refusals, 1, step)
            XCTAssertEqual(try dumpAll(store), before, step)
            try store.rawWrite("DROP TRIGGER interruption")
            XCTAssertEqual(link.activateWatch(), [4], step)
            try assertSame(store, pair.watch, pair.workoutID, step)
        }

        _ = try copyStore(lost, dir, "commit")
        let fault = FaultSwitch(on: true)
        let store = try dir.failing("commit", .watch, command: "takeReturnedSets", fault: fault)
        XCTAssertEqual(ReturnLink(store, pair.phone).activateWatch(), [])
        XCTAssertEqual(try dumpAll(store), before, "at the commit")
        XCTAssertEqual(try dumpAll(try dir.open("commit", .watch)), before, "opened again")
        fault.set(false)
        XCTAssertEqual(ReturnLink(store, pair.phone).activateWatch(), [4])
        try assertSame(try dir.open("commit", .watch), pair.watch, pair.workoutID, "opened again after the commit")
    }

    /// The app ends, or the phone goes out of reach, after the first part.
    func testAnInterruptionBetweenTwoPartsLeavesNothingBehind() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.logExtra(40, on: watch) }
        let before = try dumpAll(lost)
        for staysInReach in [true, false] {
            let link = ReturnLink(lost, pair.phone)
            let toPhone = link.toPhone
            toPhone.onAnswer = { [weak toPhone] number, answer, reply in
                if !staysInReach { toPhone?.isReachable = false }
                if number == 1 { reply(answer) }
            }
            XCTAssertEqual(link.activateWatch(), [])
            XCTAssertEqual(toPhone.questions.count, staysInReach ? 2 : 1)
            XCTAssertEqual(toPhone.queuedPayloads, [], "a question is never queued")
            XCTAssertEqual(try dumpAll(lost), before)
        }
        XCTAssertEqual(ReturnLink(lost, pair.phone).activateWatch(), [80], "asked again from the start")
        try assertSame(lost, pair.watch, pair.workoutID, "asked again")
    }

    // MARK: L8

    private final class FlushCount: StoreFlusher, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func flush() -> Bool {
            lock.lock()
            count += 1
            lock.unlock()
            return true
        }

        /// Since the last call.
        func take() -> Int {
            lock.lock()
            defer { lock.unlock() }
            let taken = count
            count = 0
            return taken
        }
    }

    /// With a question open, a set is one commit with one flush, is offered at once, and asks nothing itself.
    func testLoggingDoesNotWaitForTheQuestion() throws {
        let pair = try ReturnPair(dir)
        _ = try copyStore(pair.watch, dir, "counted")
        let flushes = FlushCount()
        let watch = try AppDatabase(
            path: dir.path("counted"), role: .watch, nowMs: 1, flusher: flushes, beforeCommit: nil)
        let link = ReturnLink(watch, pair.phone)
        var answers: [@Sendable () -> Void] = []
        link.toPhone.onAnswer = { _, answer, reply in answers.append({ reply(answer) }) }
        link.watch.activated()
        XCTAssertEqual(answers.count, 1, "the question is open")
        _ = flushes.take()
        _ = try watch.confirmSet(token: UUID(), occurrenceID: pair.slots[0], values: lift(8), nowMs: 10_000)
        XCTAssertEqual(flushes.take(), 1)
        link.watch.flush()
        XCTAssertEqual(flushes.take(), 1, "its receipt")
        XCTAssertEqual(try watch.pendingOperations().count, 0)
        XCTAssertEqual(link.toPhone.questions.count, 1, "a set asks nothing")
        for answer in answers { answer() }
        XCTAssertEqual(flushes.take(), 0, "nothing came back")
        link.toPhone.onAnswer = { _, _, reply in reply(nil) }
        link.watch.reconnected()
        XCTAssertEqual(link.toPhone.questions.count, 2)
        XCTAssertEqual(flushes.take(), 0, "nor is anything written for a phone that does not know the question")
        XCTAssertEqual(link.watchEvents.refusals, 0)
    }

    /// The return is one transaction, with the flush that every commit has. One that comes too late has none.
    func testAReturnIsFlushedOnce() throws {
        let pair = try ReturnPair(dir)
        _ = try pair.lose(dir, "counted") { watch in try pair.log(0..<5, on: watch) }
        let flushes = FlushCount()
        let lost = try AppDatabase(
            path: dir.path("counted"), role: .watch, nowMs: 1, flusher: flushes, beforeCommit: nil)
        let point = try XCTUnwrap(try lost.returnPoint())
        let operations = try XCTUnwrap(try pair.phone.returnAnswer(to: ReturnQuestion(point))).operations
        _ = flushes.take()
        XCTAssertEqual(try lost.takeReturnedSets(operations, at: point, nowMs: 1), 5)
        XCTAssertEqual(flushes.take(), 1)
        XCTAssertEqual(try lost.takeReturnedSets(operations, at: point, nowMs: 1), 0)
        XCTAssertEqual(flushes.take(), 0, "nothing logged meanwhile waits for a flush of it")
    }

    /// Out of reach or not delivered: no copy waits in the queue, no error is shown, and nothing is retried.
    func testAQuestionGoesOutLiveOrNotAtAll() throws {
        let pair = try ReturnPair(dir)
        let lost = try pair.lose(dir, "lost") { watch in try pair.log(0..<3, on: watch) }
        let link = ReturnLink(lost, pair.phone)
        link.toPhone.isReachable = false
        link.watch.activated()
        XCTAssertEqual(link.toPhone.questions.count, 0)
        link.toPhone.isReachable = true
        link.toPhone.failSends = true
        link.watch.reconnected()
        XCTAssertEqual(link.toPhone.questions.count, 1)
        XCTAssertEqual(link.toPhone.queuedPayloads, [])
        XCTAssertEqual(link.watchEvents.all, [])
        XCTAssertFalse(link.watch.hasPendingWork())
        link.toPhone.failSends = false
        link.watch.reconnected()
        XCTAssertEqual(link.watchEvents.returned, [3])
    }
}
