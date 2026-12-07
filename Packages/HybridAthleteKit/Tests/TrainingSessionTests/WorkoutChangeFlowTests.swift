import Foundation
import GRDB
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-03 host tests for swap, skip, do later, do now, undo and the time limit as the watch's screens
/// drive them, and for what the phone shows. Synthetic data; Linux and macOS; no device.
final class WorkoutChangeFlowTests: XCTestCase {
    private let bench = "Dumbbell bench press"
    private let machine = SwapOption(
        id: "machine-press", name: "Machine press", equipmentKey: "stack-machine", loadConvention: .machineStack,
        loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 75, isChecked: true)
    private let fly = SwapOption(
        id: "fly", name: "Fly", equipmentKey: "two-dumbbells", loadConvention: .perDumbbell,
        loadStepGrams: 1_000, repTargetLow: 12, repTargetHigh: 15, restSeconds: 60, isChecked: false)

    /// The three-exercise workout, running, with two alternatives for its first exercise.
    private func begin(_ store: AppDatabase) throws -> WatchSession {
        let listed = [SnapshotAlternatives(exerciseID: "db-bench-press", options: [machine, fly])]
        _ = try store.dbQueue.write { db -> Bool in try AppDatabase.storeAlternatives(db, listed) }
        let session = WatchSession(store: store, plan: .gymA, nowMs: 0)
        try startWorkout(session, store, nowMs: 0)
        return session
    }

    private func id(_ session: WatchSession, _ index: Int) -> UUID { session.screen.exercises[index].performedExerciseID }

    /// The warm-up and the first working set of the first exercise.
    private func logTwo(_ session: WatchSession, _ store: AppDatabase) throws {
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 1_000)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 2_000)
        XCTAssertEqual(session.screen.loggedSets.count, 2)
    }

    func testASwapFromTheMenuShowsTheAlternativeAndUndoBringsTheExerciseBack() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        try logTwo(session, store)
        let logged = session.screen.loggedSets
        let benchID = id(session, 0)

        XCTAssertTrue(session.openSwap(benchID))
        let menu = try XCTUnwrap(session.screen.swapMenu)
        XCTAssertEqual(menu.caption, "INSTEAD OF DUMBBELL BENCH PRESS")
        XCTAssertEqual(menu.rows.map(\.name), ["Machine press", "Fly"])
        XCTAssertEqual(menu.rows.map(\.detail), ["Same goal · no history here", "Same goal · not checked here"])
        XCTAssertEqual(menu.rows[1].spoken, "Fly, same goal, not checked here")

        let command = try XCTUnwrap(session.beginSwap("machine-press", menu.key))
        XCTAssertEqual(session.screen.savingSwapID, "machine-press")
        XCTAssertEqual(session.screen.exerciseID, benchID, "nothing is shown as changed before the commit")
        XCTAssertNil(session.beginSkip(menu.key), "one change at a time")
        let feedback = session.complete(command, command.run(on: store, nowMs: 3_000), nowMs: 3_000)
        XCTAssertEqual(feedback.event(after: command), .success)
        XCTAssertNil(session.screen.swapMenu)
        XCTAssertNil(session.screen.savingSwapID)
        XCTAssertNil(session.beginSwap("machine-press", menu.key), "a late second tap does nothing")

        let current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.exerciseName, "Machine press")
        XCTAssertEqual(current.setLine, "Set 1 of 2 · for \(bench)")
        XCTAssertNotEqual(session.screen.logButton?.isEnabled, true, "no history: no weight, and none converted")
        XCTAssertEqual(session.screen.loggedSets, logged)
        let rows = session.screen.exerciseRows
        XCTAssertEqual(rows.map(\.mark), [.swapped, .current, .open, .open])
        XCTAssertEqual(rows[0].detail, "1 of 3 · then swapped")
        XCTAssertEqual(rows[1].detail, "for \(bench) · 0 of 2")
        XCTAssertFalse(session.screen.canDoNow(benchID), "it was swapped out")

        let undo = try XCTUnwrap(session.screen.changeUndo)
        XCTAssertEqual(undo.label, "Undo swap")
        let back = try XCTUnwrap(session.beginUndoChange(undo.key))
        XCTAssertEqual(session.complete(back, back.run(on: store, nowMs: 4_000), nowMs: 4_000).event(after: back), .directionDown)
        XCTAssertEqual(session.screen.exerciseID, benchID)
        XCTAssertEqual(session.screen.exercises.count, 3)
        XCTAssertEqual(session.screen.loggedSets, logged)
        XCTAssertNil(session.screen.changeUndo)
        XCTAssertNil(session.beginUndoChange(undo.key))
    }

    func testAChangeThatIsNotSavedSaysSoAndItsRetryAppliesOnce() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "changeWorkout", fault: fault)
        let session = try begin(store)
        let benchID = id(session, 0)
        XCTAssertTrue(session.openSwap(benchID))
        let key = try XCTUnwrap(session.screen.swapMenu).key
        fault.set(true)
        let first = try XCTUnwrap(session.beginSwap("fly", key))
        let failed = session.complete(first, first.run(on: store, nowMs: 3_000), nowMs: 3_000)
        XCTAssertEqual(failed.event(after: first), .failure)
        XCTAssertTrue(session.screen.changeFailed)
        XCTAssertEqual(session.screen.exerciseID, benchID)
        XCTAssertEqual(session.screen.exercises.count, 3)
        fault.set(false)
        let second = try XCTUnwrap(session.beginSwap("fly", key), "the row works again")
        XCTAssertEqual(second, first, "the same command, so a commit that was not reported counts once")
        _ = session.complete(second, second.run(on: store, nowMs: 3_100), nowMs: 3_100)
        XCTAssertFalse(session.screen.changeFailed)
        XCTAssertEqual(session.screen.exercises.count, 4)
        XCTAssertEqual(try store.undoableChange(workoutID: try XCTUnwrap(session.screen.workoutID))?.number, 1)
    }

    func testSkipDoLaterAndDoNowMoveToTheRightExerciseAndARestartStaysThere() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        let ids = (0..<3).map { index -> UUID in id(session, index) }
        func relaunched() throws -> UUID? {
            let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
            return WatchSession(store: reopened, plan: .gymA, nowMs: 5_000).screen.exerciseID
        }

        XCTAssertTrue(session.openSwap(ids[0]))
        try runCommand(session, session.beginLater(session.screen.swapMenu?.key), on: store, nowMs: 1_000)
        XCTAssertEqual(session.screen.exerciseID, ids[1])
        XCTAssertEqual(session.screen.exerciseRows.map(\.performedExerciseID), [ids[1], ids[2], ids[0]])
        XCTAssertEqual(session.screen.exerciseRows[2].detail, "Moved to the end · 0 of 3")
        XCTAssertEqual(session.screen.changeUndo?.label, "Undo move")

        XCTAssertTrue(session.openSwap(ids[1]))
        try runCommand(session, session.beginSkip(session.screen.swapMenu?.key), on: store, nowMs: 2_000)
        XCTAssertEqual(session.screen.exerciseID, ids[2])
        XCTAssertEqual(session.screen.exerciseRows[0].mark, .skipped)
        XCTAssertEqual(session.screen.exerciseRows[0].detail, "Skipped today")
        XCTAssertEqual(session.screen.finishCheck.notDoneCount, 9, "a skipped exercise is recorded as not done")

        XCTAssertNil(session.beginDoNow(ids[0], from: ids[1]), "drawn while another exercise was on screen")
        try runCommand(session, session.beginDoNow(ids[0], from: ids[2]), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.exerciseID, ids[0])
        XCTAssertEqual(try relaunched(), ids[0], "not the first exercise of the list")
        try runCommand(session, session.beginFinish(session.screen.finishKey), on: store, nowMs: 4_000)
        XCTAssertEqual(session.screen.phase, .summary)
    }

    // MARK: Short on time

    func testTheTimeLimitProposesTheLastExercisesFirstAndChangesNothingUntilAccepted() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        // 4 sets with 120 s rest, then twice 3 sets with 90 s and a walk: 27 min 10 s with the spare.
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.neededSeconds, 1_630)
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.neededText, "About 28 min to go")
        XCTAssertNil(session.screen.timePlan(nowMs: 0)?.fits, "no limit")
        XCTAssertTrue(session.setTimeLimit(30, nowMs: 0))
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.fits, true)
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.leaveOut, [])

        // Five minutes in, 25 are left: one set of the last exercise.
        let slight = try XCTUnwrap(session.screen.timePlan(nowMs: 300_000))
        XCTAssertEqual(slight.fits, false)
        XCTAssertEqual(slight.leaveOutNames, ["Dumbbell shoulder press 1"])
        XCTAssertEqual(slight.acceptLabel, "Leave out 1 set")

        // A quarter of an hour in: the two last exercises go, the first keeps all its sets.
        let plan = try XCTUnwrap(session.screen.timePlan(nowMs: 900_000))
        XCTAssertEqual(plan.leaveOutNames, ["Dumbbell row 3", "Dumbbell shoulder press 3"])
        XCTAssertEqual(session.screen.openSlots.count, 10, "only a proposal")
        XCTAssertEqual(try store.rawChangeCount(), 0)

        try runCommand(session, session.beginLeaveOut(plan), on: store, nowMs: 900_000)
        XCTAssertEqual(try store.rawChangeCount(), 1, "one tap, one change")
        XCTAssertEqual(session.screen.openSlots.count, 4)
        XCTAssertEqual(session.screen.timePlan(nowMs: 900_000)?.fits, true)
        XCTAssertEqual(session.screen.exercises.map(\.restSeconds), [120, 90, 90], "never the rest")
        XCTAssertEqual(session.screen.exerciseRows[2].detail, "0 of 3 · 3 left out")
        XCTAssertEqual(session.screen.exerciseRows[2].mark, .skipped)
        XCTAssertNil(session.beginLeaveOut(plan), "drawn before it was accepted")
        XCTAssertEqual(session.screen.changeUndo?.label, "Undo left out")

        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        XCTAssertEqual(WatchSession(store: reopened, plan: .gymA, nowMs: 901_000).screen.timeLimitMinutes, 30)
        XCTAssertTrue(session.setTimeLimit(nil, nowMs: 902_000))
        XCTAssertNil(session.screen.timeLimitMinutes)
    }

    func testALoggedSetIsNeverLeftOutAndOneSetAlwaysStays() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        try logTwo(session, store)
        XCTAssertTrue(session.setTimeLimit(30, nowMs: 3_000))
        let plan = try XCTUnwrap(session.screen.timePlan(nowMs: 3_600_000))
        let logged = Set(session.screen.loggedSets.map(\.occurrenceID))
        XCTAssertTrue(logged.isDisjoint(with: plan.leaveOut))
        XCTAssertEqual(plan.leaveOutSetCount, 7, "of the eight that are left")
        try runCommand(session, session.beginLeaveOut(plan), on: store, nowMs: 3_600_000)
        XCTAssertEqual(session.screen.loggedSets.count, 2)
        XCTAssertEqual(session.screen.openSlots.count, 1)
        XCTAssertEqual(session.screen.exerciseID, id(session, 0))
    }

    // MARK: Scope 5. The phone

    func testThePhoneShowsWhatWasSwappedSkippedMovedAndLeftOut() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        try store.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 1)
        let session = try begin(store)
        try logTwo(session, store)
        let ids = (0..<3).map { index -> UUID in id(session, index) }
        XCTAssertTrue(session.openSwap(ids[0]))
        try runCommand(session, session.beginSwap("machine-press", session.screen.swapMenu?.key), on: store, nowMs: 3_000)
        XCTAssertTrue(session.openSwap(ids[1]))
        try runCommand(session, session.beginLater(session.screen.swapMenu?.key), on: store, nowMs: 4_000)
        XCTAssertTrue(session.openSwap(ids[2]))
        try runCommand(session, session.beginSkip(session.screen.swapMenu?.key), on: store, nowMs: 5_000)
        try sync(store, phone)

        let workout = try XCTUnwrap(try phone.phoneStoreRead().workouts.first)
        let blocks = PhoneWorkoutDetail.make(workout, clock: PhoneClock(timeZone: TimeZone(identifier: "UTC")!)).exercises
        XCTAssertEqual(blocks.map(\.performedExerciseID), session.screen.exercises.map(\.performedExerciseID))
        XCTAssertEqual(blocks[0].facts.map(\.text), ["Swapped for Machine press"])
        XCTAssertTrue(blocks[1].header.hasPrefix("Machine press"))
        XCTAssertTrue(blocks[1].header.hasSuffix("for \(bench)"))
        XCTAssertEqual(blocks[2].facts.map(\.text), ["Skipped today"])
        XCTAssertTrue(blocks[3].header.hasSuffix("moved to the end"))
    }
}

private extension AppDatabase {
    func rawChangeCount() throws -> Int {
        try dbQueue.read { db -> Int in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workout_change") ?? -1 }
    }
}
