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
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 4_000)
        XCTAssertEqual(session.screen.phase, .summary)
    }

    // MARK: Fix round 1

    /// The warm-up and the three sets of the first exercise: the second one is on screen then.
    private func logFirstExercise(_ session: WatchSession, _ store: AppDatabase) throws {
        for step in 1...4 {
            try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: Int64(step) * 1_000)
        }
        XCTAssertEqual(session.screen.exerciseID, id(session, 1))
    }

    func testARemovedSetDoesNotMoveTheScreenAlsoNotAfterARestart() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        try logFirstExercise(session, store)
        let onScreen = id(session, 1)
        session.openEditor(attemptID: try loggedSet(session, 3).attemptID)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: store, nowMs: 5_000)
        XCTAssertEqual(session.screen.loggedSets.count, 3)
        XCTAssertEqual(session.screen.exerciseID, onScreen)
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        XCTAssertEqual(WatchSession(store: reopened, plan: .gymA, nowMs: 6_000).screen.exerciseID, onScreen)
    }

    func testAChangeToAnotherExerciseLeavesTheScreenTheRestAndItsQuestionAndSoDoesItsUndo() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 60, askEffort: true), nowMs: 1)
        let session = try begin(store)
        try logFirstExercise(session, store)
        let onScreen = id(session, 1)
        let extend = try XCTUnwrap(session.screen.extendRestKey)
        let skip = try XCTUnwrap(session.screen.skipKey)
        let effort = try XCTUnwrap(session.screen.effortQuestion)
        func unchanged(_ step: String) {
            XCTAssertEqual(session.screen.exerciseID, onScreen, step)
            XCTAssertTrue(session.screen.showsRest, step)
            XCTAssertEqual(session.screen.extendRestKey, extend, step)
            XCTAssertEqual(session.screen.skipKey, skip, step)
            XCTAssertEqual(session.screen.effortQuestion, effort, step)
        }
        XCTAssertTrue(session.openSwap(id(session, 2)))
        try runCommand(session, session.beginSkip(session.screen.swapMenu?.key), on: store, nowMs: 5_000)
        XCTAssertEqual(session.screen.exerciseRows[2].mark, .skipped)
        unchanged("skip")
        try runCommand(session, session.beginUndoChange(session.screen.changeUndo?.key), on: store, nowMs: 6_000)
        XCTAssertEqual(session.screen.exerciseRows[2].mark, .open)
        unchanged("undo")
    }

    func testAnExtraSetChosenForTheExerciseOnScreenStaysWhenAnotherIsSkipped() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 1_000))
        let pending = try XCTUnwrap(session.screen.pendingAdd)
        XCTAssertTrue(session.openSwap(id(session, 2)))
        try runCommand(session, session.beginSkip(session.screen.swapMenu?.key), on: store, nowMs: 2_000)
        XCTAssertEqual(session.screen.pendingAdd, pending)
        XCTAssertEqual(session.screen.current?.isPendingAdd, true)
    }

    func testWithOnlyARemovedExtraSetLeftTheMenuOffersNoAlternative() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        try logFirstExercise(session, store)
        let extra = try store.addSet(token: UUID(), performedExerciseID: id(session, 0), kind: .working, nowMs: 5_000)
        let set = try store.confirmSet(
            token: UUID(), occurrenceID: extra.occurrenceID, values: SetValues(weightGrams: 20_000, reps: 5), nowMs: 5_001)
        _ = try store.voidSet(token: UUID(), attemptID: set.attemptID, expectedRevision: 1, nowMs: 5_002)
        session.reload(nowMs: 5_003)
        XCTAssertTrue(session.openSwap(id(session, 0)))
        XCTAssertEqual(session.screen.swapMenu?.rows, [])
        XCTAssertEqual(session.screen.swapMenu?.emptyText, "No planned sets left to swap.")
    }

    func testAnEmptyEntrySaysThatAllIsLoggedOnlyWhenItIs() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        for index in 0..<3 {
            XCTAssertTrue(session.openSwap(id(session, index)))
            try runCommand(session, session.beginSkip(session.screen.swapMenu?.key), on: store, nowMs: 1_000)
        }
        XCTAssertNil(session.screen.current)
        XCTAssertEqual(session.screen.nothingOpen.text, "Nothing left to do")
        XCTAssertFalse(session.screen.nothingOpen.isAllLogged)

        let other = try folder.open("other", .watch)
        let single = WatchSession(store: other, nowMs: 0)
        try startWorkout(single, other, nowMs: 0)
        while single.screen.current != nil, single.screen.loggedSets.count < 10 {
            try runCommand(single, single.beginLog(single.screen.current?.key), on: other, nowMs: 1_000)
        }
        XCTAssertEqual(single.screen.nothingOpen.text, "All planned sets logged")
        XCTAssertTrue(single.screen.nothingOpen.isAllLogged)
    }

    // MARK: Short on time

    func testTheTimeLimitProposesTheLastExercisesFirstAndChangesNothingUntilAccepted() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        // A warm-up, 3 sets with 120 s rest, then twice 3 sets with 90 s and a change: 25 min with the slack.
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.neededSeconds, 1_500)
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.neededText, "About 25 min to go")
        XCTAssertNil(session.screen.timePlan(nowMs: 0)?.fits, "no limit")
        XCTAssertTrue(session.setTimeLimit(30, nowMs: 0))
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.fits, true)
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.leaveOut, [])

        // Just over five minutes in, not quite 25 are left: one set of the last exercise.
        XCTAssertEqual(session.screen.timePlan(nowMs: 300_000)?.fits, true)
        let slight = try XCTUnwrap(session.screen.timePlan(nowMs: 301_000))
        XCTAssertEqual(slight.fits, false)
        XCTAssertEqual(slight.leaveOutNames, ["Dumbbell shoulder press 1"])
        XCTAssertEqual(slight.acceptLabel, "Leave out 1 set")

        // A quarter of an hour in: the last exercise goes, the one before keeps a set, the first all.
        let plan = try XCTUnwrap(session.screen.timePlan(nowMs: 900_000))
        XCTAssertEqual(plan.leaveOutNames, ["Dumbbell row 2", "Dumbbell shoulder press 3"])
        XCTAssertEqual(session.screen.openSlots.count, 10, "only a proposal")
        XCTAssertEqual(try store.rawChangeCount(), 0)

        try runCommand(session, session.beginLeaveOut(plan), on: store, nowMs: 900_000)
        XCTAssertEqual(try store.rawChangeCount(), 1, "one tap, one change")
        XCTAssertEqual(session.screen.openSlots.count, 5)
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

    func testTheRunningRestCountsOnceInTheEstimate() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = try begin(store)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 0)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 60_000, "the warm-up's own rest")
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.neededSeconds, 1_485, "75 s for the warm-up less, its rest of 60 s more")
        XCTAssertEqual(session.screen.timePlan(nowMs: 20_000)?.neededSeconds, 1_465)
        XCTAssertEqual(session.screen.timePlan(nowMs: 90_000)?.neededSeconds, 1_425, "over")
        session.skipRest(session.screen.skipKey)
        XCTAssertEqual(session.screen.timePlan(nowMs: 0)?.neededSeconds, 1_425, "skipped")
    }

    /// Build 13, 6: what fits the block's limit is not cut at once under the same limit on the watch. The
    /// two differ by the block's warm-up allowance, whatever rest the watch has after a warm-up.
    func testAnUntouchedWorkoutTakesTheBlocksTimeLessItsWarmUpAllowance() throws {
        let folder = try StoreFolder()
        let warmedUp = [Int64(105), 120, 105].enumerated().map { index, rest -> WorkoutLine in
            WorkoutLine(
                exerciseID: "lift-\(index)", warmupSets: 4, workingSets: 3, repTargetLow: 8, repTargetHigh: 12, restSeconds: rest)
        }
        XCTAssertEqual(GymEstimate.seconds(warmedUp), 2_700, "just fits 45 minutes")
        let cases: [(lines: [WorkoutLine], allowance: Int64)] = [
            (lines: warmedUp, allowance: 300), (lines: BlockTemplate.gymA.short, allowance: 600),
        ]
        for (index, item) in cases.enumerated() {
            let store = try folder.open("watch-\(index)", .watch)
            try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 300, askEffort: false), nowMs: 1)
            let plan = SyntheticPlan(
                programmeVersion: 9, sessionName: "Day",
                exercises: item.lines.map { line -> SyntheticExercise in
                    SyntheticExercise(
                        exerciseKey: line.exerciseID, warmupSets: line.warmupSets, workingSets: line.workingSets,
                        repTargetLow: line.repTargetLow, repTargetHigh: line.repTargetHigh, restSeconds: line.restSeconds)
                })
            let session = WatchSession(store: store, plan: plan, nowMs: 0)
            try startWorkout(session, store, nowMs: 0)
            XCTAssertTrue(session.setTimeLimit(45, nowMs: 0))
            let estimate = try XCTUnwrap(session.screen.timePlan(nowMs: 0))
            XCTAssertEqual(estimate.neededSeconds, GymEstimate.seconds(item.lines) - item.allowance)
            XCTAssertEqual(estimate.fits, true)
            XCTAssertEqual(estimate.leaveOut, [])
        }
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
