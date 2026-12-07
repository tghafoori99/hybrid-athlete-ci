import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-01b fix round of 3 December (Codex review of `f485c4c`): one test or more per item, host only.
final class WatchFixRoundTests: XCTestCase {
    private func exerciseID(_ session: WatchSession, _ position: Int) throws -> UUID {
        let exercises = session.screen.exercises
        guard exercises.indices.contains(position - 1) else {
            XCTFail("there is no exercise \(position)")
            throw StoreError.invalid("no such exercise")
        }
        return exercises[position - 1].performedExerciseID
    }

    /// Every slot of the workout on screen, as the store holds them.
    private func slotCount(_ store: AppDatabase, _ workoutID: UUID) throws -> Int {
        try store.workoutState(workoutID: workoutID).exercises.reduce(0) { total, exercise -> Int in
            total + exercise.slots.count
        }
    }

    private func liveSetCount(_ store: AppDatabase, _ workoutID: UUID) throws -> Int {
        try store.workoutState(workoutID: workoutID).exercises.reduce(0) { total, exercise -> Int in
            total + exercise.slots.filter { slot -> Bool in slot.live != nil }.count
        }
    }

    private func recorded(_ outcome: WatchOutcome) throws -> SetRecord {
        guard case .recorded(let record) = outcome else {
            XCTFail("not recorded: \(outcome)")
            throw StoreError.invalid("not recorded")
        }
        return record
    }

    // MARK: Item 1. An extra set or warm-up is added and logged in one transaction

    func testAFailedAddAndLogLeavesNothingAfterTheFailureACancelAndAReopenAndItsRetryAddsOnce() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "addAndConfirmSet", fault: fault)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let slots = try slotCount(store, workoutID)
        let operations = try store.pendingOperations().count
        let sets = try liveSetCount(store, workoutID)

        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 1_010_000))
        let shown = try XCTUnwrap(session.screen.current?.key)
        let log = try XCTUnwrap(session.beginLog(shown))
        session.complete(log, log.run(on: store, nowMs: 1_020_000), nowMs: 1_020_000)
        XCTAssertNotNil(session.screen.current?.failure)
        XCTAssertEqual(try slotCount(store, workoutID), slots, "no slot after the failure")
        XCTAssertEqual(try store.pendingOperations().count, operations, "no operation after the failure")
        XCTAssertEqual(try liveSetCount(store, workoutID), sets)

        // Cancel: only the draft goes.
        let cancel = try XCTUnwrap(session.screen.pendingAdd?.cancelKey)
        XCTAssertTrue(session.cancelPendingSet(cancel, nowMs: 1_030_000))
        XCTAssertEqual(try slotCount(store, workoutID), slots, "nothing after Cancel")
        XCTAssertEqual(try store.pendingOperations().count, operations)

        // Reopened: nothing either, and no pending entry.
        let reopened = WatchSession(store: store, plan: .gymA, nowMs: 1_040_000)
        XCTAssertNil(reopened.screen.pendingAdd)
        XCTAssertEqual(try slotCount(store, workoutID), slots, "nothing after reopening")
        XCTAssertEqual(try store.pendingOperations().count, operations)

        // Then chosen again and logged: one slot, one set, two operations, however often it runs.
        fault.set(false)
        XCTAssertTrue(reopened.addPendingSet(reopened.screen.addSetKey, kind: .working, nowMs: 1_050_000))
        let retry = try XCTUnwrap(reopened.beginLog(reopened.screen.current?.key))
        let outcome = retry.run(on: store, nowMs: 1_060_000)
        XCTAssertEqual(retry.run(on: store, nowMs: 1_061_000), outcome)
        reopened.complete(retry, outcome, nowMs: 1_060_000)
        XCTAssertEqual(try slotCount(store, workoutID), slots + 1)
        XCTAssertEqual(try liveSetCount(store, workoutID), sets + 1)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind).suffix(2), [.addSet, .confirmSet])
        XCTAssertEqual(try store.pendingOperations().count, operations + 2)
    }

    // MARK: Item 2. The warm-up rest is worked out in confirmSet; a retry returns its first deadline

    func testTheReturnedStoredAndScheduledWarmUpDeadlinesAgreeAndARetryKeepsTheFirst() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let scheduler = FakeScheduler()
        let session = WatchSession(
            store: store, plan: .gymA, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: 100)
        scheduler.report = { [weak session] request, failure in session?.restAlertScheduleResult(request, failure: failure) }
        try startWorkout(session, store)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        XCTAssertEqual(session.screen.current?.kind, .warmup)

        let log = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        let outcome = log.run(on: store, nowMs: 1_000_000)
        let returned = try recorded(outcome).restDeadlineMs
        session.complete(log, outcome, nowMs: 1_000_000)
        XCTAssertEqual(returned, 1_060_000, "returned: the warm-up rest, 1:00")
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_060_000, "stored")
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [1_060_000], "scheduled")
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_060_000, "shown")
        XCTAssertEqual(session.screen.rest?.restSeconds, 60)

        // "+30 s" and a new warm-up rest: the retry still answers what the first run returned.
        try runCommand(session, session.beginExtendRest(session.screen.extendRestKey), on: store, nowMs: 1_010_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_090_000)
        try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 45, askEffort: false), nowMs: 1_020_000)
        XCTAssertEqual(try recorded(log.run(on: store, nowMs: 1_030_000)).restDeadlineMs, 1_060_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 1_090_000, "the retry changed nothing")

        // A working set rests for its exercise's 2:00; its retry too.
        XCTAssertTrue(session.skipRest(session.screen.skipKey))
        let working = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        let workingOutcome = working.run(on: store, nowMs: 2_000_000)
        session.complete(working, workingOutcome, nowMs: 2_000_000)
        XCTAssertEqual(try recorded(workingOutcome).restDeadlineMs, 2_120_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, 2_120_000)
        XCTAssertEqual(scheduler.alerts.map(\.fireAtMs), [2_120_000])
        XCTAssertEqual(try recorded(working.run(on: store, nowMs: 2_010_000)).restDeadlineMs, 2_120_000)
    }

    // MARK: Item 3. The Finish screen has its own key per presentation

    func testFinishActsOnlyWithTheKeyOfTheFinishScreenOnShow() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "finishWorkout", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)

        // The Finish button only presents; it never finishes.
        let opener = try XCTUnwrap(session.screen.finishKey)
        XCTAssertNil(session.screen.finishConfirmKey)
        XCTAssertNil(session.beginFinish(opener), "the button that presents is not the one that finishes")
        XCTAssertTrue(session.openFinish(opener), "the real first tap")
        let first = try XCTUnwrap(session.screen.finishConfirmKey)
        XCTAssertFalse(session.openFinish(opener), "a replayed first tap")
        XCTAssertEqual(try store.pendingOperations().count, 2, "nothing written")

        // Keep going (or Back) retires it: a replay of the dismissed screen is refused.
        XCTAssertTrue(session.closeFinish(first))
        XCTAssertNil(session.screen.finishConfirmKey)
        XCTAssertNil(session.beginFinish(first))
        XCTAssertFalse(session.closeFinish(first))

        // Presented again: a new key. Its finish fails and is retried with the store's same token,
        // also from a later presentation.
        XCTAssertTrue(session.openFinish(session.screen.finishKey))
        let second = try XCTUnwrap(session.screen.finishConfirmKey)
        XCTAssertNotEqual(second, first)
        XCTAssertNil(session.beginFinish(first))
        fault.set(true)
        let finish = try XCTUnwrap(session.beginFinish(second))
        XCTAssertNil(session.beginFinish(second), "a double tap while it saves")
        XCTAssertFalse(session.closeFinish(second), "Back is off while it saves")
        session.complete(finish, finish.run(on: store, nowMs: 1_100_000), nowMs: 1_100_000)
        XCTAssertTrue(session.screen.finishFailed)
        XCTAssertEqual(session.screen.finishConfirmKey, second, "the screen stays, with Try again")
        XCTAssertTrue(session.closeFinish(second))
        XCTAssertTrue(session.openFinish(session.screen.finishKey))
        let third = try XCTUnwrap(session.screen.finishConfirmKey)
        XCTAssertNil(session.beginFinish(second))
        fault.set(false)
        let retry = try XCTUnwrap(session.beginFinish(third))
        XCTAssertEqual(retry, finish, "the same store token")
        session.complete(retry, retry.run(on: store, nowMs: 1_200_000), nowMs: 1_200_000)
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertNil(session.screen.finishConfirmKey)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind).filter { kind -> Bool in kind == .finishWorkout }.count, 1)
    }

    /// Fix round 3 (c): on the final rest the Next card reads NEXT · FINISH and does nothing; Finish
    /// is the button's. A second tap never replaces the confirmation on show (fix round 2, b).
    func testTheNextCardThatReadsFinishIsAPreviewAndTheFinishButtonPresentsOnce() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        for (index, reps) in [Int64(10), 9, 8].enumerated() {
            try logSet(session, store, reps: reps, nowMs: 1_000_000 + Int64(index) * 200_000)
        }
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertEqual(session.screen.nextCard?.isFinish, true)
        XCTAssertEqual(session.screen.nextCard?.caption, "NEXT · FINISH")
        let button = try XCTUnwrap(session.screen.finishKey)
        XCTAssertTrue(session.openFinish(button))
        let confirm = try XCTUnwrap(session.screen.finishConfirmKey)

        XCTAssertFalse(session.openFinish(button), "the second tap of the same button")
        XCTAssertFalse(session.openFinish(session.screen.finishKey), "nor the Finish button drawn again while it shows")
        XCTAssertEqual(session.screen.finishConfirmKey, confirm, "the confirmation on show is kept")

        // Keep going: the confirmation goes, W3 stays in front, the used key stays refused.
        XCTAssertTrue(session.closeFinish(confirm))
        XCTAssertNil(session.screen.finishConfirmKey)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertFalse(session.openFinish(button), "the used key")
        XCTAssertTrue(session.openFinish(session.screen.finishKey))
        XCTAssertNotEqual(session.screen.finishConfirmKey, confirm, "a new presentation")
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind).filter { kind -> Bool in kind == .finishWorkout }, [])
    }

    // MARK: Fix round 2 (a). "+30 s" acts only on the rest presentation in front

    func testPlusThirtySecondsActsOnlyWhileItsRestIsInFrontAndNothingElseLeavesW3WhileItSaves() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let workoutID = try XCTUnwrap(session.screen.workoutID)

        // After Skip: the key drawn on W3 is refused and none is offered.
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        let afterSkip = try XCTUnwrap(session.screen.extendRestKey)
        let firstDeadline = try XCTUnwrap(session.screen.rest).deadlineMs
        XCTAssertTrue(session.skipRest(session.screen.skipKey))
        XCTAssertNil(session.screen.extendRestKey)
        XCTAssertNil(session.beginExtendRest(afterSkip), "a tap after Skip")
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, firstDeadline, "nothing moved")

        // Closed at zero with the app in front: the same.
        try logSet(session, store, reps: 9, nowMs: 2_000_000)
        let atZero = try XCTUnwrap(session.screen.extendRestKey)
        let secondDeadline = try XCTUnwrap(session.screen.rest).deadlineMs
        _ = session.tickRest(nowMs: secondDeadline, appIsActive: true)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertNil(session.screen.extendRestKey)
        XCTAssertNil(session.beginExtendRest(atZero), "a tap after the rest closed at zero")
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, secondDeadline)

        // Fix round 3 (e, f): with the Next card gone, Skip and Undo are the only ways off W3
        // before zero, and both are refused while "+30 s" saves; its completion keeps W3.
        try logSet(session, store, reps: 8, nowMs: 3_000_000)
        let thirdDeadline = try XCTUnwrap(session.screen.rest).deadlineMs
        let extend = try XCTUnwrap(session.beginExtendRest(session.screen.extendRestKey))
        XCTAssertFalse(session.skipRest(session.screen.skipKey), "Skip while it saves")
        XCTAssertFalse(session.armUndo(session.screen.undoKey, nowMs: 3_005_000), "Undo while it saves")
        XCTAssertTrue(session.screen.showsRest)
        session.complete(extend, extend.run(on: store, nowMs: 3_010_000), nowMs: 3_010_000)
        XCTAssertEqual(try store.restTimer(workoutID: workoutID)?.deadlineMs, thirdDeadline + 30_000, "extended in the store")
        XCTAssertEqual(session.screen.rest?.deadlineMs, thirdDeadline + 30_000)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertNotNil(session.screen.extendRestKey)
    }

    // MARK: Item 4. Undo's arming runs out in the session

    func testAnUndoArmedJustBeforeTheRestEndsIsRefusedAfterItAndAReplayedFirstTapNeverArms() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        XCTAssertEqual(session.screen.rest?.deadlineMs, 1_120_000)

        // Armed a second before the rest ends; the rest screen closes at zero and disarms it.
        let firstTap = try XCTUnwrap(session.screen.undoKey)
        XCTAssertTrue(session.armUndo(firstTap, nowMs: 1_119_000))
        let secondTap = try XCTUnwrap(session.screen.undoConfirmKey)
        _ = session.tickRest(nowMs: 1_120_000, appIsActive: true)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertNil(session.screen.undoConfirmKey, "W3 closed: disarmed")
        XCTAssertNil(session.beginUndo(secondTap, nowMs: 1_121_000))
        XCTAssertFalse(session.armUndo(firstTap, nowMs: 1_121_000), "the replayed first tap")
        XCTAssertNil(session.beginUndo(secondTap, nowMs: 1_121_500))
        XCTAssertEqual(session.screen.loggedSets.count, 1, "nothing voided")

        // The arming itself lasts four seconds.
        try logSet(session, store, reps: 9, nowMs: 2_000_000)
        XCTAssertTrue(session.armUndo(session.screen.undoKey, nowMs: 2_001_000))
        let late = try XCTUnwrap(session.screen.undoConfirmKey)
        XCTAssertNil(session.beginUndo(late, nowMs: 2_005_000), "four seconds after the first tap")
        XCTAssertNil(session.screen.undoConfirmKey, "and disarmed")
        XCTAssertNil(session.beginUndo(late, nowMs: 2_001_500))
        XCTAssertTrue(session.armUndo(session.screen.undoKey, nowMs: 2_010_000))
        let inTime = try XCTUnwrap(session.screen.undoConfirmKey)
        try runCommand(session, session.beginUndo(inTime, nowMs: 2_013_999), on: store, nowMs: 2_014_000)
        XCTAssertEqual(session.screen.loggedSets.count, 1)
        XCTAssertEqual(try store.pendingOperations().map(\.operation.kind).last, .voidSet)
    }

    // MARK: Item 5. Skip and effort act only on the rest in front (the Next card has no key)

    func testSkipAndTheEffortChipsRetireWithTheirRest() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try store.setWatchSettings(WatchSettings(defaultRestSeconds: 120, warmupRestSeconds: 60, askEffort: true), nowMs: 1)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)

        // Skipped: the rest's keys no longer act.
        var skip = try XCTUnwrap(session.screen.skipKey)
        XCTAssertTrue(session.skipRest(skip))
        XCTAssertNil(session.screen.skipKey)
        XCTAssertFalse(session.skipRest(skip), "Skip replayed")

        // Ended at zero with the app in front: the same.
        try logSet(session, store, reps: 8, nowMs: 2_000_000)
        skip = try XCTUnwrap(session.screen.skipKey)
        _ = session.tickRest(nowMs: 2_120_000, appIsActive: true)
        XCTAssertFalse(session.screen.showsRest)
        XCTAssertFalse(session.skipRest(skip), "Skip after the rest ended")

        // Replaced by "+30 s": the old keys no longer act, the new ones do.
        try logSet(session, store, reps: 8, nowMs: 3_000_000)
        skip = try XCTUnwrap(session.screen.skipKey)
        try runCommand(session, session.beginExtendRest(session.screen.extendRestKey), on: store, nowMs: 3_010_000)
        XCTAssertTrue(session.screen.showsRest)
        XCTAssertFalse(session.skipRest(skip), "the key drawn before the extension")
        XCTAssertTrue(session.skipRest(session.screen.skipKey))

        // The effort chips: the last bench set asks; skipped, the chips' key answers nothing.
        try logSet(session, store, reps: 8, nowMs: 4_000_000)
        let question = try XCTUnwrap(session.screen.effortQuestion)
        XCTAssertTrue(session.skipRest(session.screen.skipKey))
        XCTAssertNil(session.screen.effortQuestion)
        XCTAssertNil(session.beginEffort(2, question), "the effort chip replayed after Skip")
        XCTAssertEqual(try loggedSet(session, 3).rir, nil)
    }

    // MARK: Item 6. Setting the crown up is never input; ownership ends its turns

    func testSettingTheCrownUpNeverSetsAMissingWeightAndATurnAfterOwnershipIsRefused() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        var plan = SyntheticPlan.benchPress
        plan.suggestedWeightGrams = nil
        let session = WatchSession(store: store, plan: plan, nowMs: 100)
        try startWorkout(session, store)
        let current = try XCTUnwrap(session.screen.current)
        XCTAssertTrue(current.entry.weightMissing)
        XCTAssertEqual(current.entry.focus, .weight)

        // The view sets the crown to the lowest step (0.5 kg): that is the setup, not a turn.
        let setUp = CrownTurn(value: 0.5, field: .weight, entry: current.key, setUpValue: 0.5, ownsCrown: true)
        XCTAssertFalse(setUp.isInput)
        XCTAssertFalse(session.setCrownValue(setUp))
        XCTAssertTrue(try XCTUnwrap(session.screen.current).entry.weightMissing, "still a dash")
        XCTAssertEqual(session.screen.current?.entry.valueText(.weight), "– –")

        // A turn after the entry stopped owning the crown (swiped to Actions) is refused.
        let away = CrownTurn(value: 1, field: .weight, entry: current.key, setUpValue: 0.5, ownsCrown: false)
        XCTAssertFalse(away.isInput)
        XCTAssertFalse(session.setCrownValue(away))
        XCTAssertTrue(try XCTUnwrap(session.screen.current).entry.weightMissing)

        // A real turn sets the lowest step.
        let turn = CrownTurn(value: 1, field: .weight, entry: current.key, setUpValue: 0.5, ownsCrown: true)
        XCTAssertTrue(turn.isInput)
        XCTAssertTrue(session.setCrownValue(turn))
        XCTAssertFalse(try XCTUnwrap(session.screen.current).entry.weightMissing)
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 500)

        // Reps: a turn to the value the crown was set up to changes nothing; ownership again.
        session.focus(.reps)
        let reps = try XCTUnwrap(session.screen.current)
        XCTAssertFalse(session.setCrownValue(CrownTurn(
            value: Double(reps.entry.reps), field: .reps, entry: reps.key, setUpValue: Double(reps.entry.reps), ownsCrown: true)))
        XCTAssertFalse(session.setCrownValue(CrownTurn(
            value: 11, field: .reps, entry: reps.key, setUpValue: Double(reps.entry.reps), ownsCrown: false)))
        XCTAssertEqual(session.screen.current?.entry.reps, reps.entry.reps)
        XCTAssertTrue(session.setCrownValue(CrownTurn(
            value: 11, field: .reps, entry: reps.key, setUpValue: Double(reps.entry.reps), ownsCrown: true)))
        XCTAssertEqual(session.screen.current?.entry.reps, 11)
    }

    // MARK: Item 7. The rest screen's alert line

    func testTheRestScreenShowsTheSpecificAlertHintOrBuzzMayBeLate() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let plain = WatchSession(store: store, nowMs: 100)
        try startWorkout(plain, store)
        try logSet(plain, store, reps: 10, nowMs: 1_000_000)
        XCTAssertNil(plain.screen.restAlertHint)
        XCTAssertEqual(plain.screen.restNote, "Buzz may be late")

        let denied = WatchSession(
            store: store, alerts: RestAlerts(scheduler: FakeScheduler(), permission: .denied), nowMs: 1_010_000)
        XCTAssertTrue(denied.screen.showsRest)
        XCTAssertEqual(denied.screen.restNote, RestAlerts.deniedHint)

        let scheduler = FakeScheduler()
        scheduler.refuseAdds = "refused by the system"
        let rejected = WatchSession(
            store: store, alerts: RestAlerts(scheduler: scheduler, permission: .granted), nowMs: 1_020_000)
        scheduler.report = { [weak rejected] request, failure in rejected?.restAlertScheduleResult(request, failure: failure) }
        rejected.returnedToForeground(permission: .granted, pending: [], nowMs: 1_030_000)
        let hint = try XCTUnwrap(rejected.screen.restAlertHint)
        XCTAssertTrue(hint.contains("refused by the system"))
        XCTAssertEqual(rejected.screen.restNote, hint)
    }

    // MARK: Item 8. The Next card colours and speaks each field as the entry does

    func testTheNextCardDrawsARestoredChangedDraftPerField() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        session.focus(.reps)
        session.setCrownValue(12)
        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 200))
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 1_000_000)
        XCTAssertTrue(session.screen.showsRest)

        let entry = try XCTUnwrap(session.screen.current).entry
        XCTAssertEqual(entry.reps, 12, "the planned slot's draft, restored")
        let card = try XCTUnwrap(session.screen.nextCard)
        XCTAssertEqual(card.weight?.tone, .suggested)
        XCTAssertEqual(card.reps, NextValue(text: "12", tone: .yours))
        XCTAssertEqual(card.note, "not logged")
        // Fix round 3 (c): a preview says each field as the entry does, without "not logged".
        XCTAssertTrue(card.accessibilityLabel.contains("kilograms per dumbbell, suggested; "))
        XCTAssertTrue(card.accessibilityLabel.hasSuffix("12 reps, changed from 8."))
        XCTAssertFalse(card.accessibilityLabel.contains("not logged"), "a preview, not the entry")
    }

    func testTheNextCardDrawsARestoredFailedDraftPerField() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let store = try folder.failingBeforeCommit("watch", .watch, command: "confirmSet", fault: fault)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store)
        session.focus(.weight)
        session.setCrownValue(30)
        let failed = try XCTUnwrap(session.beginLog(session.screen.current?.key))
        session.complete(failed, failed.run(on: store, nowMs: 900_000), nowMs: 900_000)
        XCTAssertNotNil(session.screen.current?.failure)

        XCTAssertTrue(session.addPendingSet(session.screen.addSetKey, kind: .working, nowMs: 950_000))
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 1_000_000)
        XCTAssertTrue(session.screen.showsRest)

        let entry = try XCTUnwrap(session.screen.current).entry
        XCTAssertEqual(entry.weightGrams, 30_000, "the failed draft, restored")
        let card = try XCTUnwrap(session.screen.nextCard)
        XCTAssertEqual(card.weight, NextValue(text: "30 kg", tone: .yours))
        XCTAssertEqual(card.reps?.tone, .suggested)
        XCTAssertEqual(card.note, "not logged")
        XCTAssertTrue(card.accessibilityLabel.contains("30 kilograms per dumbbell, changed from"))
        XCTAssertTrue(card.accessibilityLabel.hasSuffix(" reps, suggested."))
        XCTAssertFalse(card.accessibilityLabel.contains("not logged"))
    }

    // MARK: Item 9. Add set and Do now act only with their keys, running and finished

    func testAddSetAndDoNowSucceedOnlyWithTheirKeysWhileRunningAndOnTheSummary() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        try startWorkout(session, store)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)

        // Running: a stale Add set or Do now does not move; a fresh one lands on the entry.
        let addKey = try XCTUnwrap(session.screen.addSetKey)
        XCTAssertTrue(session.addPendingSet(addKey, kind: .working, nowMs: 200))
        XCTAssertFalse(session.addPendingSet(addKey, kind: .working, nowMs: 210), "a replayed Add set")
        XCTAssertEqual(session.screen.current?.isPendingAdd, true)
        XCTAssertFalse(session.selectExercise(row, from: row, nowMs: 220), "Do now drawn on another exercise")
        XCTAssertEqual(session.screen.exerciseID, bench)
        XCTAssertTrue(session.selectExercise(row, from: bench, nowMs: 230))
        XCTAssertEqual(session.screen.exerciseID, row)
        XCTAssertEqual(session.screen.current?.performedExerciseID, row)

        // Finished: from the summary's exercise, Add set lands on its entry.
        try logSet(session, store, reps: 10, nowMs: 1_000_000)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 2_000_000)
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertFalse(session.selectExercise(bench, from: row, nowMs: 2_100_000), "drawn for an exercise not on screen")
        XCTAssertTrue(session.selectExercise(bench, from: nil, nowMs: 2_100_000))
        let summaryAdd = try XCTUnwrap(session.screen.addSetKey)
        XCTAssertTrue(session.addPendingSet(summaryAdd, kind: .working, nowMs: 2_110_000))
        XCTAssertFalse(session.addPendingSet(summaryAdd, kind: .working, nowMs: 2_120_000))
        XCTAssertEqual(session.screen.current?.isPendingAdd, true)
        XCTAssertEqual(session.screen.current?.performedExerciseID, bench)
    }

    // MARK: Fix round 2 (c). "Last workout" follows the watch's own finish order

    func testTheLastWorkoutIsTheOneFinishedLastByTheWatchsOwnOrderEvenWhenTheClockWentBack() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, nowMs: 100)
        try startWorkout(session, store, nowMs: 4_000_000)
        let first = try XCTUnwrap(session.screen.workoutID)
        try logSet(session, store, reps: 10, nowMs: 4_100_000)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 5_000_000)
        session.closeSummary(nowMs: 5_100_000)
        XCTAssertEqual(session.screen.lastWorkout?.workoutID, first)

        // The clock went back: the next workout finishes at an earlier wall-clock time.
        try startWorkout(session, store, nowMs: 1_000_000)
        let second = try XCTUnwrap(session.screen.workoutID)
        XCTAssertNotEqual(second, first)
        try logSet(session, store, reps: 9, nowMs: 1_100_000)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 2_000_000)
        session.closeSummary(nowMs: 2_100_000)
        XCTAssertEqual(try store.lastFinishedWorkout()?.workoutID, second)
        XCTAssertEqual(try store.lastFinishedWorkout()?.finishedAtMs, 2_000_000)
        XCTAssertEqual(session.screen.lastWorkout?.workoutID, second, "finished last, though earlier by the clock")
        let relaunched = WatchSession(store: store, nowMs: 2_200_000)
        XCTAssertEqual(relaunched.screen.lastWorkout?.workoutID, second)
    }

    // MARK: Item 10. W1's Last workout row opens the stored summary, still editable

    func testFinishDoneReopenTheLastWorkoutAndCorrectASetWithItsFactsPerExercise() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        let session = WatchSession(store: store, plan: .gymA, nowMs: 100)
        XCTAssertNil(session.screen.lastWorkout, "nothing finished yet")
        try startWorkout(session, store)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        let bench = try exerciseID(session, 1)
        let row = try exerciseID(session, 2)
        try logSet(session, store, reps: 10, nowMs: 1_000_000)   // the bench warm-up
        try logSet(session, store, reps: 8, nowMs: 1_100_000)
        XCTAssertTrue(session.selectExercise(row, from: bench, nowMs: 1_150_000))
        try logSet(session, store, reps: 11, nowMs: 1_200_000)
        try runCommand(session, session.beginFinish(openedFinishKey(session)), on: store, nowMs: 2_000_000)

        func checkFacts() throws {
            let summary = try store.workoutState(workoutID: workoutID).summary
            let rows = session.screen.summaryRows
            XCTAssertEqual(rows.count, 3)
            for (index, exercise) in summary.exercises.enumerated() {
                let volume = exercise.volumeGramReps.map(DisplayText.volume) ?? "no volume for this load"
                XCTAssertEqual(rows[index].facts, "\(exercise.totalReps) reps · \(volume)", "its own reps and volume")
                XCTAssertEqual(rows[index].progression, DisplayText.shortProgression(exercise.progression))
            }
            // Never summed across exercises.
            if let total = summary.volumeGramReps {
                XCTAssertFalse(rows.contains { row -> Bool in row.facts.contains(DisplayText.volume(total)) })
            }
        }
        try checkFacts()

        // Done: Today shows the Last workout row.
        session.closeSummary(nowMs: 2_100_000)
        XCTAssertEqual(session.screen.phase, .start)
        XCTAssertEqual(session.screen.lastWorkout?.workoutID, workoutID)
        XCTAssertEqual(session.screen.lastWorkout?.finishedAtMs, 2_000_000)
        XCTAssertEqual(session.screen.lastWorkoutLine, "Last: Gym A (synthetic)")
        let lastKey = try XCTUnwrap(session.screen.lastWorkoutKey)
        XCTAssertFalse(session.openLastWorkout(nil))

        // Reopened (also after a relaunch): the stored summary.
        let relaunched = WatchSession(store: store, plan: .gymA, nowMs: 2_200_000)
        XCTAssertEqual(relaunched.screen.lastWorkout?.workoutID, workoutID)
        XCTAssertTrue(session.openLastWorkout(lastKey))
        XCTAssertFalse(session.openLastWorkout(lastKey), "a replayed tap")
        XCTAssertEqual(session.screen.phase, .summary)
        XCTAssertEqual(session.screen.workoutID, workoutID)
        try checkFacts()

        // Corrected from there: the workout stays finished and the facts follow.
        let benchSet = try XCTUnwrap(session.screen.loggedSets.first { set -> Bool in
            set.performedExerciseID == bench && set.kind == .working
        })
        session.openEditor(attemptID: benchSet.attemptID)
        session.focus(.reps)
        session.setCrownValue(9)
        try runCommand(session, session.beginCorrect(session.screen.editor?.key), on: store, nowMs: 2_300_000)
        XCTAssertEqual(session.screen.loggedSets.first { set -> Bool in set.attemptID == benchSet.attemptID }?.reps, 9)
        XCTAssertEqual(try store.workoutState(workoutID: workoutID).summary.status, .finished)
        XCTAssertEqual(session.screen.phase, .summary)
        try checkFacts()
        XCTAssertTrue(session.screen.summaryRows[0].facts.hasPrefix("9 reps"))
    }
}
