import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-3: History in design v2 (S04), as values: week groups whose header is Progress's load for the week (UIH-T1),
/// and the rows' key figures and loads. Expected values are worked out by hand. Synthetic sessions only.
final class PhoneHistoryWeeksTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000
    /// Monday 1 December 2025, 00:00:00 UTC: 52 weeks before `monday`.
    private let lastYear: Int64 = 1_764_547_200_000

    // MARK: Fixtures

    /// A Gym A workout on the watch with one bench press set, finished `minutes` after its start.
    private func workout(_ watch: AppDatabase, _ plan: SeededPlan, at startedAtMs: Int64, minutes: Int64) throws -> UUID {
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: startedAtMs)
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[1].occurrenceID,
            values: SetValues(weightGrams: 28_000, reps: 10, rir: nil), nowMs: startedAtMs + minute)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: startedAtMs + minutes * minute)
        return started.workoutID
    }

    private func deliver(_ watch: AppDatabase, to phone: AppDatabase) throws {
        for entry in try watch.pendingOperations() { _ = try phone.ingest(entry.operation, nowMs: noon) }
    }

    /// A run of 1,661 s, 28 whole minutes, over 5,012 m: 5:31 /km.
    private func run(_ id: UUID, from source: String = "Apple Watch", at startedAtMs: Int64) -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: source,
            sourceBundle: source == "Apple Watch" ? "com.apple.health.SYNTHETIC" : "com.example.runner", device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 29 * minute, durationSeconds: 1_661,
            distanceMeters: 5_012, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
    }

    /// 45 min class and 30 min sparring.
    private func bjj(_ effort: Int64?, at startedAtMs: Int64) -> BJJEntry {
        BJJEntry(startedAtMs: startedAtMs, style: .noGi, classMinutes: 45, sparringMinutes: 30, effort: effort)
    }

    private func tap(_ value: Int64, _ subject: EffortSubject, _ phone: AppDatabase) throws {
        XCTAssertEqual(
            PhoneEffort.make(subject, efforts: try phone.sessionEfforts()).tap(value, subject, on: phone, nowMs: noon),
            .saved)
    }

    private struct Reads {
        let read: PhoneStoreRead
        let runs: PhoneRuns
        let bjj: [BJJSession]
        let efforts: SessionEfforts
    }

    /// This week: gym Mon 09:00 for 50 min at effort 6 (300); BJJ Mon 18:00, 75 min at effort 7 (525), and Mon 19:30
    /// without an effort; a run Tue 07:00, 28 min at effort 4 (112). 300 + 525 + 112 = 937.
    /// Last week: gym Mon 09:00 for 40 min at effort 5 (200); a run Tue 07:00 recorded twice, answered the same run
    /// and rated 3: 28 × 3 = 84, counted once. 200 + 84 = 284.
    /// Two weeks ago: BJJ Mon 18:00 without an effort: no load.
    /// Fifty-two weeks ago: BJJ Mon 18:00 at effort 2: 75 × 2 = 150.
    private func trained(_ folder: StoreFolder) throws -> Reads {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let earlier = try workout(watch, plan, at: monday - 7 * day + 9 * hour, minutes: 40)
        let gym = try workout(watch, plan, at: monday + 9 * hour, minutes: 50)
        try deliver(watch, to: phone)
        try tap(5, .workout(earlier), phone)
        try tap(6, .workout(gym), phone)
        try phone.recordHealthRunsConnected(nowMs: noon)
        let thisWeekRun = UUID()
        let watchRun = UUID()
        let copy = UUID()
        try phone.commitHealthRuns(
            HealthRunPage(
                added: [
                    run(thisWeekRun, at: monday + day + 7 * hour), run(watchRun, at: monday - 6 * day + 7 * hour),
                    run(copy, from: "Runner", at: monday - 6 * day + 7 * hour + minute),
                ],
                deleted: [], anchor: Data([1])),
            nowMs: noon)
        try phone.settleRunPair(RunPair(watchRun, copy), as: .same, nowMs: noon)
        try tap(4, .run(thisWeekRun, PhoneRuns(try phone.healthRunsRead())), phone)
        try tap(3, .run(watchRun, PhoneRuns(try phone.healthRunsRead())), phone)
        try phone.logBJJSession(UUID(), bjj(7, at: monday + 18 * hour), nowMs: noon)
        try phone.logBJJSession(UUID(), bjj(nil, at: monday + 19 * hour + 30 * minute), nowMs: noon)
        try phone.logBJJSession(UUID(), bjj(nil, at: monday - 14 * day + 18 * hour), nowMs: noon)
        try phone.logBJJSession(UUID(), bjj(2, at: lastYear + 18 * hour), nowMs: noon)
        return Reads(
            read: try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
            efforts: try phone.sessionEfforts())
    }

    private func history(_ reads: Reads, _ filter: PhoneHistoryFilter = .all) -> PhoneHistoryWeeks {
        PhoneHistoryWeeks.make(
            reads.read, runs: reads.runs, bjj: reads.bjj, efforts: reads.efforts, filter: filter, nowMs: noon, clock: utc)
    }

    /// Progress's weeks, back to the week of `lastYear`, from the same reads.
    private func progressWeeks(_ reads: Reads) throws -> [TrainingWeek] {
        let sessions = try XCTUnwrap(
            PhoneProgress.sessions(reads.read, runs: reads.runs, bjj: reads.bjj, efforts: reads.efforts))
        return TrainingWeek.weeks(sessions, count: 53, nowMs: noon, calendar: utc.calendar)
    }

    // MARK: UIH-T1

    func testEachWeekHeaderIsTheWeeksLoadWorkedOutByHand() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let shown = history(reads)
        XCTAssertEqual(
            shown.weeks.map(\.title), ["This week", "Last week", "Week of 16 Nov", "Week of 1 Dec 2025"])
        XCTAssertEqual(
            shown.weeks.map(\.weekStartMs), [monday, monday - 7 * day, monday - 14 * day, lastYear])
        // 300 + 525 + 112 = 937; 200 + 84 = 284.
        let expected: [Int64?] = [937, 284, nil, 150]
        XCTAssertEqual(shown.weeks.map(\.loadValue), expected)
        let texts: [String?] = ["load 937", "load 284", "load –", "load 150"]
        XCTAssertEqual(shown.weeks.map(\.load), texts)
        XCTAssertEqual(
            shown.weeks.map(\.accessibilityText),
            ["This week, load 937", "Last week, load 284", "Week of 16 Nov, no load", "Week of 1 Dec 2025, load 150"])
        // Every row is in its week: 4, 3 (the run twice), 1, 1.
        XCTAssertEqual(shown.weeks.map(\.entries.count), [4, 3, 1, 1])
    }

    func testEachWeekHeaderEqualsProgresssWeeklyLoad() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let weeks = try progressWeeks(reads)
        for week in history(reads).weeks {
            let progress = try XCTUnwrap(weeks.first { item -> Bool in item.weekStartMs == week.weekStartMs })
            XCTAssertEqual(week.loadValue, progress.total.load, week.title)
        }
        // A filter's header is Progress's load of that sport.
        let filters: [(PhoneHistoryFilter, Sport)] = [(.strength, .gym), (.runs, .running), (.bjj, .bjj)]
        for (filter, sport) in filters {
            let shown = history(reads, filter).weeks
            XCTAssertFalse(shown.isEmpty, filter.title)
            for week in shown {
                let progress = try XCTUnwrap(weeks.first { item -> Bool in item.weekStartMs == week.weekStartMs })
                XCTAssertEqual(week.loadValue, progress.totals(sport).load, "\(filter.title), \(week.title)")
            }
        }
    }

    func testAFiltersHeaderIsItsSportsLoadWorkedOutByHand() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let gym: [Int64?] = [300, 200]
        XCTAssertEqual(history(reads, .strength).weeks.map(\.loadValue), gym)
        let running: [Int64?] = [112, 84]
        XCTAssertEqual(history(reads, .runs).weeks.map(\.loadValue), running)
        let bjj: [Int64?] = [525, nil, 150]
        XCTAssertEqual(history(reads, .bjj).weeks.map(\.loadValue), bjj)
        let bjjTexts: [String?] = ["load 525", "load –", "load 150"]
        XCTAssertEqual(history(reads, .bjj).weeks.map(\.load), bjjTexts)
    }

    func testAPartThatCouldNotBeReadLeavesNoTotal() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        func make(_ filter: PhoneHistoryFilter, runs: PhoneRuns?, bjj: [BJJSession]?, efforts: SessionEfforts?)
            -> [String?]
        {
            PhoneHistoryWeeks.make(
                reads.read, runs: runs, bjj: bjj, efforts: efforts, filter: filter, nowMs: noon, clock: utc
            ).weeks.map(\.load)
        }
        // Without the runs, All has no week total: one without the runs would look complete.
        let allWithoutRuns = make(.all, runs: nil, bjj: reads.bjj, efforts: reads.efforts)
        XCTAssertFalse(allWithoutRuns.isEmpty)
        XCTAssertTrue(allWithoutRuns.allSatisfy { load -> Bool in load == nil })
        let allWithoutBJJ = make(.all, runs: reads.runs, bjj: nil, efforts: reads.efforts)
        XCTAssertTrue(allWithoutBJJ.allSatisfy { load -> Bool in load == nil })
        let allWithoutEfforts = make(.all, runs: reads.runs, bjj: reads.bjj, efforts: nil)
        XCTAssertTrue(allWithoutEfforts.allSatisfy { load -> Bool in load == nil })
        // Strength needs only the efforts; BJJ needs none.
        let strength: [String?] = ["load 300", "load 200"]
        XCTAssertEqual(make(.strength, runs: nil, bjj: nil, efforts: reads.efforts), strength)
        XCTAssertTrue(make(.strength, runs: reads.runs, bjj: reads.bjj, efforts: nil).allSatisfy { load -> Bool in
            load == nil
        })
        let bjj: [String?] = ["load 525", "load –", "load 150"]
        XCTAssertEqual(make(.bjj, runs: nil, bjj: reads.bjj, efforts: nil), bjj)
        XCTAssertTrue(make(.runs, runs: reads.runs, bjj: reads.bjj, efforts: nil).allSatisfy { load -> Bool in
            load == nil
        })
    }

    // MARK: Rows

    func testTheRowsShowTheKeyFigureAndTheLoad() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let thisWeek = try XCTUnwrap(history(reads).weeks.first)
        // Newest first: the run Tue 07:00, BJJ Mon 19:30 and 18:00, gym Mon 09:00.
        XCTAssertEqual(thisWeek.entries.map(\.sport), [.running, .bjj, .bjj, .gym])
        XCTAssertEqual(thisWeek.entries.map(\.title), ["Run", "No-Gi BJJ", "No-Gi BJJ", "Gym A (synthetic)"])
        let figures: [String?] = ["5.01 km", "75 min", "75 min", "50 min"]
        XCTAssertEqual(thisWeek.entries.map(\.figure), figures)
        // 28 × 4; no effort; 75 × 7; 50 × 6.
        let loads: [String?] = ["load 112", nil, "load 525", "load 300"]
        XCTAssertEqual(thisWeek.entries.map(\.load), loads)
        XCTAssertEqual(thisWeek.entries.map(\.line), [
            "Tue 1 Dec · 27:41 · 5:31 /km", "Mon 30 Nov · class 45 · sparring 30",
            "Mon 30 Nov · class 45 · sparring 30", "Mon 30 Nov · 1 of 9 planned · 09:00 – 09:50",
        ])
        let sources: [String?] = ["Apple Watch", nil, nil, nil]
        XCTAssertEqual(thisWeek.entries.map(\.source), sources)
        XCTAssertEqual(thisWeek.entries.map(\.node), [.done, .done, .done, .done])
        // Gym A with one set of nine is incomplete: in Caution, beside its load.
        let cautions: [String?] = [nil, nil, nil, "Incomplete"]
        XCTAssertEqual(thisWeek.entries.map(\.caution), cautions)
    }

    /// Fix round 1, finding 4: a BJJ row keeps F4-03's effort beside its load: "effort 7", "effort –" when not given.
    func testABJJRowShowsItsEffortBesideItsLoad() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let thisWeek = try XCTUnwrap(history(reads).weeks.first)
        // The run, BJJ without an effort, BJJ at 7, the workout.
        let efforts: [String?] = [nil, "effort –", "effort 7", nil]
        XCTAssertEqual(thisWeek.entries.map(\.effort), efforts)
        let shown: [String?] = ["load 112", "effort –", "effort 7 · load 525", "load 300"]
        XCTAssertEqual(thisWeek.entries.map(\.effortAndLoad), shown)
        // The same under the BJJ filter, which needs no effort read.
        let bjjWeek = try XCTUnwrap(history(reads, .bjj).weeks.first)
        let bjjShown: [String?] = ["effort –", "effort 7 · load 525"]
        XCTAssertEqual(bjjWeek.entries.map(\.effortAndLoad), bjjShown)
    }

    /// Fix round 1, finding 5: VoiceOver reads what the row shows, with the built rows' words for a missing effort,
    /// a refusal or a duplicate.
    func testVoiceOverReadsWhatEachRowShows() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let weeks = history(reads).weeks
        let thisWeek = try XCTUnwrap(weeks.first)
        XCTAssertEqual(thisWeek.entries.map(\.accessibilityText), [
            "Run, Apple Watch, 5.01 km, Tue 1 Dec, 27:41, pace 5:31 /km, load 112",
            "No-Gi BJJ, Mon 30 Nov, class 45 min, sparring 30 min, 75 min, no effort given",
            "No-Gi BJJ, Mon 30 Nov, class 45 min, sparring 30 min, 75 min, effort 7, load 525",
            // The sport first: a workout's name need not say it is one.
            "Gym, Gym A (synthetic), Mon 30 Nov · 1 of 9 planned · 09:00 – 09:50, incomplete, 50 min, load 300",
        ])
        // Last week: the run answered the same run, its other recording not counted.
        let lastWeek = try XCTUnwrap(weeks.dropFirst().first)
        let runs = lastWeek.entries.filter { entry -> Bool in entry.sport == .running }.map(\.accessibilityText)
        XCTAssertEqual(runs.sorted(), [
            "Run, Apple Watch, 5.01 km, Tue 24 Nov, 27:41, pace 5:31 /km, load 84",
            "Run, Runner, 5.01 km, Tue 24 Nov, 27:41, pace 5:31 /km, not counted",
        ])
    }

    /// Fix round 1, finding 7: without the efforts, a filter whose totals need them says so.
    func testWithoutTheEffortsAFilterThatNeedsThemSaysSo() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        for filter in PhoneHistoryFilter.allCases {
            let unread = PhoneHistoryWeeks.make(
                reads.read, runs: reads.runs, bjj: reads.bjj, efforts: nil, filter: filter, nowMs: noon, clock: utc)
            XCTAssertEqual(unread.couldNotReadEfforts, filter != .bjj, filter.title)
            XCTAssertFalse(history(reads, filter).couldNotReadEfforts, filter.title)
        }
        XCTAssertEqual(EffortText.couldNotRead, "Could not read effort")
    }

    func testARunNotCountedHasNoLoadAndSaysSo() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        let lastWeek = try XCTUnwrap(history(reads).weeks.dropFirst().first)
        let runs = lastWeek.entries.filter { entry -> Bool in entry.sport == .running }
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs.filter { entry -> Bool in entry.quietNote == "Not counted" }.count, 1)
        // The one that counts carries the load, 28 × 3; the other carries none.
        let loads = runs.map(\.load)
        XCTAssertTrue(loads.contains("load 84"))
        XCTAssertTrue(loads.contains(nil))
        for entry in runs {
            XCTAssertEqual(entry.quietNote == nil, entry.load != nil, entry.source ?? "")
        }
    }

    func testRowsAndOrderAreHistoryAsBuilt() throws {
        let folder = try StoreFolder()
        let reads = try trained(folder)
        for filter in PhoneHistoryFilter.allCases {
            let weeks = history(reads, filter)
            let built = PhoneHistoryItems.make(
                reads.read, runs: reads.runs, bjj: reads.bjj, filter: filter, nowMs: noon, clock: utc)
            XCTAssertEqual(weeks.items, built, filter.title)
            XCTAssertEqual(
                weeks.weeks.flatMap(\.entries).map(\.item), built.sections.flatMap(\.items), filter.title)
        }
    }

    func testAnEmptyHistoryHasNoWeek() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let history = PhoneHistoryWeeks.make(
            try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: [],
            efforts: try phone.sessionEfforts(), filter: .all, nowMs: noon, clock: utc)
        XCTAssertTrue(history.isEmpty)
        XCTAssertEqual(history.items.emptyTitle, PhoneHistory.emptyTitle)
    }

    // MARK: Fix round 1, finding 6: local Monday midnight in a week the clocks change, and a pair of runs

    private enum PairAnswer {
        case noAnswer, sameRun, twoRuns
    }

    /// Europe/London. The clocks went forward at 01:00 GMT on Sunday 28 March 2027: the week from Monday 22 March is
    /// 167 hours long, and this week starts on Monday 29 March at 00:00 BST, which is 23:00 UTC on the Sunday.
    private let london = PhoneClock(timeZone: TimeZone(identifier: "Europe/London")!)
    /// Monday 22 March 2027, 00:00 GMT.
    private let lastMondayLondon: Int64 = 1_805_673_600_000
    /// Monday 29 March 2027, 00:00 BST.
    private let thisMondayLondon: Int64 = 1_806_274_800_000
    /// Wednesday 31 March 2027, 12:00 BST.
    private let nowLondon: Int64 = 1_806_490_800_000

    private struct AroundMidnight {
        let reads: Reads
        let watchRun: UUID
        let copy: UUID
    }

    /// Last week: BJJ on Sunday at 23:30 BST, effort 4: 75 × 4 = 300.
    /// This week: BJJ on Monday at 00:05 BST, effort 2: 75 × 2 = 150; a run on Monday at 00:30 BST from the watch,
    /// recorded again by another app a minute later, the pair answered as `answer`. Once answered, the watch's is rated
    /// 5: 28 × 5 = 140. After `Two runs` the other app's is rated 3: 28 × 3 = 84.
    private func aroundMidnight(_ folder: StoreFolder, _ answer: PairAnswer) throws -> AroundMidnight {
        let phone = try folder.open("phone", .phone)
        try phone.logBJJSession(UUID(), bjj(4, at: thisMondayLondon - 30 * minute), nowMs: nowLondon)
        try phone.logBJJSession(UUID(), bjj(2, at: thisMondayLondon + 5 * minute), nowMs: nowLondon)
        try phone.recordHealthRunsConnected(nowMs: nowLondon)
        let watchRun = UUID()
        let copy = UUID()
        try phone.commitHealthRuns(
            HealthRunPage(
                added: [
                    run(watchRun, at: thisMondayLondon + 30 * minute),
                    run(copy, from: "Runner", at: thisMondayLondon + 31 * minute),
                ],
                deleted: [], anchor: Data([1])),
            nowMs: nowLondon)
        func rate(_ value: Int64, _ runID: UUID) throws {
            let subject = EffortSubject.run(runID, PhoneRuns(try phone.healthRunsRead()))
            XCTAssertEqual(
                PhoneEffort.make(subject, efforts: try phone.sessionEfforts()).tap(value, subject, on: phone, nowMs: nowLondon),
                .saved)
        }
        switch answer {
        case .noAnswer:
            break
        case .sameRun:
            try phone.settleRunPair(RunPair(watchRun, copy), as: .same, nowMs: nowLondon)
            try rate(5, watchRun)
        case .twoRuns:
            try phone.settleRunPair(RunPair(watchRun, copy), as: .separate, nowMs: nowLondon)
            try rate(5, watchRun)
            try rate(3, copy)
        }
        let reads = Reads(
            read: try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
            efforts: try phone.sessionEfforts())
        return AroundMidnight(reads: reads, watchRun: watchRun, copy: copy)
    }

    private func londonHistory(_ reads: Reads) -> PhoneHistoryWeeks {
        PhoneHistoryWeeks.make(
            reads.read, runs: reads.runs, bjj: reads.bjj, efforts: reads.efforts, filter: .all, nowMs: nowLondon,
            clock: london)
    }

    /// The headers, by hand, and Progress's in the same calendar.
    private func checkWeeks(_ reads: Reads, thisWeek: Int64, _ answer: String) throws {
        let weeks = londonHistory(reads).weeks
        XCTAssertEqual(weeks.map(\.title), ["This week", "Last week"], answer)
        XCTAssertEqual(weeks.map(\.weekStartMs), [thisMondayLondon, lastMondayLondon], answer)
        // 167 hours: the hour the clocks went forward is missing.
        XCTAssertEqual(thisMondayLondon - lastMondayLondon, 167 * hour)
        let loads: [Int64?] = [thisWeek, 300]
        XCTAssertEqual(weeks.map(\.loadValue), loads, answer)
        // Sunday 23:30 is last week's and Monday 00:05 this week's, though both fall on Sunday in UTC.
        XCTAssertEqual(weeks.map { week -> [Sport] in week.entries.map(\.sport) }, [
            [.running, .running, .bjj], [.bjj],
        ], answer)
        let sessions = try XCTUnwrap(
            PhoneProgress.sessions(reads.read, runs: reads.runs, bjj: reads.bjj, efforts: reads.efforts))
        let progress = TrainingWeek.weeks(sessions, count: 2, nowMs: nowLondon, calendar: london.calendar)
        for week in weeks {
            let same = try XCTUnwrap(progress.first { item -> Bool in item.weekStartMs == week.weekStartMs })
            XCTAssertEqual(week.loadValue, same.total.load, "\(answer), \(week.title)")
        }
    }

    func testAPairOfRunsJustAfterLocalMondayMidnightInAClockChangeWeekBeforeAnyAnswer() throws {
        let folder = try StoreFolder()
        let around = try aroundMidnight(folder, .noAnswer)
        // One of the pair counts, the watch's, but it cannot be rated until the pair is answered: 150 this week.
        try checkWeeks(around.reads, thisWeek: 150, "no answer")
        let entries = try XCTUnwrap(londonHistory(around.reads).weeks.first?.entries)
        // Newest first: the other app's run at 00:31, the watch's at 00:30, BJJ at 00:05.
        XCTAssertEqual(entries.map(\.source), ["Runner", "Apple Watch", nil])
        let cautions: [String?] = ["Possible duplicate", "Possible duplicate", nil]
        XCTAssertEqual(entries.map(\.caution), cautions)
        let notes: [String?] = [nil, nil, nil]
        XCTAssertEqual(entries.map(\.quietNote), notes)
        let loads: [String?] = [nil, nil, "load 150"]
        XCTAssertEqual(entries.map(\.load), loads)
        XCTAssertNil(entries[0].session, "the other app's recording is not in the totals")
        // The watch's recording is: a counted run of 28 minutes, not rated yet. Unrated, not left out.
        let counted = try XCTUnwrap(entries[1].session, "the watch's recording counts")
        XCTAssertEqual(counted.sport, .running)
        XCTAssertEqual(counted.minutes, Int64(28))
        XCTAssertNil(counted.effort)
        XCTAssertNil(counted.load)
        XCTAssertEqual(entries.map(\.accessibilityText), [
            "Run, Runner, 5.01 km, Mon 29 Mar, 27:41, pace 5:31 /km, possible duplicate",
            "Run, Apple Watch, 5.01 km, Mon 29 Mar, 27:41, pace 5:31 /km, possible duplicate",
            "No-Gi BJJ, Mon 29 Mar, class 45 min, sparring 30 min, 75 min, effort 2, load 150",
        ])
    }

    func testAPairOfRunsJustAfterLocalMondayMidnightAnsweredSameRun() throws {
        let folder = try StoreFolder()
        let around = try aroundMidnight(folder, .sameRun)
        // 150 + 140 = 290.
        try checkWeeks(around.reads, thisWeek: 290, "same run")
        let entries = try XCTUnwrap(londonHistory(around.reads).weeks.first?.entries)
        XCTAssertEqual(entries.map(\.source), ["Runner", "Apple Watch", nil])
        let cautions: [String?] = [nil, nil, nil]
        XCTAssertEqual(entries.map(\.caution), cautions)
        let notes: [String?] = ["Not counted", nil, nil]
        XCTAssertEqual(entries.map(\.quietNote), notes)
        // The excluded recording carries no load.
        let loads: [String?] = [nil, "load 140", "load 150"]
        XCTAssertEqual(entries.map(\.load), loads)
        XCTAssertNil(entries[0].session)
        XCTAssertEqual(Array(entries.map(\.accessibilityText).prefix(2)), [
            "Run, Runner, 5.01 km, Mon 29 Mar, 27:41, pace 5:31 /km, not counted",
            "Run, Apple Watch, 5.01 km, Mon 29 Mar, 27:41, pace 5:31 /km, load 140",
        ])
    }

    func testAPairOfRunsJustAfterLocalMondayMidnightAnsweredTwoRuns() throws {
        let folder = try StoreFolder()
        let around = try aroundMidnight(folder, .twoRuns)
        // 150 + 140 + 84 = 374.
        try checkWeeks(around.reads, thisWeek: 374, "two runs")
        let entries = try XCTUnwrap(londonHistory(around.reads).weeks.first?.entries)
        XCTAssertEqual(entries.map(\.source), ["Runner", "Apple Watch", nil])
        let cautions: [String?] = [nil, nil, nil]
        XCTAssertEqual(entries.map(\.caution), cautions)
        let notes: [String?] = [nil, nil, nil]
        XCTAssertEqual(entries.map(\.quietNote), notes)
        let loads: [String?] = ["load 84", "load 140", "load 150"]
        XCTAssertEqual(entries.map(\.load), loads)
        XCTAssertEqual(Array(entries.map(\.accessibilityText).prefix(2)), [
            "Run, Runner, 5.01 km, Mon 29 Mar, 27:41, pace 5:31 /km, load 84",
            "Run, Apple Watch, 5.01 km, Mon 29 Mar, 27:41, pace 5:31 /km, load 140",
        ])
    }
}
