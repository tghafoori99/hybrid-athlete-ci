import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// Health as the importer sees it: an ordered log of saved and deleted workouts, read by position.
/// An app that may not read gets an empty answer with an anchor past everything, as if nothing had
/// ever been there.
private actor FakeHealth: HealthRunSource {
    private enum Event {
        case saved(HealthRunSample)
        case deleted(UUID)
    }

    private var events: [Event] = []
    private var canRead = true
    private var failure: HealthRunSourceError?
    private var failAfterPages: Int?
    /// Anchors carry the generation they were given in; another generation's are rejected.
    private var generation = 1
    private var rejectsEveryAnchor = false
    private var rejectsNextAnchor = false
    private var holdsRequest = false
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var requests = 0
    private(set) var reads = 0

    var isWaiting: Bool { waiting != nil }

    func save(_ samples: [HealthRunSample]) { events += samples.map { sample -> Event in .saved(sample) } }
    func delete(_ id: UUID) { events.append(.deleted(id)) }
    func setReadable(_ readable: Bool) { canRead = readable }
    func fail(_ error: HealthRunSourceError?, afterPages pages: Int = 0) {
        failure = error
        failAfterPages = reads + pages
    }
    func expireAnchors() { generation += 1 }
    func rejectEveryAnchor() { rejectsEveryAnchor = true }
    func rejectNextAnchor() { rejectsNextAnchor = true }
    /// The run is no longer in any answer, and no deletion says so.
    func forget(_ id: UUID) {
        events.removeAll { event -> Bool in
            if case .saved(let sample) = event { return sample.healthUUID == id }
            return false
        }
    }
    func holdRequest() { holdsRequest = true }
    func releaseRequest() {
        waiting?.resume()
        waiting = nil
    }

    func requestAccess() async throws {
        requests += 1
        // Only the first request is held.
        guard holdsRequest else { return }
        holdsRequest = false
        await withCheckedContinuation { continuation in waiting = continuation }
    }

    func changes(after anchor: Data?, limit: Int) async throws -> HealthRunPage {
        if let failure, let failAfterPages, reads >= failAfterPages { throw failure }
        // A read that never ends fails the test instead of hanging it.
        guard reads < 100 else { throw HealthRunSourceError.failed("too many reads") }
        reads += 1
        var position = 0
        if let anchor {
            if rejectsNextAnchor {
                rejectsNextAnchor = false
                throw HealthRunSourceError.anchorRejected
            }
            let parts = String(decoding: anchor, as: UTF8.self).split(separator: ":").compactMap { part -> Int? in Int(part) }
            guard !rejectsEveryAnchor, parts.count == 2, parts[0] == generation else {
                throw HealthRunSourceError.anchorRejected
            }
            position = parts[1]
        }
        guard canRead else { return HealthRunPage(added: [], deleted: [], anchor: mark(events.count)) }
        var gone = Set<UUID>()
        for case .deleted(let id) in events { gone.insert(id) }
        var added: [HealthRunSample] = []
        var deleted: [UUID] = []
        while position < events.count, added.count + deleted.count < limit {
            switch events[position] {
            case .saved(let sample): if !gone.contains(sample.healthUUID) { added.append(sample) }
            case .deleted(let id): deleted.append(id)
            }
            position += 1
        }
        return HealthRunPage(added: added, deleted: deleted, anchor: mark(position))
    }

    private func mark(_ position: Int) -> Data { Data("\(generation):\(position)".utf8) }
}

/// F4-01 and F4-02: the importer with a fake Health, and the run screens as values.
final class RunImportTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    /// Monday 30 November 2026, 07:02:00 UTC.
    private let mondayRun: Int64 = 1_796_022_120_000
    private let minute: Int64 = 60_000
    private let day: Int64 = 86_400_000

    private func sample(
        _ id: UUID = UUID(), from app: String? = nil, at startedAtMs: Int64, seconds: Double? = 1_661,
        distance: Double? = 5_012.4, heartRate: Double? = 151.6, energy: Double? = 402.2, indoor: Bool? = nil,
        activity: HealthActivity = .running
    ) -> HealthRunSample {
        HealthRunSample(
            healthUUID: id, activity: activity, sourceName: app ?? "Apple Watch",
            sourceBundle: app.map { name -> String in "com.example.\(name)" } ?? "com.apple.health.SYNTHETIC", device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 29 * minute, durationSeconds: seconds,
            distanceMeters: distance, averageHeartRate: heartRate, activeEnergyKilocalories: energy, isIndoor: indoor)
    }

    private func makeImporter(_ store: AppDatabase, _ health: FakeHealth, pageLimit: Int = 2) -> RunImporter {
        let now = noon
        return RunImporter(store: store, source: health, pageLimit: pageLimit, nowMs: { now })
    }

    /// `count` runs on consecutive days, oldest first.
    private func history(_ count: Int) -> [HealthRunSample] {
        (0..<count).map { index -> HealthRunSample in sample(at: mondayRun - Int64(count - index) * day) }
    }

    private func storedIDs(_ store: AppDatabase) throws -> Set<UUID> {
        Set(try store.healthRunsRead().runs.map(\.healthUUID))
    }

    // MARK: Permission

    func testHealthIsAskedOnlyByConnect() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        await health.save(history(1))
        let importer = makeImporter(phone, health)
        let before = await importer.importRuns()
        XCTAssertEqual(before, .notConnected)
        var reads = await health.reads
        var requests = await health.requests
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(requests, 0)
        let connected = await importer.connect()
        XCTAssertEqual(connected, .done(added: 1, removed: 0))
        _ = await importer.importRuns()
        reads = await health.reads
        requests = await health.requests
        XCTAssertGreaterThan(reads, 1)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(try phone.healthRunImportStatus().connectedAtMs, noon)
    }

    func testASecondReadDuringAReadDoesNothing() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        await health.save(history(3))
        await health.holdRequest()
        let importer = makeImporter(phone, health)
        let connecting = Task { await importer.connect() }
        while await !health.isWaiting { await Task.yield() }
        let second = await importer.importRuns()
        XCTAssertEqual(second, .busy)
        let third = await importer.connect()
        XCTAssertEqual(third, .busy)
        await health.releaseRequest()
        let first = await connecting.value
        XCTAssertEqual(first, .done(added: 3, removed: 0))
        let later = await importer.importRuns()
        XCTAssertEqual(later, .done(added: 0, removed: 0))
    }

    // MARK: R1, R2, R3. History, changes and stops

    func testTheWholeHistoryIsReadInPagesThenOnlyChanges() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        let runs = history(5)
        await health.save(runs)
        let importer = makeImporter(phone, health)
        var outcome = await importer.connect()
        XCTAssertEqual(outcome, .done(added: 5, removed: 0))
        let before = try phone.healthRunsRead().runs
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 0, removed: 0))
        outcome = await importer.importRuns(everything: true)
        XCTAssertEqual(outcome, .done(added: 0, removed: 0))
        XCTAssertEqual(try phone.healthRunsRead().runs, before, "read twice, the same rows")

        await health.delete(runs[1].healthUUID)
        await health.delete(UUID())
        let new = sample(at: mondayRun)
        await health.save([new])
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 1, removed: 1))
        let expected = Set(runs.map(\.healthUUID)).subtracting([runs[1].healthUUID]).union([new.healthUUID])
        XCTAssertEqual(try storedIDs(phone), expected)
    }

    func testAStoreThatDoesNotSaveStopsTheReadAndTheNextOneGetsEverything() async throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "commitHealthRuns", fault: fault)
        let health = FakeHealth()
        await health.save(history(5))
        let importer = makeImporter(phone, health)
        var outcome = await importer.connect()
        XCTAssertEqual(outcome, .failed("The runs could not be saved."))
        let reads = await health.reads
        XCTAssertEqual(reads, 1, "no page is asked for past one that was not saved")
        XCTAssertNil(try phone.healthRunImportStatus().anchor)
        XCTAssertNil(try phone.healthRunImportStatus().lastImportAtMs, "a stop is not an import")
        fault.set(false)
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 5, removed: 0))
    }

    func testAReadThatHealthStopsKeepsItsPagesAndContinues() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        await health.save(history(5))
        await health.fail(.failed("com.apple.healthkit 6"), afterPages: 1)
        let importer = makeImporter(phone, health)
        var outcome = await importer.connect()
        XCTAssertEqual(outcome, .failed("Health: com.apple.healthkit 6"))
        XCTAssertEqual(try storedIDs(phone).count, 2)
        await health.fail(nil)
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 3, removed: 0))
    }

    func testAccessOffRemovesNothingAndSkipsNothing() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        await health.save(history(2))
        await health.setReadable(false)
        let importer = makeImporter(phone, health)
        var outcome = await importer.connect()
        XCTAssertEqual(outcome, .done(added: 0, removed: 0))
        XCTAssertEqual(PhoneRunFacts.make(PhoneRuns(try phone.healthRunsRead()), clock: utc).connection, "No runs found")
        // Allowed later: the history from before is still found.
        await health.setReadable(true)
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 2, removed: 0))
        // Off again, with a new run meanwhile.
        await health.setReadable(false)
        await health.save([sample(at: mondayRun)])
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 0, removed: 0))
        outcome = await importer.importRuns(everything: true)
        XCTAssertEqual(outcome, .done(added: 0, removed: 0))
        XCTAssertEqual(try storedIDs(phone).count, 2, "nothing is removed for not being in an answer")
        await health.setReadable(true)
        outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 1, removed: 0))
    }

    // MARK: R7. A rejected anchor

    func testARejectedAnchorReadsEverythingAgainAndKeepsRowsAndAnswers() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        let watch = sample(at: mondayRun)
        let copy = sample(from: "Runner", at: mondayRun + minute)
        await health.save(history(3) + [watch, copy])
        let importer = makeImporter(phone, health)
        _ = await importer.connect()
        let pair = RunPair(watch.healthUUID, copy.healthUUID)
        try phone.settleRunPair(pair, as: .separate, nowMs: noon)
        let before = try phone.healthRunsRead()

        await health.expireAnchors()
        let new = sample(at: mondayRun + day)
        await health.save([new])
        let outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 1, removed: 0))
        let after = try phone.healthRunsRead()
        XCTAssertEqual(after.runs.filter { run -> Bool in run.healthUUID != new.healthUUID }, before.runs)
        XCTAssertEqual(after.decisions, [pair: .separate])
        XCTAssertEqual(RunLedger(runs: after.runs, decisions: after.decisions).countedRuns.count, 6)
        XCTAssertNotEqual(after.status.anchor, before.status.anchor)
    }

    func testAnchorsThatAreAlwaysRejectedStopTheRead() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        await health.save(history(3))
        await health.rejectEveryAnchor()
        let outcome = await makeImporter(phone, health).connect()
        XCTAssertEqual(outcome, .failed("Health refused the read."))
        let reads = await health.reads
        XCTAssertEqual(reads, 4, "two pages, and the same two once more")
        XCTAssertEqual(try storedIDs(phone).count, 2, "the first page is kept")
    }

    func testAnAnchorRejectedOnPageTwoRestartsOnceHoweverTheReadBegan() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        let watch = sample(at: mondayRun)
        let copy = sample(from: "Runner", at: mondayRun + minute)
        await health.save(history(3) + [watch, copy])
        await health.rejectNextAnchor()
        let importer = makeImporter(phone, health)
        var outcome = await importer.connect()
        XCTAssertEqual(outcome, .done(added: 5, removed: 0), "the first read")
        let pair = RunPair(watch.healthUUID, copy.healthUUID)
        try phone.settleRunPair(pair, as: .separate, nowMs: noon)
        let before = try phone.healthRunsRead()

        await health.forget(copy.healthUUID)
        let new = sample(at: mondayRun + day)
        await health.save([new])
        await health.rejectNextAnchor()
        outcome = await importer.importRuns(everything: true)
        XCTAssertEqual(outcome, .done(added: 1, removed: 0), "Read all again")
        let after = try phone.healthRunsRead()
        XCTAssertEqual(
            after.runs.filter { run -> Bool in run.healthUUID != new.healthUUID }, before.runs,
            "the run missing from the answer is kept")
        XCTAssertEqual(after.decisions, [pair: .separate])
        XCTAssertEqual(RunLedger(runs: after.runs, decisions: after.decisions).countedRuns.count, 6)
    }

    func testAPageOfUnknownDeletionsDoesNotStopTheRead() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        let old = sample(at: mondayRun)
        await health.save([old])
        let importer = makeImporter(phone, health, pageLimit: 1)
        _ = await importer.connect()
        let new = sample(at: mondayRun + day)
        await health.delete(UUID())
        await health.delete(old.healthUUID)
        await health.save([new])
        let outcome = await importer.importRuns()
        XCTAssertEqual(outcome, .done(added: 1, removed: 1))
        XCTAssertEqual(try storedIDs(phone), [new.healthUUID])
        XCTAssertEqual(try phone.healthRunImportStatus().anchor, Data("1:4".utf8), "past all four entries")
    }

    // MARK: R6. Only runs

    func testStrengthWorkoutsInHealthDoNotBecomeRuns() async throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let health = FakeHealth()
        let run = sample(at: mondayRun)
        await health.save([sample(from: "Hybrid", at: mondayRun - day, distance: nil, activity: .other), run])
        _ = await makeImporter(phone, health).connect()
        XCTAssertEqual(try storedIDs(phone), [run.healthUUID])
    }

    // MARK: The screens

    private func phoneRuns(_ phone: AppDatabase, _ samples: [HealthRunSample]) throws -> PhoneRuns {
        try phone.recordHealthRunsConnected(nowMs: noon)
        try phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([1])), nowMs: noon)
        try phone.recordHealthRunImport(nowMs: noon)
        return PhoneRuns(try phone.healthRunsRead())
    }

    private func metrics(_ detail: PhoneRunDetail?) -> [String] {
        guard let detail else { return [] }
        return (detail.main + detail.more).map(\.value)
    }

    func testARunShowsItsMeasuresAndADashForWhatIsMissing() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let full = sample(at: mondayRun)
        let bare = sample(at: mondayRun - day, seconds: 3_723, distance: nil, heartRate: nil, energy: nil, indoor: true)
        let runs = try phoneRuns(phone, [full, bare])
        let first = try XCTUnwrap(PhoneRunDetail.make(full.healthUUID, runs: runs, clock: utc))
        XCTAssertEqual((first.main + first.more).map(\.label), ["Distance", "Time", "Avg pace", "Avg heart rate", "Energy"])
        XCTAssertEqual(metrics(first), ["5.01 km", "27:41", "5:31 /km", "152 bpm", "402 kcal"])
        XCTAssertEqual(first.title, "Run")
        XCTAssertEqual(first.chip, "Mon 30 Nov · 07:02 – 07:31")
        XCTAssertEqual(first.source, "Apple Watch")
        XCTAssertNil(first.banner)
        XCTAssertTrue(first.isCounted)
        let second = PhoneRunDetail.make(bare.healthUUID, runs: runs, clock: utc)
        XCTAssertEqual(metrics(second), ["–", "1:02:03", "–", "–", "–"])
        XCTAssertEqual(second?.title, "Indoor run")
        XCTAssertNil(PhoneRunDetail.make(UUID(), runs: runs, clock: utc))
        XCTAssertEqual(RunText.distance(10_000), "10.00 km")
        XCTAssertEqual(RunText.distance(5_096), "5.10 km")
    }

    func testAPossibleDuplicateIsShownAndSettledOnTheRunScreen() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let watch = sample(at: mondayRun)
        let copy = sample(from: "Runner", at: mondayRun + minute, distance: 5_100)
        var runs = try phoneRuns(phone, [watch, copy])

        func rows() throws -> [PhoneRunRow] {
            PhoneHistoryItems.make(try phone.phoneStoreRead(), runs: runs, filter: .runs, nowMs: noon, clock: utc)
                .sections.flatMap(\.items).compactMap { item -> PhoneRunRow? in
                    if case .run(let row) = item { return row }
                    return nil
                }
        }
        XCTAssertEqual(try rows().map(\.trailing), [.possibleDuplicate, .possibleDuplicate])
        XCTAssertEqual(try rows().map(\.source), ["Runner", "Apple Watch"])
        XCTAssertEqual(try rows().first?.accessibilityText, "Run, Runner, Mon 30 Nov · 5.10 km · 27:41, possible duplicate")
        var detail = try XCTUnwrap(PhoneRunDetail.make(copy.healthUUID, runs: runs, clock: utc))
        XCTAssertEqual(detail.banner?.title, "Possible duplicate")
        XCTAssertFalse(detail.isCounted)
        let match = try XCTUnwrap(detail.matches.first)
        XCTAssertEqual(match, PhoneRunMatchLine(
            pair: RunPair(watch.healthUUID, copy.healthUUID), source: "Apple Watch", detail: "07:02 – 07:31 · 5.01 km",
            state: .possible))
        var facts = PhoneRunFacts.make(runs, clock: utc)
        XCTAssertEqual(facts, PhoneRunFacts(
            connection: "Connected", lastImport: "Wed 2 Dec, 12:02", count: "1", notCounted: "1", toCheck: "1",
            rowDetail: "Connected · Wed 2 Dec, 12:02"))
        XCTAssertEqual(PhoneRunsToCheck.make(runs), .run(copy.healthUUID), "one question: the run itself")

        try phone.settleRunPair(match.pair, as: .same, nowMs: noon)
        runs = PhoneRuns(try phone.healthRunsRead())
        XCTAssertNil(PhoneRunsToCheck.make(runs))
        XCTAssertEqual(PhoneRunsToCheck.rows(runs, clock: utc), [])
        XCTAssertEqual(try rows().map(\.trailing), [.notCounted, .chevron])
        detail = try XCTUnwrap(PhoneRunDetail.make(copy.healthUUID, runs: runs, clock: utc))
        XCTAssertNil(detail.banner)
        XCTAssertEqual(detail.matches.map(\.state), [.same])

        try phone.settleRunPair(match.pair, as: .separate, nowMs: noon)
        runs = PhoneRuns(try phone.healthRunsRead())
        XCTAssertEqual(try rows().map(\.trailing), [.chevron, .chevron])
        facts = PhoneRunFacts.make(runs, clock: utc)
        XCTAssertEqual(facts.count, "2")
        XCTAssertNil(facts.notCounted)
        XCTAssertNil(facts.toCheck)
    }

    func testAnswersThatDisagreeAreShownOnEveryRecordingOfTheRun() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let a = sample(at: mondayRun)
        let b = sample(from: "Runner", at: mondayRun + minute)
        let c = sample(from: "Tracker", at: mondayRun + 2 * minute)
        _ = try phoneRuns(phone, [a, b, c])
        let ac = RunPair(a.healthUUID, c.healthUUID)
        try phone.settleRunPair(RunPair(a.healthUUID, b.healthUUID), as: .same, nowMs: noon)
        try phone.settleRunPair(RunPair(b.healthUUID, c.healthUUID), as: .same, nowMs: noon)
        try phone.settleRunPair(ac, as: .separate, nowMs: noon)
        let runs = PhoneRuns(try phone.healthRunsRead())
        for run in [a, b, c] {
            let detail = try XCTUnwrap(PhoneRunDetail.make(run.healthUUID, runs: runs, clock: utc))
            XCTAssertEqual(detail.banner?.title, "Answers disagree")
        }
        let detail = try XCTUnwrap(PhoneRunDetail.make(a.healthUUID, runs: runs, clock: utc))
        let line = try XCTUnwrap(detail.matches.first { line -> Bool in line.pair == ac })
        XCTAssertTrue(line.saysSeparate, "the owner's answer keeps its tick")
        XCTAssertFalse(line.saysSame)
        let rows = runs.ledger.runs.map { run -> PhoneRunRow in PhoneRunRow.make(run, ledger: runs.ledger, clock: utc) }
        XCTAssertEqual(rows.map(\.trailing), [.answersDisagree, .answersDisagree, .answersDisagree])
        let facts = PhoneRunFacts.make(runs, clock: utc)
        XCTAssertEqual(facts.count, "1")
        XCTAssertEqual(facts.notCounted, "2")
        XCTAssertEqual(facts.toCheck, "1")
        XCTAssertEqual(PhoneRunsToCheck.make(runs), .run(c.healthUUID))
    }

    // Build 12 fix round 1, A: several questions open a list of only those runs, one row for each.
    func testSeveralRunsToCheckOpenAListThatShrinksWithEachAnswer() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let nextDay = mondayRun + 1_440 * minute
        let a = sample(at: mondayRun)
        let b = sample(from: "Runner", at: mondayRun + minute)
        let c = sample(at: nextDay)
        let d = sample(from: "Runner", at: nextDay + minute)
        let alone = sample(at: nextDay + 120 * minute)
        var runs = try phoneRuns(phone, [a, b, c, d, alone])
        XCTAssertEqual(PhoneRunFacts.make(runs, clock: utc).toCheck, "2")
        XCTAssertEqual(PhoneRunsToCheck.make(runs), .list)
        let rows = PhoneRunsToCheck.rows(runs, clock: utc)
        XCTAssertEqual(rows.map(\.runID), [d.healthUUID, b.healthUUID], "newest first, each question once")
        XCTAssertEqual(rows.map(\.trailing), [.possibleDuplicate, .possibleDuplicate])

        try phone.settleRunPair(RunPair(c.healthUUID, d.healthUUID), as: .separate, nowMs: noon)
        runs = PhoneRuns(try phone.healthRunsRead())
        XCTAssertEqual(PhoneRunsToCheck.rows(runs, clock: utc).map(\.runID), [b.healthUUID])
        XCTAssertEqual(PhoneRunsToCheck.make(runs), .run(b.healthUUID))
    }

    func testHistoryMixesWorkoutsAndRunsAndFiltersThem() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        // Wednesday, Tuesday and the Tuesday of the week before.
        var workoutIDs: [UUID] = []
        for startedAtMs in [noon - 8 * day, noon - day, noon - 60 * minute] {
            let started = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: startedAtMs)
            _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: startedAtMs + 30 * minute)
            workoutIDs.append(started.workoutID)
        }
        for operation in try watch.pendingOperations().map(\.operation) { _ = try phone.ingest(operation, nowMs: noon) }
        let monday = sample(at: mondayRun)
        let old = sample(at: mondayRun - 30 * day)
        let runs = try phoneRuns(phone, [monday, old])
        let read = try phone.phoneStoreRead()
        func make(_ filter: PhoneHistoryFilter, _ runs: PhoneRuns?) -> PhoneHistoryItems {
            PhoneHistoryItems.make(read, runs: runs, filter: filter, nowMs: noon, clock: utc)
        }

        let all = make(.all, runs)
        XCTAssertEqual(all.sections.map(\.title), ["This week", "Last week", "October 2026"])
        XCTAssertEqual(
            all.sections.map { section -> [UUID] in section.items.map(\.id) },
            [[workoutIDs[2], workoutIDs[1], monday.healthUUID], [workoutIDs[0]], [old.healthUUID]])
        XCTAssertEqual(make(.runs, runs).sections.flatMap(\.items).map(\.id), [monday.healthUUID, old.healthUUID])

        // Strength alone is the F3 history, row for row; also when the runs cannot be read.
        let gym = PhoneHistory.make(read, nowMs: noon, clock: utc)
        for list in [make(.strength, runs), make(.all, nil)] {
            XCTAssertEqual(list.sections.map(\.title), gym.sections.map(\.title))
            XCTAssertEqual(
                list.sections.flatMap(\.items),
                gym.sections.flatMap(\.rows).map { row -> PhoneHistoryItem in .workout(row) })
        }
    }

    func testEmptyListsSayWhatToDoAndNeverRefused() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let read = try phone.phoneStoreRead()
        var runs = PhoneRuns(try phone.healthRunsRead())
        XCTAssertEqual(PhoneRunFacts.make(runs, clock: utc), PhoneRunFacts(
            connection: "Not connected", lastImport: "–", count: "–", notCounted: nil, toCheck: nil, rowDetail: "Not connected"))
        var list = PhoneHistoryItems.make(read, runs: runs, filter: .runs, nowMs: noon, clock: utc)
        XCTAssertTrue(list.isEmpty)
        XCTAssertTrue(list.offersConnect)
        runs = try phoneRuns(phone, [])
        list = PhoneHistoryItems.make(read, runs: runs, filter: .runs, nowMs: noon, clock: utc)
        XCTAssertEqual(list.emptyTitle, "No runs found")
        XCTAssertEqual(list.emptyDetail, PhoneRuns.checkAccess)
        XCTAssertFalse(list.offersConnect)
        XCTAssertEqual(PhoneHistoryItems.make(read, runs: runs, filter: .all, nowMs: noon, clock: utc).emptyTitle, "No workouts yet")
    }
}
