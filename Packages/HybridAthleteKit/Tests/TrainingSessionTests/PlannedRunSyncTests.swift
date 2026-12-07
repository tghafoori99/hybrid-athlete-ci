import Foundation
import GRDB
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// The Workout app as the syncer sees it: a plain list of entries. It does not stop a second entry for one plan,
/// and reports no failure, as Apple's does not.
private actor FakeWorkoutApp: PlannedRunScheduler {
    enum Call: Equatable { case access, request, held, add, remove, plans }

    struct Entry {
        let key = UUID()
        let planID: UUID
        let date: DateComponents
    }

    nonisolated let limit: Int
    private(set) var entries: [Entry] = []
    /// Every call, in order, also one that changed nothing.
    private(set) var log: [Call] = []
    /// Entries added or removed.
    private(set) var writes = 0
    private var answer: PlannedRunAccess
    private var current = PlannedRunAccess.notAsked
    private var writesLeft = Int.max
    private var refusesRemovals = false
    private var links: [UUID: UUID] = [:]
    private var failsPlans = false
    private var slowCall: Call?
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
    func refuseRemovals(_ refuses: Bool) { refusesRemovals = refuses }
    func link(_ runID: UUID, to planID: UUID) { links[runID] = planID }
    func failPlans(_ fails: Bool) { failsPlans = fails }
    func repeatFirst() { entries.append(Entry(planID: entries[0].planID, date: entries[0].date)) }
    /// The next `call` is answered only after `release`.
    func hold(_ call: Call) { slowCall = call }
    func release() {
        waiting?.resume()
        waiting = nil
    }

    private func take(_ call: Call) async {
        log.append(call)
        guard slowCall == call else { return }
        slowCall = nil
        await withCheckedContinuation { continuation in waiting = continuation }
    }

    private func mayWrite() -> Bool {
        guard writesLeft > 0 else { return false }
        writesLeft -= 1
        writes += 1
        return true
    }

    func access() async -> PlannedRunAccess {
        await take(.access)
        return current
    }

    func requestAccess() async -> PlannedRunAccess {
        await take(.request)
        current = answer
        return current
    }

    func held() async -> [HeldRun] {
        await take(.held)
        return entries.map { entry -> HeldRun in
            HeldRun(planID: entry.planID, date: entry.date) { await self.remove(entry.key) }
        }
    }

    func schedule(_ run: PlannedRun) async {
        await take(.add)
        if mayWrite() { entries.append(Entry(planID: run.id, date: run.date)) }
    }

    private func remove(_ key: UUID) async {
        await take(.remove)
        if !refusesRemovals, mayWrite() { entries.removeAll { entry -> Bool in entry.key == key } }
    }

    func plans(of runIDs: [UUID]) async throws -> [UUID: UUID] {
        await take(.plans)
        if failsPlans { throw StoreError.storage("injected failure") }
        return links.filter { item -> Bool in runIDs.contains(item.key) }
    }
}

/// Seals nothing. What a backup does with its cipher is tested with the store.
private struct OpenCipher: BackupCipher {
    func randomBytes(_ count: Int) throws -> Data {
        Data((0..<count).map { _ -> UInt8 in UInt8.random(in: 0...255) })
    }
    func hash(_ data: Data) -> Data { data }
    func keyCheck(secret: Data, salt: Data) -> Data { Data(salt.prefix(16)) }
    func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data { plain }
    func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data { sealed }
}

/// F4-05: the syncer with a fake Workout app, and the switch and the marks as values.
final class PlannedRunSyncTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)

    /// Noon UTC, `day` days after that Monday.
    private func noon(_ day: Int) -> Int64 { 1_795_996_800_000 + Int64(day) * 86_400_000 + 43_200_000 }

    /// An easy run on Tuesday and a long one on Saturday, for four weeks.
    private func draft(from first: Int = 0) -> BlockDraft {
        let days = (0..<28).map { day -> [BlockSession] in
            switch day % 7 {
            case 1: return [BlockSession(.run(isLong: false, minutes: 20))]
            case 5: return [BlockSession(.run(isLong: true, minutes: 40))]
            default: return []
            }
        }
        let plan = BlockPlan(
            name: "Block", startDay: monday.adding(first), weekCount: 4, gymLimits: [Int64](repeating: 60, count: 7),
            efforts: Array(BlockRules.efforts.prefix(4)), days: days)
        return BlockDraft(
            blockID: UUID(), versionID: UUID(), basedOn: 0, effectiveDay: plan.startDay, plan: plan)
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

    private func addRun(_ phone: AppDatabase, day: Int, importedOn importDay: Int? = nil) throws -> UUID {
        let id = UUID()
        let run = HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Source", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: noon(day), endedAtMs: noon(day) + 1_200_000, durationSeconds: 1_200, distanceMeters: nil,
            averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: noon(importDay ?? day))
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
        var calls = await app.log
        XCTAssertEqual(calls, [])

        // Refused: the switch stays off and nothing is scheduled.
        var access = try await syncer.turnOn()
        XCTAssertEqual(access, .refused)
        XCTAssertNil(try phone.plannedRunsAreOn())
        outcome = await syncer.sync()
        XCTAssertEqual(outcome, .neverOn)
        calls = await app.log
        XCTAssertEqual(calls, [.request])

        await app.setAnswer(.allowed)
        access = try await syncer.turnOn()
        XCTAssertEqual(access, .allowed)
        _ = await syncer.sync()
        _ = await syncer.sync()
        calls = await app.log
        XCTAssertEqual(calls.filter { call -> Bool in call == .request }.count, 2, "once each time it is turned on, never by a sync")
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
        XCTAssertEqual(try phone.plannedRunsAreOn(), true)
    }

    // MARK: P2. One entry per run

    func testSyncingAgainAndAfterAStopGivesOneEntryPerRun() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        await app.stop(after: 2)
        var outcome = await makeSyncer(phone, app).sync()
        guard case .partly(let some) = outcome else { return XCTFail("\(outcome)") }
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

    // MARK: F3-05. After a restore

    private func makeFiles(_ folder: StoreFolder, _ name: String) throws -> StoreFiles {
        let url = folder.url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return StoreFiles(folder: url)
    }

    private func launch(_ files: StoreFiles) throws -> AppDatabase {
        try AppDatabase(path: try files.pathAtLaunch(), role: .phone, nowMs: 1)
    }

    private func restore(_ file: Data, _ code: RecoveryCode, over phone: AppDatabase, _ files: StoreFiles) throws -> AppDatabase {
        let prepared = try files.prepareRestore(file, code: code, cipher: OpenCipher(), replacing: phone)
        try files.install(prepared, closing: phone, nowMs: noon(0))
        return try launch(files)
    }

    /// The runs the block asks for, and the plans the Workout app holds, one per entry.
    private func wantedAndHeld(_ phone: AppDatabase, _ app: FakeWorkoutApp) async throws -> (wanted: [String], held: [String]) {
        let read = try phone.trainingBlocks(timeZone: utc, nowMs: noon(0))
        let wanted = read.plannedRuns(today: monday, timeZone: utc, limit: 50).map(\.id.uuidString).sorted()
        let entries = await app.entries
        return (wanted: wanted, held: entries.map { entry -> String in entry.planID.uuidString }.sorted())
    }

    /// The Workout app still holds the runs of the store that gave way, and the backup may know nothing of it: it
    /// can be from before the switch was ever on.
    func testOneSyncAfterARestoreOnThisPhoneLeavesOneEntryPerRun() async throws {
        for isOnInBackup in [false, true] {
            let folder = try StoreFolder()
            let files = try makeFiles(folder, "phone")
            let code = try RecoveryCode.make(with: OpenCipher())
            var phone = try launch(files)
            try phone.approveBlock(draft(), timeZone: utc, nowMs: noon(0))
            let app = FakeWorkoutApp()
            if isOnInBackup { _ = try await makeSyncer(phone, app).turnOn() }
            let file = try files.makeBackup(of: phone, code: code, cipher: OpenCipher(), app: "", nowMs: noon(0)).data
            _ = try await makeSyncer(phone, app).turnOn()
            var plan = try block(phone).plan
            plan.name = "Changed"
            try phone.approveBlock(
                BlockDraft(
                    blockID: try block(phone).id, versionID: UUID(), basedOn: 1, effectiveDay: monday.adding(3), plan: plan),
                timeZone: utc, nowMs: noon(0) + 1)
            _ = await makeSyncer(phone, app).sync()
            let old = try await wantedAndHeld(phone, app)
            XCTAssertEqual(old.held, old.wanted)

            phone = try restore(file, code, over: phone, files)
            let between = try await wantedAndHeld(phone, app)
            XCTAssertEqual(between.wanted.count, 4)
            XCTAssertNotEqual(between.held, between.wanted, "of a version this store does not have")
            let outcome = await makeSyncer(phone, app).sync()
            guard case .done = outcome else { return XCTFail("\(outcome)") }
            let new = try await wantedAndHeld(phone, app)
            XCTAssertEqual(new.held, between.wanted, "one entry per run")
            let scheduled = await days(app)
            XCTAssertEqual(scheduled, [1, 5, 8, 12])

            // Off on this phone stays off, whatever the backup says, and takes out what is left.
            try makeSyncer(phone, app).turnOff()
            phone = try restore(file, code, over: phone, files)
            XCTAssertEqual(try phone.plannedRunsAreOn(), false)
            let off = await makeSyncer(phone, app).sync()
            XCTAssertEqual(off, .done([]))
            let left = await app.entries.count
            XCTAssertEqual(left, 0)
        }
    }

    /// On another phone Apple has not asked yet. The switch is on as in the backup, and nothing happens until the
    /// owner turns it on there.
    func testARestoreOnAnotherPhoneSchedulesEachRunOnceWhenTheOwnerAllowsIt() async throws {
        let folder = try StoreFolder()
        let files = try makeFiles(folder, "phone")
        let code = try RecoveryCode.make(with: OpenCipher())
        let phone = try launch(files)
        try phone.approveBlock(draft(), timeZone: utc, nowMs: noon(0))
        let first = FakeWorkoutApp()
        _ = try await makeSyncer(phone, first).turnOn()
        _ = await makeSyncer(phone, first).sync()
        let file = try files.makeBackup(of: phone, code: code, cipher: OpenCipher(), app: "", nowMs: noon(0)).data

        let otherFiles = try makeFiles(folder, "other")
        let other = try restore(file, code, over: try launch(otherFiles), otherFiles)
        let app = FakeWorkoutApp()
        XCTAssertEqual(try other.plannedRunsAreOn(), true)
        let refused = await makeSyncer(other, app).sync()
        XCTAssertEqual(refused, .notAllowed(.notAsked))
        let calls = await app.log
        XCTAssertFalse(calls.contains(.request), "a sync never asks")
        _ = try await makeSyncer(other, app).turnOn()
        _ = await makeSyncer(other, app).sync()
        _ = await makeSyncer(other, app).sync()
        let found = try await wantedAndHeld(other, app)
        XCTAssertEqual(found.wanted.count, 4)
        XCTAssertEqual(found.held, found.wanted)
        let there = try await wantedAndHeld(phone, first)
        XCTAssertEqual(there.held, found.held, "the same plans as on the first phone")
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
        var outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(outcome, .partly([]), "a read showed that some are left")
        var left = await app.entries.count
        XCTAssertEqual(left, 3)
        await app.stop(after: .max)
        outcome = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertEqual(outcome, .done([]))
        left = await app.entries.count
        XCTAssertEqual(left, 0)
    }

    func testARemovalThatAppleDeclinesGivesNoSecondEntryAndNoFalseMark() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        // Week 2's easy run goes from Tuesday to Wednesday. Week 1 stays as it is.
        let current = try block(phone)
        var plan = current.plan
        plan.days[9] = plan.days[8]
        plan.days[8] = []
        let change = BlockDraft(
            blockID: current.id, versionID: UUID(), basedOn: 1, effectiveDay: monday.adding(7), plan: plan)
        try phone.approveBlock(change, timeZone: utc, nowMs: noon(0) + 1)
        await app.refuseRemovals(true)
        func id(_ versionID: UUID, _ day: Int) -> UUID {
            PlannedRun.planID(versionID: versionID, day: monday.adding(day), place: 0)
        }
        let first = current.versions[0].id
        var outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(outcome, .partly([id(first, 1), id(first, 5)]))
        var scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12], "the old entries, and no second one")
        var calls = await app.log
        XCTAssertEqual(calls.suffix(4), [.held, .remove, .remove, .held])

        await app.refuseRemovals(false)
        outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(
            outcome, .done([id(first, 1), id(first, 5), id(change.versionID, 9), id(change.versionID, 12)]))
        scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 9, 12])
        calls = await app.log
        XCTAssertEqual(calls.suffix(7), [.held, .remove, .remove, .held, .add, .add, .held])
        // Switched off, it is done only when nothing is left.
        try makeSyncer(phone, app).turnOff()
        await app.refuseRemovals(true)
        outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(outcome, .partly([]))
        await app.refuseRemovals(false)
        outcome = await makeSyncer(phone, app).sync()
        XCTAssertEqual(outcome, .done([]))
        let left = await app.entries.count
        XCTAssertEqual(left, 0)
    }

    func testWithoutABlockASyncOnlyTakesOutWhatIsLeft() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        let run = try addRun(phone, day: 1)
        await app.link(run, to: UUID())
        try phone.endBlock(try block(phone).id, timeZone: utc, nowMs: noon(1))
        let before = await app.log.count
        var outcome = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertEqual(outcome, .done([]))
        outcome = await makeSyncer(phone, app, day: 2).sync()
        XCTAssertEqual(outcome, .done([]))
        let calls = await app.log.dropFirst(before)
        XCTAssertEqual(Array(calls), [.held, .remove, .remove, .remove, .remove, .held, .held], "no access, no links")
        // The next block has its runs there without a new question.
        XCTAssertEqual(try phone.plannedRunsAreOn(), true)
        try phone.approveBlock(draft(from: 7), timeZone: utc, nowMs: noon(2))
        _ = await makeSyncer(phone, app, day: 2).sync()
        let scheduled = await days(app)
        XCTAssertEqual(scheduled, [8, 12, 15])
        let requests = await app.log.filter { call -> Bool in call == .request }.count
        XCTAssertEqual(requests, 1)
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

    func testALinkIsAskedForHoweverLateTheRunIsImported() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        _ = await makeSyncer(phone, app).sync()
        // Saturday's run was started on Tuesday and is imported fifteen days later.
        let run = try addRun(phone, day: 1, importedOn: 16)
        let version = try block(phone).versions[0]
        await app.link(run, to: PlannedRun.planID(versionID: version.id, day: monday.adding(5), place: 0))
        _ = await makeSyncer(phone, app, day: 16).sync()
        let week = try screen(phone, day: 16).weeks[0]
        XCTAssertEqual(week.days[1].sessions.map(\.stateText), ["Missed"])
        XCTAssertEqual(week.days[5].sessions.map(\.stateText), ["Done Tue"])
    }

    // MARK: P6. A failed or slow call

    func testPlansThatCannotBeReadStoreNothingAndHoldNothingUp() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        let run = try addRun(phone, day: 1)
        await app.link(run, to: try saturday(phone))
        await app.failPlans(true)
        let before = try phone.trainingBlocks(timeZone: utc, nowMs: noon(1))
        _ = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertEqual(try phone.trainingBlocks(timeZone: utc, nowMs: noon(1)), before)
        let scheduled = await days(app)
        XCTAssertEqual(scheduled, [5, 8, 12])
        await app.failPlans(false)
        _ = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertNotEqual(try phone.trainingBlocks(timeZone: utc, nowMs: noon(1)), before, "asked again")
    }

    func testAPlanThatNoBlockHasIsNotStoredAndHoldsNothingUp() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        _ = try await makeSyncer(phone, app).turnOn()
        let run = try addRun(phone, day: 1)
        await app.link(run, to: UUID())
        _ = await makeSyncer(phone, app, day: 1).sync()
        XCTAssertEqual(try linkCount(phone), 0)
        let calls = await app.log
        XCTAssertEqual(calls, [.request, .access, .plans, .held, .add, .add, .add, .held])
    }

    /// The plan of the first Saturday's run in the block's first version.
    private func saturday(_ phone: AppDatabase) throws -> UUID {
        PlannedRun.planID(versionID: try block(phone).versions[0].id, day: monday.adding(5), place: 0)
    }

    func testASlowAnswerBlocksNothingAndAPassThatWasOvertakenWritesNothingMore() async throws {
        enum Event { case switchedOff, changed, ended, nextDay }
        let folder = try StoreFolder()
        for slow in [FakeWorkoutApp.Call.access, .plans, .held, .add] {
            let isBeforeLink = slow == .access || slow == .plans
            for event in [Event.switchedOff, .changed, .ended, .nextDay] {
                let label = "\(slow) \(event)"
                let phone = try folder.open(UUID().uuidString, .phone)
                try phone.approveBlock(draft(), timeZone: utc, nowMs: noon(0))
                let current = try block(phone)
                let app = FakeWorkoutApp()
                let isNextDay = Fault(on: false)
                let (today, tomorrow) = (noon(1), noon(2))
                let zone = utc
                let syncer = PlannedRunSyncer(
                    store: phone, scheduler: app, timeZone: { zone }, nowMs: { isNextDay.isOn ? tomorrow : today })
                _ = try await syncer.turnOn()
                let run = try addRun(phone, day: 1)
                await app.link(run, to: PlannedRun.planID(versionID: current.versions[0].id, day: monday.adding(5), place: 0))
                await app.hold(slow)
                let first = Task { await syncer.sync() }
                try await waitForSlowCall(app)
                switch event {
                case .switchedOff:
                    try syncer.turnOff()
                    XCTAssertEqual(try phone.plannedRunsAreOn(), false, "stored while Apple still has to answer")
                case .changed:
                    var plan = current.plan
                    plan.name = "Changed"
                    try phone.approveBlock(
                        BlockDraft(
                            blockID: current.id, versionID: UUID(), basedOn: 1, effectiveDay: monday.adding(7), plan: plan),
                        timeZone: utc, nowMs: today)
                case .ended:
                    try phone.endBlock(current.id, timeZone: utc, nowMs: today)
                case .nextDay:
                    isNextDay.set(true)
                }
                let second = await syncer.sync()
                XCTAssertEqual(second, .busy, label)
                let before = await app.log.count
                await app.release()
                let outcome = await first.value
                // After the slow answer the first call is that of a new pass, not a write or a later step.
                let calls = Array(await app.log.dropFirst(before))
                let scheduled = await days(app)
                switch event {
                case .switchedOff, .ended:
                    XCTAssertEqual(calls.first, .held, label)
                    XCTAssertFalse(calls.contains(.add) || calls.contains(.plans), label)
                    XCTAssertEqual(outcome, .done([]), label)
                    XCTAssertEqual(scheduled, [], label)
                    XCTAssertEqual(try linkCount(phone), isBeforeLink ? 0 : 1, label)
                case .changed, .nextDay:
                    XCTAssertEqual(calls.first, .access, label)
                    XCTAssertEqual(calls.contains(.plans), isBeforeLink, "\(label): the answer was not stored")
                    if event == .nextDay {
                        XCTAssertEqual(scheduled, [8, 12, 15], label)
                    } else {
                        // A link stored after the change does not move the run of a settled day (P5).
                        XCTAssertEqual(scheduled, isBeforeLink ? [5, 8, 12] : [1, 8, 12], label)
                    }
                }
            }
        }
    }

    /// Fails instead of waiting for ever when the call does not come.
    private func waitForSlowCall(_ app: FakeWorkoutApp) async throws {
        let end = Date().addingTimeInterval(20)
        while await !app.isWaiting {
            guard Date() < end else { throw StoreError.storage("the slow call did not come") }
            await Task.yield()
        }
    }

    private func linkCount(_ phone: AppDatabase) throws -> Int {
        try phone.dbQueue.read { db -> Int in try AppDatabase.runPlans(db).count }
    }

    func testALinkIsNotStoredWhenTheBlockEndsOrTheRunGoesRightBeforeIt() async throws {
        let folder = try StoreFolder()
        for isEnded in [true, false] {
            let name = UUID().uuidString
            let phone = try folder.open(name, .phone)
            try phone.approveBlock(draft(), timeZone: utc, nowMs: noon(0))
            let blockID = try block(phone).id
            let app = FakeWorkoutApp()
            let syncer = makeSyncer(phone, app, day: 1)
            _ = try await syncer.turnOn()
            let run = try addRun(phone, day: 1)
            await app.link(run, to: try saturday(phone))
            await app.hold(.plans)
            let sync = Task { await syncer.sync() }
            try await waitForSlowCall(app)
            // Another connection to the same store, used after the pass was checked, when its transaction begins.
            let other = try folder.open(name, .phone)
            let (zone, atMs) = (utc, noon(1))
            let isDone = Fault(on: false)
            try beforeNextWrite(of: phone) {
                if isEnded {
                    try other.endBlock(blockID, timeZone: zone, nowMs: atMs)
                } else {
                    try other.commitHealthRuns(HealthRunPage(added: [], deleted: [run], anchor: Data([2])), nowMs: atMs)
                }
                isDone.set(true)
            }
            await app.release()
            _ = await sync.value
            XCTAssertTrue(isDone.isOn)
            XCTAssertEqual(try linkCount(phone), 0, "ended: \(isEnded)")
            let scheduled = await days(app)
            XCTAssertEqual(scheduled, isEnded ? [] : [1, 5, 8, 12])
        }
    }

    /// Runs `change` once, right before the store's next write transaction begins.
    private func beforeNextWrite(of phone: AppDatabase, _ change: @escaping () throws -> Void) throws {
        let isUsed = Fault(on: false)
        try phone.dbQueue.writeWithoutTransaction { db -> Void in
            db.trace { event in
                guard !isUsed.isOn, "\(event)".contains("BEGIN IMMEDIATE") else { return }
                isUsed.set(true)
                try? change()
            }
        }
    }

    func testCallsDuringASyncLeadToOneMorePass() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        let syncer = makeSyncer(phone, app, day: 1)
        _ = try await syncer.turnOn()
        let run = try addRun(phone, day: 1)
        _ = await syncer.sync()
        for isLinked in [false, true] {
            await app.hold(.held)
            let first = Task { await syncer.sync() }
            try await waitForSlowCall(app)
            // Nothing in the store changes; only Apple may have the link now.
            if isLinked { await app.link(run, to: try saturday(phone)) }
            for _ in 0..<3 {
                let outcome = await syncer.sync()
                XCTAssertEqual(outcome, .busy)
            }
            let before = await app.log.count
            await app.release()
            _ = await first.value
            let calls = Array(await app.log.dropFirst(before))
            let scheduled = await days(app)
            if isLinked {
                XCTAssertEqual(scheduled, [1, 8, 12])
            } else {
                XCTAssertEqual(calls, [.access, .plans, .held], "one for the three of them")
                XCTAssertEqual(scheduled, [5, 8, 12])
            }
        }
    }

    func testAfterAFailureOnlyWhatTheLastReadShowedKeepsItsMark() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        let syncer = makeSyncer(phone, app)
        _ = try await syncer.turnOn()
        var state = PlannedRunsSwitch(isOn: true)
        state.synced(await syncer.sync())
        XCTAssertEqual(state.onWatch.count, 4)
        // Tuesday's run is there twice. While the first copy is taken out, the store fails.
        let tuesday = await app.entries[0].planID
        let others = state.onWatch.subtracting([tuesday])
        await app.repeatFirst()
        await app.hold(.remove)
        let sync = Task { await syncer.sync() }
        try await waitForSlowCall(app)
        try breakStore(phone)
        await app.release()
        let outcome = await sync.value
        XCTAssertEqual(outcome, .failed(others))
        state.synced(outcome)
        XCTAssertEqual(state.onWatch, others)
        // A sync that cannot even begin changes nothing.
        let next = await syncer.sync()
        XCTAssertEqual(next, .failed(nil))
        state.synced(next)
        XCTAssertEqual(state.onWatch, others)
    }

    /// Build 14, fix round 2: a restore closes the store while Apple is asked to take the runs out. Only the one that
    /// was under way goes; the rest is for the app once it is opened again.
    func testASyncWhoseStoreWasClosedStopsAndChangesNothingMore() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        let syncer = makeSyncer(phone, app)
        _ = try await syncer.turnOn()
        _ = await syncer.sync()
        try syncer.turnOff()
        let before = await app.writes
        await app.hold(.remove)
        let sync = Task { await syncer.sync() }
        try await waitForSlowCall(app)
        phone.closeForGood()
        await app.release()
        let outcome = await sync.value
        XCTAssertEqual(outcome, .failed([]))
        let next = await syncer.sync()
        XCTAssertEqual(next, .failed(nil))
        XCTAssertThrowsError(try syncer.turnOff())
        let writes = await app.writes
        XCTAssertEqual(writes, before + 1)
    }

    private func breakStore(_ phone: AppDatabase) throws {
        try phone.dbQueue.write { db -> Void in try db.execute(sql: "DROP TABLE planned_run_setting") }
    }

    func testAPassThatWasOvertakenRemovesNothingMore() async throws {
        let folder = try StoreFolder()
        let phone = try makePhone(folder)
        let app = FakeWorkoutApp()
        let syncer = makeSyncer(phone, app)
        _ = try await syncer.turnOn()
        _ = await syncer.sync()
        try syncer.turnOff()
        await app.hold(.remove)
        let slow = Task { await syncer.sync() }
        try await waitForSlowCall(app)
        _ = try await syncer.turnOn()
        let before = await app.log.count
        await app.release()
        _ = await slow.value
        let calls = Array(await app.log.dropFirst(before))
        XCTAssertEqual(calls, [.access, .held, .add, .held], "only the one that was under way has to come back")
        let scheduled = await days(app)
        XCTAssertEqual(scheduled, [1, 5, 8, 12])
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
        state.synced(.done([plan, UUID()]))
        state.synced(.partly([plan]))
        XCTAssertEqual(state.onWatch, [plan], "the other one is not there any more")
        state.synced(.busy)
        state.synced(.failed(nil))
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
        state.synced(.partly([]))
        XCTAssertEqual(state.line, PlannedRunsSwitch.stillThere)
        state.synced(.busy)
        XCTAssertEqual(state.line, PlannedRunsSwitch.stillThere)
        state.synced(.done([]))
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
        let left = await app.entries.count
        XCTAssertEqual(left, 0, "Monday")
    }
}
