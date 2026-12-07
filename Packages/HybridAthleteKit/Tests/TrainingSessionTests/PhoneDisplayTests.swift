import Foundation
import XCTest
import TrainingSession
@testable import TrainingStore

/// A5: the phone shows only numbers from its own store, says when nothing has arrived, and marks a
/// summary as not complete while operations from its writer are missing or deferred.
final class PhoneDisplayTests: XCTestCase {
    private func card(_ phone: AppDatabase, file: StaticString = #filePath, line: UInt = #line) throws -> PhoneWorkoutCard {
        guard case .workout(let card) = PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()) else {
            XCTFail("the phone shows no workout", file: file, line: line)
            throw StoreError.invalid("no workout")
        }
        return card
    }

    /// The watch's operations for: start; set 1 at 10 reps; set 1 corrected to 9; set 2 at 8 reps.
    private func watchOperations(_ watch: AppDatabase) throws -> [WorkoutOperation] {
        let plan = try watch.seedSyntheticPlan(token: UUID())
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: 10)
        let slots = started.exercises[0].slots.map(\.occurrenceID)
        let first = try watch.confirmSet(
            token: UUID(), occurrenceID: slots[0], values: SetValues(weightGrams: 28_000, reps: 10), nowMs: 20)
        _ = try watch.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: 1, values: SetValues(weightGrams: 28_000, reps: 9),
            nowMs: 30)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: slots[1], values: SetValues(weightGrams: 28_000, reps: 8), nowMs: 40)
        return try watch.pendingOperations().map(\.operation)
    }

    func testNothingReceivedSaysWaitingForTheWatchAndShowsNoNumber() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()), .waitingForWatch(updatesWaiting: 0))

        // A set arrives before its workout: still nothing to show, but something is on its way.
        let operations = try watchOperations(watch)
        XCTAssertEqual(try phone.ingest(operations[1], nowMs: 100).disposition, .deferred)
        XCTAssertEqual(
            PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()), .waitingForWatch(updatesWaiting: 2),
            "one deferred and one known to be missing")
    }

    func testMissingAndDeferredOperationsMarkTheSummaryNotComplete() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let operations = try watchOperations(watch)

        _ = try phone.ingest(operations[0], nowMs: 100)
        var shown = try card(phone)
        XCTAssertEqual(shown.completeness, .complete)
        XCTAssertNil(shown.completenessText)
        XCTAssertEqual(shown.sets, [])
        XCTAssertEqual(shown.lastUpdatedAtMs, 100)
        XCTAssertFalse(shown.isFinished)
        XCTAssertEqual(shown.title, "Dumbbell bench press")

        // The correction arrives before the set it corrects: deferred, and the set is missing.
        XCTAssertEqual(try phone.ingest(operations[2], nowMs: 110).disposition, .deferred)
        shown = try card(phone)
        XCTAssertEqual(shown.completeness, .incomplete(missing: 1, waiting: 1))
        XCTAssertEqual(shown.completenessText, "Not complete yet: 1 update missing, 1 waiting")
        XCTAssertEqual(shown.sets, [], "no number the phone has not ingested")
        XCTAssertEqual(shown.totalReps, 0)
        XCTAssertEqual(shown.lastUpdatedAtMs, 100)

        // The set arrives. The correction stays deferred until the watch offers it again.
        _ = try phone.ingest(operations[1], nowMs: 120)
        shown = try card(phone)
        XCTAssertEqual(shown.completeness, .incomplete(missing: 0, waiting: 1))
        XCTAssertEqual(shown.completenessText, "Not complete yet: 1 waiting")
        XCTAssertEqual(shown.sets.map(\.reps), [10], "the phone shows what it holds, not the corrected value")
        XCTAssertEqual(shown.volumeText, "560 kg·reps")

        _ = try phone.ingest(operations[2], nowMs: 130)
        _ = try phone.ingest(operations[3], nowMs: 140)
        shown = try card(phone)
        XCTAssertEqual(shown.completeness, .complete)
        XCTAssertEqual(shown.sets.map(\.reps), [9, 8])
        XCTAssertEqual(shown.sets.map(\.setNumber), [1, 2])
        XCTAssertEqual(shown.sets.map(\.text), ["28 kg × 9", "28 kg × 8"])
        XCTAssertEqual(shown.totalReps, 17)
        XCTAssertEqual(shown.volumeGramReps, 952_000)
        XCTAssertEqual(shown.volumeText, "952 kg·reps")
        XCTAssertEqual(shown.progressionNote, DisplayText.progression("INCOMPLETE_SESSION"))
        XCTAssertEqual(shown.lastUpdatedAtMs, 140)

        let read = try phone.latestWorkoutRead()
        XCTAssertEqual(read.latest?.summary, try watch.summary(workoutID: operations[0].workoutID))
    }

    func testOperationsKnownToBeMissingMarkTheSummaryNotComplete() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let operations = try watchOperations(watch)
        _ = try phone.ingest(operations[0], nowMs: 100)
        XCTAssertEqual(try phone.ingest(operations[3], nowMs: 110).disposition, .applied)
        let shown = try card(phone)
        XCTAssertEqual(shown.completeness, .incomplete(missing: 2, waiting: 0))
        XCTAssertEqual(shown.completenessText, "Not complete yet: 2 updates missing")
        XCTAssertEqual(shown.sets.map(\.reps), [8])
        XCTAssertEqual(shown.sets.map(\.setNumber), [2])
        XCTAssertEqual(shown.sets.map(\.perDumbbell), [true])
    }

    func testTheWatchStoreReadsItsOwnWorkoutWithoutAnInbox() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let operations = try watchOperations(watch)
        let read = try watch.latestWorkoutRead()
        XCTAssertEqual(read.latest?.summary.workoutID, operations[0].workoutID)
        XCTAssertNil(read.latest?.lastUpdatedAtMs)
        XCTAssertEqual(read.latest?.missingCount, 0)
    }

    func testDisplayTextIsFormattedFromIntegers() {
        XCTAssertEqual(DisplayText.volume(1_512_000), "1,512 kg·reps")
        XCTAssertEqual(DisplayText.volume(1_456_000), "1,456 kg·reps")
        XCTAssertEqual(DisplayText.volume(1_064_000), "1,064 kg·reps")
        XCTAssertEqual(DisplayText.volume(0), "0 kg·reps")
        XCTAssertEqual(DisplayText.volume(1_500), "1.5 kg·reps")
        XCTAssertEqual(DisplayText.volume(1_234_567_890), "1,234,567.89 kg·reps")
        XCTAssertEqual(DisplayText.kilograms(28_000), "28 kg")
        XCTAssertEqual(DisplayText.kilograms(28_500), "28.5 kg")
        XCTAssertEqual(DisplayText.kilograms(500), "0.5 kg")
        XCTAssertEqual(DisplayText.kilograms(1_005), "1.005 kg")
        XCTAssertEqual(DisplayText.set(28_000, 10), "28 kg × 10")
        XCTAssertEqual(DisplayText.clock(90), "1:30")
        XCTAssertEqual(DisplayText.clock(5), "0:05")
        XCTAssertEqual(DisplayText.clock(120), "2:00")
        XCTAssertEqual(DisplayText.exerciseName("db-bench-press"), "Dumbbell bench press")
        XCTAssertEqual(DisplayText.progression("SOMETHING_NEW"), "SOMETHING_NEW")
    }

    // Build 12 fix round 1, B: the watch's summary has a short text of its own for each reason.
    func testEachReasonHasAShortTextForTheWatch() {
        let codes = [
            "INCOMPLETE_SESSION", "REVIEW_MIXED_LOAD", "NO_REP_TARGET", "REP_RANGE_TOP_NOT_MET",
            "CHECK_EFFORT_BEFORE_PROGRESSION", "HOLD_REVIEW_EFFORT", "REVIEW_CANDIDATE_INCREASE",
        ]
        let texts = codes.map { code -> String in DisplayText.shortProgression(code) }
        XCTAssertEqual(texts, [
            "Not all sets logged", "Mixed weights: check", "No rep target", "Keep the weight", "Check effort first",
            "Near failure: hold", "Maybe more weight",
        ])
        XCTAssertTrue(texts.allSatisfy { text -> Bool in text.count <= 20 })
        XCTAssertEqual(DisplayText.shortProgression("SOMETHING_NEW"), "SOMETHING_NEW")
    }
}
