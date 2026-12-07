import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F3-02 host tests for what the Plan tab shows and what the watch does with a received plan.
/// Synthetic data; no SwiftUI, no device.
final class PlanScreensTests: XCTestCase {
    private let press = ExerciseDetails(id: "press", name: "Press")
    private let stack = ExerciseDetails(
        id: "stack", name: "Chest machine", equipment: .stackMachine, loadConvention: .machineStack, loadStepGrams: 5_000,
        restSeconds: 45)
    private let pull = ExerciseDetails(
        id: "pull", name: "Pull", bodyArea: .back, equipment: .bodyweight, loadConvention: .bodyweightPlus,
        loadStepGrams: 1_250)

    private func deliverPlan(_ phone: AppDatabase, _ watch: AppDatabase) throws {
        guard case .phone(let published) = try PlanStateWire.decode(try XCTUnwrap(try phone.planState())) else {
            return XCTFail("not a phone's state")
        }
        try watch.receivePlan(published.plan, isRestored: published.isRestored, nowMs: 20)
        try watch.hearPhone(published.pairingID, of: published.plan.phoneEpoch, isRestored: published.isRestored)
        guard case .watch(let answer) = try PlanStateWire.decode(try XCTUnwrap(try watch.planState())) else {
            return XCTFail("not a watch's state")
        }
        XCTAssertNotEqual(try phone.noteWatchState(answer), .unconfirmed)
    }

    private func makePhone(_ folder: StoreFolder, _ workouts: [WorkoutDetails]) throws -> AppDatabase {
        let phone = try folder.open("phone", .phone)
        for exercise in [press, stack, pull] { try phone.saveExercise(exercise) }
        for workout in workouts { try phone.saveWorkout(workout) }
        return phone
    }

    // MARK: The watch's Today

    func testTodayKeepsTheBuiltInWorkoutUntilAPlanArrivesThenStartsFromThePlan() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let session = WatchSession(store: watch, plan: .gymA, nowMs: 100)
        XCTAssertNil(session.screen.planChoices)
        XCTAssertEqual(session.screen.planName, SyntheticPlan.gymA.sessionName)
        XCTAssertTrue(session.screen.otherWorkouts.isEmpty)

        let day1 = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(stack), WorkoutLine(press)])
        let day2 = WorkoutDetails(name: "Day 2", lines: [WorkoutLine(pull)])
        let phone = try makePhone(folder, [day1, day2])
        try deliverPlan(phone, watch)
        session.reload(nowMs: 200)
        XCTAssertEqual(session.screen.planName, "Day 1")
        XCTAssertEqual(session.screen.planExerciseCount, 2)
        XCTAssertEqual(session.screen.otherWorkouts.map(\.name), ["Day 2"])

        XCTAssertTrue(session.pickWorkout(day2.id, nowMs: 210))
        XCTAssertFalse(session.pickWorkout(UUID(), nowMs: 211), "a workout that is not in the plan")
        XCTAssertEqual(session.screen.planName, "Day 2")
        XCTAssertEqual(session.screen.otherWorkouts.map(\.name), ["Day 1"])
        session.reload(nowMs: 220)
        XCTAssertEqual(session.screen.planName, "Day 2", "the pick stays over a reload")

        let command = try XCTUnwrap(session.beginStart())
        XCTAssertFalse(session.pickWorkout(day1.id, nowMs: 230), "not while a start saves")
        let feedback = session.complete(command, command.run(on: watch, nowMs: 300), nowMs: 300)
        XCTAssertEqual(feedback.event(after: command), .start)
        XCTAssertEqual(session.screen.phase, .logging)
        XCTAssertEqual(session.screen.current?.exerciseName, "Pull")
        XCTAssertEqual(session.screen.current?.loadConvention, .bodyweightPlus)
    }

    func testAFailedStartKeepsItsTokenAndANewVersionGetsANewOne() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let watch = try folder.failingBeforeCommit("watch", .watch, command: "startWorkout", fault: fault)
        var day = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(press)])
        let phone = try makePhone(folder, [day])
        try deliverPlan(phone, watch)
        let session = WatchSession(store: watch, nowMs: 100)
        func attempt() throws -> (token: UUID, plan: UUID) {
            let command = try XCTUnwrap(session.beginStart())
            guard case .startPlanned(let token, let plan) = command.action else {
                XCTFail("not a start from the plan")
                return (token: UUID(), plan: UUID())
            }
            _ = session.complete(command, command.run(on: watch, nowMs: 200), nowMs: 200)
            return (token: token, plan: plan)
        }
        let first = try attempt()
        let again = try attempt()
        XCTAssertEqual(first.token, again.token, "a retry is the same command")
        guard case .notSaved = session.screen.status else { return XCTFail("the failure is shown") }

        day.name = "Day one"
        try phone.saveWorkout(day)
        try deliverPlan(phone, watch)
        session.reload(nowMs: 300)
        XCTAssertEqual(session.screen.status, .idle)
        fault.set(false)
        let next = try attempt()
        XCTAssertNotEqual(next.token, first.token)
        XCTAssertNotEqual(next.plan, first.plan)
        XCTAssertEqual(session.screen.phase, .logging)
    }

    func testAPlanWithoutWorkoutsOffersNoStart() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let day = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(press)])
        let phone = try makePhone(folder, [day])
        try phone.setWorkoutArchived(day.id, true)
        try deliverPlan(phone, watch)
        let session = WatchSession(store: watch, plan: .gymA, nowMs: 100)
        XCTAssertTrue(session.screen.hasNoWorkouts)
        XCTAssertNil(session.beginStart(), "the built-in workout does not come back")
    }

    // MARK: The Crown step, unit and rest come from the exercise

    func testTheCrownStepUnitAndRestComeFromTheExercise() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try makePhone(folder, [WorkoutDetails(name: "Day 1", lines: [WorkoutLine(stack)])])
        try deliverPlan(phone, watch)
        let session = WatchSession(store: watch, nowMs: 100)
        try startWorkout(session, watch)
        var entry = try XCTUnwrap(session.screen.current?.entry)
        XCTAssertTrue(entry.weightMissing)
        XCTAssertEqual(entry.weightStepGrams, 5_000)
        XCTAssertEqual(entry.crownStep, 5)
        XCTAssertEqual(entry.crownRange, 5...500)
        session.setCrownValue(5)
        session.setCrownValue(40)
        entry = try XCTUnwrap(session.screen.current?.entry)
        XCTAssertEqual(entry.weightGrams, 40_000)
        try runCommand(session, session.beginLog(session.screen.current?.key), on: watch, nowMs: 1_000)
        let workoutID = try XCTUnwrap(session.screen.workoutID)
        XCTAssertEqual(try watch.restTimer(workoutID: workoutID)?.deadlineMs, 46_000, "45 s, from the exercise")
        XCTAssertEqual(session.screen.current?.entry.weightStepGrams, 5_000, "the next set keeps the step")
        XCTAssertEqual(session.screen.exercises.first?.weightStepGrams, 5_000)
    }

    // MARK: Fix round 1. No added weight, and no total over different equipment

    func testASetWithoutAddedWeightIsEnteredAndShownAsBW() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try makePhone(folder, [WorkoutDetails(name: "Day 1", lines: [WorkoutLine(pull)])])
        try deliverPlan(phone, watch)
        let session = WatchSession(store: watch, nowMs: 100)
        try startWorkout(session, watch)
        XCTAssertEqual(session.screen.current?.entry.valueText(.weight), DisplayText.dash, "never a sample")
        XCTAssertEqual(try XCTUnwrap(session.screen.current).entry.crownRange, 0...500)
        XCTAssertNil(session.beginLog(session.screen.current?.key), "no weight chosen yet")
        session.setCrownValue(1.25)
        XCTAssertEqual(session.screen.current?.entry.valueText(.weight), "BW", "the first turn lands on the lowest")
        XCTAssertEqual(session.screen.current?.logAccessibilityLabel, "Log set 1, bodyweight, 8 reps")
        try logSet(session, watch, reps: 8, nowMs: 1_000)
        XCTAssertEqual(try loggedSet(session, 0).valueText, "BW × 8")
        XCTAssertEqual(
            try loggedSet(session, 0).accessibilityLabel(convention: .bodyweightPlus), "Set 1, bodyweight, 8 reps, logged")

        var entry = try XCTUnwrap(session.screen.current?.entry)
        XCTAssertEqual(entry.values.weightGrams, 0, "the next set starts from the last one")
        XCTAssertEqual(entry.tone(.weight), .suggested)
        entry.focus = .weight
        entry.adjust(by: 1)
        XCTAssertEqual(entry.valueText(.weight), "1.25")
        XCTAssertEqual(entry.wasText(.weight), "was BW")
        XCTAssertEqual(
            entry.accessibilityValue(.weight, convention: .bodyweightPlus, inEditor: false),
            "1.25 bodyweight plus kilograms, changed from bodyweight, not logged")
        entry.adjust(by: -5)
        XCTAssertEqual(entry.weightGrams, 0)
        session.focus(.weight)
        session.setCrownValue(5)
        try logSet(session, watch, reps: 5, nowMs: 2_000)

        session.openEditor(attemptID: try loggedSet(session, 1).attemptID)
        XCTAssertEqual(session.screen.editor?.entry.allowsNoLoad, true, "a correction can take the weight off")
        XCTAssertEqual(session.screen.summaryRows.first?.sets, "BW × 8, 5 kg × 5")
        try sync(watch, phone)
        let clock = PhoneClock(timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertEqual(
            PlanWords.lastTimes(pull, try phone.phoneStoreRead(), clock: clock).map(\.detail), ["BW × 8 · 5 kg × 5"],
            "one history with and without a belt")

        let other = SetEntry(weightGrams: 0, reps: 8, source: .lastLoggedSet, weightStepGrams: 2_000)
        XCTAssertFalse(other.allowsNoLoad)
        XCTAssertGreaterThan(other.weightGrams, 0)
        XCTAssertEqual(StarterLibrary.exercises.filter { $0.loadConvention == .bodyweightPlus }.map(\.name), ["Dip", "Pull-up"])
    }

    func testNoScreenAddsUpTheVolumeOfDifferentExercises() throws {
        let clock = PhoneClock(timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        func check(_ session: WatchSession, _ watch: AppDatabase, _ phone: AppDatabase, own: [String], total: String) throws {
            try runCommand(session, session.beginFinish(openedFinishKey(session)), on: watch, nowMs: 9_000)
            try sync(watch, phone)
            let read = try phone.phoneStoreRead()
            let workout = try XCTUnwrap(read.workouts.first)
            guard case .workout(let card) = PhoneWorkoutDisplay.make(try phone.latestWorkoutRead()) else {
                return XCTFail("the phone shows no workout")
            }
            XCTAssertNil(card.volumeText)
            let watchText = "\(session.screen.summaryRows)"
            let detail = "\(PhoneWorkoutDetail.make(workout, clock: clock))"
            let lists = "\(PhoneHistoryRow.make(workout, clock: clock))"
                + "\(PhoneToday.make(read, link: .connected, nowMs: 9_500, clock: clock))"
            for volume in own {
                XCTAssertTrue(watchText.contains(volume), "\(volume) on the watch")
                XCTAssertTrue(detail.contains(volume), "\(volume) on the phone")
            }
            for text in [watchText, detail, lists] { XCTAssertFalse(text.contains(total), text) }
        }

        // Built in: 28 kg × 8 and 26 kg × 10, both dumbbells.
        let first = try StoreFolder()
        let builtInWatch = try first.open("watch", .watch)
        let builtIn = WatchSession(store: builtInWatch, plan: .gymA, nowMs: 100)
        try startWorkout(builtIn, builtInWatch)
        let exercises = builtIn.screen.exercises.map(\.performedExerciseID)
        try logSet(builtIn, builtInWatch, reps: 10, nowMs: 1_000)
        try logSet(builtIn, builtInWatch, reps: 8, nowMs: 2_000)
        XCTAssertTrue(builtIn.selectExercise(exercises[1], from: exercises[0], nowMs: 2_100))
        try logSet(builtIn, builtInWatch, reps: 10, nowMs: 3_000)
        try check(builtIn, builtInWatch, try first.open("phone", .phone), own: ["448 kg", "520 kg"], total: "968 kg")

        // From the library: 20 kg × 10 with two dumbbells, 35 kg × 10 on a stack.
        let second = try StoreFolder()
        let watch = try second.open("watch", .watch)
        let phone = try makePhone(second, [WorkoutDetails(name: "Day 1", lines: [WorkoutLine(press), WorkoutLine(stack)])])
        try deliverPlan(phone, watch)
        let session = WatchSession(store: watch, nowMs: 100)
        try startWorkout(session, watch)
        let ids = session.screen.exercises.map(\.performedExerciseID)
        session.setCrownValue(2)
        session.setCrownValue(20)
        try logSet(session, watch, reps: 10, nowMs: 1_000)
        XCTAssertTrue(session.selectExercise(ids[1], from: ids[0], nowMs: 1_100))
        session.setCrownValue(5)
        session.setCrownValue(35)
        try logSet(session, watch, reps: 10, nowMs: 2_000)
        try check(session, watch, phone, own: ["400 kg", "350 kg"], total: "750 kg")
    }

    func testEachConventionHasItsUnitLineAndVolumeWords() {
        XCTAssertEqual(
            LoadConvention.libraryChoices.map { DisplayText.unitLine($0) }, ["KG EACH", "KG", "KG PLATES", "KG STACK", "BW + KG"])
        XCTAssertEqual(
            LoadConvention.libraryChoices.map { PhoneWords.countedAs($0) },
            ["Per dumbbell", "Bar, total", "Plates on a machine", "Machine stack", "Bodyweight plus load"])
        XCTAssertEqual(
            PlanWords.loadFooter(.bodyweightPlus), "The watch shows BW + KG. Volume is not computed for this load.")
        XCTAssertEqual(PlanWords.loadFooter(.perDumbbell), "The watch shows KG EACH. Volume counts both dumbbells.")
    }

    func testTheCrownMovesOnWholeStepsAlsoFromAWeightBetweenThem() {
        func turned(_ grams: Int64, step: Int64, by steps: Int64) -> Int64 {
            var entry = SetEntry(weightGrams: grams, reps: 8, source: .lastLoggedSet, focus: .weight, weightStepGrams: step)
            entry.adjust(by: steps)
            return entry.weightGrams
        }
        XCTAssertEqual(turned(28_000, step: 2_000, by: 1), 30_000)
        XCTAssertEqual(turned(28_000, step: 2_000, by: -1), 26_000)
        XCTAssertEqual(turned(27_000, step: 2_000, by: 1), 28_000)
        XCTAssertEqual(turned(27_000, step: 2_000, by: -1), 26_000)
        XCTAssertEqual(turned(5_000, step: 5_000, by: -3), 5_000, "one step is the lowest")
        XCTAssertEqual(turned(498_000, step: 3_000, by: 9), 498_000, "the highest whole step within the limit")
        XCTAssertEqual(turned(1_250, step: 1_250, by: 1), 2_500)
        let logged = SetEntry(weightGrams: 3_000, reps: 8, source: .loggedValues, weightStepGrams: 5_000)
        XCTAssertEqual(logged.weightGrams, 3_000, "a logged weight is shown as it is")
    }

    // MARK: The Plan tab

    func testTheFooterCountsWhatTheWatchHasNotAcknowledged() throws {
        let folder = try StoreFolder()
        var day = WorkoutDetails(name: "Day 1")
        let phone = try makePhone(folder, [day])
        XCTAssertNil(PlanWatchLine.make(try phone.planLibrary()), "nothing to send yet")
        day.lines = [WorkoutLine(press)]
        try phone.saveWorkout(day)
        XCTAssertEqual(PlanWatchLine.make(try phone.planLibrary())?.text, "1 change waiting to reach the watch.")
        day.name = "Day one"
        try phone.saveWorkout(day)
        XCTAssertEqual(
            PlanWatchLine.make(try phone.planLibrary()),
            PlanWatchLine(text: "2 changes waiting to reach the watch.", isUpToDate: false))
        try deliverPlan(phone, try folder.open("watch", .watch))
        XCTAssertEqual(
            PlanWatchLine.make(try phone.planLibrary()), PlanWatchLine(text: "The watch has all changes.", isUpToDate: true))
    }

    func testTheListsWords() {
        XCTAssertEqual(PlanWords.libraryLine(press), "Dumbbells · kg each · 2 kg steps")
        XCTAssertEqual(PlanWords.libraryLine(pull), "Bodyweight · bodyweight + kg · 1.25 kg steps")
        XCTAssertEqual(PlanWords.spoken(press), "Press, dumbbells, kilograms per dumbbell, 2 kilogram steps")
        var line = WorkoutLine(press)
        XCTAssertEqual(PlanWords.line(line), "3 sets · 8–12 reps · rest 2:00")
        line.warmupSets = 1
        line.repTargetLow = 12
        XCTAssertEqual(PlanWords.line(line), "1 warm-up · 3 sets · 12 reps · rest 2:00")
        XCTAssertEqual(PlanWords.summary(WorkoutDetails(name: "Day", lines: [line])), "1 exercise · 3 sets")
        XCTAssertEqual(PlanWords.summary(WorkoutDetails(name: "Day")), "No exercises yet")
        XCTAssertEqual(PhoneWords.equipmentName("stack-machine"), "Stack machine")
        XCTAssertEqual(PlanWords.bodyArea(.legs), "Legs")
    }

    func testTheExerciseListIsGroupedSearchedAndLeavesOutTheArchived() throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder, [])
        func names(_ search: String = "") throws -> [[String]] {
            PlanExerciseGroup.make(try phone.planLibrary(), search: search).map { group -> [String] in
                group.exercises.map(\.details.name)
            }
        }
        XCTAssertEqual(try names(), [["Chest machine", "Press"], ["Pull"]])
        XCTAssertEqual(try names(" STACK chest"), [["Chest machine"]], "name and equipment, in any order")
        XCTAssertEqual(try names("nothing"), [])
        try phone.setExerciseArchived("press", true)
        XCTAssertEqual(try names(), [["Chest machine"], ["Pull"]])
    }

    func testWhereSaysConfirmedWithTheDateOrNotChecked() throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder, [])
        let clock = PhoneClock(timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        try phone.saveGym(id: UUID(), name: "Gym")
        let gym = try XCTUnwrap(try phone.planLibrary().gyms.first)
        func text() throws -> String {
            PlanWords.confirmed(try XCTUnwrap(try phone.planLibrary().exercise("press")), at: gym, clock: clock)
        }
        XCTAssertEqual(try text(), "Not checked")
        try phone.setConfirmed(gymID: gym.id, exerciseID: "press", atMs: 1_795_867_200_000)
        XCTAssertEqual(try text(), "You confirmed, \(clock.day(1_795_867_200_000))")
    }

    func testLastTimesComeOnlyFromTheSameExerciseEquipmentAndCounting() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try makePhone(folder, [WorkoutDetails(name: "Day 1", lines: [WorkoutLine(press), WorkoutLine(stack)])])
        try deliverPlan(phone, watch)
        let session = WatchSession(store: watch, nowMs: 100)
        try startWorkout(session, watch)
        session.setCrownValue(2)
        session.setCrownValue(20)
        try logSet(session, watch, reps: 10, nowMs: 1_000)
        try sync(watch, phone)
        let read = try phone.phoneStoreRead()
        let clock = PhoneClock(timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        let times = PlanWords.lastTimes(press, read, clock: clock)
        XCTAssertEqual(times.map(\.detail), ["20 kg × 10"])
        XCTAssertEqual(PlanWords.lastTimes(stack, read, clock: clock), [], "planned and not done")
        let onBar = ExerciseDetails(id: "press", name: "Press", equipment: .barbell)
        XCTAssertEqual(PlanWords.lastTimes(onBar, read, clock: clock), [])
        let asStack = ExerciseDetails(id: "press", name: "Press", loadConvention: .machineStack)
        XCTAssertEqual(PlanWords.lastTimes(asStack, read, clock: clock), [])
        let detail = PhoneWorkoutDetail.block(
            try XCTUnwrap(read.workouts.first?.exercises.first), read.workouts.first?.summary.exercises.first, settled: true)
        XCTAssertEqual(detail.header, "Press · per dumbbell", "History uses the plan's name")
    }

    func testAStepIsReadInKilogramsWithAPointOrAComma() {
        let expected: [(String, Int64?)] = [
            ("2", 2_000), ("2.5", 2_500), (" 1,25 ", 1_250), ("0", 0), ("-1", -1_000), (".5", 500), ("2.", 2_000),
            ("", nil), (".", nil), ("-", nil), ("abc", nil), ("1.2.3", nil), ("1.2345", nil), ("12345678", nil),
        ]
        for (text, grams) in expected { XCTAssertEqual(PlanWords.grams(text), grams, "\"\(text)\"") }
        XCTAssertEqual(PlanWords.stepText(2_500), "2.5")
        XCTAssertEqual(PlanWords.reason(StoreError.invalid("Give it a name.")), "Give it a name.")
        XCTAssertEqual(PlanWords.reason(StoreError.storage("disk")), "Not saved. Try again.")
    }

    func testTheBuiltInWorkoutsAreOfferedUntilAdded() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(PlanWords.startingWorkouts(try phone.planLibrary()).map(\.name), ["Gym A", "Upper A"])
        try phone.addStarterWorkout(StarterLibrary.workouts[0].id)
        XCTAssertEqual(PlanWords.startingWorkouts(try phone.planLibrary()).map(\.name), ["Upper A"])
    }
}
