import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// Host tests for the watch's logging screen state (F2 brief A, guarantees A1 to A4). They drive
/// `WatchSession` against a real store on Linux and macOS; no SwiftUI, no watch.
final class WatchSessionTests: XCTestCase {
    private func token(_ command: WatchCommand) -> UUID {
        switch command.action {
        case .start(_, let token, _), .log(let token, _, _), .correct(let token, _, _, _), .remove(let token, _, _),
             .finish(let token, _), .addSet(let token, _, _), .extendRest(let token, _, _, _),
             .addAndLog(_, let token, _, _, _), .effort(let token, _, _, _), .startPlanned(let token, _),
             .change(let token, _, _, _):
            return token
        case .startRequested(let request):
            return request.requestID
        }
    }

    private func isNotSaved(_ status: SaveStatus?) -> Bool {
        if case .notSaved = status { return true }
        return false
    }

    // MARK: A1. "Saved" only after the commit

    func testSavedOnlyAfterCommitAndAFailureBeforeCommitKeepsTheValuesAndTheToken() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "confirmSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        var offered = 0
        session.onCommitted = { offered += 1 }
        try startWorkout(session, store)
        XCTAssertEqual(offered, 1, "the start is offered to the phone after it committed")
        session.focus(.reps)
        session.setCrownValue(10)

        fault.set(true)
        let first = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(session.screen.status, .saving)
        XCTAssertTrue(session.screen.isBusy)
        let failed = session.complete(first, first.run(on: store, nowMs: 1_000), nowMs: 1_000)
        XCTAssertEqual(failed.haptic, .failure)
        XCTAssertTrue(isNotSaved(session.screen.status), "got \(session.screen.status)")
        XCTAssertFalse(session.screen.isBusy)
        XCTAssertFalse(session.screen.canUndo)
        XCTAssertEqual(offered, 1, "nothing is offered after a failed save")
        XCTAssertEqual(session.screen.current?.setNumber, 1)
        XCTAssertEqual(session.screen.current?.entry.reps, 10, "the entered values stay")
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 28_000)
        XCTAssertEqual(session.screen.loggedSets, [])
        XCTAssertNil(session.screen.rest)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        XCTAssertEqual(try store.summary(workoutID: workoutID).exercises[0].sets, [])

        fault.set(false)
        let retry = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(retry, first, "the retry is the same command with the same token")
        let saved = session.complete(retry, retry.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertEqual(saved.haptic, .success)
        XCTAssertEqual(session.screen.status, .saved)
        XCTAssertTrue(session.screen.canUndo)
        XCTAssertEqual(offered, 2)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [10])
        XCTAssertEqual(session.screen.current?.setNumber, 2)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 122_000)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind), [.startWorkout, .confirmSet])
    }

    func testAFailedCommitShowsNotSavedAndTheRetrySavesOnce() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingAtCommit("watch", .watch, command: "confirmSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)

        fault.set(true)
        let first = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(session.complete(first, first.run(on: store, nowMs: 1_000), nowMs: 1_000).haptic, .failure)
        XCTAssertTrue(isNotSaved(session.screen.status))
        XCTAssertEqual(session.screen.loggedSets, [])
        XCTAssertNil(session.screen.rest)
        XCTAssertEqual(try store.pendingOperations().count, 1, "a failed COMMIT keeps nothing")

        fault.set(false)
        let retry = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(token(retry), token(first))
        XCTAssertEqual(session.complete(retry, retry.run(on: store, nowMs: 2_000), nowMs: 2_000).haptic, .success)
        XCTAssertEqual(session.screen.status, .saved)
        XCTAssertEqual(session.screen.loggedSets.count, 1)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.sequence), [1, 2], "no gap, no second set")
    }

    func testAFailedUndoKeepsItsTokenAndTheRetryVoidsOnce() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "voidSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)

        fault.set(true)
        let undo = try XCTUnwrap(session.beginUndo(armedUndoKey(session), nowMs: 0))
        XCTAssertEqual(session.complete(undo, undo.run(on: store, nowMs: 2_000), nowMs: 2_000).haptic, .failure)
        XCTAssertEqual(session.screen.loggedSets.count, 1, "the set is still logged")
        XCTAssertTrue(isNotSaved(session.screen.status))

        XCTAssertTrue(session.screen.canUndo, "Undo stays offered after a failed undo")

        fault.set(false)
        let retry = try XCTUnwrap(session.beginUndo(armedUndoKey(session), nowMs: 0))
        XCTAssertEqual(retry, undo, "the retry reuses the undo's token")
        let outcome = retry.run(on: store, nowMs: 3_000)
        guard case .recorded(let record) = outcome else { return XCTFail("the retry did not commit: \(outcome)") }
        XCTAssertEqual(record.status, .voided)
        XCTAssertEqual(undo.run(on: store, nowMs: 4_000), outcome, "the same token voids once")
        XCTAssertEqual(session.complete(retry, outcome, nowMs: 3_000).haptic, .success)
        XCTAssertEqual(session.screen.loggedSets, [])
        XCTAssertFalse(session.screen.canUndo)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind), [.startWorkout, .confirmSet, .voidSet])
    }

    // MARK: A2. One token per pending entry; one set however often it is tapped

    func testDoubleTapAndRepeatedRunsMakeOneSetAndANewTokenComesOnlyAfterTheCommit() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)

        let tap = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertNil(session.beginLog(session.screen.current?.key), "a second tap while saving is ignored")
        XCTAssertNil(session.beginFinish(openedFinishKey(session)))
        XCTAssertNil(session.beginUndo(armedUndoKey(session), nowMs: 0))
        session.setCrownValue(12)
        XCTAssertEqual(session.screen.current?.entry.reps, 8, "values are frozen while saving")

        let outcome = tap.run(on: store, nowMs: 1_000)
        XCTAssertEqual(tap.run(on: store, nowMs: 1_500), outcome, "running the same command again returns the first result")
        XCTAssertEqual(session.complete(tap, outcome, nowMs: 1_000).haptic, .success)
        XCTAssertNil(session.complete(tap, outcome, nowMs: 1_000).haptic, "a second completion is ignored")
        XCTAssertEqual(session.screen.loggedSets.count, 1)
        XCTAssertEqual(try store.pendingOperations().count, 2)

        let next = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertNotEqual(token(next), token(tap), "the committed save moved the screen on, so the token is new")
        XCTAssertEqual(session.complete(next, next.run(on: store, nowMs: 3_000), nowMs: 3_000).haptic, .success)
        XCTAssertEqual(session.screen.loggedSets.map(\.setNumber), [1, 2])
        XCTAssertEqual(try store.pendingOperations().count, 3)
    }

    func testUndoVoidsTheSetJustLoggedAndTheOpenSlotIsLoggedAgainAsANewAttempt() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        let firstAttempt = try loggedSet(session, 0).attemptID
        XCTAssertTrue(session.screen.canUndo)

        try runCommand(session, session.beginUndo(armedUndoKey(session), nowMs: 0), on: store, nowMs: 2_000)
        XCTAssertEqual(session.screen.loggedSets, [])
        XCTAssertFalse(session.screen.canUndo)
        XCTAssertEqual(session.screen.current?.setNumber, 1, "the slot is open again")
        XCTAssertEqual(session.screen.current?.entry.source, .planSuggestion)
        XCTAssertNil(session.screen.rest, "the void cleared its own rest")

        try logSet(session, store, reps: 9, nowMs: 3_000)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [9])
        XCTAssertNotEqual(try loggedSet(session, 0).attemptID, firstAttempt, "a new attempt, not the voided one")
        XCTAssertEqual(
            try store.pendingOperations().map(\.operation.kind), [.startWorkout, .confirmSet, .voidSet, .confirmSet])
    }

    func testEditorCorrectsWithTheSetsRevisionRemovesItAndAFailedSaveKeepsItsToken() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "correctSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        for (index, reps) in [Int64(10), 9, 8].enumerated() {
            try logSet(session, store, reps: reps, nowMs: 1_000 + Int64(index) * 200_000)
        }
        XCTAssertNil(session.screen.current, "every planned set is logged")
        XCTAssertEqual(session.screen.volumeGramReps, 1_512_000)
        let third = try loggedSet(session, 2)

        session.openEditor(attemptID: third.attemptID)
        XCTAssertEqual(session.screen.editor?.entry.source, .loggedValues)
        XCTAssertEqual(session.screen.editor?.entry.isSuggestion, false)
        session.focus(.reps)
        session.adjust(by: -1)
        fault.set(true)
        let correct = try XCTUnwrap(session.beginCorrect(session.screen.editor?.key))
        XCTAssertEqual(session.screen.editor?.status, .saving)
        XCTAssertNil(session.beginRemove(session.screen.editor?.key), "one command at a time")
        XCTAssertEqual(session.complete(correct, correct.run(on: store, nowMs: 700_000), nowMs: 700_000).haptic, .failure)
        XCTAssertTrue(isNotSaved(session.screen.editor?.status))
        XCTAssertEqual(session.screen.editor?.entry.reps, 7, "the editor keeps the values")
        XCTAssertEqual(try loggedSet(session, 2).reps, 8)

        fault.set(false)
        let retry = try XCTUnwrap(session.beginCorrect(session.screen.editor?.key))
        XCTAssertEqual(retry, correct)
        XCTAssertEqual(session.complete(retry, retry.run(on: store, nowMs: 710_000), nowMs: 710_000).haptic, .success)
        XCTAssertNil(session.screen.editor)
        XCTAssertEqual(try loggedSet(session, 2).reps, 7)
        XCTAssertEqual(try loggedSet(session, 2).revision, 2)
        XCTAssertEqual(session.screen.volumeGramReps, 1_456_000)

        session.openEditor(attemptID: third.attemptID)
        XCTAssertEqual(session.screen.editor?.revision, 2)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: store, nowMs: 720_000)
        XCTAssertNil(session.screen.editor)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [10, 9])
        XCTAssertEqual(session.screen.volumeGramReps, 1_064_000)
        XCTAssertEqual(session.screen.progression, ["INCOMPLETE_SESSION"])
        XCTAssertEqual(session.screen.current?.setNumber, 3)
        XCTAssertEqual(session.screen.current?.entry.source, .lastLoggedSet)
        XCTAssertEqual(session.screen.current?.entry.reps, 9)
    }

    // MARK: A3. A suggestion is never shown as logged

    func testASuggestionIsMarkedAndNeverCountedOnTheWatchOrThePhone() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let session = WatchSession(store: store, nowMs: 100)
        XCTAssertEqual(session.screen.phase, .start)
        XCTAssertEqual(session.screen.title, "Today: synthetic bench press")
        try startWorkout(session, store)

        let entry = try XCTUnwrap(session.screen.current?.entry)
        XCTAssertEqual(entry.weightGrams, 28_000)
        XCTAssertEqual(entry.reps, 8)
        XCTAssertEqual(entry.source, .planSuggestion)
        XCTAssertTrue(entry.isSuggestion)
        XCTAssertEqual(session.screen.current?.setNumber, 1)
        XCTAssertEqual(session.screen.current?.setCount, 3)
        XCTAssertEqual(session.screen.current?.exerciseName, "Dumbbell bench press")
        XCTAssertEqual(session.screen.current?.perDumbbell, true)
        XCTAssertEqual(session.screen.loggedSets, [])
        XCTAssertEqual(session.screen.totalReps, 0)
        XCTAssertEqual(session.screen.volumeGramReps, 0)

        try sync(store, phone)
        guard case .workout(let before) = PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()) else {
            return XCTFail("the phone holds the started workout")
        }
        XCTAssertEqual(before.sets, [], "the phone never shows the suggestion")
        XCTAssertEqual(before.totalReps, 0)

        session.setCrownValue(10)
        XCTAssertEqual(session.screen.current?.entry.source, .adjusted)
        XCTAssertEqual(session.screen.current?.entry.isSuggestion, false)
        XCTAssertEqual(session.screen.loggedSets, [], "an adjusted entry is still not logged")

        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 1_000)
        let next = try XCTUnwrap(session.screen.current?.entry)
        XCTAssertEqual(next.weightGrams, 28_000)
        XCTAssertEqual(next.reps, 10, "later sets start from the last logged set")
        XCTAssertEqual(next.source, .lastLoggedSet)
        XCTAssertTrue(next.isSuggestion)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [10])
        XCTAssertEqual(session.screen.totalReps, 10)

        try sync(store, phone)
        guard case .workout(let after) = PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()) else {
            return XCTFail("the phone holds the workout")
        }
        XCTAssertEqual(after.sets.map(\.reps), [10])
    }

    func testCrownMovesWeightInHalfKilogramsAndRepsByOneWithinTheStoreLimits() {
        var entry = SetEntry(weightGrams: 28_000, reps: 8, source: .planSuggestion, focus: .weight)
        XCTAssertEqual(entry.focusedCrownValue, 28)
        entry.adjust(by: 1)
        XCTAssertEqual(entry.weightGrams, 28_500)
        entry.adjust(by: -3)
        XCTAssertEqual(entry.weightGrams, 27_000)
        entry.setFocused(crownValue: 28.3)
        XCTAssertEqual(entry.weightGrams, 28_500)
        entry.setFocused(crownValue: 0.1)
        XCTAssertEqual(entry.weightGrams, 500)
        entry.setFocused(crownValue: 9_999)
        XCTAssertEqual(entry.weightGrams, 500_000)
        entry.setFocused(crownValue: .nan)
        XCTAssertEqual(entry.weightGrams, 500_000)
        entry.focus = .reps
        entry.setFocused(crownValue: 0)
        XCTAssertEqual(entry.reps, 1)
        entry.setFocused(crownValue: 250)
        XCTAssertEqual(entry.reps, 100)
        entry.adjust(by: -5)
        XCTAssertEqual(entry.reps, 95)
        XCTAssertEqual(entry.focusedCrownValue, 95)
        XCTAssertEqual(entry.source, .adjusted)
        XCTAssertEqual(entry.values, SetValues(weightGrams: 500_000, reps: 95, rir: nil))

        let unchanged = SetEntry(weightGrams: 28_000, reps: 8, source: .planSuggestion)
        var same = unchanged
        same.setFocused(crownValue: 8)
        XCTAssertEqual(same, unchanged, "turning the crown to the same value keeps it a suggestion")
    }

    // MARK: A4. Rest time from the stored deadline and the clock

    func testRestTimeComesFromTheStoredDeadlineAndIsRightAfterARelaunch() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)

        let rest = try XCTUnwrap(session.screen.rest)
        XCTAssertEqual(rest.deadlineMs, 1_120_000)
        XCTAssertEqual(rest.restSeconds, 120)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertEqual(RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: 1_030_000), 90)
        XCTAssertEqual(RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: 1_030_400), 90)
        XCTAssertEqual(RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: 1_119_001), 1)
        XCTAssertEqual(RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: 1_120_000), 0)
        XCTAssertEqual(RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: 1_500_000), 0)
        XCTAssertEqual(RestClock.label(deadlineMs: rest.deadlineMs, nowMs: 1_030_000), "1:30")
        XCTAssertEqual(RestClock.label(deadlineMs: rest.deadlineMs, nowMs: 1_115_000), "0:05")
        XCTAssertEqual(RestClock.label(deadlineMs: rest.deadlineMs, nowMs: 1_120_000), "Rest over")
        XCTAssertEqual(RestClock.remainingFraction(deadlineMs: rest.deadlineMs, nowMs: 1_000_000, restSeconds: 120), 1)
        XCTAssertEqual(RestClock.remainingFraction(deadlineMs: rest.deadlineMs, nowMs: 1_060_000, restSeconds: 120), 0.5)
        XCTAssertEqual(RestClock.remainingFraction(deadlineMs: rest.deadlineMs, nowMs: 1_130_000, restSeconds: 120), 0)

        // The app is killed and opened again 50 s later: a new connection and a new screen.
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = WatchSession(store: reopened, nowMs: 1_050_000)
        XCTAssertEqual(relaunched.screen.phase, .logging, "an active workout opens straight away")
        XCTAssertEqual(relaunched.screen.rest, rest)
        XCTAssertTrue(relaunched.screen.showsRest)
        XCTAssertEqual(RestClock.remainingSeconds(deadlineMs: try XCTUnwrap(relaunched.screen.rest).deadlineMs, nowMs: 1_050_000), 70)
        XCTAssertEqual(relaunched.screen.current?.setNumber, 2)
        XCTAssertEqual(relaunched.screen.current?.entry.reps, 10)
        let workoutID = try XCTUnwrap(relaunched.screen.workoutID)

        // "Skip rest" moves on without changing the stored deadline; its key goes with the rest
        // screen (fix round, item 5; the Next card is not a button, fix round 3, c).
        let skipDrawn = try XCTUnwrap(relaunched.screen.skipKey)
        XCTAssertTrue(relaunched.skipRest(skipDrawn))
        XCTAssertFalse(relaunched.screen.showsRest)
        XCTAssertTrue(relaunched.screen.restSkipped)
        XCTAssertNil(relaunched.screen.skipKey)
        XCTAssertFalse(relaunched.skipRest(skipDrawn))
        XCTAssertEqual(try reopened.restTimer(workoutID: workoutID)?.deadlineMs, 1_120_000)
        XCTAssertEqual(relaunched.screen.rest?.deadlineMs, 1_120_000)

        // Removing that set clears the rest exactly as the store does.
        relaunched.openEditor(attemptID: try loggedSet(relaunched, 0).attemptID)
        try runCommand(relaunched, relaunched.beginRemove(relaunched.screen.editor?.key), on: reopened, nowMs: 1_060_000)
        XCTAssertNil(try reopened.restTimer(workoutID: workoutID))
        XCTAssertNil(relaunched.screen.rest)

        // So does finishing.
        try logSet(relaunched, reopened, reps: 9, nowMs: 1_300_000)
        XCTAssertEqual(relaunched.screen.rest?.deadlineMs, 1_420_000)
        XCTAssertTrue(relaunched.screen.showsRest, "a new rest comes to the front")
        try runCommand(relaunched, relaunched.beginFinish(openedFinishKey(relaunched)), on: reopened, nowMs: 1_310_000)
        XCTAssertEqual(relaunched.screen.phase, .summary)
        XCTAssertNil(relaunched.screen.rest)
        XCTAssertNil(try reopened.restTimer(workoutID: workoutID))
    }

    func testInAppBuzzPlaysOnceAtZeroAndOnlyWhileTheAppIsActive() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)

        XCTAssertFalse(session.tickRest(nowMs: 1_118_000, appIsActive: true))
        XCTAssertFalse(session.tickRest(nowMs: 1_119_000, appIsActive: true))
        XCTAssertTrue(session.tickRest(nowMs: 1_120_000, appIsActive: true), "one buzz at zero")
        XCTAssertFalse(session.tickRest(nowMs: 1_121_000, appIsActive: true))
        XCTAssertFalse(session.tickRest(nowMs: 1_122_000, appIsActive: true))

        // Relaunched after the deadline: no second buzz for the same rest.
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = WatchSession(store: reopened, nowMs: 1_130_000)
        // A8 C (mutation N23): a rest that ended before the launch is not brought to the front,
        // so the screen never "switches at its end" either: no REST OVER for it.
        XCTAssertFalse(relaunched.screen.showsRest)
        XCTAssertNil(relaunched.screen.restEndedKey, "not in front at its end")
        XCTAssertFalse(relaunched.tickRest(nowMs: 1_130_000, appIsActive: true))
        XCTAssertFalse(relaunched.tickRest(nowMs: 1_131_000, appIsActive: true))

        // Wrist down across the deadline: no in-app buzz; the notification covers that rest.
        try logSet(relaunched, reopened, reps: 9, nowMs: 1_200_000)
        XCTAssertFalse(relaunched.tickRest(nowMs: 1_319_000, appIsActive: true))
        XCTAssertFalse(relaunched.tickRest(nowMs: 1_319_500, appIsActive: false))
        XCTAssertFalse(relaunched.tickRest(nowMs: 1_320_500, appIsActive: true))
        XCTAssertFalse(relaunched.tickRest(nowMs: 1_321_500, appIsActive: true))
    }

    // MARK: Finish

    func testFinishShowsTheWatchsOwnSummaryAndANewWorkoutCanStart() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 9, nowMs: 2_000)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 3_000)

        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertEqual(session.screen.summary, try store.summary(workoutID: workoutID))
        XCTAssertEqual(session.screen.summary?.status, .finished)
        XCTAssertEqual(session.screen.totalReps, 19)
        XCTAssertEqual(session.screen.volumeGramReps, 1_064_000)
        XCTAssertEqual(session.screen.progression, ["INCOMPLETE_SESSION"])
        XCTAssertNil(session.beginLog(session.screen.current?.key))
        session.reload(nowMs: 4_000)
        XCTAssertEqual(session.screen.phase, .summary, "the summary stays until it is closed")

        session.closeSummary(nowMs: 5_000)
        XCTAssertEqual(session.screen.phase, .start)
        try startWorkout(session, store, nowMs: 6_000)
        XCTAssertNotEqual(session.screen.workoutID, workoutID)
        XCTAssertEqual(session.screen.loggedSets, [])
        // F3-03: the second time starts from the first, not from the plan.
        XCTAssertEqual(session.screen.current?.entry.source, .lastTime)
    }

    // MARK: Fix round, 2 December

    /// Blocker 1: a button carries what it showed. Replaying it after its save does nothing.
    func testAReplayedTapAfterItsSaveWritesNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)

        let logKey = try XCTUnwrap(session.screen.current?.key)
        try runCommand(session, session.beginLog(logKey), on: store, nowMs: 1_000)
        XCTAssertEqual(session.screen.loggedSets.count, 1)
        XCTAssertNil(session.beginLog(logKey), "the old Log button was drawn for a slot that is now logged")
        XCTAssertEqual(session.screen.status, .saved, "a stale tap changes nothing on screen")
        XCTAssertFalse(session.screen.isBusy)
        XCTAssertEqual(try store.pendingOperations().count, 2, "nothing written")

        let undoKey = try XCTUnwrap(armedUndoKey(session))
        try runCommand(session, session.beginUndo(undoKey, nowMs: 0), on: store, nowMs: 2_000)
        XCTAssertNil(session.beginUndo(undoKey, nowMs: 0))
        // A2 (mutation S05): the voided set's slot is back on screen with a new token, so the Log
        // drawn for it before its save still does nothing.
        XCTAssertEqual(session.screen.current?.occurrenceID, logKey.target, "the reopened slot")
        XCTAssertNotEqual(session.screen.current?.key, logKey, "with a new token")
        XCTAssertNil(session.beginLog(logKey))
        try logSet(session, store, reps: 9, nowMs: 3_000)
        XCTAssertNil(session.beginUndo(undoKey, nowMs: 0), "an Undo drawn for another set does nothing")

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        let editorKey = try XCTUnwrap(session.screen.editor?.key)
        session.setCrownValue(7)
        try runCommand(session, session.beginCorrect(editorKey), on: store, nowMs: 4_000)
        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        XCTAssertNil(session.beginCorrect(editorKey), "a Save drawn for a closed editor does nothing")
        XCTAssertNil(session.beginRemove(editorKey))
        session.closeEditor()

        let finishKey = try XCTUnwrap(openedFinishKey(session))
        try runCommand(session, session.beginFinish(finishKey), on: store, nowMs: 5_000)
        session.closeSummary(nowMs: 6_000)
        try startWorkout(session, store, nowMs: 7_000)
        XCTAssertNil(session.beginFinish(finishKey), "a Finish drawn for the last workout does nothing")

        XCTAssertEqual(
            try store.pendingOperations().map(\.operation.kind),
            [.startWorkout, .confirmSet, .voidSet, .confirmSet, .correctSet, .finishWorkout, .startWorkout])
    }

    /// Should-fix 9: a correction writes the fields the person changed and keeps the rest.
    func testACorrectionKeepsTheFieldsThePersonDidNotChange() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        let slot = try XCTUnwrap(session.screen.current?.occurrenceID)
        // A set with RIR and a weight below the crown's first step, as another screen could write.
        _ = try store.confirmSet(
            token: UUID(), occurrenceID: slot, values: SetValues(weightGrams: 300, reps: 8, rir: 2), nowMs: 1_000)
        session.reload(nowMs: 1_000)
        let row = try loggedSet(session, 0)
        XCTAssertEqual(row.rir, 2)
        let workoutID = try XCTUnwrap(session.screen.workoutID)

        session.openEditor(attemptID: row.attemptID)
        XCTAssertEqual(session.screen.editor?.entry.weightGrams, 300, "shown as it was logged")
        XCTAssertEqual(session.screen.editor?.values, SetValues(weightGrams: 300, reps: 8, rir: 2))
        session.focus(.reps)
        session.setCrownValue(9)
        XCTAssertEqual(session.screen.editor?.values, SetValues(weightGrams: 300, reps: 9, rir: 2))
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 2_000)
        let corrected = try XCTUnwrap(try store.summary(workoutID: workoutID).exercises.first?.sets.first)
        XCTAssertEqual(corrected.reps, 9)
        XCTAssertEqual(corrected.weightGrams, 300, "the weight nobody touched stays as stored")
        XCTAssertEqual(corrected.rir, 2, "RIR stays as stored")
        XCTAssertEqual(corrected.revision, 2)

        session.openEditor(attemptID: row.attemptID)
        session.focus(.weight)
        session.setCrownValue(30)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 3_000)
        let reweighed = try XCTUnwrap(try store.summary(workoutID: workoutID).exercises.first?.sets.first)
        XCTAssertEqual(reweighed.weightGrams, 30_000)
        XCTAssertEqual(reweighed.reps, 9)
        XCTAssertEqual(reweighed.rir, 2)
    }

    /// Should-fix 10: an untouched prefill follows a correction of the set it came from; values
    /// the person adjusted stay, with their token.
    func testAnUntouchedPrefillFollowsACorrectionButAnAdjustedEntryStays() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        let before = try XCTUnwrap(session.screen.current?.key)
        XCTAssertEqual(session.screen.current?.entry.reps, 10)

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        session.setCrownValue(12)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 2_000)
        XCTAssertEqual(session.screen.current?.setNumber, 2)
        XCTAssertEqual(session.screen.current?.entry.reps, 12, "the prefill follows the corrected set")
        XCTAssertEqual(session.screen.current?.entry.source, .lastLoggedSet)
        XCTAssertNil(session.beginLog(before), "a tap drawn with the old values does nothing")

        session.setCrownValue(6)
        let adjusted = try XCTUnwrap(session.screen.current?.key)
        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        session.setCrownValue(11)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.current?.entry.reps, 6, "values the person set stay")
        XCTAssertEqual(session.screen.current?.key, adjusted, "with their token")
        try runCommand(session, session.beginLog(adjusted), on: store, nowMs: 4_000)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [11, 6])
    }

    // MARK: Crown turns observed late (crown focus fix round, 2 Dec)

    /// A reps turn delivered after the person switched to weight changes nothing: 9 reps is never
    /// read as 9 kg, on the set entry or in the editor.
    func testACrownTurnForTheFieldBeforeASwitchChangesNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        let key = try XCTUnwrap(session.screen.current?.key)
        XCTAssertEqual(session.screen.current?.entry.focus, .reps)
        let late = CrownTurn(value: 9, field: .reps, entry: key, setUpValue: -1, ownsCrown: true)
        session.focus(.weight)
        XCTAssertFalse(session.setCrownValue(late), "a reps turn observed after the switch to weight is refused")
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 28_000, "9 reps is not read as 9 kg")
        XCTAssertEqual(session.screen.current?.entry.reps, 8)
        XCTAssertTrue(session.setCrownValue(CrownTurn(value: 28.5, field: .weight, entry: key, setUpValue: -1, ownsCrown: true)))
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 28_500, "a turn for the highlighted field applies")

        try logSet(session, store, reps: 10, nowMs: 1_000)
        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        let editorKey = try XCTUnwrap(session.screen.editor?.key)
        session.focus(.reps)
        let lateInEditor = CrownTurn(value: 9, field: .reps, entry: editorKey, setUpValue: -1, ownsCrown: true)
        session.focus(.weight)
        XCTAssertFalse(session.setCrownValue(lateInEditor))
        XCTAssertEqual(session.screen.editor?.values, SetValues(weightGrams: 28_500, reps: 10, rir: nil))
        XCTAssertEqual(session.screen.editor?.entry.editedFields, [])
    }

    /// A turn drawn in an editor that has since closed changes neither the set entry nor a new
    /// editor opened for the same set.
    func testACrownTurnFromAClosedEditorChangesNeitherEntry() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        let entryBefore = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(entryBefore.entry.focus, .reps)
        let attemptID = try loggedSet(session, 0).attemptID

        session.openEditor(attemptID: attemptID)
        let editorKey = try XCTUnwrap(session.screen.editor?.key)
        let late = CrownTurn(value: 7, field: .reps, entry: editorKey, setUpValue: -1, ownsCrown: true)
        session.closeEditor()
        XCTAssertFalse(session.setCrownValue(late), "the editor it was drawn in is gone")
        XCTAssertEqual(session.screen.current, entryBefore, "the set entry is unchanged")

        session.openEditor(attemptID: attemptID)
        XCTAssertNotEqual(session.screen.editor?.key, editorKey, "a new editor has a new key")
        XCTAssertFalse(session.setCrownValue(late), "not the editor it was drawn in")
        XCTAssertEqual(session.screen.editor?.values, SetValues(weightGrams: 28_000, reps: 10, rir: nil))
        XCTAssertEqual(session.screen.editor?.entry.editedFields, [])
    }

    /// A turn while a save runs changes nothing; the set is logged as it was shown.
    func testACrownTurnWhileSavingChangesNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        let key = try XCTUnwrap(session.screen.current?.key)
        let command = try XCTUnwrap(session.beginLog(key))
        XCTAssertTrue(session.screen.isBusy)
        XCTAssertFalse(session.setCrownValue(CrownTurn(value: 12, field: .reps, entry: key, setUpValue: -1, ownsCrown: true)))
        XCTAssertEqual(session.screen.current?.entry.reps, 8)
        XCTAssertEqual(session.screen.current?.entry.source, .planSuggestion)
        session.complete(command, command.run(on: store, nowMs: 1_000), nowMs: 1_000)
        XCTAssertEqual(try loggedSet(session, 0).reps, 8, "the set is logged as it was shown")
    }

    func testAFailedEntryKeepsItsValuesAndTokenWhenAnEarlierSetIsCorrected() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "confirmSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)

        fault.set(true)
        let first = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        session.complete(first, first.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertTrue(isNotSaved(session.screen.status))

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        session.setCrownValue(12)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.current?.entry.reps, 10, "the entry that failed keeps its values")
        XCTAssertTrue(isNotSaved(session.screen.status), "and still shows that it was not saved")

        fault.set(false)
        let retry = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(retry, first, "the same command with the same token")
        session.complete(retry, retry.run(on: store, nowMs: 4_000), nowMs: 4_000)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [12, 10])
    }

    func testAfterAVoidThePrefillFollowsTheSetConfirmedLast() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 9, nowMs: 2_000)
        XCTAssertEqual(session.screen.current?.entry.reps, 9)

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.current?.setNumber, 1, "the voided slot is open again")
        XCTAssertEqual(session.screen.current?.entry.reps, 9)

        try logSet(session, store, reps: 11, nowMs: 4_000)
        XCTAssertEqual(session.screen.current?.setNumber, 3)
        XCTAssertEqual(session.screen.current?.entry.reps, 11, "from the set confirmed last, not the highest slot")
        XCTAssertEqual(session.screen.current?.entry.source, .lastLoggedSet)
    }

    /// Should-fix 7: a swipe cannot close the editor while it saves or after its save failed.
    func testASwipeCannotCloseTheEditorWhileItSavesOrAfterItsSaveFailed() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "correctSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        let attemptID = try loggedSet(session, 0).attemptID

        session.openEditor(attemptID: attemptID)
        XCTAssertTrue(session.screen.editorCanBeDismissed)
        session.setCrownValue(9)
        fault.set(true)
        let correct = try XCTUnwrap(session.beginCorrect(session.screen.editor?.key))
        XCTAssertFalse(session.screen.editorCanBeDismissed)
        session.editorDismissedInteractively()
        XCTAssertNotNil(session.screen.editor, "not while saving")
        session.complete(correct, correct.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertFalse(session.screen.editorCanBeDismissed)
        session.editorDismissedInteractively()
        XCTAssertNotNil(session.screen.editor, "not after a failed save")
        XCTAssertEqual(session.screen.editor?.entry.reps, 9)

        fault.set(false)
        let retry = try XCTUnwrap(session.beginCorrect(session.screen.editor?.key))
        XCTAssertEqual(retry, correct, "the same token")
        session.complete(retry, retry.run(on: store, nowMs: 3_000), nowMs: 3_000)
        XCTAssertNil(session.screen.editor)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [9])

        // Cancel closes a failed editor; an untouched one can be swiped away.
        session.openEditor(attemptID: attemptID)
        session.setCrownValue(8)
        fault.set(true)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 4_000)
        session.closeEditor()
        XCTAssertNil(session.screen.editor)
        session.openEditor(attemptID: attemptID)
        session.editorDismissedInteractively()
        XCTAssertNil(session.screen.editor)
    }

    /// Should-fix 8: the "Next" line on the Saved and rest screens says the values are suggested.
    func testTheNextSetPreviewIsLabelledAsASuggestion() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        XCTAssertEqual(session.screen.nextSet?.text, "Next: set 1 of 3 · 28 kg × 8 (suggested)")
        try logSet(session, store, reps: 10, nowMs: 1_000)
        XCTAssertEqual(session.screen.nextSet?.isSuggestion, true)
        XCTAssertEqual(session.screen.nextSet?.text, "Next: set 2 of 3 · 28 kg × 10 (suggested)")
        session.setCrownValue(9)
        XCTAssertEqual(session.screen.nextSet?.text, "Next: set 2 of 3 · 28 kg × 9 (not logged yet)")
    }

    // MARK: Fix round 2: drafts and the saved line

    /// F: an adjusted entry on set 3 survives a void of set 1 and the re-log of set 1.
    func testAnAdjustedDraftComesBackWhenTheScreenReturnsToItsSlot() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 9, nowMs: 2_000)
        session.focus(.reps)
        session.setCrownValue(6)
        let drawn = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(drawn.setNumber, 3)

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.current?.setNumber, 1)
        try logSet(session, store, reps: 10, nowMs: 4_000)

        XCTAssertEqual(session.screen.current?.setNumber, 3)
        XCTAssertEqual(session.screen.current?.entry, drawn.entry, "the adjusted values are back")
        XCTAssertEqual(session.screen.current?.key, drawn.key, "with the same token")
    }

    /// F, the case Codex gave: set 3's log failed, then set 1 is voided and logged again.
    func testAFailedDraftKeepsItsValuesAndTokenAcrossAVoidAndReLogOfAnEarlierSet() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "confirmSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 9, nowMs: 2_000)

        fault.set(true)
        session.focus(.reps)
        session.setCrownValue(7)
        let failed = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        session.complete(failed, failed.run(on: store, nowMs: 3_000), nowMs: 3_000)
        XCTAssertTrue(isNotSaved(session.screen.status))
        let drawn = try XCTUnwrap(session.screen.current)
        fault.set(false)

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        try runCommand(session, session.beginRemove(session.screen.editor?.key), on: store, nowMs: 4_000)
        XCTAssertEqual(session.screen.current?.setNumber, 1)
        try logSet(session, store, reps: 11, nowMs: 5_000)

        XCTAssertEqual(session.screen.current?.setNumber, 3)
        XCTAssertEqual(session.screen.current?.entry.reps, 7, "not replaced by the new prefill")
        XCTAssertEqual(session.screen.current?.key, drawn.key)
        let retry = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertEqual(retry, failed, "the retry is the same command with the same token")
        session.complete(retry, retry.run(on: store, nowMs: 6_000), nowMs: 6_000)
        XCTAssertEqual(session.screen.loggedSets.map(\.reps), [11, 9, 7])
    }

    /// G: "Saved" names the set.
    func testSavedNamesTheSet() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        XCTAssertEqual(session.screen.savedText, "Set 1 saved")
        try logSet(session, store, reps: 9, nowMs: 2_000)
        XCTAssertEqual(session.screen.savedText, "Set 2 saved")

        session.openEditor(attemptID: try loggedSet(session, 0).attemptID)
        session.setCrownValue(8)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.status, .saved)
        XCTAssertEqual(session.screen.savedText, "Set 1 saved", "a correction names the set it changed")
    }
}
