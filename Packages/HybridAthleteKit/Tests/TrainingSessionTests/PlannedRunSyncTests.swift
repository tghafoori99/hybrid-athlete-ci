import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// The Workout app as the syncer sees it: a plain list of entries. It does not stop a second entry for one plan,
/// and reports no failure, as Apple's does not.
private actor FakeWorkoutApp: PlannedRunScheduler {
    nonisolated let limit: Int
    private(set) var entries: [HeldRun] = []
    private(set) var calls = 0
    private(set) var requests = 0
    /// Entries added or removed.
    private(set) var writes = 0
    private var answer: PlannedRunAccess
    private var current = PlannedRunAccess.notAsked
    private var writesLeft = Int.max
    private var links: [UUID: UUID] = [:]
    private var failsPlans = false
    private var holds = false
    private var waiting: CheckedContinuation<Void, Never>?

    init(answer: PlannedRunAccess = .allowed, limit: Int = 50) {
        self.answer = answer
        self.limit = limit
    }

    var isWaiting: Bool { waiting != nil }

    func setAccess(_ access: PlannedRunAccess) { current = access }
    func setAnswer(_ access: PlannedRunAccess) { answer = access }
    /// Nothing reaches the app after `count` more writes, as when the process ends.
    func stop(after count: Int) { writesLeft = count }
    func link(_ runID: UUID, to planID: UUID) { links[runID] = planID }
    func failPlans(_ fails: Bool) { failsPlans = fails }
    func repeatFirst() { entries.append(entries[0]) }
    func hold() { holds = true }
    func release() {
        holds = false
        waiting?.resume()
        waiting = nil
    }

    private func mayWrite() -> Bool {
        calls += 1
        guard writesLeft > 0 else { return false }
        writesLeft -= 1
        writes += 1
        return true
    }

    func access() async -> PlannedRunAccess {
        calls += 1
        return current
    }

    func requestAccess() async -> PlannedRunAccess {
        calls += 1
        requests += 1
        current = answer
        return current
    }

    func held() async -> [HeldRun] {
        calls += 1
        if holds, waiting == nil { await withCheckedContinuation { continuation in waiting = continuation } }
        return entries
    }

    func schedule(_ run: PlannedRun) async {
        if mayWrite() { entries.append(HeldRun(planID: run.id, date: run.date)) }
    }

    func remove(_ entry: HeldRun) async {
        guard mayWrite(), let index = entries.firstIndex(of: entry) else { return }
        entries.remove(at: index)
    }

    func plans(of runIDs: [UUID]) async throws -> [UUID: UUID] {
        calls += 1
        if failsPlans { throw StoreError.storage("injected failure") }
        return links.filter { item -> Bool in runIDs.contains(item.key) }
    }
}

/// F4-05: the syncer with a fake Workout app, and the switch and the marks as values.
final class PlannedRunSyncTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)

    /// Noon UTC, `day` days after that Monday.
    private func noon(_ day: Int) -> Int64 { 1_795_996_800_000 + Int64(day) * 86_400_000 + 43_200_000 }

    /// An easy run on Tuesday and a long one on Saturday, for four weeks.
    private func draft() -> BlockDraft {
        let days = (0..<28).map { day -> [BlockSession] in
            switch day % 7 {
            case 1: return [BlockSession(.run(isLong: false, minutes: 20))]
            case 5: return [BlockSession(.run(isLong: true, minutes: 40))]
            default: return []
            }
        }
        let plan = BlockPlan(
            name: "Block", startDay: monday, weekCount: 4, gymLimits: [Int64](repeating: 60, count: 7),
            efforts: Array(BlockRules.efforts.prefix(4)), days: days)
        return BlockDraft(blockID: UUID(), versionID: UUID(), basedOn: 0, effectiveDay: monday, plan: plan)
    }

    /// A phone with the block approved on its first day.
    private func makePhone(_ folder: StoreFolder) throws -> AppDatabase {
        let phone = try folder.open("phone", .phone)
        try phone.approveBlock(draft(), timeZone: utc, nowMs: noon(0))
        return phone
    }

    private func makeSyncer(_ phone: AppDatabase, _ app: FakeWorkoutApp, day: Int = 0) -> PlannedRunSyncer {
        makeSyncer(phone, app, atMs: noon(day), zone: utc)
    }

    private func makeSyncer(_ phone: AppDatabase, _ app: FakeWorkoutApp, atMs: Int64, zone: TimeZone) -> PlannedRunSyncer {
        PlannedRunSyncer(store: phone, scheduler: app, timeZone: { zone }, nowMs: { atMs })
    }

    private func block(_ phone: AppDatabase) throws -> TrainingBlock {
        let read = try phone.trainingBlocks(timeZone: utc, nowMs: noon(0))
        return try XCTUnwrap(read.block)
    }

    private func screen(_ phone: AppDatabase, day: Int, onWatch: Set<UUID> = []) throws -> PhoneBlock {
        let read = try phone.trainingBlocks(timeZone: utc, nowMs: noon(day))
        return try XCTUnwrap(PhoneBlock.make(
            read, library: try phone.planLibrary(), onWatch: onWatch, nowMs: noon(day), clock: PhoneClock(timeZone: utc)))
    }

    private func addRun(_ phone: AppDatabase, day: Int) throws -> UUID {
        let id = UUID()
        let run = HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Source", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: noon(day), endedAtMs: noon(day) + 1_200_000, durationSeconds: 1_200, distanceMeters: nil,
            averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: noon(day))
        return id
    }

    /// The days of the entries, counted from the Monday, in order. One per entry.
    private func days(_ app: FakeWorkoutApp) async -> [Int] {
        let entries = await app.entries
        let first = (0..<60).map { day -> DateComponents in
            PlannedRun(id: UUID(), day: monday.adding(day), minutes: 1).date
        }
        return entries.compactMap { entry -> Int? in first.firstIndex(of: entry.date) }.sorted()
    }

    // MARK: P1. Nothing before the switch

    func testAppleIsAskedNothingBeforeTheSwitchIsTurnedOn() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp(answer: .refused)
        let syncer = makeSyncer(phone, app)
        var outcome = await syncer.sync()
        XCTAssertEqual(outcome, .neverOn)
        var calls = await app.calls
        XCTAssertEqual(calls, 0)

        // Refused: the switch stays off and nothing is scheduled.
        var access = try await syncer.turnOn()
        XCTAssertEqual(access, .refused)
        XCTAssertNil(try phone.plannedRunSetting())
        outcome = await syncer.sync()
        XCTAssertEqual(outcome, .neverOn)
        calls = await app.calls
        XCTAssertEqual(calls, 1, "the question")

        await app.setAnswer(.allowed)
        access = try await syncer.turnOn()
        XCTAssertEqual(access, .allowed)
        _ = await syncer.sync()
        _ = await syncer.sync()
        let requests = await app.requests
        XCTAssertEqual(requests, 2, "once each time it is turned on, never by a sync")
        let scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12])
    }

    func testAccessTakenAwayChangesNothing() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        let before = await app.writes
        await app.setAccess(.refused)
        let outcome = await makeSyncer(phone, app, day: 3).sync()
        XCTAssertEqual(outcome, .notAllowed(.refused))
        let after = await app.writes
        XCTAssertEqual(after, before)
        XCTAssertEqual(try phone.plannedRunSetting()?.isOn, true)
    }

    // MARK: P2. One entry per run

    func testSyncingAgainAndAfterAStopGivesOneEntryPerRun() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        await app.stop(after: 2)
        var outcome = await makeSyncer(phone, app).sync()
        guard case .done(let some) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(some.count, 2, "only what Apple holds is on the watch")
        await app.stop(after: .max)
        outcome = await makeSyncer(phone, app).sync()
        guard case .done(let all) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(all.count, 4)
        var scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12])
        let writes = await app.writes
        XCTAssertEqual(writes, 4)
        outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(outcome, .done(all))
        let again = await app.writes
        XCTAssertEqual(again, 4, "nothing to change")

        // A change that stops half-way never leaves two entries for a day.
        var plan = try block(phone).plan
        plan.name = "Changed"
        let current = try block(phone)
        try phone.approveBlock(
            BlockDraft(blockID: current.id, versionID: UUID(), basedOn: 1, effectiveDay: monday.adding(3), plan: plan),
            timeZone: utc, nowMs: noon(0) + 1)
        for _ in 0..<6 {
            await app.stop(after: 1)
            _ = await makeSyncer(phone, app).sync()
            scheduled = await days(app)
            XCTAssertEqual(Set(scheduled).count, scheduled.count)
        }
        XCTAssertEqual(scheduled, [1, 5, 8, 12], "three out, three in")

        await app.stop(after: .max)
        await app.repeatFirst()
        _ = await makeSyncer(phone, app).sync()
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12])
    }

    func testNoMoreIsScheduledThanAppleTakes() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp(limit: 3)
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        let scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8])
    }

    // MARK: P3. Nothing left over

    func testAChangedDoneMissedOrEndedRunHasNoEntryLeft() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()

        // Tuesday was missed; week 3 begins to show.
        _ = await makeSyncer(phone, app, day: 2).sync()
        var scheduled = await days(app)
        XCTAssertEqual(scheduled, [5, 8, 12, 15])
        // Saturday's run is done.
        _ = try addRun(phone, day: 5)
        _ = await makeSyncer(phone, app, day: 5).sync()
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [8, 12, 15])
        // Week 2's easy run goes from Tuesday to Wednesday.
        let current = try block(phone)
        var plan = current.plan
        plan.days[9] = plan.days[8]
        plan.days[8] = []
        try phone.approveBlock(
            BlockDraft(blockID: current.id, versionID: UUID(), basedOn: 1, effectiveDay: monday.adding(7), plan: plan),
            timeZone: utc, nowMs: noon(6))
        _ = await makeSyncer(phone, app, day: 6).sync()
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [9, 12, 15, 19])
        try phone.endBlock(current.id, timeZone: utc, nowMs: noon(6))
        let outcome = await makeSyncer(phone, app, day: 6).sync()
        XCTAssertEqual(outcome, .done([]))
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [])
    }

    func testTurningItOffTakesEveryEntryOutAlsoAfterAStop() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        try makeSyncer(phone, app).turnOff()
        await app.stop(after: 1)
        _ = await makeSyncer(phone, app).sync()
        var left = await app.entries.count
        XCTAssertEqual(left, 3)
        await app.stop(after: .max)
        let outcome = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertEqual(outcome, .done([]))
        left = await app.entries.count
        XCTAssertEqual(left, 0)
    }

    // MARK: P4. The run that was started from the plan

    func testALinkedRunFulfilsItsOwnSessionAndItsEntryGoes() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        // Saturday's long run was started on Tuesday. Apple has the link only later.
        let run = try addRun(phone, day: 1)
        _ = await makeSyncer(phone, app, day: 1).sync()
        var scheduled = await days(app)
        XCTAssertEqual(scheduled, [5, 8, 12], "the nearest day, as without a link")
        let saturday = PlannedRun.planID(versionID: try block(phone).versions[0].id, day: monday.adding(5), place: 0)
        await app.link(run, to: saturday)
        _ = await makeSyncer(phone, app, day: 1).sync()
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 8, 12])
        let week = try screen(phone, day: 1).weeks[0]
        XCTAssertEqual(week.days[1].sessions.map(\.stateText), ["To do"])
        XCTAssertEqual(week.days[5].sessions.map(\.stateText), ["Done Tue"])
        XCTAssertEqual(week.days.flatMap(\.extras), [])
    }

    func testARunFromBeforeTheSwitchIsNotAskedAbout() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        let run = try addRun(phone, day: 1)
        await app.link(run, to: UUID())
        _ = try await makeSyncer(phone, app, day: 2).turnOn()
        _ = await makeSyncer(phone, app, day: 2).sync()
        XCTAssertEqual(try phone.runsWithoutPlan(sinceMs: 0), [run])
    }

    // MARK: P6. A failed or slow call

    func testPlansThatCannotBeReadStoreNothingAndHoldNothingUp() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        let run = try addRun(phone, day: 1)
        await app.link(run, to: UUID())
        await app.failPlans(true)
        let before = try phone.trainingBlocks(timeZone: utc, nowMs: noon(1))
        _ = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertEqual(try phone.trainingBlocks(timeZone: utc, nowMs: noon(1)), before)
        XCTAssertEqual(try phone.runsWithoutPlan(sinceMs: 0), [run], "asked again next time")
        let scheduled = await days(app)
        XCTAssertEqual(scheduled, [5, 8, 12])
    }

    func testASlowAnswerBlocksNothingAndTheSyncStartsOverForWhatChanged() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        let syncer = makeSyncer(phone, app)
        _ = try await syncer.turnOn()
        await app.hold()
        let slow = Task { await syncer.sync() }
        while await !app.isWaiting { await Task.yield() }
        let second = await syncer.sync()
        XCTAssertEqual(second, .busy)
        try syncer.turnOff()
        XCTAssertEqual(try phone.plannedRunSetting()?.isOn, false, "stored while Apple still has to answer")
        let third = await syncer.sync()
        XCTAssertEqual(third, .busy)
        await app.release()
        let first = await slow.value
        XCTAssertEqual(first, .done([]))
        let left = await app.entries
        XCTAssertEqual(left, [], "the sync that was under way ends with what is wanted now")
    }

    func testASwitchThatIsNotStoredSchedulesNothing() async throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "turnPlannedRuns", fault: fault)
        try phone.approveBlock(draft(), timeZone: utc, nowMs: noon(0))
        let app = FakeWorkoutApp()
        let access = try? await makeSyncer(phone, app).turnOn()
        XCTAssertNil(access)
        let outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(outcome, .neverOn)
        let writes = await app.writes
        XCTAssertEqual(writes, 0)
    }

    // MARK: P7. The screens

    func testOnlyARunThatTheWorkoutAppHoldsHasAMark() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let before = try screen(phone, day: 1)
        XCTAssertTrue(before.hasRuns)
        func marked(_ screen: PhoneBlock) -> [Int] {
            screen.weeks.flatMap(\.days).filter { day -> Bool in day.sessions.contains(where: \.isOnWatch) }
                .map { day -> Int in day.day.days(since: monday) }
        }
        XCTAssertEqual(marked(before), [])
        XCTAssertEqual(before.today.first?.accessibilityText, "Easy run, 20 min, To do")
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app, day: 1).turnOn()
        XCTAssertEqual(try screen(phone, day: 1), before, "the switch alone changes no row")
        guard case .done(let plans) = await makeSyncer(phone, app, day: 1).sync() else { return XCTFail("not synced") }
        let after = try screen(phone, day: 1, onWatch: plans)
        XCTAssertEqual(marked(after), [1, 5, 8, 12])
        XCTAssertEqual(after.today.first?.accessibilityText, "Easy run, 20 min, To do, On the watch")
        // Done: no mark, also before the next sync.
        _ = try addRun(phone, day: 1)
        XCTAssertEqual(marked(try screen(phone, day: 1, onWatch: plans)), [5, 8, 12])
    }

    func testTheSwitchSaysOneShortLineOnlyWhenNeeded() {
        let plan = UUID()
        var state = PlannedRunsSwitch(isOn: false)
        state.synced(.done([plan]))
        XCTAssertEqual(state, PlannedRunsSwitch(isOn: false), "off shows nothing")
        state.ask()
        XCTAssertTrue(state.isAsking)
        state.answered(.refused)
        XCTAssertFalse(state.isOn || state.isAsking)
        XCTAssertEqual(state.line, PlannedRunsSwitch.refused)
        state.ask()
        XCTAssertNil(state.line)
        state.answered(nil)
        XCTAssertFalse(state.isOn)
        XCTAssertEqual(state.line, BlockText.notSaved)
        state.answered(.allowed)
        XCTAssertTrue(state.isOn)
        XCTAssertNil(state.line)
        state.synced(.done([plan]))
        XCTAssertEqual(state.onWatch, [plan])
        state.synced(.busy)
        state.synced(.failed)
        XCTAssertEqual(state.onWatch, [plan])
        state.synced(.notAllowed(.notAsked))
        XCTAssertEqual(state.onWatch, [])
        XCTAssertEqual(state.line, PlannedRunsSwitch.notAsked)
        state.synced(.done([plan]))
        state.turnedOff(isSaved: false)
        XCTAssertTrue(state.isOn)
        XCTAssertEqual(state.line, BlockText.notSaved)
        state.turnedOff(isSaved: true)
        XCTAssertEqual(state, PlannedRunsSwitch(isOn: false))
    }

    // MARK: P8. The owner's days

    func testTodayIsTheDayOnTheOwnersClock() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        // Tuesday 11:30 UTC is Wednesday 00:30 in Auckland.
        let late = noon(1) - 1_800_000
        _ = await makeSyncer(phone, app, atMs: late, zone: utc).sync()
        var scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12])
        let auckland = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))
        _ = await makeSyncer(phone, app, atMs: late, zone: auckland).sync()
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [5, 8, 12, 15])
        // Back west, Tuesday is today again, with one entry.
        let west = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        _ = await makeSyncer(phone, app, atMs: late, zone: west).sync()
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12])
    }

    func testTheClockChangeMovesNoRun() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        // Monday 19 October 2026, 00:00 BST. The clock goes back on Sunday; the week has 169 hours.
        let start: Int64 = 1_792_364_400_000
        let first = TrainingDay(start, timeZone: london)
        var days = [[BlockSession]](repeating: [], count: 28)
        days[6] = [BlockSession(.run(isLong: false, minutes: 20))]
        let plan = BlockPlan(
            name: "Block", startDay: first, weekCount: 4, gymLimits: [Int64](repeating: 60, count: 7),
            efforts: Array(BlockRules.efforts.prefix(4)), days: days)
        try phone.approveBlock(
            BlockDraft(blockID: UUID(), versionID: UUID(), basedOn: 0, effectiveDay: first, plan: plan),
            timeZone: london, nowMs: start)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app, atMs: start, zone: london).turnOn()
        let hour: Int64 = 3_600_000
        for atMs in [start, start + 144 * hour, start + 169 * hour - 1] {
            _ = await makeSyncer(phone, app, atMs: atMs, zone: london).sync()
            let dates = await app.entries.map(\.date)
            XCTAssertEqual(dates, [DateComponents(year: 2026, month: 10, day: 25, hour: 12, minute: 0)])
        }
        let writes = await app.writes
        XCTAssertEqual(writes, 1)
        _ = await makeSyncer(phone, app, atMs: start + 169 * hour, zone: london).sync()
        let left = await app.entries
        XCTAssertEqual(left, [], "Monday")
    }
}
