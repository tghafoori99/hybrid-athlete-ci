import Foundation
import GRDB
import XCTest
import TrainingSession
@testable import TrainingStore

/// F3-03, scope 1 and guarantee S6: the suggestion from the last time. Synthetic data; Linux and
/// macOS; no device.
final class LastTimeTests: XCTestCase {
    private let press = SyntheticExercise(
        exerciseKey: "press", equipmentKey: "two-dumbbells", workingSets: 3, repTargetLow: 8, repTargetHigh: 10,
        suggestedWeightGrams: nil, suggestedReps: nil)

    private func plan(_ exercises: [SyntheticExercise], version: Int64 = 5) -> SyntheticPlan {
        SyntheticPlan(programmeVersion: version, sessionName: "Day", exercises: exercises)
    }

    /// One workout of `exercise`, with a set per value, finished.
    @discardableResult
    private func history(
        _ store: AppDatabase, _ exercise: SyntheticExercise, _ sets: [SetValues], version: Int64 = 1, nowMs: Int64 = 100,
        before finish: (StartedWorkout, [SetRecord]) throws -> Void = { _, _ in }
    ) throws -> [SetRecord] {
        let seeded = try store.seedSyntheticPlan(token: UUID(), plan: plan([exercise], version: version))
        let started = try store.startWorkout(token: UUID(), plannedSessionID: seeded.plannedSessionID, nowMs: nowMs)
        let slots = started.exercises[0].slots.filter { slot -> Bool in slot.kind == .working }
        var records: [SetRecord] = []
        for (index, values) in sets.enumerated() {
            records.append(try store.confirmSet(
                token: UUID(), occurrenceID: slots[index].occurrenceID, values: values, nowMs: nowMs + 1))
        }
        try finish(started, records)
        _ = try store.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: nowMs + 2)
        return records
    }

    private func values(_ kilograms: Int64, _ reps: Int64, rir: Int64? = nil) -> SetValues {
        SetValues(weightGrams: kilograms * 1000, reps: reps, rir: rir)
    }

    private func begin(_ store: AppDatabase, _ exercise: SyntheticExercise) throws -> WatchSession {
        let session = WatchSession(store: store, plan: plan([exercise], version: 9), nowMs: 10_000)
        try startWorkout(session, store, nowMs: 10_000)
        return session
    }

    func testTheFirstSetStartsFromTheFirstSetOfLastTimeAndIsNotLogged() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, press, [values(30, 8), values(26, 12), values(24, 11)])
        let session = try begin(store, press)
        let current = try XCTUnwrap(session.screen.current)
        XCTAssertEqual(current.entry.values, values(30, 8))
        XCTAssertEqual(current.entry.source, .lastTime)
        XCTAssertTrue(current.entry.isSuggestion)
        XCTAssertEqual(current.entry.tone(.weight), .suggested)
        XCTAssertEqual(session.screen.entryStateLine?.text, "From last time · not logged")
        XCTAssertEqual(session.screen.logButton?.isEnabled, true, "one tap logs it unchanged")
        XCTAssertEqual(session.screen.loggedSets, [], "a suggestion is not a set")
    }

    /// The statements a store runs.
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ text: String) {
            lock.lock()
            list.append(text)
            lock.unlock()
        }
        func all() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return list
        }
    }

    /// S9: one tap stores the suggestion as it is, once, and reads nothing about undo, the time limit
    /// or changes before its haptic.
    func testOneTapLogsTheSuggestionUnchangedAndReadsNothingMore() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, press, [values(30, 8), values(26, 12), values(24, 11)])
        for changes in [false, true] {
            let start: Int64 = changes ? 30_000 : 10_000
            if changes {
                let workoutID = try XCTUnwrap(try store.activeWorkoutID())
                _ = try store.finishWorkout(token: UUID(), workoutID: workoutID, nowMs: 20_000)
            }
            let exercises = changes ? [press, SyntheticExercise(exerciseKey: "other")] : [press]
            let session = WatchSession(store: store, plan: plan(exercises, version: changes ? 11 : 9), nowMs: start)
            try startWorkout(session, store, nowMs: start)
            if changes {
                XCTAssertTrue(session.openSwap(session.screen.exercises[1].performedExerciseID))
                try runCommand(session, session.beginSkip(session.screen.swapMenu?.key), on: store, nowMs: start + 500)
                XCTAssertNotNil(session.screen.changeUndo)
            }
            let offered = try XCTUnwrap(session.screen.current).entry.values
            XCTAssertEqual(session.screen.current?.entry.source, .lastTime)
            let statements = Statements()
            try store.dbQueue.writeWithoutTransaction { db -> Void in
                db.trace { event in statements.add("\(event)") }
            }
            let feedback = try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: start + 1_000)
            try store.dbQueue.writeWithoutTransaction { db -> Void in db.trace(nil) }
            XCTAssertEqual(feedback.haptic, .success)

            let stored = try store.summary(workoutID: try XCTUnwrap(session.screen.workoutID)).exercises[0].sets
            XCTAssertEqual(stored.count, 1)
            XCTAssertEqual(stored.first?.weightGrams, offered.weightGrams)
            XCTAssertEqual(stored.first?.reps, offered.reps)
            let ran = statements.all()
            XCTAssertEqual(ran.filter { text -> Bool in text.contains("INSERT INTO set_attempt") }.count, 1)
            XCTAssertFalse(ran.contains { text -> Bool in text.contains("JOIN operation_outbox made") }, "undo is not read")
            XCTAssertEqual(
                ran.filter { text -> Bool in text.contains("SELECT body FROM workout_change") }.count, changes ? 2 : 0,
                "once for the screen and once for the rest alert, which read the workout before F3-03 too; none without changes")
            XCTAssertNil(session.screen.changeUndo)
        }
    }

    /// A lighter weight than one step of today is offered and stored as it was lifted.
    func testTheWeightOfferedIsExactlyTheStoredOneWhateverTheStep() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, press, [SetValues(weightGrams: 100, reps: 8)])
        let session = try begin(store, press)
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 100)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 11_000)
        XCTAssertEqual(try loggedSet(session, 0).weightGrams, 100)
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 100, "and for the next set")
        session.focus(.weight)
        session.setCrownValue(0.5)
        XCTAssertEqual(session.screen.current?.entry.weightGrams, 500, "the step counts from the first turn")
    }

    func testTheWeightJustLoggedLeadsAndTheRepsFollowLastTime() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, press, [values(30, 10), values(26, 9)])
        let session = try begin(store, press)
        session.focus(.weight)
        session.setCrownValue(32)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 11_000)
        XCTAssertEqual(session.screen.current?.entry.values, values(32, 9), "today's weight, set 2's reps")
        XCTAssertEqual(session.screen.entryStateLine?.text, "Suggested · not logged")
        try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 12_000)
        XCTAssertEqual(session.screen.current?.entry.values, values(32, 9), "there was no set 3: its last one")
        XCTAssertEqual(session.screen.entryStateLine?.text, "Same as set 2 · not logged")
    }

    func testCorrectedValuesCountAndRemovedSetsDoNot() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, press, [values(50, 5), values(30, 8)]) { _, records in
            _ = try store.voidSet(token: UUID(), attemptID: records[0].attemptID, expectedRevision: 1, nowMs: 102)
            _ = try store.correctSet(
                token: UUID(), attemptID: records[1].attemptID, expectedRevision: 1, values: self.values(28, 9), nowMs: 102)
        }
        XCTAssertEqual(try begin(store, press).screen.current?.entry.values, values(28, 9))
    }

    /// S6: nothing comes from another exercise, machine, convention or number of implements.
    func testNothingComesFromAnotherExerciseEquipmentOrConvention() throws {
        var exercise = press
        exercise.exerciseKey = "other"
        var equipment = press
        equipment.equipmentKey = "machine"
        var convention = press
        convention.loadConvention = .machineStack
        var implements = press
        implements.implementCount = 1
        for (name, other) in [("exercise", exercise), ("equipment", equipment), ("convention", convention), ("implements", implements)] {
            let folder = try StoreFolder()
            let store = try folder.open("watch", .watch)
            try history(store, other, [values(60, 8)])
            let session = try begin(store, press)
            XCTAssertEqual(session.screen.current?.entry.weightMissing, true, name)
            XCTAssertEqual(session.screen.entryStateLine?.text, "No history here · set weight", name)
            XCTAssertEqual(session.screen.logButton?.isEnabled, false, name)
        }
    }

    func testLastMeansFinishedLastWhateverTheClockSays() throws {
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, press, [values(30, 8)], version: 1, nowMs: 5_000)
        try history(store, press, [values(32, 8)], version: 2, nowMs: 1_000)
        // Nothing logged: not a last time.
        try history(store, press, [], version: 3, nowMs: 7_000)
        XCTAssertEqual(try begin(store, press).screen.current?.entry.values, values(32, 8))
    }

    func testMoreWeightIsOnlyAHintOfOneStepAndOnlyWhenTheCodesAllowIt() throws {
        let allowed = [values(30, 10, rir: 2), values(30, 10, rir: 3), values(30, 10, rir: 2)]
        let unknownEffort = [values(30, 10), values(30, 10), values(30, 10)]
        for (sets, text) in [(allowed, "Maybe +0.5 kg · not logged"), (unknownEffort, "From last time · not logged")] {
            let folder = try StoreFolder()
            let store = try folder.open("watch", .watch)
            try history(store, press, sets)
            let session = try begin(store, press)
            XCTAssertEqual(session.screen.current?.entry.weightGrams, 30_000, "never filled in")
            XCTAssertEqual(session.screen.entryStateLine?.text, text)
            try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: 11_000)
            XCTAssertNil(session.screen.current?.maybeStepGrams, "the set just logged leads")
        }
    }

    func testAWarmUpNeverTakesOrGivesAWorkingSet() throws {
        var exercise = press
        exercise.warmupSets = 1
        let folder = try StoreFolder()
        let store = try folder.open("watch", .watch)
        try history(store, exercise, []) { started, _ in
            _ = try store.confirmSet(
                token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: self.values(15, 10), nowMs: 101)
        }
        XCTAssertEqual(try begin(store, press).screen.current?.entry.weightMissing, true, "only a warm-up was logged")
        let second = try StoreFolder()
        let other = try second.open("watch", .watch)
        try history(other, exercise, [values(30, 8)])
        XCTAssertEqual(try begin(other, exercise).screen.current?.kind, .warmup)
        XCTAssertNotEqual(try running(other).entry.source, .lastTime)
    }

    /// The entry of the workout already running on `store`.
    private func running(_ store: AppDatabase) throws -> CurrentSet {
        try XCTUnwrap(WatchSession(store: store, plan: plan([press], version: 9), nowMs: 12_000).screen.current)
    }
}
