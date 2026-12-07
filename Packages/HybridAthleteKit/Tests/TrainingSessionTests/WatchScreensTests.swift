import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-01b host tests: the watch's screens of `docs/design/screens-v1.md` as values (guarantees
/// WS1 to WS4) and every new wording the views draw. They drive `WatchSession` against a real
/// store on Linux and macOS; no SwiftUI, no watch.
final class WatchScreensTests: XCTestCase {
    private func exerciseID(_ session: WatchSession, _ position: Int) throws -> UUID {
        let exercises = session.screen.exercises
        guard exercises.indices.contains(position - 1) else {
            XCTFail("there is no exercise \(position)")
            throw StoreError.invalid("no such exercise")
        }
        return exercises[position - 1].performedExerciseID
    }

    private func isNotSaved(_ status: SaveStatus?) -> Bool {
        if case .notSaved = status { return true }
        return false
    }

    /// Logs with the weight on screen changed to `kilograms` first.
    @discardableResult
    private func logWeighted(_ session: WatchSession, _ store: AppDatabase, kilograms: Double, reps: Int64, nowMs: Int64) throws -> WatchFeedback {
        session.focus(.weight)
        session.setCrownValue(kilograms)
        return try logSet(session, store, reps: reps, nowMs: nowMs)
    }

    /// Every slot of the workout on screen, as the store holds them.
    private func slotCount(_ session: WatchSession, _ store: AppDatabase) throws -> Int {
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        return try store.workoutState(workoutID: workoutID).exercises.reduce(0) { total, exercise -> Int in
            total + exercise.slots.count
        }
    }

    // MARK: WS1. Undo takes two taps; each new action carries its key

    func testUndoTakesTwoTapsAndADoubleTapNeverVoidsTwice() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(session.screen.restStatus, StateLine(icon: .logged, text: "Set 1 saved", tone: .saved))
        let undoKey = try XCTUnwrap(session.screen.undoKey)
        XCTAssertNil(session.screen.undoConfirmKey, "not armed until the first tap")

        // The first tap only arms; the Undo button's own key never voids.
        XCTAssertNil(session.beginUndo(undoKey, nowMs: 0), "one tap does not undo")
        XCTAssertTrue(session.armUndo(undoKey, nowMs: 0))
        let confirm = try XCTUnwrap(session.screen.undoConfirmKey)
        XCTAssertEqual(confirm.target, undoKey.target)
        XCTAssertEqual(session.screen.undoConfirmLabel, "Undo set 1")
        XCTAssertNil(session.beginUndo(undoKey, nowMs: 0), "the first button's key is not the second's")
        XCTAssertEqual(try store.pendingOperations().count, 2, "nothing written")

        // "Keep" (or the few seconds running out) disarms; the drawn confirm no longer acts.
        session.keepSet(confirm)
        XCTAssertNil(session.screen.undoConfirmKey)
        XCTAssertNil(session.beginUndo(confirm, nowMs: 0))
        XCTAssertFalse(session.armUndo(nil, nowMs: 0))

        // The first tap's key was used: replayed, it does not arm again. The button's new key does,
        // and the arming before is stale.
        XCTAssertFalse(session.armUndo(undoKey, nowMs: 0))
        XCTAssertNotEqual(session.screen.undoKey, undoKey)
        XCTAssertTrue(session.armUndo(session.screen.undoKey, nowMs: 0))
        let second = try XCTUnwrap(session.screen.undoConfirmKey)
        XCTAssertNotEqual(second, confirm)
        XCTAssertNil(session.beginUndo(confirm, nowMs: 0))
        let undo = try XCTUnwrap(session.beginUndo(second, nowMs: 0))
        XCTAssertEqual(session.screen.restStatus, StateLine(icon: .progress, text: "Undoing…", tone: .quiet))
        XCTAssertNil(session.beginUndo(second, nowMs: 0), "a second tap while it saves does nothing")
        XCTAssertFalse(session.armUndo(undoKey, nowMs: 0), "nor does arming")
        // Mutation V02: not even with the button's current key, while the void runs.
        XCTAssertTrue(session.screen.canUndo)
        XCTAssertFalse(session.armUndo(session.screen.undoKey, nowMs: 0), "not while a command runs")
        let outcome = undo.run(on: store, nowMs: 1_001_000)
        XCTAssertEqual(undo.run(on: store, nowMs: 1_002_000), outcome, "the same token voids once")
        let feedback = session.complete(undo, outcome, nowMs: 1_001_000)
        XCTAssertEqual(feedback.event(after: undo), .directionDown)
        XCTAssertEqual(session.screen.loggedSets, [])
        XCTAssertNil(session.beginUndo(second, nowMs: 0))
        XCTAssertFalse(session.armUndo(undoKey, nowMs: 0))
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind), [.startWorkout, .confirmSet, .voidSet])
    }

    func testAFailedUndoSaysSoOnTheRestScreenAndItsRetryNeedsTwoTapsAgain() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "voidSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        fault.set(true)
        let undo = try XCTUnwrap(session.beginUndo(armedUndoKey(session), nowMs: 0))
        let feedback = session.complete(undo, undo.run(on: store, nowMs: 1_001_000), nowMs: 1_001_000)
        XCTAssertEqual(feedback.event(after: undo), .failure)
        XCTAssertEqual(session.screen.restStatus, StateLine(icon: .warning, text: "Undo not saved", tone: .failed))
        XCTAssertNil(session.screen.undoConfirmKey, "the retry is armed again")
        fault.set(false)
        let retry = try XCTUnwrap(session.beginUndo(armedUndoKey(session), nowMs: 0))
        XCTAssertEqual(retry, undo, "the same token")
        session.complete(retry, retry.run(on: store, nowMs: 1_002_000), nowMs: 1_002_000)
        XCTAssertEqual(session.screen.loggedSets, [])
    }

    /// Add set and Warm-up (W4) show an entry and write nothing until its Log; the Log adds the
    /// slot and logs it, once, however often it runs.
    func testAddSetWritesNothingUntilItsLogAndThenAddsAndLogsOnce() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let planned = try XCTUnwrap(session.screen.current)
        let slots = try slotCount(session, store)
        let operations = try store.pendingOperations().count

        let addKey = try XCTUnwrap(session.screen.addSetKey)
        XCTAssertTrue(session.screen.canAddToExercise)
        XCTAssertTrue(session.addPendingSet(addKey, kind: .working, nowMs: 1_010_000))
        XCTAssertFalse(session.addPendingSet(addKey, kind: .working, nowMs: 1_010_000), "a second tap of the same cell")
        let pending = try XCTUnwrap(session.screen.current)
        XCTAssertTrue(pending.isPendingAdd)
        XCTAssertEqual(pending.setLine, "Extra · Dumbbell bench press", "fix round 3, d: it names its exercise")
        XCTAssertEqual(pending.entry.values, SetValues(weightGrams: 28_000, reps: 10, rir: nil), "from the set logged last")
        XCTAssertEqual(session.screen.entryStateLine, StateLine(icon: .notLogged, text: "Same as set 1 · not logged", tone: .suggested))
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(try slotCount(session, store), slots, "nothing written")
        XCTAssertEqual(try store.pendingOperations().count, operations)

        // Cancel brings the planned entry back, as it was.
        let cancel = try XCTUnwrap(session.screen.pendingAdd?.cancelKey)
        XCTAssertFalse(session.cancelPendingSet(addKey, nowMs: 1_011_000), "another control's key")
        XCTAssertTrue(session.cancelPendingSet(cancel, nowMs: 1_011_000))
        XCTAssertFalse(session.cancelPendingSet(cancel, nowMs: 1_011_000))
        XCTAssertNil(session.screen.pendingAdd)
        XCTAssertEqual(session.screen.current?.occurrenceID, planned.occurrenceID)
        XCTAssertEqual(session.screen.current?.key, planned.key)
        XCTAssertEqual(try slotCount(session, store), slots)

        // Chosen again and logged: one slot and one set, however often the command runs.
        XCTAssertNotEqual(session.screen.addSetKey, addKey, "a new key")
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 1_020_000))
        let shown = try XCTUnwrap(session.screen.current?.key)
        let log = try XCTUnwrap(session.beginLog(shown))
        XCTAssertNil(session.beginLog(shown), "a double tap while it saves")
        XCTAssertEqual(session.screen.logButton, PrimaryButton(label: "Saving…", role: .busy))
        let outcome = log.run(on: store, nowMs: 1_030_000)
        XCTAssertEqual(log.run(on: store, nowMs: 1_031_000), outcome, "a retry repeats nothing")
        let feedback = session.complete(log, outcome, nowMs: 1_030_000)
        XCTAssertEqual(feedback.event(after: log), .success)
        XCTAssertEqual(try slotCount(session, store), slots + 1)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind).suffix(2), [.addSet, .confirmSet])
        XCTAssertNil(session.screen.pendingAdd)
        XCTAssertEqual(session.screen.restStatus.text, "Set 4 saved")
        XCTAssertEqual(session.screen.current?.occurrenceID, planned.occurrenceID, "back to the planned slot")
        XCTAssertNil(session.beginLog(shown))
    }

    func testAWarmUpFromActionsThatFailsKeepsItsNumbersAndItsRetryAddsOneSlot() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "addAndConfirmSet", fault: fault)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let row = try exerciseID(session, 2)
        XCTAssertTrue(session.selectExercise(row, from: session.screen.exerciseID, nowMs: 200))
        let slots = try slotCount(session, store)
        XCTAssertTrue(session.addPendingSet(session.screen.addWarmupKey, kind: .warmup, nowMs: 300))
        XCTAssertEqual(session.screen.current?.setLine, "Warm-up · Dumbbell row", "fix round 3, d")
        XCTAssertEqual(session.screen.current?.logLabel, "Log warm-up")
        // The row has no warm-up of its own: half its suggestion, as for the bench without one.
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 13_000)

        fault.set(true)
        let shown = try XCTUnwrap(session.screen.current?.key)
        let log = try XCTUnwrap(session.beginLog(shown))
        let feedback = session.complete(log, log.run(on: store, nowMs: 1_000), nowMs: 1_000)
        XCTAssertEqual(feedback.event(after: log), .failure)
        XCTAssertEqual(session.screen.current?.key, shown, "the same entry and token")
        XCTAssertNotNil(session.screen.current?.failure)
        XCTAssertEqual(session.screen.entryStateLine?.text, "Not saved · numbers kept")
        XCTAssertEqual(session.screen.logButton, PrimaryButton(label: "Try again", role: .write))

        fault.set(false)
        let retry = try XCTUnwrap(session.beginLog(shown))
        XCTAssertEqual(retry, log)
        session.complete(retry, retry.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertEqual(try slotCount(session, store), slots + 1, "one added warm-up")
        XCTAssertEqual(session.screen.loggedSets.map(\.kind), [.warmup])
        XCTAssertEqual(session.screen.restStatus.text, "Warm-up 1 saved")
        XCTAssertEqual(session.screen.rest?.restSeconds, 60, "D5: 1:00 after a warm-up")
    }

    /// Moving to another exercise leaves an extra set that was not logged: nothing was written.
    func testLeavingThePendingSetsExerciseDropsItWithoutWriting() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        let slots = try slotCount(session, store)
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 200))
        XCTAssertTrue(session.selectExercise(row, from: bench, nowMs: 300))
        XCTAssertNil(session.screen.pendingAdd)
        XCTAssertTrue(session.selectExercise(bench, from: row, nowMs: 400))
        XCTAssertEqual(session.screen.current?.kind, .warmup, "the planned warm-up again")
        XCTAssertFalse(session.screen.current?.isPendingAdd ?? true)
        XCTAssertEqual(try slotCount(session, store), slots)
    }

    // MARK: WS2. A suggestion never looks logged; "was" only for a changed value

    func testSuggestedValuesAreBlueUntilChangedAndOnlyAChangedValueShowsWas() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        var current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.setLine, "Set 1 of 3 · 8–12 reps")
        XCTAssertEqual(current.logLabel, "Log set")
        XCTAssertEqual(current.entry.tone(.weight), .suggested)
        XCTAssertEqual(current.entry.tone(.reps), .suggested)
        XCTAssertNil(current.entry.wasText(.weight))
        XCTAssertNil(current.entry.wasText(.reps))
        XCTAssertEqual(current.entry.valueText(.weight), "28")
        XCTAssertEqual(DisplayText.unitLine(current.loadConvention), "KG EACH")
        XCTAssertEqual(session.screen.entryStateLine, StateLine(icon: .notLogged, text: "Suggested · not logged", tone: .suggested))
        XCTAssertEqual(
            current.entry.accessibilityValue(.weight, convention: current.loadConvention, inEditor: false),
            "28 kilograms per dumbbell, suggested, not logged")
        XCTAssertEqual(current.logAccessibilityLabel, "Log set 1, 28 kilograms per dumbbell, 8 reps")

        session.focus(.reps)
        session.setCrownValue(9)
        current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.entry.tone(.reps), .yours)
        XCTAssertEqual(current.entry.wasText(.reps), "was 8")
        XCTAssertEqual(current.entry.tone(.weight), .suggested, "the untouched field stays a suggestion")
        XCTAssertNil(current.entry.wasText(.weight))
        XCTAssertEqual(session.screen.entryStateLine, StateLine(icon: .notLogged, text: "Changed · not logged", tone: .quiet))
        XCTAssertEqual(
            current.entry.accessibilityValue(.reps, convention: current.loadConvention, inEditor: false),
            "9 reps, changed from 8, not logged")
        session.setCrownValue(8)
        XCTAssertNil(session.screen.current?.entry.wasText(.reps), "back to the suggestion: no was mark")
        XCTAssertEqual(session.screen.current?.entry.tone(.reps), .suggested)

        session.focus(.weight)
        session.setCrownValue(28.5)
        XCTAssertEqual(session.screen.current?.entry.wasText(.weight), "was 28")
        XCTAssertEqual(session.screen.current?.entry.valueText(.weight), "28.5")
        session.setCrownValue(26)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 2_000)

        // The next set copies the set logged last: still a suggestion, and it says from where.
        current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.entry.weightGrams, 26_000)
        XCTAssertEqual(current.entry.tone(.weight), .suggested)
        XCTAssertEqual(session.screen.entryStateLine, StateLine(icon: .notLogged, text: "Same as set 1 · not logged", tone: .suggested))
        let next = try XCTUnwrap(session.screen.nextCard)
        XCTAssertEqual(next, NextCard(
            caption: "NEXT · SET 2 OF 3", weight: NextValue(text: "26 kg", tone: .suggested),
            reps: NextValue(text: "8", tone: .suggested), note: "suggested", isFinish: false,
            accessibilityLabel: "Next, set 2 of 3, 26 kilograms per dumbbell, 8 reps, suggested."))
        XCTAssertEqual(next.value, "26 kg × 8")

        // Logged values are never drawn as a suggestion.
        session.openEditor(attemptID: try loggedSet(session, 1).attemptID)
        let editor = try XCTUnwrap(session.screen.editor)
        XCTAssertEqual(editor.entry.tone(.weight), .yours)
        XCTAssertEqual(editor.entry.tone(.reps), .yours)
        XCTAssertNil(editor.entry.wasText(.reps))
        XCTAssertEqual(editor.line, "Set 1 · Dumbbell bench press")
        XCTAssertEqual(editor.stateLine, StateLine(icon: .logged, text: "Logged values", tone: .saved))
        XCTAssertEqual(editor.saveButton, PrimaryButton(label: "Save change", role: .off), "off until something changed")
        XCTAssertEqual(editor.removeQuestion, "Remove set 1?")
        XCTAssertEqual(editor.removeExplanation, "26 kg × 8 stops counting. You can log it again.")
        XCTAssertEqual(editor.entry.accessibilityValue(.reps, convention: .perDumbbell, inEditor: true), "8 reps, logged")
        session.focus(.reps)
        session.setCrownValue(7)
        XCTAssertEqual(session.screen.editor?.entry.wasText(.reps), "was 8")
        XCTAssertEqual(session.screen.editor?.stateLine, StateLine(icon: .notLogged, text: "Changed · not saved", tone: .quiet))
        XCTAssertEqual(session.screen.editor?.saveButton, PrimaryButton(label: "Save change", role: .write))
        XCTAssertEqual(
            session.screen.editor?.entry.accessibilityValue(.reps, convention: .perDumbbell, inEditor: true),
            "7 reps, changed from 8, not saved")
        let correct = try XCTUnwrap(session.beginCorrect(session.screen.editor?.key))
        XCTAssertEqual(session.screen.editor?.saveButton, PrimaryButton(label: "Saving…", role: .busy))
        XCTAssertEqual(session.screen.editor?.stateLine.text, "Saving…")
        let feedback = session.complete(correct, correct.run(on: store, nowMs: 3_000), nowMs: 3_000)
        XCTAssertEqual(feedback.event(after: correct), .success)
        XCTAssertTrue(try loggedSet(session, 1).isCorrected)
        XCTAssertEqual(session.screen.setRows(for: try exerciseID(session, 1))[1].detail, "corrected")
    }

    func testWithNoHistoryAndNoSuggestionTheWeightIsADashAndLogWaitsForOne() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        var plan = SyntheticPlan.benchPress
        plan.suggestedWeightGrams = nil
        let session = WatchSession(store: store, plan: plan, nowMs: 100)
        try startWorkout(session, store)
        let current = try XCTUnwrap(session.screen.current)
        XCTAssertTrue(current.entry.weightMissing)
        XCTAssertEqual(current.entry.valueText(.weight), "– –")
        XCTAssertEqual(current.entry.tone(.weight), .missing)
        XCTAssertEqual(current.entry.focus, .weight, "the weight is highlighted")
        XCTAssertEqual(session.screen.entryStateLine, StateLine(icon: .notLogged, text: "No history here · set weight", tone: .quiet))
        XCTAssertEqual(session.screen.logButton, PrimaryButton(label: "Log set", role: .off))
        XCTAssertNil(session.beginLog(current.key), "nothing to log yet")
        XCTAssertEqual(current.logAccessibilityLabel, "Log set 1, no weight yet, 8 reps")
        XCTAssertEqual(session.screen.nextCard?.value, "– – × 8")

        session.setCrownValue(40)
        let set = try XCTUnwrap(session.screen.current)
        XCTAssertFalse(set.entry.weightMissing)
        XCTAssertEqual(set.entry.weightGrams, 500, "the first turn lands on the lowest step, never a sample")
        XCTAssertNil(set.entry.wasText(.weight), "no was mark for a weight set from nothing")
        XCTAssertEqual(set.entry.tone(.weight), .yours)
        XCTAssertEqual(session.screen.logButton, PrimaryButton(label: "Log set", role: .write))
        session.setCrownValue(20)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 1_000)
        XCTAssertEqual(try loggedSet(session, 0).weightGrams, 20_000)
    }

    // MARK: WS3. At the end of the rest the next set comes to the front, once

    func testTheEndOfTheRestBringsTheNextSetToTheFrontOnceWithTheAppInFront() throws {
        XCTAssertEqual(RestAlerts.systemPresentation, [.banner, .list, .sound], "fix round 4, a: as build 5, which buzzed")
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let rest = try XCTUnwrap(session.screen.rest)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertEqual(session.screen.topClock(nowMs: 1_030_000, onRestScreen: true), .elapsed(seconds: 1_029))
        XCTAssertEqual(session.screen.topClock(nowMs: 1_030_000, onRestScreen: false), .rest(secondsLeft: 90))
        XCTAssertEqual(session.screen.topClock(nowMs: 1_030_000, onRestScreen: false).text, "Rest 1:30")

        _ = session.tickRest(nowMs: 1_119_000, appIsActive: true)
        XCTAssertTrue(session.screen.showsRest, "not before the end")
        _ = session.tickRest(nowMs: 1_120_000, appIsActive: false)
        XCTAssertTrue(session.screen.showsRest, "not while the app is not in front")
        XCTAssertNil(session.screen.restEndedKey)
        _ = session.tickRest(nowMs: 1_120_400, appIsActive: true)
        XCTAssertFalse(session.screen.showsRest, "the next set is in front")
        XCTAssertEqual(session.screen.restEndedKey, rest.key)
        XCTAssertTrue(session.screen.restIsOver(nowMs: 1_120_400))
        XCTAssertEqual(session.screen.topClock(nowMs: 1_125_000, onRestScreen: false), .restOver)
        XCTAssertEqual(TopClock.restOver.text, "REST OVER")
        XCTAssertEqual(session.screen.timeOverText(nowMs: 1_125_000), "+0:05")

        // Once: later ticks and reads change nothing.
        for now in stride(from: Int64(1_121_000), through: 1_130_000, by: 1_000) {
            _ = session.tickRest(nowMs: now, appIsActive: true)
            XCTAssertFalse(session.screen.showsRest)
        }
        session.reload(nowMs: 1_131_000)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(session.screen.restEndedKey, rest.key)

        // The next set clears REST OVER; its own rest ends the same way.
        try logSet(session, store, reps: 9, nowMs: 1_200_000)
        XCTAssertFalse(session.screen.restIsOver(nowMs: 1_200_000))
        XCTAssertTrue(session.screen.showsRest)
        _ = session.tickRest(nowMs: 1_320_000, appIsActive: true)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertEqual(session.screen.restEndedKey, try XCTUnwrap(session.screen.rest).key)
        XCTAssertNotEqual(session.screen.restEndedKey, rest.key)
    }

    func testASkippedRestNeverSaysRestOver() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        session.skipRest(session.screen.skipKey)
        _ = session.tickRest(nowMs: 1_130_000, appIsActive: true)
        XCTAssertFalse(session.screen.restIsOver(nowMs: 1_130_000))
        XCTAssertNil(session.screen.restEndedKey)
        XCTAssertEqual(session.screen.topClock(nowMs: 1_130_000, onRestScreen: false), .elapsed(seconds: 1_129))
    }

    // MARK: WS4. The effort question: off by default, never in the way

    func testTheEffortQuestionNeverAppearsWhileTheSettingIsOff() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        XCTAssertFalse(session.screen.askEffort, "D4: off until switched on")
        try startWorkout(session, store)
        for (index, reps) in [Int64(10), 9, 8].enumerated() {
            try logSet(session, store, reps: reps, nowMs: 1_000_000 + Int64(index) * 200_000)
            XCTAssertNil(session.screen.effortQuestion)
        }
        XCTAssertNil(session.beginEffort(2, session.screen.undoKey), "no question, so no key answers it")
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind), [.startWorkout, .confirmSet, .confirmSet, .confirmSet])
    }

    func testTheEffortQuestionFollowsTheLastSetOfAnExerciseAndNeverBlocksTheNextLog() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 60, askEffort: true), nowMs: 1)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        XCTAssertTrue(session.screen.askEffort)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertNil(session.screen.effortQuestion, "not after a warm-up")
        try logSet(session, store, reps: 8, nowMs: 1_100_000)
        try logSet(session, store, reps: 8, nowMs: 1_300_000)
        XCTAssertNil(session.screen.effortQuestion, "not before the last set")
        try logSet(session, store, reps: 8, nowMs: 1_500_000)
        let question = try XCTUnwrap(session.screen.effortQuestion)
        let last = try loggedSet(session, 3)
        XCTAssertEqual(question.target, last.attemptID)
        XCTAssertEqual(WatchScreen.effortChoices.map(\.label), ["0", "1", "2", "3+"])
        XCTAssertEqual(session.screen.nextCard?.caption, "NEXT · DUMBBELL ROW", "the exercise changes")

        // Refused: out of range, a stale question.
        XCTAssertNil(session.beginEffort(4, question))
        XCTAssertNil(session.beginEffort(-1, question))
        XCTAssertEqual(session.screen.undoKey?.target, question.target)
        XCTAssertNil(session.beginEffort(1, session.screen.undoKey), "another control's key for the same set")

        let answer = try XCTUnwrap(session.beginEffort(3, question))
        XCTAssertNil(session.beginEffort(3, question), "a double tap answers once")
        let outcome = answer.run(on: store, nowMs: 1_510_000)
        XCTAssertEqual(answer.run(on: store, nowMs: 1_511_000), outcome)
        let feedback = session.complete(answer, outcome, nowMs: 1_510_000)
        XCTAssertNil(feedback.event(after: answer), "its click was the tap")
        XCTAssertNil(session.screen.effortQuestion)
        XCTAssertEqual(session.screen.effortAnswer, 3)
        XCTAssertEqual(session.screen.restStatus, StateLine(icon: .logged, text: "Set 3 saved · 3+ left", tone: .saved))
        let answered = try loggedSet(session, 3)
        XCTAssertEqual(answered.rir, 3)
        XCTAssertEqual(answered.weightGrams, last.weightGrams)
        XCTAssertEqual(answered.reps, last.reps)
        XCTAssertFalse(answered.isCorrected, "an effort answer is not a correction of the numbers")
        XCTAssertNil(session.beginEffort(2, question))

        // Undo still undoes the set, at its new revision.
        try runCommand(session, session.beginUndo(armedUndoKey(session), nowMs: 0), on: store, nowMs: 1_520_000)
        XCTAssertEqual(session.screen.loggedSets.count, 3)

        // Logged again; the question is there, and the next Log goes through without an answer.
        XCTAssertTrue(session.selectExercise(bench, from: row, nowMs: 1_550_000))
        try logSet(session, store, reps: 8, nowMs: 1_600_000)
        XCTAssertNotNil(session.screen.effortQuestion)
        XCTAssertEqual(session.screen.current?.exerciseName, "Dumbbell row")
        // Mutation V17: logged while the question is still on show, unanswered.
        XCTAssertTrue(session.screen.showsRest)
        try logSet(session, store, reps: 10, nowMs: 1_700_000)
        XCTAssertEqual(session.screen.loggedSets.count, 5)
        XCTAssertNil(session.screen.effortQuestion, "the question goes with its rest")
    }

    // MARK: The crown while dimmed

    func testACrownTurnWhileTheScreenIsDimmedChangesNothing() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        let current = try XCTUnwrap(session.screen.current)
        XCTAssertFalse(session.setCrownValue(CrownTurn(value: 12, field: current.entry.focus, entry: current.key, setUpValue: -1, ownsCrown: true, whileDimmed: true)))
        XCTAssertEqual(session.screen.current, current)
        XCTAssertTrue(session.setCrownValue(CrownTurn(value: 12, field: current.entry.focus, entry: current.key, setUpValue: -1, ownsCrown: true)))
        XCTAssertEqual(session.screen.current?.entry.reps, 12)
    }

    // MARK: Presentation values of the workout pages, Finish and the summary

    func testTheWorkoutListTheExerciseScreenAndThePhonesCopy() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        XCTAssertEqual(session.screen.planName, "Gym A (synthetic)")
        XCTAssertEqual(session.screen.todaySupportingLine, "3 exercises")
        XCTAssertEqual(session.screen.startButton, PrimaryButton(label: "Start", role: .write))
        XCTAssertNil(session.screen.phoneLine)
        let start = try XCTUnwrap(session.beginStart())
        XCTAssertEqual(session.screen.startButton, PrimaryButton(label: "Starting…", role: .busy))
        XCTAssertEqual(session.complete(start, start.run(on: store, nowMs: 500), nowMs: 500).event(after: start), .start)
        let bench = try exerciseID(session, 1)

        XCTAssertEqual(session.screen.sessionName, "Gym A (synthetic)")
        XCTAssertEqual(session.screen.workoutCaption, "GYM A (SYNTHETIC) · 0 OF 9 SETS")
        XCTAssertEqual(session.screen.topClock(nowMs: 60_500, onRestScreen: false), .elapsed(seconds: 60))
        XCTAssertEqual(session.screen.exerciseRows.map(\.mark), [.current, .open, .open])
        XCTAssertEqual(session.screen.exerciseRows.map(\.detail), ["0 of 3", "0 of 3", "0 of 3"])
        XCTAssertEqual(session.screen.setRows(for: bench).map(\.badge), ["W", "1", "2", "3"])
        XCTAssertEqual(session.screen.setRows(for: bench).map(\.text), [
            "Planned warm-up", "Planned · 8–12 reps", "Planned · 8–12 reps", "Planned · 8–12 reps",
        ])
        XCTAssertEqual(session.screen.setRows(for: bench)[1].accessibilityLabel, "Set 1, planned · 8 to 12 reps, not logged")
        XCTAssertEqual(session.screen.setRows(for: bench).map(\.label), ["Warm-up", "Set 1", "Set 2", "Set 3"])
        XCTAssertEqual(session.screen.setRows(for: bench)[0].accessibilityLabel, "Warm-up 1, planned warm-up, not logged")

        try logSet(session, store, reps: 10, nowMs: 1_000)
        for (index, reps) in [Int64(8), 8, 9].enumerated() {
            try logSet(session, store, reps: reps, nowMs: 100_000 + Int64(index) * 100_000)
        }
        XCTAssertEqual(session.screen.workoutCaption, "GYM A (SYNTHETIC) · 3 OF 9 SETS")
        XCTAssertEqual(session.screen.exerciseRows.map(\.mark), [.done, .current, .open])
        XCTAssertEqual(session.screen.exerciseRows[0].detail, "3 of 3 · 1 warm-up")
        XCTAssertEqual(session.screen.exerciseRows[0].accessibilityLabel, "Dumbbell bench press, done, 3 of 3 sets, 1 warm-up")
        let rows = session.screen.setRows(for: bench)
        XCTAssertEqual(rows.map(\.text), ["14 kg × 10", "28 kg × 8", "28 kg × 8", "28 kg × 9"])
        XCTAssertEqual(rows.map(\.isLogged), [true, true, true, true])
        XCTAssertEqual(rows[1].accessibilityLabel, "Set 1, 28 kilograms per dumbbell, 8 reps, logged")
        XCTAssertEqual(rows[0].label, "Warm-up")
        XCTAssertEqual(rows[0].accessibilityLabel, "Warm-up 1, 14 kilograms per dumbbell, 10 reps, logged")
        XCTAssertEqual(session.screen.soFarLine, "3 sets · 25 reps")
        XCTAssertEqual(session.screen.phoneLine, PhoneCopyLine(text: "iPhone has 0 of 4 sets · 5 waiting", isBlocked: false))

        try sync(store, phone)
        session.reload(nowMs: 400_000)
        XCTAssertEqual(session.screen.phoneLine, PhoneCopyLine(text: "iPhone has 4 of 4 sets", isBlocked: false))
        XCTAssertTrue(session.screen.loggedSets.allSatisfy(\.isOnPhone))
    }

    func testFinishSaysWhatIsNotDoneAndTheSummaryGroupsByWeight() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 8, nowMs: 100_000)
        try logSet(session, store, reps: 8, nowMs: 200_000)
        try logWeighted(session, store, kilograms: 26, reps: 9, nowMs: 300_000)

        XCTAssertEqual(session.screen.finishCheck, FinishCheck(
            notDoneCount: 6, headline: "6 planned sets not done:",
            notDoneList: "Dumbbell row 3 · Dumbbell shoulder press 3"))
        XCTAssertEqual(session.screen.finishButton, PrimaryButton(label: "Finish workout", role: .off),
                       "not before the Finish screen is presented")
        XCTAssertTrue(session.openFinish(session.screen.finishKey))
        XCTAssertEqual(session.screen.finishButton, PrimaryButton(label: "Finish workout", role: .write))
        XCTAssertFalse(session.screen.finishFailed)
        let finish = try XCTUnwrap(session.beginFinish(session.screen.finishConfirmKey))
        XCTAssertEqual(session.screen.finishButton, PrimaryButton(label: "Finishing…", role: .busy))
        let feedback = session.complete(finish, finish.run(on: store, nowMs: 2_000_500), nowMs: 2_000_500)
        XCTAssertEqual(feedback.event(after: finish), .stop)
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertEqual(session.screen.durationText, "33:20")
        XCTAssertEqual(session.screen.workingSetCount, 3)
        XCTAssertEqual(session.screen.incompleteNotice, "6 planned sets not done")
        XCTAssertEqual(session.screen.summaryRows.map(\.sets), [
            "28 kg × 8, 8, 26 kg × 9 · + 1 warm-up", "No sets", "No sets",
        ])
        XCTAssertEqual(session.screen.nextCard, nil, "no Next card on the summary")
        XCTAssertEqual(session.screen.topClock(nowMs: 2_100_000, onRestScreen: false), TopClock.hidden)
    }

    func testAFinishThatDidNotSaveSaysSoAndIsRetried() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "finishWorkout", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        XCTAssertEqual(session.screen.finishCheck, FinishCheck(notDoneCount: 3, headline: "3 planned sets not done:", notDoneList: "Dumbbell bench press 3"))
        let finish = try XCTUnwrap(session.beginFinish(openedFinishKey(session)))
        session.complete(finish, finish.run(on: store, nowMs: 1_000), nowMs: 1_000)
        XCTAssertTrue(session.screen.finishFailed)
        XCTAssertEqual(session.screen.finishButton, PrimaryButton(label: "Try again", role: .write))
        XCTAssertEqual(session.screen.phase, .logging, "still running")
        fault.set(false)
        let retry = try XCTUnwrap(session.beginFinish(openedFinishKey(session)))
        XCTAssertEqual(retry, finish)
        session.complete(retry, retry.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertEqual(session.screen.durationText, "0:01")
        XCTAssertEqual(session.screen.finishCheck.headline, "3 planned sets not done:")
    }

    func testTheNextCardAfterTheLastSetReadsFinish() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        for (index, reps) in [Int64(10), 9, 8].enumerated() {
            try logSet(session, store, reps: reps, nowMs: 1_000_000 + Int64(index) * 200_000)
        }
        XCTAssertEqual(session.screen.nextCard?.caption, "NEXT · FINISH")
        XCTAssertEqual(session.screen.nextCard?.isFinish, true)
        XCTAssertNil(session.screen.nextCard?.value)
        XCTAssertEqual(session.screen.nextCard?.accessibilityLabel, "Next, finish.")
        XCTAssertEqual(session.screen.finishCheck, FinishCheck(notDoneCount: 0, headline: "3 of 3 sets logged", notDoneList: nil))
        XCTAssertNil(session.screen.logButton)
        XCTAssertFalse(session.screen.restIsOver(nowMs: 2_000_000), "nothing left to log: no REST OVER")
    }
}
