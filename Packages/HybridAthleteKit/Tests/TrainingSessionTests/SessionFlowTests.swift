import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-01a host tests for the watch's session across exercises and the phone's grouped view: moving
/// between exercises, extra sets and warm-ups, a forgotten set after finishing, "+30 s" and the
/// RIR of a logged set. A real store on Linux and macOS; no SwiftUI, no watch.
final class SessionFlowTests: XCTestCase {
    private func isNotSaved(_ status: SaveStatus?) -> Bool {
        if case .notSaved = status { return true }
        return false
    }

    private func exerciseID(_ session: WatchSession, _ position: Int, file: StaticString = #filePath, line: UInt = #line) throws -> UUID {
        let exercises = session.screen.exercises
        guard exercises.indices.contains(position - 1) else {
            XCTFail("there is no exercise \(position)", file: file, line: line)
            throw StoreError.invalid("no such exercise")
        }
        return exercises[position - 1].performedExerciseID
    }

    func testSeedTokensKeepVersionOneAndGiveEachPlanItsOwn() {
        XCTAssertEqual(WatchSession.seedToken(for: .benchPress), WatchSession.syntheticSeedToken)
        XCTAssertEqual(WatchSession.seedToken(for: .gymA).uuidString, "5EED0000-0000-4000-8000-000000000002")
    }

    // MARK: F2, F1 and F4 through the session: the oracle, logged on the watch, shown on the phone

    func testTheOracleAcrossThreeExercisesOnTheWatchAndThePhone() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        XCTAssertEqual(session.screen.title, "Today: Gym A (synthetic)")
        try startWorkout(session, store)
        XCTAssertEqual(session.screen.exercises.map(\.name), ["Dumbbell bench press", "Dumbbell row", "Dumbbell shoulder press"])
        XCTAssertEqual(session.screen.exercises.map(\.position), [1, 2, 3])
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        let press = try exerciseID(session, 3)

        // Warm-ups come first and are labelled.
        XCTAssertEqual(session.screen.exerciseID, bench)
        var current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.kind, .warmup)
        XCTAssertEqual(current.title, "Warm-up 1 of 1")
        XCTAssertEqual(current.entry.weightGrams, 14_000)
        XCTAssertEqual(current.entry.reps, 10)
        XCTAssertEqual(current.entry.source, .planSuggestion)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        XCTAssertEqual(try loggedSet(session, 0).label, "Warm-up 1")
        current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(session.screen.exerciseID, bench, "the bench still has open sets")
        XCTAssertEqual(current.title, "Set 1 of 3")
        XCTAssertEqual(current.entry.weightGrams, 28_000, "a warm-up never prefills a working set")
        XCTAssertEqual(current.entry.reps, 8)
        XCTAssertEqual(session.screen.totalReps, 0, "a warm-up is never counted")

        // Moving between exercises changes no logged set and keeps an entry the person changed.
        XCTAssertTrue(session.skipRest(session.screen.skipKey))
        session.focus(.reps)
        session.setCrownValue(11)
        XCTAssertEqual(session.screen.current?.entry.reps, 11)
        XCTAssertTrue(session.screen.hasNextExercise)
        XCTAssertFalse(session.screen.hasPreviousExercise)
        XCTAssertTrue(session.nextExercise(from: bench, nowMs: 1_100))
        XCTAssertEqual(session.screen.exerciseID, row)
        XCTAssertEqual(session.screen.current?.title, "Set 1 of 3")
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 26_000)
        XCTAssertEqual(session.screen.current?.entry.reps, 10)
        XCTAssertEqual(session.screen.loggedSets.count, 1)
        XCTAssertEqual(session.screen.nextSet?.exerciseName, "Dumbbell row")
        XCTAssertTrue(session.selectExercise(press, from: row, nowMs: 1_200))
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 18_000)
        XCTAssertFalse(session.screen.hasNextExercise)
        XCTAssertFalse(session.nextExercise(from: press, nowMs: 1_250))
        XCTAssertEqual(session.screen.exerciseID, press, "there is no exercise after the last")
        XCTAssertTrue(session.previousExercise(from: press, nowMs: 1_300))
        XCTAssertTrue(session.previousExercise(from: row, nowMs: 1_400))
        XCTAssertEqual(session.screen.exerciseID, bench)
        XCTAssertEqual(session.screen.current?.entry.reps, 11, "the changed entry came back")
        XCTAssertEqual(session.screen.current?.title, "Set 1 of 3")
        XCTAssertEqual(session.screen.loggedSets.count, 1)

        // While a save runs, the screen does not move.
        session.focus(.reps)
        session.setCrownValue(10)
        let saving = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        XCTAssertFalse(session.nextExercise(from: bench, nowMs: 1_500))
        XCTAssertFalse(session.selectExercise(press, from: bench, nowMs: 1_500))
        XCTAssertEqual(session.screen.exerciseID, bench)
        session.complete(saving, saving.run(on: store, nowMs: 2_000), nowMs: 2_000)
        try logSet(session, store, reps: 9, nowMs: 3_000)
        XCTAssertEqual(session.screen.exerciseID, bench)
        XCTAssertEqual(session.screen.current?.entry.source, .lastLoggedSet)
        try logSet(session, store, reps: 8, nowMs: 4_000)
        // The last open set of the bench is logged: the next exercise comes up.
        XCTAssertEqual(session.screen.exerciseID, row)
        XCTAssertEqual(session.screen.current?.title, "Set 1 of 3")
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 26_000)

        // An extra set on the bench, from the row.
        XCTAssertTrue(session.selectExercise(bench, from: row, nowMs: 4_100))
        XCTAssertNil(session.screen.current, "every bench slot is logged")
        let addKey = try XCTUnwrap(session.screen.addSetKey)
        XCTAssertNil(session.beginAddSet(addKey, kind: .warmup), "the Add set button does not add a warm-up")
        try runCommand(session, session.beginAddSet(addKey), on: store, nowMs: 4_500)
        XCTAssertEqual(session.screen.sideStatus, .saved)
        XCTAssertNil(session.beginAddSet(addKey), "a tap drawn before the slot was added does nothing")
        current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.title, "Set 4 (extra)")
        XCTAssertTrue(current.isExtra)
        XCTAssertEqual(current.entry.weightGrams, 28_000)
        XCTAssertEqual(current.entry.source, .lastLoggedSet)
        try logSet(session, store, reps: 6, nowMs: 5_000)
        XCTAssertEqual(session.screen.exerciseID, row, "on to the next exercise with an open set")

        try logSet(session, store, reps: 10, nowMs: 6_000)
        try logSet(session, store, reps: 10, nowMs: 7_000)
        try logSet(session, store, reps: 9, nowMs: 8_000)
        XCTAssertEqual(session.screen.exerciseID, press)
        try logSet(session, store, reps: 10, nowMs: 9_000)
        try logSet(session, store, reps: 9, nowMs: 10_000)
        XCTAssertEqual(session.screen.current?.title, "Set 3 of 3")
        XCTAssertEqual(session.screen.exercises.map(\.openSlotCount), [0, 0, 1])
        XCTAssertEqual(session.screen.exercises.map(\.loggedPlannedSetCount), [3, 3, 2])
        XCTAssertEqual(session.screen.totalReps, 81)
        XCTAssertEqual(session.screen.volumeGramReps, 4_040_000)
        XCTAssertFalse(session.screen.isComplete)
        let labels = session.screen.loggedSets.map { "\($0.exerciseName): \($0.label)" }
        XCTAssertEqual(labels, [
            "Dumbbell bench press: Warm-up 1", "Dumbbell bench press: Set 1", "Dumbbell bench press: Set 2",
            "Dumbbell bench press: Set 3", "Dumbbell bench press: Set 4 (extra)",
            "Dumbbell row: Set 1", "Dumbbell row: Set 2", "Dumbbell row: Set 3",
            "Dumbbell shoulder press: Set 1", "Dumbbell shoulder press: Set 2",
        ])

        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 11_000)
        XCTAssertEqual(session.screen.phase, .summary)
        let summary = try XCTUnwrap(session.screen.summary)
        XCTAssertEqual(summary.exercises.map(\.totalReps), [33, 29, 19])
        XCTAssertEqual(summary.exercises.map(\.volumeGramReps), [1_848_000, 1_508_000, 684_000])
        XCTAssertEqual(summary.totalReps, 81)
        XCTAssertEqual(summary.volumeGramReps, 4_040_000)
        XCTAssertFalse(summary.isComplete)

        // The phone, from its own store, through the same summary function.
        try sync(store, phone)
        guard case .workout(let card) = PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()) else {
            return XCTFail("the phone shows no workout")
        }
        XCTAssertTrue(card.isFinished)
        XCTAssertEqual(card.totalReps, 81)
        XCTAssertEqual(card.volumeGramReps, 4_040_000)
        XCTAssertNil(card.volumeText, "never shown over different exercises")
        XCTAssertFalse(card.isWorkoutComplete)
        XCTAssertEqual(card.completeness, .complete)
        XCTAssertEqual(card.exercises.map(\.name), ["Dumbbell bench press", "Dumbbell row", "Dumbbell shoulder press"])
        XCTAssertEqual(card.exercises.map(\.totalReps), [33, 29, 19])
        XCTAssertEqual(card.exercises.map(\.volumeGramReps), [1_848_000, 1_508_000, 684_000])
        XCTAssertEqual(card.exercises.map(\.isComplete), [true, true, false])
        XCTAssertEqual(card.exercises[0].warmups.map(\.label), ["Warm-up 1"])
        XCTAssertEqual(card.exercises[0].warmups.map(\.isWarmup), [true])
        XCTAssertEqual(card.exercises[0].sets.map(\.label), ["Set 1", "Set 2", "Set 3", "Set 4 (extra)"])
        XCTAssertEqual(card.exercises[0].progressText, "3 of 3 planned sets · 1 extra")
        XCTAssertEqual(card.exercises[2].progressText, "2 of 3 planned sets")
        XCTAssertEqual(card.sets.count, 9, "working sets only; the warm-up is listed in its exercise")
    }

    // MARK: F3. A forgotten set and a correction after finishing

    func testAForgottenSetIsAddedAndLoggedFromTheSummaryWithoutARest() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 10, nowMs: 2_000)
        let row = try exerciseID(session, 2)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertNil(session.screen.exerciseID)
        XCTAssertNil(session.screen.current)
        XCTAssertNil(session.screen.finishKey)
        XCTAssertNil(session.beginFinish(nil))

        // Pick the row, log its first set: saved, no rest, still finished.
        XCTAssertTrue(session.selectExercise(row, from: nil, nowMs: 4_000))
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertEqual(session.screen.current?.title, "Set 1 of 3")
        let feedback = try logSet(session, store, reps: 12, nowMs: 5_000)
        XCTAssertEqual(feedback.haptic, .success)
        XCTAssertEqual(session.screen.status, .saved)
        XCTAssertEqual(session.screen.phase, .summary, "the workout stays finished")
        XCTAssertNil(session.screen.rest)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertNil(try store.restTimer(workoutID: try XCTUnwrap(session.screen.workoutID)))
        XCTAssertFalse(session.tickRest(nowMs: 200_000, appIsActive: true))
        XCTAssertEqual(session.screen.summary?.exercises[1].sets.map(\.reps), [12])
        XCTAssertEqual(session.screen.summary?.status, .finished)

        // An extra set after finishing, added and logged.
        try runCommand(session, session.beginAddSet(session.screen.addSetKey), on: store, nowMs: 6_000)
        XCTAssertEqual(session.screen.current?.title, "Set 4 (extra)", "the entry moves to the slot just added")
        XCTAssertTrue(session.closeExercise(from: session.screen.exerciseID, nowMs: 6_100))
        XCTAssertNil(session.screen.exerciseID)
        XCTAssertNil(session.screen.current)

        // A correction of the RIR alone, from the summary.
        let logged = try loggedSet(session, 1)
        session.openEditor(attemptID: logged.attemptID)
        let editorKey = try XCTUnwrap(session.screen.editor?.key)
        XCTAssertFalse(session.setEditorRIR(11, editor: editorKey), "outside 0 to 10")
        XCTAssertTrue(session.setEditorRIR(3, editor: editorKey))
        XCTAssertEqual(session.screen.editor?.values, SetValues(weightGrams: logged.weightGrams, reps: logged.reps, rir: 3))
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 7_000)
        XCTAssertNil(session.screen.editor)
        let stored = try XCTUnwrap(try store.summary(workoutID: try XCTUnwrap(session.screen.workoutID)).exercises[0].sets.first)
        XCTAssertEqual(stored.rir, 3)
        XCTAssertEqual(stored.reps, logged.reps)
        XCTAssertEqual(stored.weightGrams, logged.weightGrams)
        XCTAssertEqual(session.screen.summary?.exercises[0].sets.first?.rir, 3, "the summary shows it at once")

        XCTAssertEqual(
            try store.pendingOperations().map(\.operation.kind).suffix(4),
            [.finishWorkout, .confirmSet, .addSet, .correctSet])
        try sync(store, phone)
        XCTAssertTrue(try store.pendingOperations().isEmpty)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        XCTAssertEqual(try phone.summary(workoutID: workoutID), try store.summary(workoutID: workoutID))

        session.closeSummary(nowMs: 8_000)
        XCTAssertEqual(session.screen.phase, .start)
    }

    func testTheEditorWritesTheStoredRIRUnlessThePersonSetsIt() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        let logged = try loggedSet(session, 0)
        session.openEditor(attemptID: logged.attemptID)
        XCTAssertNil(session.screen.editor?.rir)
        let editorKey = try XCTUnwrap(session.screen.editor?.key)
        XCTAssertTrue(session.setEditorRIR(2, editor: editorKey))
        XCTAssertTrue(session.setEditorRIR(nil, editor: editorKey))
        XCTAssertEqual(session.screen.editor?.rirEdited, false, "set back to what is stored")
        XCTAssertTrue(session.setEditorRIR(4, editor: editorKey))
        let command = try XCTUnwrap(session.beginCorrect(session.screen.editor?.key))
        XCTAssertFalse(session.setEditorRIR(5, editor: editorKey), "not while the save runs")
        session.complete(command, command.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertEqual(try loggedSet(session, 0).rir, 4)
        XCTAssertEqual(try loggedSet(session, 0).reps, 10)
        XCTAssertFalse(session.setEditorRIR(1, editor: editorKey), "no editor is open")
    }

    // MARK: F1. Add set: one token per tap, kept for a retry

    func testAFailedAddSetKeepsItsTokenAndDoesNotDisturbTheEntry() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "addSet", fault: fault)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let current = session.screen.current
        let key = try XCTUnwrap(session.screen.addSetKey)
        let failed = try XCTUnwrap(session.beginAddSet(key))
        XCTAssertNil(session.beginAddSet(key), "a second tap while saving is ignored")
        XCTAssertNil(session.beginLog(session.screen.current?.key))
        let feedback = session.complete(failed, failed.run(on: store, nowMs: 1_000), nowMs: 1_000)
        XCTAssertEqual(feedback.haptic, .failure)
        XCTAssertTrue(isNotSaved(session.screen.sideStatus))
        XCTAssertEqual(session.screen.status, .idle, "the set entry is not affected")
        XCTAssertEqual(session.screen.current, current)

        fault.set(false)
        let retry = try XCTUnwrap(session.beginAddSet(key))
        XCTAssertEqual(retry, failed, "the retry is the same command with the same token")
        session.complete(retry, retry.run(on: store, nowMs: 2_000), nowMs: 2_000)
        XCTAssertEqual(session.screen.sideStatus, .saved)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind), [.startWorkout, .addSet])
        XCTAssertEqual(session.screen.current?.title, "Set 4 (extra)", "the entry moves to the slot just added")

        try runCommand(session, session.beginAddSet(session.screen.addWarmupKey, kind: .warmup), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.current?.title, "Warm-up 2 (extra)")
        try logSet(session, store, reps: 10, nowMs: 4_000)
        XCTAssertEqual(session.screen.savedText, "Dumbbell bench press · Warm-up 2 (extra) saved")
        XCTAssertEqual(session.screen.current?.title, "Warm-up 1 of 1", "warm-ups before working sets")
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 14_000)
        XCTAssertEqual(session.screen.nextSet?.isWarmup, true)
        XCTAssertEqual(session.screen.nextSet?.text, "Next: Dumbbell bench press · warm-up 1 of 1 · 14 kg × 10 (suggested)")
    }

    // MARK: F6. "+30 s"

    func testPlusThirtySecondsMovesTheStoredRestOnceAndItsAlertWithIt() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = WatchSession(
            store: store, plan: .gymA, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: 100)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        try startWorkout(session, store)
        XCTAssertNil(session.screen.extendRestKey, "no rest yet")
        XCTAssertNil(session.beginExtendRest(nil))
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_060_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_060_000])

        let key = try XCTUnwrap(session.screen.extendRestKey)
        let command = try XCTUnwrap(session.beginExtendRest(key))
        XCTAssertEqual(scheduler.alerts, [], "the alert is withdrawn before the rest moves")
        XCTAssertNil(session.beginExtendRest(key), "a second tap while saving is ignored")
        session.complete(command, command.run(on: store, nowMs: 1_010_000), nowMs: 1_010_000)
        XCTAssertEqual(session.screen.sideStatus, .saved)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_090_000)
        XCTAssertEqual(session.screen.rest?.restSeconds, 90)
        XCTAssertTrue(session.screen.showsRest)
        let rest = try XCTUnwrap(session.screen.rest)
        XCTAssertEqual(scheduler.alerts, [ScheduledRestAlert(rest: rest.key)], "handed over again for the new end")
        XCTAssertEqual(try store.restTimer(workoutID: try XCTUnwrap(session.screen.workoutID))?.deadlineMs, 1_090_000)
        XCTAssertNil(session.beginExtendRest(key), "drawn for the rest before it moved")

        // A second "+30 s" is a new command.
        try runCommand(session, session.beginExtendRest(session.screen.extendRestKey), on: store, nowMs: 1_020_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_120_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_120_000])

        // A relaunch reads the extended rest from the store.
        let reopened = try AppDatabase(path: folder.path("watch"), role: .watch, nowMs: 2)
        let relaunched = WatchSession(store: reopened, plan: .gymA, nowMs: 1_030_000)
        XCTAssertEqual(relaunched.screen.rest?.deadlineMs, 1_120_000)
        XCTAssertEqual(relaunched.screen.rest?.restSeconds, 120)
        XCTAssertTrue(relaunched.screen.showsRest)

        // A skipped rest is not extended.
        session.skipRest(session.screen.skipKey)
        XCTAssertNil(session.screen.extendRestKey)
        XCTAssertNil(session.beginExtendRest(session.screen.extendRestKey))
    }

    func testPlusThirtySecondsForARestThatChangedMeanwhileIsRefusedAndTheAlertComesBack() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = WatchSession(
            store: store, plan: .gymA, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: 100)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let command = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        // Another writer of this store moved the rest on before the command ran.
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        let rest = try XCTUnwrap(session.screen.rest)
        _ = try store.extendRest(
            token: UUID(), workoutID: workoutID, attemptID: rest.attemptID, deadlineMs: rest.deadlineMs, nowMs: 1_001_000)
        let feedback = session.complete(command, command.run(on: store, nowMs: 1_002_000), nowMs: 1_002_000)
        XCTAssertEqual(feedback.haptic, .failure)
        XCTAssertTrue(isNotSaved(session.screen.sideStatus))
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_090_000, "the store's rest, read again")
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_090_000], "the alert follows the stored rest")
    }

    // MARK: Fix round, 2 Dec

    /// "+ Set" moves the entry to the slot it added, so the next Log fills it; the entry the
    /// person left on the planned slot is kept, with its token, and comes back after. Two of three
    /// planned sets and one extra, the same on the watch and the phone.
    func testAddSetMovesTheEntryToTheNewSlotAndKeepsThePlannedSlotsDraft() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        XCTAssertTrue(session.selectExercise(row, from: bench, nowMs: 200))
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 10, nowMs: 2_000)
        XCTAssertEqual(session.screen.current?.title, "Set 3 of 3")
        session.focus(.reps)
        session.setCrownValue(7)
        let planned = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(planned.entry.reps, 7)

        try runCommand(session, session.beginAddSet(session.screen.addSetKey), on: store, nowMs: 2_500)
        let extra = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(extra.title, "Set 4 (extra)")
        XCTAssertTrue(extra.isExtra)
        XCTAssertNotEqual(extra.key, planned.key)
        XCTAssertEqual(session.screen.nextSet?.text, "Next: Dumbbell row · set 4 (extra) · 26 kg × 10 (suggested)")
        try logSet(session, store, reps: 12, nowMs: 3_000)
        XCTAssertEqual(session.screen.savedText, "Dumbbell row · Set 4 (extra) saved")

        // Back on the planned slot, with the entry the person left there and its token.
        XCTAssertEqual(session.screen.exerciseID, row)
        XCTAssertEqual(session.screen.current?.occurrenceID, planned.occurrenceID)
        XCTAssertEqual(session.screen.current?.title, "Set 3 of 3")
        XCTAssertEqual(session.screen.current?.entry.reps, 7)
        XCTAssertEqual(session.screen.current?.key, planned.key)
        let extraRow = try loggedSet(session, 2)
        XCTAssertEqual(extraRow.label, "Set 4 (extra)")
        session.openEditor(attemptID: extraRow.attemptID)
        XCTAssertEqual(session.screen.editor?.title, "Dumbbell row · Set 4 (extra)")
        session.closeEditor()

        let workoutID = try XCTUnwrap(session.screen.workoutID)
        let onWatch = try store.summary(workoutID: workoutID).exercises[1]
        XCTAssertEqual(onWatch.loggedPlannedSetCount, 2)
        XCTAssertEqual(onWatch.sets.map(\.reps), [10, 10, 12])
        XCTAssertEqual(onWatch.extraSets.map(\.reps), [12])
        XCTAssertFalse(onWatch.isComplete)
        try sync(store, phone)
        XCTAssertEqual(try phone.summary(workoutID: workoutID), try store.summary(workoutID: workoutID))
        guard case .workout(let card) = PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()) else {
            return XCTFail("the phone shows no workout")
        }
        XCTAssertEqual(card.exercises[1].sets.map(\.label), ["Set 1", "Set 2", "Set 4 (extra)"])
        XCTAssertEqual(card.exercises[1].progressText, "2 of 3 planned sets · 1 extra")
        XCTAssertFalse(card.exercises[1].isComplete)
    }

    /// Fix round 2, item 4. The planned slot's Log failed; "+ Set" moves the entry to the slot it
    /// added and that set is saved. Back on the planned slot, its values, its token and its own
    /// failure are shown again, and the retry commits that entry.
    func testThePlannedSlotsFailureComesBackAfterAnExtraSetIsSaved() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "confirmSet", fault: fault)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        XCTAssertTrue(session.selectExercise(row, from: bench, nowMs: 200))
        try logSet(session, store, reps: 10, nowMs: 1_000)
        try logSet(session, store, reps: 10, nowMs: 2_000)
        XCTAssertEqual(session.screen.current?.title, "Set 3 of 3")
        fault.set(true)
        try logSet(session, store, reps: 7, nowMs: 2_200)
        XCTAssertTrue(isNotSaved(session.screen.status))
        let planned = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(planned.entry.reps, 7)
        fault.set(false)

        try runCommand(session, session.beginAddSet(session.screen.addSetKey), on: store, nowMs: 2_500)
        XCTAssertEqual(session.screen.current?.title, "Set 4 (extra)")
        XCTAssertFalse(isNotSaved(session.screen.status), "the new slot has no failure of its own")
        try logSet(session, store, reps: 12, nowMs: 3_000)

        XCTAssertEqual(session.screen.current?.occurrenceID, planned.occurrenceID)
        XCTAssertEqual(session.screen.current?.key, planned.key)
        XCTAssertEqual(session.screen.current?.entry.reps, 7)
        // F3-01a carry-over (Codex's final check): the rest screen in front keeps the extra set's
        // "Saved" and its Undo; the planned slot's failure shows on its own entry only.
        XCTAssertTrue(session.screen.showsRest, "the extra set's rest is in front")
        XCTAssertEqual(session.screen.status, .saved)
        XCTAssertEqual(session.screen.restStatus, StateLine(icon: .logged, text: "Set 4 saved", tone: .saved))
        XCTAssertTrue(session.screen.canUndo)
        XCTAssertEqual(session.screen.undoKey?.target, try loggedSet(session, 2).attemptID, "Undo is the extra set's")
        XCTAssertNotNil(session.screen.current?.failure, "its Log is still not saved")
        XCTAssertEqual(
            session.screen.entryStateLine,
            StateLine(icon: .warning, text: "Not saved · numbers kept", tone: .failed))
        XCTAssertEqual(session.screen.logButton, PrimaryButton(label: "Try again", role: .write))
        XCTAssertTrue(session.skipRest(session.screen.skipKey))
        XCTAssertEqual(session.screen.entryStateLine?.text, "Not saved · numbers kept", "shown where its entry is")
        try runCommand(session, session.beginLog(planned.key), on: store, nowMs: 4_000)
        XCTAssertNil(session.screen.current?.failure)
        XCTAssertEqual(session.screen.status, .saved)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        let onWatch = try store.summary(workoutID: workoutID).exercises[1]
        XCTAssertEqual(onWatch.loggedPlannedSetCount, 3)
        XCTAssertEqual(onWatch.sets.map(\.reps).sorted(), [7, 10, 10, 12])
        XCTAssertEqual(onWatch.extraSets.map(\.reps), [12])
    }

    /// Fix round 2, item 6. "Back to summary" carries the exercise it was drawn on: once another
    /// is on screen, or none, the tap does nothing.
    func testBackToSummaryIsRefusedOnceAnotherExerciseIsShown() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        try logSet(session, store, reps: 10, nowMs: 1_000)
        XCTAssertFalse(session.closeExercise(from: bench, nowMs: 1_500), "only on the summary")
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 3_000)
        XCTAssertEqual(session.screen.phase, .summary)

        XCTAssertTrue(session.selectExercise(row, from: nil, nowMs: 4_000))
        // Drawn on the row; the bench is on screen by the time it lands.
        XCTAssertTrue(session.selectExercise(bench, from: row, nowMs: 4_100))
        XCTAssertFalse(session.closeExercise(from: row, nowMs: 4_200), "drawn on the row")
        XCTAssertFalse(session.closeExercise(from: nil, nowMs: 4_200))
        XCTAssertEqual(session.screen.exerciseID, bench)
        XCTAssertTrue(session.closeExercise(from: bench, nowMs: 4_300))
        XCTAssertNil(session.screen.exerciseID)
        XCTAssertFalse(session.closeExercise(from: bench, nowMs: 4_400), "a second tap of the same button")
    }

    /// While "+30 s" runs, Skip is not offered and a Skip tap does nothing: it would silence the
    /// deadline the extension is replacing. Afterwards the extended rest is the one on screen.
    func testSkipIsRefusedWhilePlusThirtySecondsRuns() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = WatchSession(
            store: store, plan: .gymA, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: 100)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let drawnSkip = try XCTUnwrap(session.screen.skipKey)

        // "+30 s" starts; its completion is held.
        let command = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        XCTAssertNil(session.screen.skipKey, "Skip is not offered while +30 s runs")
        session.skipRest(drawnSkip)
        XCTAssertFalse(session.screen.restSkipped)
        session.reload(nowMs: 1_005_000)
        XCTAssertNil(session.screen.skipKey, "a read of the store meanwhile does not offer it again")
        session.skipRest(drawnSkip)
        XCTAssertFalse(session.screen.restSkipped)

        session.complete(command, command.run(on: store, nowMs: 1_010_000), nowMs: 1_010_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_090_000)
        XCTAssertFalse(session.screen.restSkipped, "the extended rest still runs")
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_090_000], "and still buzzes")
        session.skipRest(drawnSkip)
        XCTAssertFalse(session.screen.restSkipped, "drawn for the rest before it moved")
        session.skipRest(try XCTUnwrap(session.screen.skipKey))
        XCTAssertTrue(session.screen.restSkipped)
    }

    /// Next, previous and go-to-exercise carry the exercise on screen when they were drawn, and
    /// the editor's RIR the editor's key: a tap replayed after the screen moved on does nothing.
    func testMovingBetweenExercisesAndTheEditorsRIRRefuseATapDrawnForWhatIsNoLongerShown() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        let press = try exerciseID(session, 3)

        XCTAssertTrue(session.nextExercise(from: bench, nowMs: 200))
        XCTAssertEqual(session.screen.exerciseID, row)
        XCTAssertFalse(session.nextExercise(from: bench, nowMs: 300), "Next drawn on the bench")
        XCTAssertFalse(session.previousExercise(from: press, nowMs: 300), "Previous drawn on the press")
        XCTAssertFalse(session.selectExercise(press, from: bench, nowMs: 300), "a pick drawn on the bench")
        XCTAssertFalse(session.nextExercise(from: nil, nowMs: 300))
        XCTAssertEqual(session.screen.exerciseID, row)

        // The automatic move after the last open set makes a tap drawn before it late.
        XCTAssertTrue(session.previousExercise(from: row, nowMs: 400))
        XCTAssertEqual(session.screen.exerciseID, bench)
        for (index, reps) in [Int64(10), 10, 9, 8].enumerated() {
            try logSet(session, store, reps: reps, nowMs: 1_000 + Int64(index) * 1_000)
        }
        XCTAssertEqual(session.screen.exerciseID, row, "on to the next exercise with an open set")
        XCTAssertFalse(session.selectExercise(press, from: bench, nowMs: 5_000))
        XCTAssertEqual(session.screen.exerciseID, row)

        // A RIR drawn on one editor never lands on another, nor on the same set's editor opened again.
        let first = try loggedSet(session, 1)
        let second = try loggedSet(session, 2)
        session.openEditor(attemptID: first.attemptID)
        XCTAssertEqual(session.screen.editor?.title, "Dumbbell bench press · Set 1")
        let firstKey = try XCTUnwrap(session.screen.editor?.key)
        session.closeEditor()
        session.openEditor(attemptID: second.attemptID)
        XCTAssertFalse(session.setEditorRIR(4, editor: firstKey))
        XCTAssertFalse(session.setEditorRIR(4, editor: nil))
        XCTAssertEqual(session.screen.editor?.rirEdited, false)
        session.closeEditor()
        session.openEditor(attemptID: first.attemptID)
        XCTAssertFalse(session.setEditorRIR(4, editor: firstKey))
        XCTAssertEqual(session.screen.editor?.rirEdited, false)
        XCTAssertTrue(session.setEditorRIR(4, editor: session.screen.editor?.key))
        XCTAssertEqual(session.screen.editor?.rir, 4)
    }
}
