import Foundation
import GRDB
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// What a made-up athlete has. The default one, with every figure worked out by hand:
///
///   Workouts: Short 3 exercises × 3 sets, 2,175 s, 37 min. Long × 6 sets, 3,570 s, 60 min. Quick × 2 sets, 1,710 s,
///   29 min. Arms 1 exercise × 3 sets, 1,005 s, 17 min. Block of 4 weeks from Mon 30 Nov 2026, gym time 45 min a day:
///   Mon Short, Tue BJJ, Thu easy run, Sat Short (optional).
///   Mon 30 Nov gym 50 min, effort 6: 300 AU. Press 28 kg × 8, squat 60 kg × 5.
///   Tue 1 Dec BJJ 60 + 30 min, effort 6: 540 AU.   Thu 3 Dec run 33 min, effort 4: 132 AU.
///   Mon 7 Dec gym 40 min, effort 7: 280 AU. Press 30 kg × 8, squat 60 kg × 6.   Tue 8 Dec BJJ 60 min, no effort.
///   Estimated 1RM of press: 28 × (1 + 8 / 30) = 35.47 kg, 30 × (1 + 8 / 30) = 38 kg.
struct CoachSetup: Sendable {
    var press = "Press"
    var squat = "Squat"
    var incline = "Incline"
    var triceps = "Rope"
    var short = "Short"
    var long = "Long"
    var block = "Block"
    var goal: String? = "Feel good"
    var notes: String? = "Felt flat"
    var hasPlan = true
    var hasRecords = true
    /// The days with a run. Without any, runs are not connected either.
    var runDays = [3]
    var runMinutes: Int64 = 33
    /// Nil for a block without runs.
    var plannedRun: Int64? = 23
    /// F5-01 drafts the block, from imported runs of so many minutes a week; 0 for no runs at all. Mon Short, Sat Long,
    /// Tue and Thu BJJ, gym time 60 min a day. Runs can be on Wed and Thu: 10 minutes a week make one, 40 make two.
    var draftedFrom: Int64?
    /// Rows of Health that cannot be read.
    var hasBrokenRun = false
    /// The press of 7 Dec is corrected to 26 kg, and the BJJ of 1 Dec is deleted.
    var isCorrected = false
    /// One more workout that could take Short's place: `Spare`, the same as Quick.
    var hasSpare = false
    /// A BJJ session today, which no plan asked for.
    var trainsToday = false
    var marks: [Int: BlockDayMark] = [:]
    /// Days after the first Monday. Wed 9 Dec.
    var today = 9
}

/// A made-up athlete's phone and watch in a temporary folder.
final class CoachAthlete {
    /// Monday 30 November 2026.
    static let monday = TrainingDay(number: 20_787)
    static let utc = TimeZone(secondsFromGMT: 0)!
    static let minuteMs: Int64 = 60_000

    static func noon(_ day: Int) -> Int64 { monday.adding(day).utcMs + 720 * minuteMs }

    let setup: CoachSetup
    let url: URL
    let phone: AppDatabase
    let watch: AppDatabase
    let shortID = UUID()
    let longID = UUID()
    let quickID = UUID()
    let armsID = UUID()
    let spareID = UUID()
    /// Runs when anything goes to the phone's connection, before it waits for it.
    let onAccess = Hook()
    let blockID = UUID()

    init(_ setup: CoachSetup = CoachSetup()) throws {
        self.setup = setup
        url = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-coach-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let onAccess = self.onAccess
        phone = try AppDatabase(
            path: url.appendingPathComponent("phone.sqlite").path, role: .phone, nowMs: 1, taken: { onAccess.run() },
            beforeCommit: nil)
        watch = try AppDatabase(path: url.appendingPathComponent("watch.sqlite").path, role: .watch, nowMs: 1)
        if setup.hasPlan { try addPlan() }
        if setup.hasPlan, setup.hasRecords { try addRecords() }
        if setup.hasBrokenRun { try breakRuns() }
        for (day, mark) in setup.marks {
            try phone.markBlockDay(Self.monday.adding(day), as: mark, timeZone: Self.utc, nowMs: nowMs)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var nowMs: Int64 { Self.noon(setup.today) }

    func read(today: Int? = nil) throws -> CoachRead {
        try phone.coachRead(timeZone: Self.utc, nowMs: today.map { day -> Int64 in Self.noon(day) } ?? nowMs)
    }

    func facts() throws -> BlockFacts {
        try XCTUnwrap(try phone.blockFacts(timeZone: Self.utc, nowMs: nowMs), "an active block")
    }

    func engine(
        _ provider: (any CoachProvider)?, policy: CoachPolicy = .forTests, limits: CoachLimits = CoachLimits(),
        pace: CoachPace = CoachPace(), line: CoachLine = CoachLine(), onClock: @escaping @Sendable () -> Void = {}
    ) -> CoachEngine {
        let nowMs = self.nowMs
        return CoachEngine(
            store: phone, provider: provider, policy: policy, limits: limits, timeZone: { CoachAthlete.utc },
            nowMs: { () -> Int64 in
                onClock()
                return nowMs
            },
            pace: pace, line: line)
    }

    /// The bytes of the phone's store and how many rows its connection ever changed.
    func fingerprint() throws -> [Data] {
        let changes = try phone.dbQueue.read { db -> Int in db.totalChangesCount }
        let files = ["phone.sqlite", "phone.sqlite-wal"].map { name -> Data in
            (try? Data(contentsOf: url.appendingPathComponent(name))) ?? Data()
        }
        return [Data("\(changes)".utf8)] + files
    }

    // MARK: The plan

    private func addPlan() throws {
        let incline = ExerciseDetails(id: "incline", name: setup.incline)
        let press = ExerciseDetails(id: "press", name: setup.press, alternatives: ["incline"])
        let squat = ExerciseDetails(
            id: "squat", name: setup.squat, bodyArea: .legs, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 2_500)
        let pull = ExerciseDetails(
            id: "pull", name: "Pull", bodyArea: .back, equipment: .bodyweight, loadConvention: .bodyweightPlus,
            loadStepGrams: 1_250)
        let triceps = ExerciseDetails(
            id: "triceps", name: setup.triceps, bodyArea: .arms, equipment: .cable, loadConvention: .machineStack,
            restSeconds: 60)
        for exercise in [incline, press, squat, pull, triceps] { try phone.saveExercise(exercise, nowMs: 10) }
        func fullBody(_ id: UUID, _ name: String, sets: Int64) -> WorkoutDetails {
            var lines = [WorkoutLine(press), WorkoutLine(squat), WorkoutLine(pull)]
            for index in lines.indices { lines[index].workingSets = sets }
            return WorkoutDetails(id: id, name: name, lines: lines)
        }
        try phone.saveWorkout(fullBody(shortID, setup.short, sets: 3), nowMs: 11)
        try phone.saveWorkout(fullBody(longID, setup.long, sets: 6), nowMs: 12)
        try phone.saveWorkout(fullBody(quickID, "Quick", sets: 2), nowMs: 13)
        try phone.saveWorkout(WorkoutDetails(id: armsID, name: "Arms", lines: [WorkoutLine(triceps)]), nowMs: 14)
        if setup.hasSpare { try phone.saveWorkout(fullBody(spareID, "Spare", sets: 2), nowMs: 15) }

        let first = try setup.draftedFrom.map { minutes -> BlockDraft in try self.draft(from: minutes) } ?? draftByHand()
        try phone.approveBlock(first, timeZone: Self.utc, nowMs: Self.noon(0) - 300 * Self.minuteMs)
        try deliverPlan()
    }

    private func draftByHand() -> BlockDraft {
        var week: [Int: [BlockSession]] = [
            0: [BlockSession(.gym(workoutID: shortID))],
            1: [BlockSession(.bjj(classMinutes: 60, sparringMinutes: 30))],
            5: [BlockSession(.gym(workoutID: shortID), isCore: false)],
        ]
        if let minutes = setup.plannedRun { week[3] = [BlockSession(.run(isLong: false, minutes: minutes))] }
        let plan = BlockPlan(
            name: setup.block, goal: setup.goal, startDay: Self.monday, weekCount: 4,
            gymLimits: [Int64](repeating: 45, count: 7),
            efforts: [BlockEffort(3, 3), BlockEffort(2, 3), BlockEffort(2, 2), BlockEffort(3, 4)],
            days: (0..<28).map { day -> [BlockSession] in week[day % 7] ?? [] })
        return BlockDraft(blockID: blockID, versionID: UUID(), basedOn: 0, effectiveDay: Self.monday, plan: plan)
    }

    private func draft(from minutes: Int64) throws -> BlockDraft {
        var choices = BlockSetup(startDay: Self.monday)
        choices.name = setup.block
        choices.goal = setup.goal ?? ""
        choices.weekCount = 4
        choices.gymDays = [0, 5]
        choices.bjjDays = [1, 3]
        choices.sparringMinutes = 30
        if minutes > 0 {
            for week in 1...4 { try addRun(day: 7 * week - 33, minutes: minutes) }
            let runs = PhoneRuns(try phone.healthRunsRead())
            choices.runDays = [2, 3]
            choices.longRunDay = 2
            choices.weeklyRunMinutes = BlockRules.recentRunMinutes(
                runs.ledger, isConnected: runs.isConnected, today: Self.monday, timeZone: Self.utc)
            XCTAssertEqual(choices.weeklyRunMinutes, minutes)
        }
        return try BlockRules.draft(choices, library: try phone.planLibrary(), blockID: blockID, versionID: UUID())
    }

    func deliverPlan() throws {
        guard case .phone(let state) = try PlanStateWire.decode(try XCTUnwrap(try phone.planState())) else {
            return XCTFail("not a phone's state")
        }
        try watch.receivePlan(state.plan, isRestored: state.isRestored, nowMs: 20)
        try watch.hearPhone(
            state.pairingID, of: state.plan.phoneEpoch, installationID: state.plan.phoneInstallationID,
            isRestored: state.isRestored)
        guard case .watch(let answer) = try PlanStateWire.decode(try XCTUnwrap(try watch.planState())) else {
            return XCTFail("not a watch's state")
        }
        _ = try phone.noteWatchState(answer)
    }

    // MARK: Records

    /// Short, unless another one is named.
    func start(day: Int, _ workoutID: UUID? = nil) throws -> StartedWorkout {
        let wanted = workoutID ?? shortID
        let choices = try XCTUnwrap(try watch.watchPlan()).choices
        let choice = try XCTUnwrap(choices.first { choice -> Bool in choice.workoutID == wanted })
        return try watch.startWorkout(
            token: UUID(), plannedSessionID: choice.plannedSessionID, nowMs: Self.noon(day))
    }

    func log(
        _ started: StartedWorkout, exercise: Int, set: Int = 0, _ kilograms: Int64, _ reps: Int64, rir: Int64? = nil
    ) throws -> SetRecord {
        try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[exercise].slots[set].occurrenceID,
            values: SetValues(weightGrams: kilograms * 1_000, reps: reps, rir: rir),
            nowMs: started.startedAtMs + Int64(exercise + 1) * Self.minuteMs)
    }

    func finish(_ started: StartedWorkout, minutes: Int64) throws {
        _ = try watch.finishWorkout(
            token: UUID(), workoutID: started.workoutID, nowMs: started.startedAtMs + minutes * Self.minuteMs)
        try sync()
    }

    func sync() throws {
        for entry in try watch.pendingOperations() {
            let receipt = try phone.ingest(entry.operation, nowMs: 50)
            XCTAssertEqual(receipt.disposition, .applied)
            try watch.acknowledge(receipt, nowMs: 60)
        }
    }

    private func addRecords() throws {
        let first = try start(day: 0)
        _ = try log(first, exercise: 0, 28, 8, rir: 3)
        _ = try log(first, exercise: 1, 60, 5)
        try finish(first, minutes: 50)
        try phone.rateWorkout(first.workoutID, effort: 6, nowMs: Self.noon(0))
        let classID = UUID()
        try phone.logBJJSession(classID, bjj(day: 1, sparring: 30, effort: 6), nowMs: Self.noon(2))
        for day in setup.runDays { try addRun(day: day, minutes: setup.runMinutes) }
        let second = try start(day: 7)
        let press = try log(second, exercise: 0, 30, 8, rir: 2)
        _ = try log(second, exercise: 1, 60, 6)
        try finish(second, minutes: 40)
        try phone.rateWorkout(second.workoutID, effort: 7, nowMs: Self.noon(7))
        try phone.logBJJSession(UUID(), bjj(day: 8, sparring: 0, effort: nil), nowMs: Self.noon(9))
        if setup.trainsToday { try trainToday() }
        guard setup.isCorrected else { return }
        _ = try watch.correctSet(
            token: UUID(), attemptID: press.attemptID, expectedRevision: press.revision,
            values: SetValues(weightGrams: 26_000, reps: 8, rir: 2), nowMs: Self.noon(8))
        try sync()
        try phone.deleteBJJSession(classID, from: 1, nowMs: Self.noon(8))
    }

    private func bjj(day: Int, sparring: Int64, effort: Int64?) -> BJJEntry {
        BJJEntry(
            startedAtMs: Self.noon(day), style: .gi, classMinutes: 60, sparringMinutes: sparring, effort: effort,
            notes: setup.notes)
    }

    func trainToday() throws {
        let entry = BJJEntry(startedAtMs: nowMs - 120 * Self.minuteMs, style: .gi, classMinutes: 60, sparringMinutes: 0)
        try phone.logBJJSession(UUID(), entry, nowMs: nowMs)
    }

    private func addRun(day: Int, minutes: Int64) throws {
        let id = UUID()
        let startMs = Self.noon(day) - 180 * Self.minuteMs
        let importMs = Self.noon(day)
        let run = HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Source", sourceBundle: "com.example.one", device: nil,
            startedAtMs: startMs, endedAtMs: startMs + minutes * Self.minuteMs,
            durationSeconds: Double(minutes * 60),
            distanceMeters: 5_437, averageHeartRate: 171, activeEnergyKilocalories: 433, isIndoor: nil)
        try phone.recordHealthRunsConnected(nowMs: startMs)
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: importMs)
        try phone.recordHealthRunImport(nowMs: importMs)
        try phone.rateRun(id, recordings: [id], effort: 4, nowMs: importMs)
    }

    private func breakRuns() throws {
        try phone.dbQueue.write { db -> Void in
            try db.execute(sql: """
                INSERT INTO health_run
                    (health_uuid, source_name, source_bundle, started_at_ms, ended_at_ms, first_imported_at_ms)
                VALUES ('broken', 'Source', 'com.example.one', 1, 2, 3);
                INSERT INTO session_effort (answer, sport, session_id, rated_id, effort, answered_at_ms)
                VALUES (1000, 'run', 'broken', 'broken', 5, 3);
                """)
        }
    }
}

extension CoachPolicy {
    /// Everything that can be allowed.
    static let forTests = CoachPolicy(allowing: Set(Allowed.allCases))

    static let all: [CoachPolicy] = (0..<8).map { bits -> CoachPolicy in
        CoachPolicy(allowing: Set(Allowed.allCases.enumerated().compactMap { index, item -> Allowed? in
            bits & (1 << index) == 0 ? nil : item
        }))
    }
}

// MARK: Time and order

/// Runs what it was given last. Nothing before that.
final class Hook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    func set(_ action: (@Sendable () -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        self.action = action
    }

    private var current: (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return action
    }

    func run() { current?() }
}

/// Holds whoever waits for it until it is given, also after their task is cancelled.
final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var isGiven = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func give() {
        for continuation in letGo() { continuation.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !hold(continuation) { continuation.resume() }
        }
    }

    private func letGo() -> [CheckedContinuation<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        isGiven = true
        let all = held
        held = []
        return all
    }

    /// False when there is nothing to wait for any more.
    private func hold(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isGiven else { return false }
        held.append(continuation)
        return true
    }
}

/// A clock that stands still until it is told to go on.
///
/// A wait longer than `longest` fails the running test and ends after `longest` instead. The tests move this clock on
/// by the limit they expect, so a longer wait would never end: a test that hangs names no failed test, and the
/// mutation check could not count it as caught (CC51 and CC52 held two shards for four hours on 10 Dec 2026).
final class StillClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ContinuousClock.now
    private var waiting: [(end: ContinuousClock.Instant, continuation: AsyncStream<Void>.Continuation)] = []
    private let longest: Duration

    init(longest: Duration = CoachLimits().time) {
        self.longest = longest
    }

    var now: ContinuousClock.Instant {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func pass(_ duration: Duration) {
        lock.lock()
        defer { lock.unlock() }
        time = time.advanced(by: duration)
        for item in waiting where item.end <= time { item.continuation.finish() }
        waiting.removeAll { item -> Bool in item.end <= time }
    }

    /// Ends at once when its task is cancelled.
    func wait(until end: ContinuousClock.Instant) async throws {
        for await _ in stream(until: end) {}
        try Task.checkCancellation()
    }

    private func stream(until end: ContinuousClock.Instant) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        lock.lock()
        let latest = time.advanced(by: longest)
        let wanted = time.duration(to: end)
        if end <= time {
            continuation.finish()
        } else {
            waiting.append((end: min(end, latest), continuation: continuation))
        }
        lock.unlock()
        if end > latest {
            XCTFail("a wait of \(wanted) is longer than the \(longest) this test expects")
        }
        return stream
    }

    /// An engine's time on this clock.
    var pace: CoachPace {
        CoachPace(now: { self.now }, wait: { end -> Void in try await self.wait(until: end) })
    }
}

// MARK: A scripted provider

/// A message as a provider reads it.
struct SentMessage: Decodable, Sendable {
    struct Fact: Decodable, Equatable, Sendable {
        let id: String
        let kind: String
        let value: String
        let sport: String?
        let period: String?
        let about: String?
    }

    struct Call: Decodable, Sendable {
        let tool: String
    }

    struct Turn: Decodable, Sendable {
        let call: Call
        let isValid: Bool
        let facts: [Fact]
        let withheld: [String]
    }

    struct NoSuchFact: Error {}

    let question: String
    let turns: [Turn]
    let refused: String?

    var facts: [Fact] { turns.flatMap { turn -> [Fact] in turn.facts } }

    /// The ID of the first fact like this. `about` is the name it is about.
    func id(
        _ kind: CoachFactKind, _ value: String? = nil, sport: Sport? = nil, on period: String? = nil, about: String? = nil
    ) throws -> String {
        let all = facts
        let found = all.first { fact -> Bool in
            guard fact.kind == kind.rawValue else { return false }
            if let value, fact.value != value { return false }
            if let sport, fact.sport != sport.rawValue { return false }
            if let period, fact.period != period { return false }
            guard let about else { return true }
            return all.contains { other -> Bool in other.id == fact.about && other.value == about }
        }
        guard let found else { throw NoSuchFact() }
        return found.id
    }
}

/// One reply of a script.
enum ScriptStep: Sendable {
    case say(@Sendable (SentMessage) throws -> String)
    case fail(CoachProviderError)
    /// No reply before `ScriptedProvider.release` is given, also after it was cancelled.
    case hang
}

/// Says what its script says; the last step again and again once the script is over.
actor ScriptedProvider: CoachProvider {
    private var steps: [ScriptStep]
    private let onHang: @Sendable () -> Void
    nonisolated let release = Signal()
    private(set) var messages: [Data] = []

    init(_ steps: [ScriptStep], onHang: @escaping @Sendable () -> Void = {}) {
        self.steps = steps
        self.onHang = onHang
    }

    func reply(to message: CoachOutgoing) async throws -> Data {
        messages.append(message.data)
        guard let step = steps.first else { throw CoachProviderError.unavailable }
        if steps.count > 1 { steps.removeFirst() }
        switch step {
        case .say(let reply): return Data(try reply(try JSONDecoder().decode(SentMessage.self, from: message.data)).utf8)
        case .fail(let error): throw error
        case .hang:
            onHang()
            await release.wait()
            return Data()
        }
    }
}

/// Around any provider: keeps every message, and changes the store when the first one comes, as the owner or an import
/// can at any time. The engine has read it by then.
actor WatchedProvider: CoachProvider {
    private let inner: any CoachProvider
    private let store: AppDatabase
    private let change: (@Sendable (AppDatabase) throws -> Void)?
    private(set) var messages: [Data] = []

    init(_ inner: any CoachProvider, store: AppDatabase, change: (@Sendable (AppDatabase) throws -> Void)?) {
        self.inner = inner
        self.store = store
        self.change = change
    }

    func reply(to message: CoachOutgoing) async throws -> Data {
        messages.append(message.data)
        if messages.count == 1, let change { try change(store) }
        return try await inner.reply(to: message)
    }
}

// MARK: Replies

enum Say {
    static func calls(_ calls: String...) -> String { "{\"calls\":[\(calls.joined(separator: ","))]}" }

    static let block = "{\"tool\":\"get_training_block\"}"
    static let review = "{\"tool\":\"get_block_review\"}"
    static func summary(_ weeks: Int) -> String { "{\"tool\":\"get_training_summary\",\"weeks\":\(weeks)}" }
    static func history(_ id: String) -> String { "{\"tool\":\"get_exercise_history\",\"exercise\":\"\(id)\"}" }
    static func options(_ id: String) -> String { "{\"tool\":\"get_equipment_options\",\"exercise\":\"\(id)\"}" }
    static func fits(_ id: String, _ minutes: Int) -> String {
        "{\"tool\":\"check_session_fits\",\"workout\":\"\(id)\",\"minutes\":\(minutes)}"
    }

    static func words(_ text: String) -> String { "{\"words\":\"\(text)\"}" }
    static func fact(_ id: String) -> String { "{\"fact\":\"\(id)\"}" }

    static func remark(_ remark: CoachRemark) -> String { "{\"remark\":\"\(remark.rawValue)\"}" }
    static func replace(_ id: String, with other: String) -> String { "{\"replace\":\"\(id)\",\"with\":\"\(other)\"}" }

    static func answer(_ parts: String...) -> String { "{\"answer\":[\(parts.joined(separator: ","))]}" }

    /// `version` is the ID of a fact.
    static func change(_ text: String, version: String, _ steps: String...) -> String {
        let body = "\"change\":{\"version\":\"\(version)\",\"steps\":[\(steps.joined(separator: ","))]}"
        return "{\"answer\":[\(words(text))],\(body)}"
    }

    /// From the version that the message has.
    static func change(_ text: String, _ sent: SentMessage, _ step: String) throws -> String {
        change(text, version: try sent.id(.blockVersion), step)
    }

    static func move(_ id: String, to weekday: String) -> String {
        "{\"do\":\"move\",\"session\":\"\(id)\",\"weekday\":\"\(weekday)\"}"
    }
    static func takeOut(_ id: String) -> String { "{\"do\":\"take_out\",\"session\":\"\(id)\"}" }
    static func use(_ id: String, _ workout: String) -> String {
        "{\"do\":\"use_workout\",\"session\":\"\(id)\",\"workout\":\"\(workout)\"}"
    }
}
