import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F4-04: the effort targets and the Progress tab as values, built from real stores. Expected values are
/// worked out by hand. Synthetic sessions only.
final class PhoneProgressTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000

    private func progress(_ phone: AppDatabase, nowMs: Int64? = nil) throws -> PhoneProgress {
        try XCTUnwrap(PhoneProgress.make(
            try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
            efforts: try phone.sessionEfforts(), nowMs: nowMs ?? noon, clock: utc))
    }

    /// A Gym A workout on the watch with one bench press set, finished.
    private func workout(
        _ watch: AppDatabase, _ plan: SeededPlan, at startedAtMs: Int64, minutes: Int64, weight: Int64, reps: Int64
    ) throws -> (id: UUID, set: SetRecord) {
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: startedAtMs)
        let set = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[1].occurrenceID,
            values: SetValues(weightGrams: weight, reps: reps, rir: nil), nowMs: startedAtMs + minute)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: startedAtMs + minutes * minute)
        return (id: started.workoutID, set: set)
    }

    private func deliver(_ watch: AppDatabase, to phone: AppDatabase) throws {
        for entry in try watch.pendingOperations() { _ = try phone.ingest(entry.operation, nowMs: noon) }
    }

    private func sample(
        _ id: UUID, _ bundle: String = "com.example.runner", at startedAtMs: Int64, seconds: Double? = 1_661,
        distance: Double? = 5_012
    ) -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Runner", sourceBundle: bundle, device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 30 * minute, durationSeconds: seconds,
            distanceMeters: distance, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
    }

    private func importRuns(_ phone: AppDatabase, _ added: [HealthRunSample], deleted: [UUID] = []) throws {
        try phone.commitHealthRuns(HealthRunPage(added: added, deleted: deleted, anchor: Data([1])), nowMs: noon)
    }

    private func bjj(_ effort: Int64?, classMinutes: Int64 = 45) -> BJJEntry {
        BJJEntry(
            startedAtMs: monday + 18 * hour, style: .noGi, classMinutes: classMinutes, sparringMinutes: 30, effort: effort)
    }

    /// Returns whether it was stored.
    private func tap(_ value: Int64, _ subject: EffortSubject, _ phone: AppDatabase) throws -> Bool {
        try outcome(value, subject, phone) == .saved
    }

    private func outcome(_ value: Int64, _ subject: EffortSubject, _ phone: AppDatabase) throws -> EffortOutcome {
        PhoneEffort.make(subject, efforts: try phone.sessionEfforts()).tap(value, subject, on: phone, nowMs: noon)
    }

    private func effort(_ subject: EffortSubject, _ phone: AppDatabase) throws -> PhoneEffort {
        PhoneEffort.make(subject, efforts: try phone.sessionEfforts())
    }

    // MARK: The ten targets

    func testATapStoresAnEffortAnotherChangesItAndTheSameClearsIt() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let fault = Fault(on: false)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "rateWorkout", fault: fault)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let done = try workout(watch, plan, at: monday, minutes: 50, weight: 28_000, reps: 10)
        try deliver(watch, to: phone)
        let subject = EffortSubject.workout(done.id)
        XCTAssertEqual(try effort(subject, phone), .targets(effort: nil, recordings: []))
        XCTAssertTrue(try tap(7, subject, phone))
        XCTAssertEqual(try effort(subject, phone), .targets(effort: 7, recordings: []))
        XCTAssertTrue(try tap(5, subject, phone))
        fault.set(true)
        XCTAssertEqual(try outcome(9, subject, phone).refusal, "Not saved. Try again.", "and the old effort stays")
        fault.set(false)
        XCTAssertEqual(try effort(subject, phone), .targets(effort: 5, recordings: []))
        XCTAssertTrue(try tap(5, subject, phone))
        XCTAssertEqual(try effort(subject, phone), .targets(effort: nil, recordings: []))
        XCTAssertEqual(PhoneEffort.make(subject, efforts: nil), .couldNotRead)
        XCTAssertEqual(PhoneEffort.couldNotRead.tap(5, subject, on: phone, nowMs: noon), .notSaved)
        XCTAssertEqual(
            PhoneEffort.targets(effort: nil, recordings: []).tap(5, subject, on: nil, nowMs: noon), .notSaved)
    }

    func testEveryRecordingOfARunShowsItsOneEffort() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let one = UUID()
        let two = UUID()
        try importRuns(phone, [sample(one, at: monday), sample(two, "com.example.second", at: monday + minute)])
        let runs = PhoneRuns(try phone.healthRunsRead())
        XCTAssertTrue(try tap(3, .run(two, runs), phone))
        for id in [one, two] {
            XCTAssertEqual(try effort(.run(id, runs), phone), .targets(effort: 3, recordings: [one, two]))
        }
        XCTAssertTrue(try tap(3, .run(one, runs), phone))
        XCTAssertEqual(try effort(.run(two, runs), phone), .targets(effort: nil, recordings: [one, two]))

        // A long recording across two separate runs: which one is it?
        let long = UUID()
        let next = UUID()
        try importRuns(phone, [sample(next, at: monday + 40 * minute), HealthRunSample(
            healthUUID: long, activity: .running, sourceName: "Long", sourceBundle: "com.example.long", device: nil,
            startedAtMs: monday, endedAtMs: monday + 70 * minute, durationSeconds: nil, distanceMeters: nil,
            averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)])
        let now = PhoneRuns(try phone.healthRunsRead())
        XCTAssertEqual(try effort(.run(long, now), phone), .settleFirst)
        XCTAssertFalse(try tap(5, .run(long, now), phone))
    }

    /// Codex finding 8: the screen still shows the runs from before an import.
    func testATapOnARunThatChangedMeanwhileSaysSoAndWorksAfterReading() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let one = UUID()
        try importRuns(phone, [sample(one, at: monday)])
        let before = PhoneRuns(try phone.healthRunsRead())
        try importRuns(phone, [sample(UUID(), "com.example.second", at: monday)])
        XCTAssertEqual(try outcome(5, .run(one, before), phone), .runChanged)
        XCTAssertEqual(EffortOutcome.runChanged.refusal, "The run changed. Not saved.")
        XCTAssertEqual(try phone.sessionEfforts(), SessionEfforts())
        let after = PhoneRuns(try phone.healthRunsRead())
        XCTAssertEqual(try outcome(5, .run(one, after), phone), .saved)
        XCTAssertNil(EffortOutcome.saved.refusal)
    }

    // MARK: P1. The same as a calculation from nothing

    /// One phone lives through ratings, edits, a deletion, a correction, a removed set and new imports. After
    /// each step it shows what a phone shows that was only ever given what is true now.
    func testAfterEveryChangeProgressEqualsACalculationFromNothing() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let first = try workout(watch, plan, at: monday - 3 * day, minutes: 50, weight: 28_000, reps: 10)
        let second = try workout(watch, plan, at: monday + 9 * hour, minutes: 40, weight: 30_000, reps: 8)
        let run = UUID()
        let twin = UUID()
        let class1 = UUID()
        let class2 = UUID()

        /// What is true now.
        var workoutEfforts: [UUID: Int64] = [:]
        var runs: [HealthRunSample] = []
        var runEffort: Int64?
        var classes: [BJJEntry] = []
        var copies = 0
        func fresh() throws -> PhoneProgress {
            copies += 1
            let store = try folder.open("fresh\(copies)", .phone)
            try deliver(watch, to: store)
            if !runs.isEmpty { try importRuns(store, runs) }
            for entry in classes { try store.logBJJSession(UUID(), entry, nowMs: noon) }
            for (id, effort) in workoutEfforts { try store.rateWorkout(id, effort: effort, nowMs: noon) }
            if let runEffort { XCTAssertTrue(try tap(runEffort, .run(run, PhoneRuns(try store.healthRunsRead())), store)) }
            return try progress(store)
        }
        func check(_ step: String, thisWeek load: String, _ coverage: String) throws {
            let shown = try progress(phone)
            XCTAssertEqual(shown, try fresh(), step)
            XCTAssertEqual(shown.week.week(nil)?.load, load, step)
            XCTAssertEqual(shown.week.week(nil)?.coverage, coverage, step)
        }

        try deliver(watch, to: phone)
        try check("received", thisWeek: "–", "0 of 1 session rated")

        XCTAssertTrue(try tap(7, .workout(second.id), phone))
        XCTAssertTrue(try tap(6, .workout(first.id), phone))
        workoutEfforts = [second.id: 7, first.id: 6]
        try check("rated", thisWeek: "280 AU", "1 of 1 session rated")

        XCTAssertTrue(try tap(5, .workout(second.id), phone))
        workoutEfforts[second.id] = 5
        try check("rated again", thisWeek: "200 AU", "1 of 1 session rated")

        try phone.logBJJSession(class1, bjj(7), nowMs: noon)
        try phone.logBJJSession(class2, bjj(nil), nowMs: noon)
        classes = [bjj(7), bjj(nil)]
        try check("BJJ logged", thisWeek: "725 AU", "2 of 3 sessions rated")

        try phone.editBJJSession(class1, from: 1, to: bjj(5, classMinutes: 60), nowMs: noon)
        classes[0] = bjj(5, classMinutes: 60)
        try check("BJJ edited", thisWeek: "650 AU", "2 of 3 sessions rated")

        try phone.deleteBJJSession(class2, from: 1, nowMs: noon)
        classes.removeLast()
        try check("BJJ deleted", thisWeek: "650 AU", "2 of 2 sessions rated")

        runs = [sample(run, at: monday + day)]
        try importRuns(phone, runs)
        try check("run imported", thisWeek: "650 AU", "2 of 3 sessions rated")

        XCTAssertTrue(try tap(3, .run(run, PhoneRuns(try phone.healthRunsRead())), phone))
        runEffort = 3
        try check("run rated", thisWeek: "734 AU", "3 of 3 sessions rated")

        runs.append(sample(twin, "com.example.second", at: monday + day + minute, seconds: nil, distance: nil))
        try importRuns(phone, runs)
        try check("the same run from another app", thisWeek: "734 AU", "3 of 3 sessions rated")

        _ = try watch.correctSet(
            token: UUID(), attemptID: second.set.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 32_000, reps: 8, rir: nil), nowMs: noon)
        try deliver(watch, to: phone)
        try check("set corrected", thisWeek: "734 AU", "3 of 3 sessions rated")
        XCTAssertEqual(try progress(phone).lifts.first?.points.map(\.best), ["28 kg each × 10", "32 kg each × 8"])

        XCTAssertTrue(try tap(5, .workout(second.id), phone))
        workoutEfforts[second.id] = nil
        try check("effort cleared", thisWeek: "534 AU", "2 of 3 sessions rated")

        _ = try watch.voidSet(token: UUID(), attemptID: second.set.attemptID, expectedRevision: 2, nowMs: noon)
        try deliver(watch, to: phone)
        try check("its only set removed", thisWeek: "534 AU", "2 of 2 sessions rated")
        XCTAssertEqual(try progress(phone).lifts.first?.points.map(\.best), ["28 kg each × 10"])

        try importRuns(phone, [], deleted: [run, twin])
        runs = []
        runEffort = nil
        try check("run deleted in Health", thisWeek: "450 AU", "1 of 1 session rated")
    }

    // MARK: Week

    func testTheWeekPartShowsSessionsMinutesLoadAndWhatItCovers() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let older = try workout(watch, plan, at: monday - 14 * day, minutes: 45, weight: 28_000, reps: 10)
        let rated = try workout(watch, plan, at: monday, minutes: 50, weight: 28_000, reps: 10)
        let leftOpen = try workout(watch, plan, at: monday + day, minutes: 241, weight: 28_000, reps: 10)
        try deliver(watch, to: phone)
        XCTAssertTrue(try tap(6, .workout(rated.id), phone))
        XCTAssertTrue(try tap(6, .workout(leftOpen.id), phone))
        try phone.logBJJSession(UUID(), bjj(nil), nowMs: noon)

        let week = try progress(phone).week
        XCTAssertNil(week.empty)
        XCTAssertEqual(
            week.weeks.map(\.label), ["12 Oct", "19 Oct", "26 Oct", "2 Nov", "9 Nov", "16 Nov", "23 Nov", "30 Nov"])
        XCTAssertEqual(week.weeks.suffix(3).map(\.title), ["Week of 16 Nov", "Last week", "This week"])
        let now = try XCTUnwrap(week.week(nil))
        XCTAssertEqual(now.load, "300 AU")
        XCTAssertEqual(now.coverage, "1 of 3 sessions rated · 1 without time")
        XCTAssertEqual(now.accessibilityText, "This week, load 300 AU, 1 of 3 sessions rated · 1 without time")
        XCTAssertEqual(now.sports.map(\.name), ["Gym", "Running", "BJJ"])
        XCTAssertEqual(now.sports.map(\.sessions), ["2", "–", "1"], "runs are not connected: not 0")
        XCTAssertEqual(now.sports.map(\.minutes), ["50 min", "–", "75 min"])
        XCTAssertEqual(now.sports.map(\.load), ["300 AU", "–", "–"])
        XCTAssertEqual(now.sports.map(\.accessibilityText), [
            "Gym, 2 sessions, 50 min, load 300 AU", "Running, not connected", "BJJ, 1 session, 75 min, no load",
        ])
        XCTAssertEqual(week.bars, [PhoneLoadBar(
            weekLabel: "30 Nov", sport: .gym, load: 300, accessibilityLabel: "This week, Gym",
            accessibilityValue: "300 AU, 1 of 2 sessions rated · 1 without time")])

        // A tap on another week.
        let tapped = try XCTUnwrap(week.week("16 Nov"))
        XCTAssertEqual(tapped.load, "–")
        XCTAssertEqual(tapped.coverage, "0 of 1 session rated")
        XCTAssertEqual(tapped.sports.first?.minutes, "45 min")
        XCTAssertEqual(week.week("23 Nov")?.coverage, "No sessions")
        // The arrows and VoiceOver step through the weeks and stop at both ends; nil is this week.
        XCTAssertEqual(week.label(after: nil, forward: false), "23 Nov")
        XCTAssertEqual(week.label(after: "16 Nov", forward: true), "23 Nov")
        XCTAssertNil(week.label(after: "23 Nov", forward: true))
        XCTAssertNil(week.label(after: nil, forward: true))
        XCTAssertEqual(week.label(after: "12 Oct", forward: false), "12 Oct")
        XCTAssertTrue(try tap(2, .workout(older.id), phone))
        XCTAssertEqual(try progress(phone).week.bars.map(\.weekLabel), ["16 Nov", "30 Nov"])

        try phone.recordHealthRunsConnected(nowMs: noon)
        XCTAssertEqual(try progress(phone).week.week(nil)?.sports.map(\.sessions), ["2", "0", "1"])
    }

    /// Codex findings 9 and 10: no bar to tap, and a chosen week that is no longer one of the eight.
    func testEveryWeekCanBeChosenWithoutABarAndAWeekNoLongerShownIsNotChosen() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        _ = try workout(watch, plan, at: monday - 7 * day, minutes: 45, weight: 28_000, reps: 10)
        try deliver(watch, to: phone)
        try importRuns(phone, [sample(UUID(), at: monday - 7 * day, distance: nil)])
        let shown = try progress(phone)
        XCTAssertEqual(shown.week.bars, [])
        XCTAssertEqual(shown.running.bars, [])
        var label: String? = nil
        var reached = [shown.week.week(nil)?.label]
        var runWeeks = [shown.running.week(nil)?.label]
        for _ in 1..<8 {
            label = shown.week.label(after: label, forward: false)
            reached.append(shown.week.week(label)?.label)
            runWeeks.append(shown.running.week(label)?.label)
        }
        XCTAssertEqual(reached, shown.week.weeks.reversed().map { week -> String? in week.label })
        XCTAssertEqual(runWeeks, reached)
        XCTAssertEqual(shown.week.week("23 Nov")?.sports.map(\.minutes), ["45 min", "28 min", "–"])
        XCTAssertEqual(shown.running.week("23 Nov")?.detail, "1 run · 1 without distance")

        XCTAssertEqual(shown.week.chosen("12 Oct"), "12 Oct")
        XCTAssertEqual(shown.running.chosen("12 Oct"), "12 Oct")
        XCTAssertNil(shown.week.chosen(nil))
        let nextWeek = try progress(phone, nowMs: noon + 7 * day)
        XCTAssertNil(nextWeek.week.chosen("12 Oct"))
        XCTAssertNil(nextWeek.running.chosen("12 Oct"))
        XCTAssertEqual(nextWeek.week.week(nextWeek.week.chosen("12 Oct"))?.title, "This week")
        XCTAssertEqual(nextWeek.week.chosen("23 Nov"), "23 Nov")
    }

    func testNothingLoggedSaysWhatToLogFirstAndAFailedReadIsNotEmpty() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let empty = try progress(phone)
        XCTAssertEqual(empty.week.empty?.title, "No sessions yet")
        XCTAssertEqual(empty.week.weeks.count, 8)
        XCTAssertEqual(empty.week.bars, [])
        XCTAssertEqual(empty.lifts, [])
        XCTAssertNil(empty.lift(nil))
        XCTAssertEqual(empty.running.empty?.title, "No runs yet")
        XCTAssertTrue(empty.running.offersConnect)
        try phone.recordHealthRunsConnected(nowMs: noon)
        XCTAssertFalse(try progress(phone).running.offersConnect)
        XCTAssertEqual(try progress(phone).running.empty?.title, "No runs found")

        let read = try phone.phoneStoreRead()
        let runs = PhoneRuns(try phone.healthRunsRead())
        let efforts = SessionEfforts()
        func make(_ read: PhoneStoreRead?, _ runs: PhoneRuns?, _ bjj: [BJJSession]?, _ efforts: SessionEfforts?) -> PhoneProgress? {
            PhoneProgress.make(read, runs: runs, bjj: bjj, efforts: efforts, nowMs: noon, clock: utc)
        }
        XCTAssertNotNil(make(read, runs, [], efforts))
        XCTAssertNil(make(nil, runs, [], efforts))
        XCTAssertNil(make(read, nil, [], efforts))
        XCTAssertNil(make(read, runs, nil, efforts))
        XCTAssertNil(make(read, runs, [], nil))
    }

    // MARK: Lifts

    private func history(
        _ convention: LoadConvention, _ sets: [(Int64, Int64)], key: String = "lift", equipment: String = "barbell"
    ) -> LiftHistory {
        LiftHistory(
            id: LiftID(exerciseKey: key, equipmentKey: equipment, loadConvention: convention, implementCount: 1),
            name: "Lift",
            workouts: sets.enumerated().map { index, item -> LiftWorkout in
                LiftWorkout(
                    workoutID: UUID(), startedAtMs: monday + Int64(index) * day, weightGrams: item.0, reps: item.1,
                    estimate: OneRepMaxEstimate.make(weightGrams: item.0, reps: item.1, convention: convention))
            })
    }

    func testALiftIsShownAsTheExerciseRecordsItWithALabelledEstimate() throws {
        func lift(_ convention: LoadConvention, _ sets: [(Int64, Int64)]) -> PhoneLift {
            PhoneLift.make(history(convention, sets), title: "Lift", clock: utc)
        }
        let dumbbells = lift(.perDumbbell, [(28_000, 8), (28_000, 10), (30_000, 15)])
        XCTAssertEqual(dumbbells.scale, "Best set, kg each")
        XCTAssertEqual(dumbbells.points.map(\.best), ["28 kg each × 8", "28 kg each × 10", "30 kg each × 15"])
        XCTAssertEqual(
            dumbbells.points.map(\.estimate), ["est. 1RM 35.47 kg each", "est. 1RM 37.33 kg each", nil])
        XCTAssertEqual(dumbbells.points[0].estimateSource, "from 28 kg each × 8")
        XCTAssertEqual(dumbbells.points[0].accessibilityValue, "28 kg each × 8, est. 1RM 35.47 kg each")
        XCTAssertEqual(dumbbells.points[2].accessibilityValue, "30 kg each × 15")
        XCTAssertEqual(dumbbells.points.map(\.value), [28, 28, 30])
        XCTAssertEqual(dumbbells.valueRange, 27...31)
        XCTAssertTrue(dumbbells.showsChart)
        XCTAssertEqual(dumbbells.point(nil), dumbbells.points[2], "the newest first")
        XCTAssertEqual(dumbbells.point(dumbbells.points[0].workoutID), dumbbells.points[0])
        let tapped = Date(timeIntervalSince1970: Double(monday + day + 11 * hour) / 1000)
        XCTAssertEqual(dumbbells.nearest(tapped), dumbbells.points[1])

        XCTAssertEqual(lift(.barTotal, [(100_000, 1)]).points[0].estimate, "est. 1RM 100 kg")
        XCTAssertFalse(lift(.barTotal, [(100_000, 1)]).showsChart, "one workout is no trend")
        XCTAssertEqual(lift(.machinePlates, [(60_000, 8)]).points[0].best, "60 kg plates × 8")

        let added = lift(.bodyweightPlus, [(0, 12), (10_000, 5)])
        XCTAssertEqual(added.scale, "Best set, kg added")
        XCTAssertEqual(added.points.map(\.best), ["BW × 12", "BW + 10 kg × 5"])
        XCTAssertEqual(added.points.map(\.value), [0, 10])
        XCTAssertEqual(added.points.map(\.estimate), [nil, nil])
        let plain = lift(.bodyweightPlus, [(0, 8), (0, 12)])
        XCTAssertEqual(plain.scale, "Best set, reps")
        XCTAssertEqual(plain.points.map(\.value), [8, 12])
    }

    // MARK: Running

    func testRunningShowsDistancePerWeekAndTheLatestPaces() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        try phone.recordHealthRunsConnected(nowMs: noon)
        let newest = UUID()
        let twin = UUID()
        try importRuns(phone, [
            sample(newest, at: monday + day), sample(UUID(), at: monday, seconds: nil, distance: nil),
            sample(UUID(), at: monday - 1, distance: 7_400),
            // The newest run again, from another app, with less in it.
            sample(twin, "com.example.second", at: monday + day + minute, seconds: nil),
        ])
        let running = try progress(phone).running
        XCTAssertNil(running.empty)
        XCTAssertEqual(running.weeks.map(\.distance), ["–", "–", "–", "–", "–", "–", "7.40 km", "5.01 km"])
        XCTAssertEqual(running.weeks.suffix(2).map(\.detail), ["1 run", "2 runs · 1 without distance"])
        XCTAssertEqual(running.bars, [
            PhoneDistanceBar(
                label: "23 Nov", kilometres: 7.4, accessibilityLabel: "Last week", accessibilityValue: "7.40 km, 1 run"),
            PhoneDistanceBar(
                label: "30 Nov", kilometres: 5.012, accessibilityLabel: "This week",
                accessibilityValue: "5.01 km, 2 runs · 1 without distance"),
        ], "a week without a distance has no bar, not one of 0")
        XCTAssertEqual(running.week(nil)?.title, "This week")
        XCTAssertEqual(running.week("12 Oct")?.accessibilityText, "Week of 12 Oct, No runs")
        XCTAssertEqual(running.label(after: nil, forward: false), "23 Nov")
        XCTAssertEqual(running.latest.prefix(2).map(\.accessibilityText), [
            "Tue 1 Dec, 5.01 km, 5:31 /km", "Mon 30 Nov, distance not known, pace not known",
        ])
        XCTAssertEqual(running.latest.map(\.day), ["Tue 1 Dec", "Mon 30 Nov", "Sun 29 Nov"])
        XCTAssertEqual(running.latest.map(\.distance), ["5.01 km", "–", "7.40 km"])
        XCTAssertEqual(running.latest.map(\.pace), ["5:31 /km", "–", "3:44 /km"])
        XCTAssertEqual(running.latest.first?.runID, newest)

        for index in 0..<5 { try importRuns(phone, [sample(UUID(), at: monday - Int64(20 + index) * day)]) }
        XCTAssertEqual(try progress(phone).running.latest.count, 5)
    }
}
