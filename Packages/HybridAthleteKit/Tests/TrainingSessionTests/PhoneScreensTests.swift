import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F3-01b, the iPhone screens P1 to P6 as values, built from real stores: a watch logs, the phone
/// ingests what the test delivers, and the screens are read from the phone's store only.
///
/// PS1: every number comes from the phone's own store; a value it does not hold is a dash.
/// PS2: "Waiting for the watch" and "Not complete yet" appear exactly when the sync status says so.
/// PS3: warm-ups are listed, never counted; extras are labelled and counted; no volume across
/// exercises.
/// Fix round, 2 Dec: no "not done" while updates are missing or waiting; no computed duration;
/// extras explicit; sync wording; haptics from identified new events; A7 on the P2 presenter;
/// effort and warm-up-only text.
final class PhoneScreensTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    private let minute: Int64 = 60_000
    private let second: Int64 = 1_000

    /// A Gym A workout on the watch, with its slots by exercise.
    private struct Gym {
        let store: AppDatabase
        let started: StartedWorkout

        var workoutID: UUID { started.workoutID }

        func exerciseID(_ index: Int) -> UUID { started.exercises[index].performedExerciseID }

        func slots(_ exercise: Int, _ kind: SlotKind = .working) -> [UUID] {
            started.exercises[exercise].slots.filter { slot -> Bool in slot.kind == kind }
                .map { slot -> UUID in slot.occurrenceID }
        }

        static func start(_ store: AppDatabase, _ plan: SeededPlan, at nowMs: Int64) throws -> Gym {
            Gym(store: store, started: try store.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: nowMs))
        }

        @discardableResult
        func log(_ slot: UUID, _ weight: Int64, _ reps: Int64, rir: Int64? = nil, at nowMs: Int64) throws -> SetRecord {
            try store.confirmSet(
                token: UUID(), occurrenceID: slot, values: SetValues(weightGrams: weight, reps: reps, rir: rir), nowMs: nowMs)
        }

        /// The warm-up and every planned working set, at the plan's weights, 10 reps each.
        func logEverything(from nowMs: Int64) throws {
            try log(slots(0, .warmup)[0], 14_000, 10, at: nowMs)
            let weights: [Int64] = [28_000, 26_000, 18_000]
            for exercise in 0..<3 {
                for (index, slot) in slots(exercise).enumerated() {
                    try log(slot, weights[exercise], 10, at: nowMs + Int64(exercise * 3 + index + 1) * 1_000)
                }
            }
        }

        func finish(at nowMs: Int64) throws {
            _ = try store.finishWorkout(token: UUID(), workoutID: workoutID, nowMs: nowMs)
        }
    }

    /// Every operation the watch has written and not had acknowledged, in sequence order.
    private func operations(_ watch: AppDatabase) throws -> [WorkoutOperation] {
        try watch.pendingOperations().map(\.operation)
    }

    private func deliver(_ operations: [WorkoutOperation], to phone: AppDatabase, at nowMs: Int64) throws {
        for operation in operations { _ = try phone.ingest(operation, nowMs: nowMs) }
    }

    /// The F3-01a oracle, logged on the watch from 12:02 and finished at 12:49 (unless `finish` is
    /// false). 13 operations: start, warm-up, bench 1 to 3, add set, extra, row 1 to 3, press 1
    /// and 2, finish. The third press set is never logged.
    private func logOracle(_ watch: AppDatabase, finish: Bool = true) throws -> Gym {
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0, .warmup)[0], 14_000, 10, at: noon + minute)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + 3 * minute)
        try gym.log(gym.slots(0)[1], 28_000, 9, at: noon + 6 * minute)
        try gym.log(gym.slots(0)[2], 28_000, 8, at: noon + 9 * minute)
        let extra = try watch.addSet(token: UUID(), performedExerciseID: gym.exerciseID(0), kind: .working, nowMs: noon + 10 * minute)
        try gym.log(extra.occurrenceID, 28_000, 6, at: noon + 12 * minute)
        try gym.log(gym.slots(1)[0], 26_000, 10, at: noon + 15 * minute)
        try gym.log(gym.slots(1)[1], 26_000, 10, at: noon + 18 * minute)
        try gym.log(gym.slots(1)[2], 26_000, 9, at: noon + 21 * minute)
        try gym.log(gym.slots(2)[0], 18_000, 10, at: noon + 24 * minute)
        try gym.log(gym.slots(2)[1], 18_000, 9, at: noon + 27 * minute)
        if finish { try gym.finish(at: noon + 47 * minute) }
        return gym
    }

    /// Every string a phone screen shows for `read`.
    private func everyText(_ read: PhoneStoreRead, nowMs: Int64) -> [String] {
        var texts: [String] = []
        let today = PhoneToday.make(read, link: .connected, nowMs: nowMs, clock: utc)
        texts += [today.linkLine, today.banner?.title, today.banner?.detail, today.lastWorkout?.subtitle].compactMap { $0 }
        switch today.main {
        case .inProgress(let card):
            texts += [card.title, card.timesLine, card.receivedHeader] + card.exercises.map(\.detail)
        case .finishedToday(let card):
            texts += [card.chip, card.title, card.timesLine, card.totalsLine] + card.metrics.map(\.value)
        case .waitingForWatch, .idle:
            break
        }
        for workout in read.workouts {
            let detail = PhoneWorkoutDetail.make(workout, clock: utc)
            texts += [detail.chip] + detail.banners.flatMap { [$0.title, $0.detail] } + detail.metrics.map(\.value)
            for block in detail.exercises {
                texts += [block.header, block.footer] + block.rows.map(\.value) + block.rows.compactMap(\.note)
            }
        }
        for section in PhoneHistory.make(read, nowMs: nowMs, clock: utc).sections {
            texts += section.rows.map(\.subtitle) + section.rows.map(\.accessibilityText)
        }
        return texts
    }

    private func finishedCard(_ read: PhoneStoreRead, nowMs: Int64, file: StaticString = #filePath, line: UInt = #line) throws -> PhoneFinishedCard {
        guard case .finishedToday(let card) = PhoneToday.make(read, link: .connected, nowMs: nowMs, clock: utc).main else {
            XCTFail("no workout finished today", file: file, line: line)
            throw StoreError.invalid("no card")
        }
        return card
    }

    private func liveCard(_ read: PhoneStoreRead, file: StaticString = #filePath, line: UInt = #line) throws -> PhoneLiveCard {
        guard case .inProgress(let card) = PhoneToday.make(read, link: .connected, nowMs: noon, clock: utc).main else {
            XCTFail("no workout in progress", file: file, line: line)
            throw StoreError.invalid("no card")
        }
        return card
    }

    // MARK: PS2. Waiting for the watch

    func testNothingReceivedIsWaitingForTheWatchOnEveryTab() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)

        var read = try phone.phoneStoreRead()
        XCTAssertEqual(read.workouts, [])
        XCTAssertEqual(read.plans, [])
        XCTAssertNil(read.lastAppliedAtMs)
        var today = PhoneToday.make(read, link: .connected, nowMs: noon, clock: utc)
        XCTAssertEqual(today.main, .waitingForWatch(waiting: 0, missing: 0))
        XCTAssertEqual(PhoneWaiting.make(waiting: 0, missing: 0), PhoneWaiting(
            title: "Waiting for the watch",
            detail: "Nothing has arrived from the watch yet. Open Hybrid Athlete on the watch once so the two can find each other.",
            isCaution: false))
        XCTAssertNil(today.linkLine, "no link line while waiting, as the design says")
        XCTAssertNil(today.banner)
        XCTAssertNil(today.nextUp)
        XCTAssertNil(today.lastWorkout)
        XCTAssertTrue(PhoneHistory.make(read, nowMs: noon, clock: utc).isEmpty)
        XCTAssertTrue(PhonePlan.make(read, clock: utc).isEmpty)
        XCTAssertEqual(PhoneWatchFacts.make(read, link: .notInReach, clock: utc),
                       PhoneWatchFacts(link: "Not in reach", lastReceived: "–", waitingToArrive: "None known"))

        // Fix round 2, item 1. One set arrives before its workout's start, which has not arrived:
        // one update waits, one is known to be missing, and each is said for what it is.
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0, .warmup)[0], 14_000, 10, at: noon + minute)
        let sent = try operations(watch)
        XCTAssertEqual(try phone.ingest(sent[1], nowMs: noon + 2 * minute).disposition, .deferred)
        read = try phone.phoneStoreRead()
        today = PhoneToday.make(read, link: .connected, nowMs: noon, clock: utc)
        XCTAssertEqual(today.main, .waitingForWatch(waiting: 1, missing: 1))
        XCTAssertEqual(PhoneWaiting.make(waiting: 1, missing: 1), PhoneWaiting(
            title: "Waiting for the workout start",
            detail: "1 update arrived before the workout's start. It is waiting for the start. 1 update not received yet.",
            isCaution: true))
        XCTAssertEqual(PhoneWaiting.make(waiting: 2, missing: 0).detail,
                       "2 updates arrived before the workout's start. They are waiting for the start.")
        XCTAssertEqual(PhoneWaiting.make(waiting: 0, missing: 1), PhoneWaiting(
            title: "Waiting for the watch", detail: "1 update not received yet.", isCaution: true))
        XCTAssertTrue(PhoneHistory.make(read, nowMs: noon, clock: utc).isEmpty)
        XCTAssertEqual(PhoneWatchFacts.make(read, link: .connected, clock: utc).waitingToArrive, "2 updates")

        // The start alone arrives: the workout shows, the early set still waits and is not shown.
        _ = try phone.ingest(sent[0], nowMs: noon + 3 * minute)
        read = try phone.phoneStoreRead()
        today = PhoneToday.make(read, link: .connected, nowMs: noon, clock: utc)
        guard case .inProgress(let started) = today.main else { return XCTFail("the phone shows \(today.main)") }
        XCTAssertEqual(today.banner, PhoneBanner(tone: .caution, title: "Not complete yet", detail: "1 waiting."))
        XCTAssertEqual(today.linkLine, "Watch connected · 1 update on the way")
        XCTAssertEqual(started.receivedHeader, "Received so far · 0 of 9 planned")
        XCTAssertEqual(started.exercises.map(\.detail), ["–", "–", "–"])

        // The set is offered again: applied, nothing waits.
        _ = try phone.ingest(sent[1], nowMs: noon + 4 * minute)
        read = try phone.phoneStoreRead()
        today = PhoneToday.make(read, link: .connected, nowMs: noon, clock: utc)
        guard case .inProgress(let complete) = today.main else { return XCTFail("the phone shows \(today.main)") }
        XCTAssertNil(today.banner)
        XCTAssertEqual(today.linkLine, "Watch connected · all received so far")
        XCTAssertEqual(complete.exercises.map(\.detail), ["warm-up 14 kg × 10", "–", "–"])
        XCTAssertEqual(PhoneToday.make(read, link: .notInReach, nowMs: noon, clock: utc).linkLine, "Watch not in reach",
                       "away from the watch with no known gap: reachability only")
    }

    // MARK: PS1 and PS2. Not complete yet, on Today and on the workout

    func testNotCompleteYetAppearsExactlyWhileSomethingIsMissingOrWaiting() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0, .warmup)[0], 14_000, 10, at: noon + minute)
        let first = try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + 3 * minute)
        try gym.log(gym.slots(0)[1], 28_000, 9, at: noon + 6 * minute)
        _ = try watch.correctSet(
            token: UUID(), attemptID: first.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 28_000, reps: 11), nowMs: noon + 7 * minute)
        let sent = try operations(watch)
        XCTAssertEqual(sent.map(\.kind), [.startWorkout, .confirmSet, .confirmSet, .confirmSet, .correctSet])

        // Set 1 is lost on the way; its correction arrives and waits for it.
        let arrival = noon + 8 * minute + 30 * second
        try deliver([sent[0], sent[1], sent[3]], to: phone, at: noon + 8 * minute)
        XCTAssertEqual(try phone.ingest(sent[4], nowMs: arrival).disposition, .deferred)
        var read = try phone.phoneStoreRead()

        let today = PhoneToday.make(read, link: .notInReach, nowMs: noon + 9 * minute, clock: utc)
        XCTAssertEqual(today.banner, PhoneBanner(tone: .caution, title: "Not complete yet", detail: "1 update missing, 1 waiting."))
        XCTAssertEqual(today.banner?.accessibilityText, "Not complete yet, 1 update missing, 1 waiting")
        XCTAssertEqual(today.linkLine, "Watch not in reach · 2 updates on the way")
        XCTAssertNil(today.nextUp, "no Start button while a workout runs")
        guard case .inProgress(let card) = today.main else { return XCTFail("the phone shows \(today.main)") }
        XCTAssertEqual(card.title, "Gym A (synthetic)")
        XCTAssertEqual(card.timesLine, "Started 12:02 · last update 12:10:00", "the last applied operation, not the deferred one")
        XCTAssertEqual(card.receivedHeader, "Received so far · 1 of 9 planned", "set 1 is not here and the warm-up is not counted")
        XCTAssertEqual(card.exercises.map(\.detail), ["warm-up 14 kg × 10 · 28 kg × 9", "–", "–"])

        var detail = PhoneWorkoutDetail.make(try XCTUnwrap(read.workouts.first), clock: utc)
        XCTAssertEqual(detail.chip, "In progress on the watch")
        XCTAssertEqual(detail.banners, [
            PhoneBanner(tone: .caution, title: "Not complete yet", detail: "1 update missing, 1 waiting. Last update 12:10:00."),
        ], "no incomplete-session banner while the workout runs")
        XCTAssertEqual(detail.metrics.map(\.value), ["–", "–", "–"], "no ticking duration, heart rate or energy")
        let bench = detail.exercises[0]
        XCTAssertEqual(bench.rows.map(\.label), ["Warm-up", "Set 1", "Set 2", "Set 3"])
        XCTAssertEqual(bench.rows.map(\.value), ["14 kg × 10", "–", "28 kg × 9", "–"])
        XCTAssertEqual(bench.rows.map(\.isReceived), [true, false, true, false])
        XCTAssertEqual(bench.rows[1].accessibilityText, "Set 1, not received")
        XCTAssertEqual(bench.footer, "1 of 3 planned received · 9 reps · volume 504 kg · warm-up not counted")
        XCTAssertEqual(detail.exercises[1].rows.map(\.value), ["–", "–", "–"], "the plan's suggestion is never shown")
        XCTAssertEqual(detail.exercises[1].footer, "0 of 3 planned received")

        // Set 1 arrives and the correction is offered again: complete, and set 1 shows its corrected value.
        _ = try phone.ingest(sent[2], nowMs: noon + 9 * minute)
        _ = try phone.ingest(sent[4], nowMs: noon + 9 * minute)
        read = try phone.phoneStoreRead()
        XCTAssertNil(PhoneToday.make(read, link: .connected, nowMs: noon + 9 * minute, clock: utc).banner)
        detail = PhoneWorkoutDetail.make(try XCTUnwrap(read.workouts.first), clock: utc)
        XCTAssertEqual(detail.banners, [])
        XCTAssertEqual(detail.exercises[0].rows.map(\.value), ["14 kg × 10", "28 kg × 11", "28 kg × 9", "–"])
        XCTAssertEqual(detail.exercises[0].rows.map(\.note), [nil, "corrected", nil, nil])
        XCTAssertEqual(detail.exercises[0].footer, "20 reps · volume 1,120 kg · warm-up not counted")
        XCTAssertEqual(detail.exercises[1].footer, "No sets received")
        XCTAssertEqual(
            try XCTUnwrap(read.workouts.first).summary, try watch.summary(workoutID: gym.workoutID),
            "the phone's numbers are the watch's once everything has arrived")
    }

    func testARemovedSetIsADashNeverItsOldValue() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        let first = try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + minute)
        _ = try watch.voidSet(token: UUID(), attemptID: first.attemptID, expectedRevision: 1, nowMs: noon + 2 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 3 * minute)

        let read = try phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first)
        let bench = PhoneWorkoutDetail.make(workout, clock: utc).exercises[0]
        XCTAssertEqual(bench.rows.map(\.value), ["–", "–", "–", "–"])
        XCTAssertEqual(bench.footer, "No sets received")
        XCTAssertEqual(PhoneHistoryRow.make(workout, clock: utc).subtitle, "In progress on the watch · 0 of 9 planned received")
        XCTAssertEqual(try liveCard(read).receivedHeader, "Received so far · 0 of 9 planned")
        XCTAssertFalse(everyText(read, nowMs: noon + 3 * minute).contains { $0.contains("28 kg") })
    }

    // MARK: PS3. The oracle on the phone

    func testTheOracleOnThePhoneCountsExtrasNotWarmUpsAndNeverTotalsVolume() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        _ = try logOracle(watch)
        try deliver(try operations(watch), to: phone, at: noon + 48 * minute)
        let read = try phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first)

        let detail = PhoneWorkoutDetail.make(workout, clock: utc)
        XCTAssertEqual(detail.title, "Gym A (synthetic)")
        XCTAssertTrue(detail.isFinished)
        XCTAssertEqual(detail.chip, "Finished · Wed 2 Dec · 12:02 – 12:49")
        XCTAssertEqual(detail.banners, [
            PhoneBanner(tone: .caution, title: "Incomplete session", detail: "1 planned set not done."),
        ], "everything has arrived, so the missing press set really was not done")
        XCTAssertEqual(detail.metrics, [
            PhoneMetric(label: "Duration", value: "–"),
            PhoneMetric(label: "Avg heart rate", value: "–"),
            PhoneMetric(label: "Energy", value: "–"),
        ], "the session's duration is the watch's to send (F3-07)")
        XCTAssertEqual(detail.exercises.map(\.header), [
            "Dumbbell bench press · per dumbbell", "Dumbbell row · per dumbbell", "Dumbbell shoulder press · per dumbbell",
        ])
        let bench = detail.exercises[0]
        XCTAssertEqual(bench.rows.map(\.label), ["Warm-up", "Set 1", "Set 2", "Set 3", "Set 4"])
        XCTAssertEqual(bench.rows.map(\.value), ["14 kg × 10", "28 kg × 10", "28 kg × 9", "28 kg × 8", "28 kg × 6"])
        XCTAssertEqual(bench.rows.map(\.note), [nil, nil, nil, nil, "extra"])
        XCTAssertEqual(bench.rows.map(\.isWarmup), [true, false, false, false, false])
        XCTAssertEqual(bench.footer, "33 reps · volume 1,848 kg · warm-up not counted", "the extra counts, the warm-up does not")
        XCTAssertEqual(detail.exercises[1].footer, "29 reps · volume 1,508 kg")
        let press = detail.exercises[2]
        XCTAssertEqual(press.rows.map(\.value), ["18 kg × 10", "18 kg × 9", "–"])
        XCTAssertEqual(press.footer, "19 reps · volume 684 kg")

        let today = PhoneToday.make(read, link: .connected, nowMs: noon + 60 * minute, clock: utc)
        XCTAssertNil(today.banner)
        XCTAssertNil(today.lastWorkout)
        let card = try finishedCard(read, nowMs: noon + 60 * minute)
        XCTAssertEqual(card.chip, "Finished 12:49")
        XCTAssertEqual(card.timesLine, "12:02 – 12:49")
        XCTAssertEqual(card.totalsLine, "8 of 9 planned · 1 extra · 81 reps", "the extra is named, the warm-up is not counted")
        XCTAssertEqual(card.metrics.map(\.value), ["–", "–", "–"])
        XCTAssertEqual(today.nextUp?.title, "Gym A (synthetic)")

        let history = PhoneHistory.make(read, nowMs: noon + 60 * minute, clock: utc)
        XCTAssertEqual(history.sections.map(\.title), ["This week"])
        XCTAssertEqual(history.sections[0].rows.map(\.subtitle), ["Wed 2 Dec · 8 of 9 planned · 1 extra · 12:02 – 12:49"])
        XCTAssertEqual(history.sections[0].rows.map(\.trailing), [.incomplete])
        XCTAssertEqual(
            history.sections[0].rows[0].accessibilityText,
            "Gym A (synthetic), Wed 2 Dec · 8 of 9 planned · 1 extra · 12:02 – 12:49, incomplete")

        // The workout's total over every exercise (4,040 kg·reps) is never shown on the phone.
        let texts = everyText(read, nowMs: noon + 60 * minute)
        XCTAssertFalse(texts.contains { $0.contains("4,040") }, "no volume across exercises: \(texts)")
        XCTAssertFalse(texts.contains { $0.contains("91 reps") }, "the warm-up's reps are never counted")
        XCTAssertFalse(texts.contains { $0.contains("47 min") }, "no duration computed on the phone")
    }

    // Fix round, item 3: extras are explicit on P1 live, P1 finished and P3, before and after the finish.
    func testTheSameWorkoutBeforeAndAfterTheFinishNamesItsExtra() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let gym = try logOracle(watch, finish: false)
        try deliver(try operations(watch), to: phone, at: noon + 28 * minute)
        var read = try phone.phoneStoreRead()
        let live = try liveCard(read)
        XCTAssertEqual(live.receivedHeader, "Received so far · 8 of 9 planned · 1 extra", "the warm-up is not counted")
        XCTAssertEqual(live.exercises.map(\.detail), [
            "warm-up 14 kg × 10 · 28 kg × 10, 9, 8 · extra 28 kg × 6", "26 kg × 10, 10, 9", "18 kg × 10, 9",
        ])
        let running = try XCTUnwrap(read.workouts.first)
        XCTAssertEqual(PhoneHistoryRow.make(running, clock: utc).subtitle, "In progress on the watch · 8 of 9 planned received · 1 extra")
        XCTAssertEqual(PhoneWorkoutDetail.make(running, clock: utc).banners, [], "nothing is called not done while it runs")

        try gym.finish(at: noon + 47 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 48 * minute)
        read = try phone.phoneStoreRead()
        XCTAssertEqual(try finishedCard(read, nowMs: noon + 60 * minute).totalsLine, "8 of 9 planned · 1 extra · 81 reps")
        XCTAssertEqual(
            PhoneHistoryRow.make(try XCTUnwrap(read.workouts.first), clock: utc).subtitle,
            "Wed 2 Dec · 8 of 9 planned · 1 extra · 12:02 – 12:49")
    }

    // Fix round, item 1 (blocker): while updates are missing or waiting, no screen says a set was not done.
    func testNoSetIsCalledNotDoneUntilTheUpdatesHaveSettledInEitherOrder() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        _ = try logOracle(watch)
        let sent = try operations(watch)
        XCTAssertEqual(sent.count, 13)
        let later = noon + 60 * minute

        func assertNothingCalledNotDone(_ read: PhoneStoreRead, file: StaticString = #filePath, line: UInt = #line) {
            let texts = everyText(read, nowMs: later)
            XCTAssertFalse(texts.contains { $0.contains("not done") || $0.contains("Incomplete") || $0.contains("incomplete") },
                           "\(texts)", file: file, line: line)
            XCTAssertEqual(PhoneHistory.make(read, nowMs: later, clock: utc).sections.first?.rows.first?.trailing,
                           .notCompleteYet, file: file, line: line)
        }

        func assertSkippedSetIsNamed(_ phone: AppDatabase, file: StaticString = #filePath, line: UInt = #line) throws {
            let read = try phone.phoneStoreRead()
            let workout = try XCTUnwrap(read.workouts.first)
            XCTAssertEqual(PhoneWorkoutDetail.make(workout, clock: utc).banners, [
                PhoneBanner(tone: .caution, title: "Incomplete session", detail: "1 planned set not done."),
            ], file: file, line: line)
            let row = PhoneHistoryRow.make(workout, clock: utc)
            XCTAssertEqual(row.trailing, .incomplete, file: file, line: line)
            XCTAssertEqual(row.subtitle, "Wed 2 Dec · 8 of 9 planned · 1 extra · 12:02 – 12:49", file: file, line: line)
            XCTAssertEqual(try finishedCard(read, nowMs: later).totalsLine, "8 of 9 planned · 1 extra · 81 reps",
                           file: file, line: line)
        }

        // In order, with press set 2 lost on the way: the phone knows one update is missing.
        let inOrder = try folder.open("phone-in-order", .phone)
        try deliver(sent.enumerated().filter { $0.offset != 11 }.map(\.element), to: inOrder, at: noon + 48 * minute)
        var read = try inOrder.phoneStoreRead()
        assertNothingCalledNotDone(read)
        var workout = try XCTUnwrap(read.workouts.first)
        var detail = PhoneWorkoutDetail.make(workout, clock: utc)
        XCTAssertEqual(detail.banners.map(\.title), ["Not complete yet"])
        XCTAssertEqual(detail.exercises[2].footer, "1 of 3 planned received · 10 reps · volume 360 kg")
        XCTAssertEqual(PhoneHistoryRow.make(workout, clock: utc).subtitle, "Wed 2 Dec · 7 of 9 planned received · 1 extra · 12:02 – 12:49")
        XCTAssertEqual(try finishedCard(read, nowMs: later).totalsLine, "7 of 9 planned received · 1 extra · 72 reps")
        // It arrives: now the third press set, which really was skipped, is named.
        _ = try inOrder.ingest(sent[11], nowMs: noon + 50 * minute)
        try assertSkippedSetIsNamed(inOrder)

        // In reverse: everything but the start waits for something.
        let reversed = try folder.open("phone-reversed", .phone)
        try deliver(sent.reversed(), to: reversed, at: noon + 48 * minute)
        read = try reversed.phoneStoreRead()
        workout = try XCTUnwrap(read.workouts.first)
        XCTAssertEqual(workout.deferredCount, 12)
        XCTAssertEqual(workout.summary.status, .active, "the finish waits too")
        detail = PhoneWorkoutDetail.make(workout, clock: utc)
        XCTAssertEqual(detail.banners.map(\.title), ["Not complete yet"])
        XCTAssertEqual(detail.exercises.map(\.footer), ["0 of 3 planned received", "0 of 3 planned received", "0 of 3 planned received"])
        XCTAssertFalse(everyText(read, nowMs: later).contains { $0.contains("not done") || $0.contains("ncomplete") })
        // Offered again in order, as the watch's pending list does, until it settles.
        for _ in 0..<3 { try deliver(sent, to: reversed, at: noon + 50 * minute) }
        try assertSkippedSetIsNamed(reversed)
    }

    func testVolumeIsNotComputedForATotalLoadAndNotTotalledWithOtherExercises() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(
            token: UUID(),
            plan: SyntheticPlan(
                programmeVersion: 3, sessionName: "Mixed (synthetic)",
                exercises: [
                    SyntheticExercise(exerciseKey: "db-row", workingSets: 1, suggestedWeightGrams: 26_000, suggestedReps: 10),
                    SyntheticExercise(
                        exerciseKey: "leg-press", equipmentKey: "leg-press-machine", loadConvention: .total,
                        implementCount: 1, workingSets: 1, suggestedWeightGrams: 120_000, suggestedReps: 10),
                ]))
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0)[0], 26_000, 10, at: noon + minute)
        try gym.log(gym.slots(1)[0], 120_000, 12, at: noon + 2 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 3 * minute)
        let read = try phone.phoneStoreRead()
        let detail = PhoneWorkoutDetail.make(try XCTUnwrap(read.workouts.first), clock: utc)
        XCTAssertEqual(detail.exercises.map(\.header), ["Dumbbell row · per dumbbell", "leg-press · total load"])
        XCTAssertEqual(detail.exercises.map(\.footer), ["10 reps · volume 520 kg", "12 reps · volume not computed for this load"])
        let library = PhonePlan.make(read, clock: utc).library
        XCTAssertEqual(library.map(\.libraryLine), ["Dumbbells · kg each", "leg-press-machine · kg"])
        XCTAssertEqual(library.map(\.loadFooter), [
            "The watch shows KG EACH. Volume counts both dumbbells.",
            "The watch shows KG. Volume is not computed for this load.",
        ])
    }

    // MARK: After F3-01a: a set the phone refused, and its correction refused with it (parentRefused)

    func testASetThePhoneRefusedIsNeverCalledNotDone() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + minute)
        let second = try gym.log(gym.slots(0)[1], 28_000, 9, at: noon + 2 * minute)
        _ = try watch.correctSet(
            token: UUID(), attemptID: second.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 28_000, reps: 8), nowMs: noon + 3 * minute)
        try gym.finish(at: noon + 4 * minute)
        let sent = try operations(watch)
        XCTAssertEqual(sent.map(\.kind), [.startWorkout, .confirmSet, .confirmSet, .correctSet, .finishWorkout])

        // Set 2 first reaches the phone garbled under its own ID (no reps): refused, and the real
        // one under that ID is refused too. Its correction can then never apply: refused, not left waiting.
        let real = sent[2]
        let body = try XCTUnwrap(BodyCoding.decode(ConfirmSetBody.self, real))
        let garbled = WorkoutOperation(
            operationID: real.operationID, senderInstallationID: real.senderInstallationID,
            senderEpoch: real.senderEpoch, sequence: real.sequence, writerGeneration: real.writerGeneration,
            workoutID: real.workoutID, kind: real.kind,
            body: try BodyCoding.encode(ConfirmSetBody(
                attemptID: body.attemptID, occurrenceID: body.occurrenceID, priorAttemptID: nil,
                values: SetValues(weightGrams: 28_000, reps: 0), confirmedAtMs: body.confirmedAtMs)))
        XCTAssertEqual(try phone.ingest(garbled, nowMs: noon + 5 * minute).reason, .invalid)
        try deliver(sent, to: phone, at: noon + 5 * minute)
        XCTAssertEqual(try phone.ingest(sent[3], nowMs: noon + 6 * minute).reason, .parentRefused)

        let read = try phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first)
        XCTAssertEqual(workout.summary.status, .finished)
        XCTAssertEqual([workout.missingCount, workout.deferredCount, workout.refusedCount], [0, 0, 2])
        let detail = PhoneWorkoutDetail.make(workout, clock: utc)
        XCTAssertEqual(detail.banners, [
            PhoneBanner(
                tone: .failed, title: "Some updates from the watch were refused",
                detail: "This phone refused 2 updates for this workout. See Settings › Diagnostics for the sync status."),
            PhoneBanner(tone: .caution, title: "Incomplete session", detail: "8 planned sets not on this phone."),
        ], "the watch did set 2; the phone refused it, so it is not called not done")
        XCTAssertEqual(detail.exercises[0].rows.map(\.value), ["–", "28 kg × 10", "–", "–"])
        XCTAssertFalse(everyText(read, nowMs: noon + 10 * minute).contains { $0.contains("not done") })

        // Follow-up, 3 Dec, item 3: the history row, Today's last-workout row and the finished card
        // keep the received count and say what was refused; none says "Incomplete".
        let row = PhoneHistoryRow.make(workout, clock: utc)
        XCTAssertEqual(row.subtitle, "Wed 2 Dec · 1 of 9 planned received · 2 refused · 12:02 – 12:06")
        XCTAssertEqual(row.trailing, .refused)
        XCTAssertEqual(
            row.accessibilityText,
            "Gym A (synthetic), Wed 2 Dec · 1 of 9 planned received · 2 refused · 12:02 – 12:06, some updates refused")
        XCTAssertEqual(try finishedCard(read, nowMs: noon + 10 * minute).totalsLine, "1 of 9 planned received · 2 refused · 10 reps")
        let later = PhoneToday.make(read, link: .connected, nowMs: noon + 2 * 24 * 60 * minute, clock: utc)
        XCTAssertEqual(later.main, .idle)
        XCTAssertEqual(later.lastWorkout, row)
    }

    /// Fix round 3 (phone b): a finished workout with refused updates and one still missing. The
    /// hourglass takes the trailing mark while anything is pending; the subtitle still says what
    /// was refused.
    func testARefusalWithAMissingUpdateShowsTheHourglassAndStillSaysRefused() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + minute)
        let secondSet = try gym.log(gym.slots(0)[1], 28_000, 9, at: noon + 2 * minute)
        _ = try watch.correctSet(
            token: UUID(), attemptID: secondSet.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 28_000, reps: 8), nowMs: noon + 3 * minute)
        try gym.log(gym.slots(0)[2], 28_000, 8, at: noon + 3 * minute + 30 * second)
        try gym.finish(at: noon + 4 * minute)
        let sent = try operations(watch)
        XCTAssertEqual(sent.map(\.kind), [.startWorkout, .confirmSet, .confirmSet, .correctSet, .confirmSet, .finishWorkout])

        // Set 2 garbled under its own ID: refused, its correction with it. Set 3 is lost on the way.
        let real = sent[2]
        let body = try XCTUnwrap(BodyCoding.decode(ConfirmSetBody.self, real))
        let garbled = WorkoutOperation(
            operationID: real.operationID, senderInstallationID: real.senderInstallationID,
            senderEpoch: real.senderEpoch, sequence: real.sequence, writerGeneration: real.writerGeneration,
            workoutID: real.workoutID, kind: real.kind,
            body: try BodyCoding.encode(ConfirmSetBody(
                attemptID: body.attemptID, occurrenceID: body.occurrenceID, priorAttemptID: nil,
                values: SetValues(weightGrams: 28_000, reps: 0), confirmedAtMs: body.confirmedAtMs)))
        XCTAssertEqual(try phone.ingest(garbled, nowMs: noon + 5 * minute).reason, .invalid)
        try deliver([sent[0], sent[1], sent[2], sent[3], sent[5]], to: phone, at: noon + 5 * minute)

        let read = try phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first)
        XCTAssertEqual(workout.summary.status, .finished)
        XCTAssertEqual(workout.refusedCount, 2)
        XCTAssertGreaterThan(workout.missingCount + workout.deferredCount, 0, "set 3 is still to come")

        let row = PhoneHistoryRow.make(workout, clock: utc)
        XCTAssertEqual(row.trailing, .notCompleteYet, "the hourglass while anything is pending")
        XCTAssertEqual(row.subtitle, "Wed 2 Dec · 1 of 9 planned received · 2 refused · 12:02 – 12:06")
        XCTAssertTrue(row.accessibilityText.contains("2 refused"))
    }

    // MARK: Fix round, item 6: the A7 device sequence on phoneStoreRead and the P2 presenter

    func testTheA7SequenceOnThePhonesWorkoutScreen() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .benchPress)
        let gym = try Gym.start(watch, plan, at: noon)
        let slots = gym.slots(0)

        func bench(file: StaticString = #filePath, line: UInt = #line) throws -> PhoneExerciseBlock {
            try sync(watch, phone)
            let workout = try XCTUnwrap(try phone.phoneStoreRead().workouts.first, file: file, line: line)
            XCTAssertEqual(workout.summary, try watch.summary(workoutID: gym.workoutID), file: file, line: line)
            return PhoneWorkoutDetail.make(workout, clock: utc).exercises[0]
        }

        try gym.log(slots[0], 28_000, 10, at: noon + minute)
        try gym.log(slots[1], 28_000, 9, at: noon + 2 * minute)
        let third = try gym.log(slots[2], 28_000, 8, at: noon + 3 * minute)
        var shown = try bench()
        XCTAssertEqual(shown.header, "Dumbbell bench press · per dumbbell")
        XCTAssertEqual(shown.rows.map(\.label), ["Set 1", "Set 2", "Set 3"])
        XCTAssertEqual(shown.rows.map(\.value), ["28 kg × 10", "28 kg × 9", "28 kg × 8"])
        XCTAssertEqual(shown.footer, "27 reps · volume 1,512 kg")

        _ = try watch.correctSet(
            token: UUID(), attemptID: third.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 28_000, reps: 7), nowMs: noon + 4 * minute)
        shown = try bench()
        XCTAssertEqual(shown.rows.map(\.value), ["28 kg × 10", "28 kg × 9", "28 kg × 7"])
        XCTAssertEqual(shown.rows.map(\.note), [nil, nil, "corrected"])
        XCTAssertEqual(shown.footer, "26 reps · volume 1,456 kg")

        _ = try watch.voidSet(token: UUID(), attemptID: third.attemptID, expectedRevision: 2, nowMs: noon + 5 * minute)
        shown = try bench()
        XCTAssertEqual(shown.rows.map(\.value), ["28 kg × 10", "28 kg × 9", "–"])
        XCTAssertEqual(shown.footer, "19 reps · volume 1,064 kg")

        try gym.finish(at: noon + 6 * minute)
        shown = try bench()
        let read = try phone.phoneStoreRead()
        let workout = try XCTUnwrap(read.workouts.first)
        let detail = PhoneWorkoutDetail.make(workout, clock: utc)
        XCTAssertEqual(detail.banners, [
            PhoneBanner(tone: .caution, title: "Incomplete session", detail: "1 planned set not done."),
        ])
        XCTAssertEqual(shown.footer, "19 reps · volume 1,064 kg")
        XCTAssertEqual(PhoneHistoryRow.make(workout, clock: utc).trailing, .incomplete)
        XCTAssertEqual(PhoneHistoryRow.make(workout, clock: utc).subtitle, "Wed 2 Dec · 2 of 3 planned · 12:02 – 12:08")
    }

    // MARK: Fix round, item 7 and Q4: effort, a re-logged set, a warm-up-only exercise

    func testEffortARelogAndAWarmUpOnlyExerciseAreSaidPlainly() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0, .warmup)[0], 14_000, 10, at: noon + minute)
        try gym.log(gym.slots(1)[0], 26_000, 10, rir: 1, at: noon + 2 * minute)
        let second = try gym.log(gym.slots(1)[1], 26_000, 8, at: noon + 3 * minute)
        _ = try watch.voidSet(token: UUID(), attemptID: second.attemptID, expectedRevision: 1, nowMs: noon + 4 * minute)
        try gym.log(gym.slots(1)[1], 26_000, 9, at: noon + 5 * minute)
        // The coordinator's ruling, 2 Dec: a correction of the effort alone is not "corrected".
        let third = try gym.log(gym.slots(1)[2], 26_000, 8, at: noon + 6 * minute)
        _ = try watch.correctSet(
            token: UUID(), attemptID: third.attemptID, expectedRevision: 1,
            values: SetValues(weightGrams: 26_000, reps: 8, rir: 2), nowMs: noon + 7 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 8 * minute)

        let detail = PhoneWorkoutDetail.make(try XCTUnwrap(try phone.phoneStoreRead().workouts.first), clock: utc)
        XCTAssertEqual(detail.exercises[0].footer, "No working sets received · warm-up not counted")
        let row = detail.exercises[1]
        XCTAssertEqual(row.rows.map(\.value), ["26 kg × 10", "26 kg × 9", "26 kg × 8"])
        XCTAssertEqual(row.rows.map(\.note), ["1 left", "corrected", "2 left"],
                       "logged again after a removal is a correction; a change of effort alone is not")
        XCTAssertEqual(row.rows[0].accessibilityText, "Set 1, 26 kg × 10, 1 left")
        XCTAssertEqual(row.rows[2].accessibilityText, "Set 3, 26 kg × 8, 2 left")
        XCTAssertEqual(row.footer, "27 reps · volume 1,404 kg")
    }

    // MARK: P1 and P3. Today's states and the history

    func testHistoryIsNewestFirstByWeekThenMonthAndTodayLeadsWithTheNextWorkout() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        // Tue 20 Oct, complete, 08:00 to 08:44.
        var gym = try Gym.start(watch, plan, at: 1_792_483_200_000)
        try gym.logEverything(from: 1_792_483_200_000 + minute)
        try gym.finish(at: 1_792_483_200_000 + 44 * minute)
        // Mon 16 Nov, complete, 08:00 to 09:05.
        gym = try Gym.start(watch, plan, at: 1_794_816_000_000)
        try gym.logEverything(from: 1_794_816_000_000 + minute)
        try gym.finish(at: 1_794_816_000_000 + 65 * minute)
        // Thu 26 Nov, two sets, 18:00 to 18:41.
        gym = try Gym.start(watch, plan, at: 1_795_716_000_000)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: 1_795_716_000_000 + minute)
        try gym.log(gym.slots(0)[1], 28_000, 10, at: 1_795_716_000_000 + 2 * minute)
        try gym.finish(at: 1_795_716_000_000 + 41 * minute)
        // Mon 30 Nov, complete, 09:00 to 09:45.
        gym = try Gym.start(watch, plan, at: 1_796_029_200_000)
        try gym.logEverything(from: 1_796_029_200_000 + minute)
        try gym.finish(at: 1_796_029_200_000 + 45 * minute)
        let monday = gym.workoutID
        try deliver(try operations(watch), to: phone, at: 1_796_029_200_000 + 46 * minute)

        // Wednesday 2 Dec before noon: nothing running, nothing finished today.
        var read = try phone.phoneStoreRead()
        let history = PhoneHistory.make(read, nowMs: noon, clock: utc)
        XCTAssertEqual(history.sections.map(\.title), ["This week", "Last week", "November 2026", "October 2026"])
        XCTAssertEqual(history.sections.flatMap(\.rows).map(\.subtitle), [
            "Mon 30 Nov · 9 of 9 planned · 09:00 – 09:45", "Thu 26 Nov · 2 of 9 planned · 18:00 – 18:41",
            "Mon 16 Nov · 9 of 9 planned · 08:00 – 09:05", "Tue 20 Oct · 9 of 9 planned · 08:00 – 08:44",
        ])
        XCTAssertEqual(history.sections.flatMap(\.rows).map(\.trailing), [.chevron, .incomplete, .chevron, .chevron])

        var today = PhoneToday.make(read, link: .connected, nowMs: noon, clock: utc)
        XCTAssertEqual(today.main, .idle)
        XCTAssertNil(today.banner)
        XCTAssertEqual(today.lastWorkout?.workoutID, monday)
        XCTAssertEqual(today.lastWorkout?.subtitle, "Mon 30 Nov · 9 of 9 planned · 09:00 – 09:45")
        let next = try XCTUnwrap(today.nextUp)
        XCTAssertEqual(next.title, "Gym A (synthetic)")
        XCTAssertEqual(next.summary, "3 exercises · 9 sets")
        XCTAssertEqual(next.exercises, [
            PhoneLine(title: "Dumbbell bench press", detail: "1 warm-up · 3 × 8–12"),
            PhoneLine(title: "Dumbbell row", detail: "3 × 8–12"),
            PhoneLine(title: "Dumbbell shoulder press", detail: "3 × 8–12"),
        ])
        XCTAssertEqual(next.plannedSessionID, read.plans.first?.plannedSessionID, "what Start on watch asks for (F3-07b)")

        // A workout starts now: it leads Today and History; the last workout is Monday's.
        let now = try Gym.start(watch, plan, at: noon)
        if let entry = try watch.pendingOperations().last { _ = try phone.ingest(entry.operation, nowMs: noon + second) }
        read = try phone.phoneStoreRead()
        today = PhoneToday.make(read, link: .connected, nowMs: noon + minute, clock: utc)
        guard case .inProgress(let card) = today.main else { return XCTFail("the phone shows \(today.main)") }
        XCTAssertEqual(card.workoutID, now.workoutID)
        XCTAssertEqual(card.timesLine, "Started 12:02 · last update 12:02:01")
        XCTAssertEqual(today.lastWorkout?.workoutID, monday)
        let first = try XCTUnwrap(PhoneHistory.make(read, nowMs: noon + minute, clock: utc).sections.first?.rows.first)
        XCTAssertEqual(first.subtitle, "In progress on the watch · 0 of 9 planned received")
        XCTAssertEqual(first.trailing, .inProgress)
    }

    // MARK: P4 and P5. The plans the phone has received

    func testThePlanTabShowsThePlansCarriedByReceivedStartsReadOnly() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let versionOne = try watch.seedSyntheticPlan(token: UUID(), plan: .benchPress)
        var gym = try Gym.start(watch, versionOne, at: 1_796_029_200_000)
        try gym.log(gym.slots(0)[0], 26_000, 8, at: 1_796_029_200_000 + minute)
        try gym.finish(at: 1_796_029_200_000 + 30 * minute)
        let gymA = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        gym = try Gym.start(watch, gymA, at: noon)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + minute)
        try gym.log(gym.slots(0)[1], 28_000, 9, at: noon + 2 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 3 * minute)

        let read = try phone.phoneStoreRead()
        XCTAssertEqual(read.plans.map(\.programmeVersion), [2, 1], "newest first, the order Start uses")
        let plan = PhonePlan.make(read, clock: utc)
        XCTAssertFalse(plan.isEmpty)
        XCTAssertEqual(plan.workouts.map(\.title), ["Gym A (synthetic)", "Synthetic upper A"])
        XCTAssertEqual(plan.workouts.map(\.subtitle), ["3 exercises · 9 sets", "1 exercise · 3 sets"])
        XCTAssertEqual(plan.workouts[0].exercises.map(\.planLine), [
            "3 sets · 8–12 reps · rest 2:00", "3 sets · 8–12 reps · rest 1:30", "3 sets · 8–12 reps · rest 1:30",
        ])
        XCTAssertEqual(plan.workouts[1].exercises.map(\.planLine), ["3 sets · 8–10 reps · rest 2:00"])
        XCTAssertEqual(plan.library.map(\.title), ["Dumbbell bench press", "Dumbbell row", "Dumbbell shoulder press"])

        let bench = plan.library[0]
        XCTAssertEqual(bench.plannedExerciseID, gymA.plannedExerciseIDs[0], "from the newest plan")
        XCTAssertEqual(bench.libraryLine, "Dumbbells · kg each")
        XCTAssertEqual(bench.countedAs, "Per dumbbell")
        XCTAssertEqual(bench.step, "–", "the load step is not in the store yet")
        XCTAssertEqual(bench.reps, "8–12")
        XCTAssertEqual(bench.rest, "2:00")
        XCTAssertEqual(bench.warmups, "1")
        XCTAssertEqual(bench.whereText, "Not checked")
        XCTAssertEqual(bench.lastTimes, [
            PhoneLine(title: "Wed 2 Dec", detail: "28 kg × 10, 9"),
            PhoneLine(title: "Mon 30 Nov", detail: "26 kg × 8"),
        ])
        XCTAssertEqual(plan.library[1].lastTimes, [], "no row logged yet")
        XCTAssertTrue(PhonePlan.emptyDetail.contains("F3-02"))
    }

    // MARK: Shared parts

    func testLinkLineWatchFactsAndTextsAreFromIntegers() throws {
        XCTAssertEqual(PhoneWords.linkLine(.connected, onTheWay: 0), "Watch connected · all received so far")
        XCTAssertEqual(PhoneWords.linkLine(.connected, onTheWay: 1), "Watch connected · 1 update on the way")
        XCTAssertEqual(PhoneWords.linkLine(.notInReach, onTheWay: 0), "Watch not in reach")
        XCTAssertEqual(PhoneWords.linkLine(.noWatchApp, onTheWay: 0), "No watch app found")
        XCTAssertEqual(PhoneWords.linkLine(.noWatchApp, onTheWay: 3), "No watch app found · 3 updates on the way")
        XCTAssertNil(PhoneWords.notCompleteBanner(missing: 0, waiting: 0))
        XCTAssertEqual(PhoneWords.notCompleteBanner(missing: 2, waiting: 0)?.detail, "2 updates missing.")
        XCTAssertEqual(PhoneWords.notCompleteBanner(missing: 0, waiting: 1)?.detail, "1 waiting.")
        XCTAssertEqual(PhoneWords.span(startedAtMs: noon, finishedAtMs: noon + 47 * minute, clock: utc), "12:02 – 12:49")
        XCTAssertEqual(PhoneWords.span(startedAtMs: noon, finishedAtMs: nil, clock: utc), "12:02 – –")
        XCTAssertEqual(PhoneWords.sets([]), "–")
        XCTAssertEqual(utc.time(noon), "12:02")
        XCTAssertEqual(utc.timeWithSeconds(noon + 67 * second), "12:03:07")
        XCTAssertEqual(utc.day(noon), "Wed 2 Dec")
        XCTAssertEqual(utc.month(noon), "December 2026")
        XCTAssertEqual(PhoneClock(timeZone: TimeZone(secondsFromGMT: 3600)!).time(noon), "13:02")

        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        _ = try logOracle(watch)
        try deliver(try operations(watch), to: phone, at: noon + 47 * minute + 30 * second)
        let facts = PhoneWatchFacts.make(try phone.phoneStoreRead(), link: .connected, clock: utc)
        XCTAssertEqual(facts, PhoneWatchFacts(link: "Connected", lastReceived: "Wed 2 Dec, 12:49:30", waitingToArrive: "None known"))
    }

    // MARK: Haptics: identified new events, each once, in order, only in front (fix rounds 1 and 2)

    func testThePhoneBuzzesOncePerNewStartOrFinishOnlyInFront() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        var haptics = PhoneHaptics()
        haptics.sceneChanged(isActive: true)
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "the first read after launch is a silent baseline")

        // A start and its finish arrive in one reload: both play, in order. The same read again, or
        // the same operations delivered again, play nothing.
        var gym = try Gym.start(watch, plan, at: noon)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + minute)
        try gym.finish(at: noon + 2 * minute)
        let first = try operations(watch)
        try deliver(first, to: phone, at: noon + 3 * minute)
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [.started(gym.workoutID), .finished(gym.workoutID)])
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "a replayed read")
        try deliver(first, to: phone, at: noon + 4 * minute)
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "a replayed delivery")

        // A second workout's start arrives and is read while the app is in the background; its finish
        // arrives while the app is suspended and not reloading. Back in front: nothing plays.
        for entry in try watch.pendingOperations() { _ = try watch.acknowledge(try phone.ingest(entry.operation, nowMs: noon), nowMs: noon) }
        haptics.sceneChanged(isActive: false)
        gym = try Gym.start(watch, plan, at: noon + 10 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 10 * minute)
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "nothing plays in the background")
        try gym.finish(at: noon + 11 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 12 * minute)
        haptics.sceneChanged(isActive: true)
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "nothing plays on the return to the front")
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "and what was there stays known")

        // Fix round 2, item 3: back in front, the first read fails. The baseline waits for the
        // next read that succeeds, so the workout that arrived meanwhile is silent.
        for entry in try watch.pendingOperations() { _ = try watch.acknowledge(try phone.ingest(entry.operation, nowMs: noon), nowMs: noon) }
        haptics.sceneChanged(isActive: false)
        gym = try Gym.start(watch, plan, at: noon + 13 * minute)
        try gym.finish(at: noon + 14 * minute)
        try deliver(try operations(watch), to: phone, at: noon + 15 * minute)
        haptics.sceneChanged(isActive: true)
        XCTAssertEqual(haptics.reloaded(nil), [], "the read failed")
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [], "the listener's reload is the baseline")
        XCTAssertEqual(haptics.reloaded(try phone.phoneStoreRead()), [])

        // A fresh launch with workouts already stored: silent.
        var relaunched = PhoneHaptics()
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [])
        relaunched.sceneChanged(isActive: true)
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [])
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [], "and the stored workouts stay known")

        // In front: a new start plays; its finish and the first "Not complete yet" arriving in one
        // reload both play, finish first; filling the gap is silent.
        for entry in try watch.pendingOperations() { _ = try watch.acknowledge(try phone.ingest(entry.operation, nowMs: noon), nowMs: noon) }
        gym = try Gym.start(watch, plan, at: noon + 20 * minute)
        try gym.log(gym.slots(0)[0], 28_000, 10, at: noon + 21 * minute)
        try gym.log(gym.slots(0)[1], 28_000, 10, at: noon + 22 * minute)
        try gym.finish(at: noon + 23 * minute)
        let third = try operations(watch)
        XCTAssertEqual(third.count, 4)
        _ = try phone.ingest(third[0], nowMs: noon + 24 * minute)
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [.started(gym.workoutID)], "the watch's start arrived")
        _ = try phone.ingest(third[2], nowMs: noon + 24 * minute)
        _ = try phone.ingest(third[3], nowMs: noon + 24 * minute)
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [.finished(gym.workoutID), .notCompleteYet])
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [])
        _ = try phone.ingest(third[1], nowMs: noon + 24 * minute)
        XCTAssertEqual(relaunched.reloaded(try phone.phoneStoreRead()), [], "filling the gap is silent")
        XCTAssertTrue(PhoneHaptic.notCompleteYet.isWarning)
        XCTAssertFalse(PhoneHaptic.finished(gym.workoutID).isWarning)
    }

    // MARK: Follow-up, 3 Dec, items 1 and 2: one playback queue, in order, spaced, dropped out of front

    /// A clock a test sets by hand.
    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ start: Int64) { value = start }
        var nowMs: Int64 {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ ms: Int64) {
            lock.lock()
            value = ms
            lock.unlock()
        }
    }

    private func feedbackQueue(wall: ManualClock, monotonic: ManualClock) -> PhoneFeedbackQueue {
        PhoneFeedbackQueue(clocks: PhoneFeedbackClocks(wallMs: { wall.nowMs }, monotonicMs: { monotonic.nowMs }))
    }

    func testFeedbackPlaysInOrderAtLeastSpacedAndIsDroppedWhenTheAppLeavesTheFront() {
        let first = UUID()
        let second = UUID()
        let clock = ManualClock(0)
        var queue = feedbackQueue(wall: ManualClock(1_700_000_000_000), monotonic: clock)
        func next(_ ms: Int64, _ active: Bool) -> PhoneFeedbackQueue.Step {
            clock.set(ms)
            return queue.next(isActive: active)
        }
        XCTAssertEqual(PhoneFeedbackQueue.spacingMs, 400)
        XCTAssertEqual(next(0, true), .idle)

        queue.enqueue([.started(first), .finished(first)])
        XCTAssertEqual(next(1_000, true), .play(.started(first)))
        XCTAssertEqual(next(1_100, true), .wait(untilMs: 1_400), "at least 0.4 s apart")
        // A later reload's feedback queues behind; it never overtakes.
        queue.enqueue([.started(second), .notCompleteYet])
        XCTAssertEqual(next(1_400, true), .play(.finished(first)))
        XCTAssertEqual(next(1_401, true), .wait(untilMs: 1_800))
        XCTAssertEqual(next(1_850, true), .play(.started(second)))

        // The app leaves the front before the next buzz: what is queued is dropped, also for the return.
        XCTAssertEqual(next(2_300, false), .idle)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(next(2_400, true), .idle, "nothing stale plays on the return")

        // The spacing holds across an idle queue too: from the last buzz, not from the enqueue.
        queue.enqueue([.notCompleteYet])
        XCTAssertEqual(next(2_500, true), .play(.notCompleteYet))
        queue.enqueue([.finished(second)])
        XCTAssertEqual(next(2_600, true), .wait(untilMs: 2_900))
        XCTAssertEqual(next(2_900, true), .play(.finished(second)))
        XCTAssertEqual(next(3_000, true), .idle)
    }

    /// Fix round 3 (phone a): the wall clock jumps back an hour between two events, then forward
    /// an hour; the spacing and the player's sleep follow the monotonic clock only.
    func testTheHapticSpacingRunsOnTheMonotonicClockWhateverTheWallClockDoes() {
        let wall = ManualClock(1_700_000_000_000)
        let monotonic = ManualClock(5_000)
        var queue = feedbackQueue(wall: wall, monotonic: monotonic)
        queue.enqueue([.notCompleteYet, .notCompleteYet, .notCompleteYet])
        XCTAssertEqual(queue.next(isActive: true), .play(.notCompleteYet))

        wall.set(1_700_000_000_000 - 3_600_000)
        monotonic.set(5_100)
        XCTAssertEqual(queue.next(isActive: true), .wait(untilMs: 5_400), "0.3 s still to wait, not an hour")
        XCTAssertEqual(queue.sleepMs(until: 5_400), 300)
        monotonic.set(5_400)
        XCTAssertEqual(queue.next(isActive: true), .play(.notCompleteYet), "the second buzz on time")

        wall.set(1_700_000_000_000 + 3_600_000)
        monotonic.set(5_500)
        XCTAssertEqual(queue.next(isActive: true), .wait(untilMs: 5_800), "the gap is not skipped")
        XCTAssertEqual(queue.sleepMs(until: 5_800), 300)
        monotonic.set(5_800)
        XCTAssertEqual(queue.next(isActive: true), .play(.notCompleteYet))
        XCTAssertEqual(queue.next(isActive: true), .idle)
    }
}
