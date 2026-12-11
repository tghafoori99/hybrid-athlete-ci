import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-1: Today's week ring, its legend and the week line, as values (PL-T3 to PL-T6). Expected values are worked out
/// by hand. Synthetic sessions only.
final class PhoneWeekRingTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Monday 30 November 2026, 00:00:00 UTC.
    private let monday: Int64 = 1_795_996_800_000
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000
    private let firstDay = TrainingDay(number: 20_787)

    // MARK: Fixtures

    /// A Gym A workout on the watch with one bench press set, finished.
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

    /// A run of 1,661 s: 28 whole minutes.
    private func run(_ id: UUID, at startedAtMs: Int64) -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Runner", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 30 * minute, durationSeconds: 1_661,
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

    private func sessions(_ phone: AppDatabase) throws -> [SportSession]? {
        PhoneProgress.sessions(
            try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
            efforts: try phone.sessionEfforts())
    }

    /// This week: gym 50 min at effort 6, a run of 28 min at effort 4, BJJ 75 min at effort 7 and BJJ without an
    /// effort. Last week: gym 40 min at effort 5, which is not this week's.
    private func trainedWeek(_ folder: StoreFolder) throws -> AppDatabase {
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let earlier = try workout(watch, plan, at: monday - 7 * day + 9 * hour, minutes: 40)
        let gym = try workout(watch, plan, at: monday + 9 * hour, minutes: 50)
        try deliver(watch, to: phone)
        try tap(5, .workout(earlier), phone)
        try tap(6, .workout(gym), phone)
        try phone.recordHealthRunsConnected(nowMs: noon)
        let runID = UUID()
        try phone.commitHealthRuns(
            HealthRunPage(added: [run(runID, at: monday + day + 7 * hour)], deleted: [], anchor: Data([1])), nowMs: noon)
        try tap(4, .run(runID, PhoneRuns(try phone.healthRunsRead())), phone)
        try phone.logBJJSession(UUID(), bjj(7, at: monday + 18 * hour), nowMs: noon)
        try phone.logBJJSession(UUID(), bjj(nil, at: monday + 19 * hour + 30 * minute), nowMs: noon)
        return phone
    }

    private func sportSession(_ sport: Sport, minutes: Int64, effort: Int64?) -> SportSession {
        SportSession(sport: sport, startedAtMs: monday + 10 * hour, minutes: minutes, effort: effort)
    }

    /// The week of `noon` made of `sessions`, as Progress makes it.
    private func week(_ sessions: [SportSession]) throws -> TrainingWeek {
        try XCTUnwrap(TrainingWeek.weeks(sessions, count: 1, nowMs: noon, calendar: utc.calendar).last)
    }

    /// Gym 260, running 200, BJJ 180: the spec's example.
    private var example: [SportSession] {
        [
            sportSession(.gym, minutes: 52, effort: 5), sportSession(.running, minutes: 40, effort: 5),
            sportSession(.bjj, minutes: 60, effort: 3),
        ]
    }

    /// Planned 1,600, 1,000 of it by today.
    private var examplePlan: PlannedWeek {
        PlannedWeek(
            monday: firstDay, today: firstDay.adding(2), isLighter: false,
            planned: SportLoads(gym: 600, running: 500, bjj: 500), byToday: SportLoads(gym: 400, running: 300, bjj: 300))
    }

    private func assertArcs(
        _ geometry: PhoneRingGeometry, _ expected: [(Sport, Double, Double)], file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(geometry.arcs.map(\.sport), expected.map { item -> Sport in item.0 }, file: file, line: line)
        for (arc, item) in zip(geometry.arcs, expected) {
            XCTAssertEqual(arc.start, item.1, accuracy: 1e-9, "start of \(item.0)", file: file, line: line)
            XCTAssertEqual(arc.length, item.2, accuracy: 1e-9, "length of \(item.0)", file: file, line: line)
        }
    }

    // MARK: PL-T3, the same sums as Progress

    func testTheRingsDoneLoadPerSportIsProgresssWeeklyLoad() throws {
        let folder = try StoreFolder()
        let phone = try trainedWeek(folder)
        let ring = try XCTUnwrap(PhoneTodayWeek.make(
            nil, block: nil, library: nil, sessions: try sessions(phone), nowMs: noon, clock: utc).ring)
        XCTAssertEqual(ring.sportLoads, [50 * 6, 28 * 4, 75 * 7])
        XCTAssertEqual(ring.doneLoad, 50 * 6 + 28 * 4 + 75 * 7)
        XCTAssertEqual(ring.done, "937")
        XCTAssertEqual(ring.sports.map(\.load), ["300", "112", "525"])

        let progress = try XCTUnwrap(PhoneProgress.make(
            try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
            efforts: try phone.sessionEfforts(), nowMs: noon, clock: utc))
        let thisWeek = try XCTUnwrap(progress.week.week(nil))
        XCTAssertEqual(thisWeek.title, "This week")
        XCTAssertEqual(ring.sportLoads.map { load -> String in ProgressText.load(load) }, thisWeek.sports.map(\.load))
        XCTAssertEqual(ProgressText.load(ring.doneLoad), thisWeek.load)
    }

    // MARK: PL-T4, the rated count

    func testTheLegendCountsTheSessionsWithoutAnEffortAsProgressDoes() throws {
        let folder = try StoreFolder()
        let phone = try trainedWeek(folder)
        let ring = try XCTUnwrap(PhoneTodayWeek.make(
            nil, block: nil, library: nil, sessions: try sessions(phone), nowMs: noon, clock: utc).ring)
        XCTAssertEqual(ring.rated, "3 of 4 rated")
        let progress = try XCTUnwrap(PhoneProgress.make(
            try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
            efforts: try phone.sessionEfforts(), nowMs: noon, clock: utc))
        XCTAssertEqual(progress.week.week(nil)?.coverage, "3 of 4 sessions rated")

        // Every session rated: nothing to say. None rated: no load, a dash, never 0 (P2).
        XCTAssertNil(PhoneWeekRing.make(try week(example), plan: nil).rated)
        let unrated = PhoneWeekRing.make(
            try week([sportSession(.gym, minutes: 50, effort: nil), sportSession(.bjj, minutes: 60, effort: nil)]),
            plan: nil)
        XCTAssertEqual(unrated.rated, "0 of 2 rated")
        XCTAssertEqual(unrated.done, PhoneText.dash)
        XCTAssertNil(unrated.doneLoad)
        XCTAssertEqual(unrated.sports.map(\.load), [PhoneText.dash, PhoneText.dash, PhoneText.dash])
        XCTAssertNil(PhoneWeekRing.make(try week([]), plan: nil).rated)
    }

    // MARK: PL-T5, words for VoiceOver

    func testTheRingIsReadInWordsAndWithoutABlockSaysNothingPlanned() throws {
        let ring = PhoneWeekRing.make(try week(example), plan: examplePlan)
        XCTAssertEqual(
            ring.accessibilityLabel,
            "Week load 640 of 1,600 planned: gym 260, running 200, BJJ 180. Plan by today 1,000.")
        XCTAssertEqual(ring.done, "640")
        XCTAssertEqual(ring.planned, "of 1,600")
        XCTAssertEqual(ring.planByToday, "1,000")
        XCTAssertEqual(ring.footer, RingText.typicalEfforts)
        XCTAssertEqual(ring.sports.map(\.name), ["Gym", "Running", "BJJ"])

        let free = PhoneWeekRing.make(try week(example), plan: nil)
        XCTAssertEqual(free.accessibilityLabel, "Week load 640: gym 260, running 200, BJJ 180.")
        XCTAssertFalse(free.accessibilityLabel.contains("planned"))
        XCTAssertNil(free.planned)
        XCTAssertNil(free.planByToday)
        XCTAssertNil(free.pace)
        XCTAssertNil(free.footer)
        XCTAssertEqual(free.geometry, PhoneRingGeometry(arcs: [], tick: nil), "a full grey track, no tick")

        let nothing = PhoneWeekRing.make(try week([]), plan: nil)
        XCTAssertEqual(nothing.accessibilityLabel, "Week load none: gym none, running none, BJJ none.")
    }

    func testBehindByMoreThanATenthOfThePlanIsCaution() throws {
        XCTAssertEqual(PhoneWeekRing.make(try week(example), plan: examplePlan).pace, .behind(1_000 - 640))
        XCTAssertEqual(PhoneRingPace.behind(360).text, "Behind by 360")
        XCTAssertTrue(PhoneRingPace.behind(360).isCaution)
        XCTAssertEqual(PhoneRingPace.make(done: 1_000 - 160, byToday: 1_000, planned: 1_600), .onPlan)
        XCTAssertEqual(PhoneRingPace.make(done: 1_000 - 161, byToday: 1_000, planned: 1_600), .behind(161))
        XCTAssertEqual(PhoneRingPace.make(done: 1_000 + 160, byToday: 1_000, planned: 1_600), .onPlan)
        XCTAssertEqual(PhoneRingPace.make(done: 1_000 + 161, byToday: 1_000, planned: 1_600), .ahead(161))
        XCTAssertEqual(PhoneRingPace.ahead(1_161).text, "Ahead by 1,161")
        XCTAssertFalse(PhoneRingPace.ahead(161).isCaution)
        XCTAssertEqual(PhoneRingPace.onPlan.text, "On plan")
        XCTAssertFalse(PhoneRingPace.onPlan.isCaution)
    }

    // MARK: PL-T6, ring geometry

    func testTheArcsAreGymRunningBJJEachItsLoadOverThePlanAndTheTickIsPlanByToday() throws {
        let ring = PhoneRingGeometry.make(done: SportLoads(gym: 260, running: 200, bjj: 180), planned: 1_600, byToday: 1_000)
        assertArcs(ring, [
            (.gym, 0, 260.0 / 1_600), (.running, 260.0 / 1_600, 200.0 / 1_600), (.bjj, 460.0 / 1_600, 180.0 / 1_600),
        ])
        XCTAssertEqual(try XCTUnwrap(ring.tick), 1_000.0 / 1_600, accuracy: 1e-9)
        XCTAssertEqual(PhoneWeekRing.make(try week(example), plan: examplePlan).geometry, ring, "the ring Today draws")

        let noRun = PhoneRingGeometry.make(done: SportLoads(gym: 260, bjj: 180), planned: 1_600, byToday: 0)
        assertArcs(noRun, [(.gym, 0, 260.0 / 1_600), (.bjj, 260.0 / 1_600, 180.0 / 1_600)])
        XCTAssertEqual(noRun.tick, 0)
    }

    func testOverThePlanTheArcsStopAtTheFullCircle() throws {
        let over = PhoneRingGeometry.make(
            done: SportLoads(gym: 1_000, running: 500, bjj: 400), planned: 1_600, byToday: 1_600)
        assertArcs(over, [
            (.gym, 0, 1_000.0 / 1_600), (.running, 1_000.0 / 1_600, 500.0 / 1_600), (.bjj, 1_500.0 / 1_600, 100.0 / 1_600),
        ])
        XCTAssertEqual(over.arcs.map(\.length).reduce(0, +), 1, accuracy: 1e-9)
        XCTAssertEqual(over.tick, 1)

        let gymAlone = PhoneRingGeometry.make(done: SportLoads(gym: 2_000, running: 100), planned: 1_600, byToday: 2_000)
        assertArcs(gymAlone, [(.gym, 0, 1)])
        XCTAssertEqual(gymAlone.tick, 1, "the tick stays on the circle")

        // The centre says the real figure.
        let ring = PhoneWeekRing.make(
            try week([sportSession(.gym, minutes: 50, effort: 10), sportSession(.gym, minutes: 50, effort: 10)]),
            plan: PlannedWeek(
                monday: firstDay, today: firstDay.adding(2), isLighter: false, planned: SportLoads(gym: 600),
                byToday: SportLoads(gym: 600)))
        XCTAssertEqual(ring.done, "1,000")
        XCTAssertEqual(ring.planned, "of 600")
        assertArcs(ring.geometry, [(.gym, 0, 1)])
    }

    func testWithoutAPlannedLoadThereIsNoArcAndNoTick() {
        let done = SportLoads(gym: 260, running: 200, bjj: 180)
        XCTAssertEqual(PhoneRingGeometry.make(done: done, planned: nil, byToday: nil), PhoneRingGeometry(arcs: [], tick: nil))
        XCTAssertEqual(PhoneRingGeometry.make(done: done, planned: 0, byToday: 0), PhoneRingGeometry(arcs: [], tick: nil))
    }

    // MARK: The effort picker's sum

    func testThePickerShowsTheLoadAsASumOrAsksForAnEffort() {
        XCTAssertEqual(EffortText.loadLine(effort: 5, minutes: 52), "Load 260 = 5 × 52 min")
        XCTAssertEqual(EffortText.loadLine(effort: 10, minutes: 150), "Load 1,500 = 10 × 150 min")
        XCTAssertEqual(EffortText.loadLine(effort: nil, minutes: 52), "Load: rate effort")
        XCTAssertNil(EffortText.loadLine(effort: 5, minutes: nil), "no time, no load")
        XCTAssertNil(EffortText.loadLine(effort: 5, minutes: 0))
    }

    // MARK: The week line

    private func row(_ sport: Sport, _ title: String, _ state: PhoneBlockState, _ text: String) -> PhoneBlockRow {
        PhoneBlockRow(
            sport: sport, title: title, detail: "30 min", state: state, isOptional: state == .leftOut, stateText: text,
            plannedSessionID: nil)
    }

    func testEachDayOfTheBlockHasOneNodeAMissedSessionFirst() {
        let today = firstDay.adding(3)
        func line(_ offset: Int, _ sessions: [PhoneBlockRow], extras: [PhoneBlockRow] = []) -> PhoneLineDay {
            let day = firstDay.adding(offset)
            return PhoneLineDay.make(
                PhoneBlockDay(day: day, isToday: day == today, sessions: sessions, extras: extras), today: today)
        }
        let mixed = line(1, [row(.gym, "Gym A", .done, "Done"), row(.bjj, "BJJ", .missed, "Missed")])
        XCTAssertEqual(mixed.sport, .bjj)
        XCTAssertEqual(mixed.state, .missed)
        XCTAssertEqual(mixed.title, "Gym A + BJJ")
        XCTAssertEqual(mixed.trailing, "Done · Missed")
        XCTAssertEqual(mixed.weekday, "Tue")
        XCTAssertFalse(mixed.isToday)
        XCTAssertFalse(mixed.isLater)
        XCTAssertEqual(mixed.accessibilityText, "Tuesday, Gym A, 30 min, Done, BJJ, 30 min, Missed")

        let free = line(2, [])
        XCTAssertNil(free.sport)
        XCTAssertEqual(free.state, .free)
        XCTAssertEqual(free.title, "Free")
        XCTAssertEqual(free.trailing, "")
        XCTAssertEqual(free.accessibilityText, "Wednesday, free")

        let now = line(3, [row(.running, "Easy run", .toDo, "To do")])
        XCTAssertTrue(now.isToday)
        XCTAssertFalse(now.isLater, "today is not after today")
        XCTAssertEqual(now.state, .toDo)
        XCTAssertEqual(now.sport, .running)

        let later = line(4, [row(.gym, "Gym B", .toDo, "To do")])
        XCTAssertTrue(later.isLater)

        let extra = line(0, [], extras: [row(.bjj, "BJJ", .extra, "Extra")])
        XCTAssertEqual(extra.state, .done)
        XCTAssertEqual(extra.sport, .bjj)

        let leftOut = line(0, [row(.running, "Easy run", .leftOut, "Optional")])
        XCTAssertEqual(leftOut.state, .free, "an optional session left out is no miss")
        XCTAssertEqual(leftOut.trailing, "Optional")
    }

    func testWithoutABlockTheLineIsTheLastSevenDaysWithTheirLoad() throws {
        let folder = try StoreFolder()
        let phone = try trainedWeek(folder)
        let today = PhoneTodayWeek.make(nil, block: nil, library: nil, sessions: try sessions(phone), nowMs: noon, clock: utc)
        XCTAssertNil(today.blockLine)
        XCTAssertEqual(today.todayLoads, [])
        XCTAssertEqual(today.days.map(\.weekday), ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"])
        XCTAssertEqual(today.days.map(\.isToday), [false, false, false, false, false, false, true])
        XCTAssertEqual(today.days[4].title, "Gym + BJJ")
        XCTAssertEqual(today.days[4].sport, .gym)
        XCTAssertEqual(today.days[4].state, .done)
        XCTAssertEqual(today.days[4].trailing, "\(50 * 6 + 75 * 7)")
        XCTAssertEqual(today.days[4].accessibilityText, "Monday, Gym + BJJ, load 825")
        XCTAssertEqual(today.days[5].title, "Running")
        XCTAssertEqual(today.days[5].trailing, "\(28 * 4)")
        XCTAssertEqual(today.days[6].state, .free)
        XCTAssertEqual(today.days[6].accessibilityText, "Today, free")
        XCTAssertEqual(today.days[0].state, .free, "last week's workout is not in the last seven days")
        let ring = try XCTUnwrap(today.ring)
        XCTAssertNil(ring.planned, "no block, no plan")

        // A part that could not be read: no ring and no line, rather than one without a sport.
        let unread = PhoneTodayWeek.make(nil, block: nil, library: nil, sessions: nil, nowMs: noon, clock: utc)
        XCTAssertNil(unread.ring)
        XCTAssertEqual(unread.days, [])
    }

    func testWithABlockTheLineIsItsWeekAndTodaysCardSaysWhatEachSessionAdds() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let zone = utc.calendar.timeZone
        let nowMs = monday + 12 * hour
        var form = PhoneBlockSetup(try phone.trainingBlocks(timeZone: zone, nowMs: nowMs), runs: nil, nowMs: nowMs, timeZone: zone)
        form.setup.name = "Winter"
        form.setup.gymDays = [0, 2, 3]
        form.setup.bjjDays = [1]
        form.setup.runDays = [2, 5]
        form.setup.weeklyRunMinutes = 60
        guard case .review(let editor) = form.draft(try phone.planLibrary()) else { return XCTFail("no draft") }
        XCTAssertEqual(editor.approve(to: phone, timeZone: zone, nowMs: nowMs), .approved)

        let read = try phone.trainingBlocks(timeZone: zone, nowMs: nowMs)
        let library = try phone.planLibrary()
        let block = try XCTUnwrap(PhoneBlock.make(read, library: library, nowMs: nowMs, clock: utc))
        let today = PhoneTodayWeek.make(
            read, block: block, library: library, sessions: try sessions(phone), nowMs: nowMs, clock: utc)
        XCTAssertEqual(today.blockLine, "Week 1 of 6")
        XCTAssertEqual(block.today.map(\.detail), ["About 59 min"])
        XCTAssertEqual(today.todayLoads, ["about +\(59 * 6)"], "the minutes Today shows, at the typical gym effort")
        XCTAssertEqual(today.days.count, 7)
        XCTAssertEqual(today.days[0].title, "Gym A")
        XCTAssertTrue(today.days[0].isToday)
        XCTAssertEqual(today.days[0].state, .toDo)
        XCTAssertEqual(today.days[0].sport, .gym)
        XCTAssertTrue(today.days[1].isLater)
        XCTAssertEqual(today.days[1].sport, .bjj)
        XCTAssertEqual(today.days[4].state, .free)
        let ring = try XCTUnwrap(today.ring)
        XCTAssertEqual(ring.footer, RingText.typicalEfforts)
        XCTAssertTrue(ring.accessibilityLabel.contains(" planned: "))
        XCTAssertEqual(ring.geometry.arcs, [], "nothing done yet")
        XCTAssertNotNil(ring.geometry.tick)
    }
}
