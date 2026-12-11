import Foundation
import GRDB
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// Keeps the tools that came with each message.
actor ToolsSeen: CoachProvider {
    private let inner: any CoachProvider
    private(set) var tools: [[CoachTool]] = []
    private(set) var messages: [String] = []

    init(_ inner: any CoachProvider) {
        self.inner = inner
    }

    func reply(to message: CoachOutgoing) async throws -> Data {
        tools.append(message.tools)
        messages.append(String(decoding: message.data, as: UTF8.self))
        return try await inner.reply(to: message)
    }
}

/// A paid provider with limits of its own.
struct LimitedProvider: CoachPaidProvider {
    let inner: PaidProvider
    let limits: CoachLimits

    var info: CoachProviderInfo { inner.info }

    func mostCost(of message: CoachOutgoing) -> CoachMoney { inner.mostCost(of: message) }

    func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall { inner.start(message, key: key) }
}

/// F5-04c: the second consent, for summaries of runs and workouts. CS-T1 to CS-T6.
final class CoachSummariesTests: XCTestCase {
    private static let question = "How was my week?"
    private static let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
    private static let runs = "{\"tool\":\"get_runs\",\"weeks\":2}"
    private static let workouts = "{\"tool\":\"get_workout_figures\",\"weeks\":2}"
    private static let allRuns = "{\"tool\":\"get_runs\",\"weeks\":12}"
    private static let allWorkouts = "{\"tool\":\"get_workout_figures\",\"weeks\":12}"
    private static let plainTools: [CoachTool] = [
        .getTrainingBlock, .getTrainingSummary, .getExerciseHistory, .getBlockReview, .getEquipmentOptions,
        .checkSessionFits,
    ]
    /// What reads the summaries, and nothing else does.
    private static let summaryReads = ["FROM health_run ORDER BY", "FROM session_figures"]

    // MARK: Made-up runs and figures

    /// One run of Health, `minutes` long from that time of that day, in UTC.
    @discardableResult
    private func addRun(
        _ athlete: CoachAthlete, day: Int, hour: Int64 = 9, minute: Int64 = 0, minutes: Double? = 30,
        metres: Double? = nil, heartRate: Double? = nil, bundle: String = "com.example.two"
    ) throws -> UUID {
        let id = UUID()
        let startMs = CoachAthlete.monday.adding(day).utcMs + (hour * 60 + minute) * CoachAthlete.minuteMs
        let run = HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Other source", sourceBundle: bundle, device: "Made-up watch",
            startedAtMs: startMs, endedAtMs: startMs + Int64((minutes ?? 30) * 60_000), durationSeconds: minutes.map {
                value -> Double in value * 60
            }, distanceMeters: metres, averageHeartRate: heartRate, activeEnergyKilocalories: 377, isIndoor: true)
        try athlete.phone.recordHealthRunsConnected(nowMs: startMs)
        try athlete.phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([2])), nowMs: startMs)
        try athlete.phone.recordHealthRunImport(nowMs: startMs)
        return id
    }

    /// 61 more runs, one a day from Mon 21 Sep, the first day of 12 weeks, to Fri 20 Nov.
    private func addManyRuns(_ athlete: CoachAthlete) throws {
        let samples = (0..<61).map { day -> HealthRunSample in
            let startMs = CoachAthlete.monday.adding(day - 70).utcMs + 7 * 60 * CoachAthlete.minuteMs
            return HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: "Other source", sourceBundle: "com.example.two",
                device: nil, startedAtMs: startMs, endedAtMs: startMs + 20 * CoachAthlete.minuteMs, durationSeconds: 1_200,
                distanceMeters: 3_000, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        }
        try athlete.phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([3])), nowMs: 1)
    }

    /// The finished gym workouts on the phone, oldest first.
    private func workoutIDs(_ athlete: CoachAthlete) throws -> [String] {
        try athlete.phone.dbQueue.read { db -> [String] in
            try String.fetchAll(db, sql: "SELECT id FROM workout WHERE status = 'finished' ORDER BY started_at_ms")
        }
    }

    /// What the watch sent about a workout.
    private func addFigures(_ athlete: CoachAthlete, _ workoutID: String, seconds: Int64?, heartRate: Double?) throws {
        try athlete.phone.dbQueue.write { db -> Void in
            try db.execute(
                sql: """
                    INSERT INTO session_figures (workout_id, duration_seconds, average_heart_rate, active_kilocalories)
                    VALUES (?, ?, ?, 288)
                    """,
                arguments: [workoutID, seconds, heartRate])
        }
    }

    /// With the second consent, unless it is said otherwise.
    private func read(_ athlete: CoachAthlete, timeZone: TimeZone = CoachAthlete.utc) throws -> CoachRead {
        try athlete.phone.coachRead(timeZone: timeZone, nowMs: athlete.nowMs, summaries: true)
    }

    /// The same read with other workouts.
    private func read(_ read: CoachRead, workouts: [CoachWorkoutFigures]) -> CoachRead {
        var other = read
        other.summaries = CoachSummaryRead(runs: read.summaries?.runs, workouts: workouts)
        return other
    }

    /// The message a provider gets after this call, as it gets it.
    private func sent(_ call: CoachCall, _ read: CoachRead, policy: CoachPolicy = CoachDesk.withSummaries) throws
        -> String
    {
        let result = CoachTools.run(call, number: 1, read: read, given: [:])
        let message = try CoachGate.message(question: Self.question, turns: [result], policy: policy)
        return String(decoding: message.data, as: UTF8.self)
    }

    private func values(_ call: CoachCall, _ read: CoachRead, _ kind: CoachFactKind) -> [String] {
        CoachTools.run(call, number: 1, read: read, given: [:]).facts.filter { fact -> Bool in fact.kind == kind }
            .map { fact -> String in fact.value.text }
    }

    /// An access that offers the second consent, over the phone's file and Keychain.
    private func offering(_ phone: CoachPhone, _ calls: FileCalls = FileCalls()) -> CoachAccess {
        let time = phone.time
        return CoachAccess(
            file: DurableFile(phone.fileURL, calls: calls), vault: phone.vault, nowMs: { () -> Int64 in time.now },
            offersSummaries: true)
    }

    /// The coach on, with the second consent.
    private func summariesOn(_ phone: CoachPhone) throws -> CoachAccess {
        let access = offering(phone)
        try CoachPhone.turnOn(access, Self.info)
        try access.allowSummaries(Self.info)
        return access
    }

    private func stored(_ phone: CoachPhone) throws -> CoachAccess.Record {
        try JSONDecoder().decode(CoachAccess.Record.self, from: try Data(contentsOf: phone.fileURL))
    }

    private func store(_ record: CoachAccess.Record, _ phone: CoachPhone) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(record).write(to: phone.fileURL)
    }

    /// Every statement on the phone's store from now on.
    private func observe(_ athlete: CoachAthlete) throws -> Events {
        let statements = Events()
        try athlete.phone.dbQueue.writeWithoutTransaction { db -> Void in
            db.trace { event in statements.add("\(event)") }
        }
        return statements
    }

    private func summaryReads(_ statements: Events) -> [String] {
        statements.all.filter { text -> Bool in Self.summaryReads.contains { part -> Bool in text.contains(part) } }
    }

    /// Asks once, after the provider has looked at both summaries, and gives what it was offered and sent.
    private func ask(_ phone: CoachPhone, _ access: CoachAccess) async throws
        -> (result: CoachResult, tools: [[CoachTool]], messages: [String])
    {
        let seen = ToolsSeen(ScriptedProvider([
            .say { _ -> String in Say.calls(Self.runs, Self.workouts) },
            .say { _ -> String in Say.answer(Say.words("Done.")) },
        ]))
        let desk = phone.desk(PaidProvider(inner: seen), access)
        let result = await desk.open(Self.question, on: phone.athlete.phone).run().result
        return (result: result, tools: await seen.tools, messages: await seen.messages)
    }

    // MARK: CS-T1 nothing without the second consent

    func testTheGateOffersTheNewToolsOnlyWithTheSecondConsent() {
        XCTAssertEqual(CoachTool.allCases.filter { tool -> Bool in tool.isSummary }, [.getRuns, .getWorkoutFigures])
        XCTAssertEqual(CoachTool.getRuns.classes, [.summaries])
        XCTAssertEqual(CoachTool.getWorkoutFigures.classes, [.plan, .logged, .words, .summaries])
        for policy in CoachPolicy.all {
            XCTAssertFalse(policy.allows([.summaries]), "\(policy.allowed)")
            XCTAssertEqual(CoachGate.tools(policy), Self.plainTools, "\(policy.allowed)")
            let second = CoachPolicy(allowing: policy.allowed, summaries: true)
            XCTAssertTrue(second.allows([.summaries]))
            XCTAssertFalse(second.allows([.health, .summaries]), "health stays closed")
            XCTAssertEqual(CoachGate.tools(second), Self.plainTools + [.getRuns, .getWorkoutFigures])
        }
        XCTAssertEqual(CoachDesk.policy, .forTests)
        XCTAssertFalse(CoachDesk.policy.summaries)
        XCTAssertEqual(CoachDesk.withSummaries, CoachPolicy(allowing: Set(CoachPolicy.Allowed.allCases), summaries: true))
    }

    /// Summaries that were worked out go nowhere under a policy without them, whatever else it allows.
    func testTheGateLetsNoSummaryThroughWithoutIt() throws {
        let athlete = try CoachAthlete()
        let ids = try workoutIDs(athlete)
        try addFigures(athlete, ids[1], seconds: 2_400, heartRate: 141.6)
        let read = try read(athlete)
        let turns = [
            CoachTools.run(.getRuns(weeks: 2), number: 1, read: read, given: [:]),
            CoachTools.run(.getWorkoutFigures(weeks: 2), number: 2, read: read, given: [:]),
        ]
        XCTAssertGreaterThan(turns.flatMap { turn -> [CoachFact] in turn.facts }.count, 10)
        let policies = CoachPolicy.all + [CoachPolicy(allowing: [.plan, .words], summaries: true)]
        for policy in policies {
            let message = try CoachGate.message(question: Self.question, turns: turns, policy: policy)
            let sent = try JSONDecoder().decode(SentMessage.self, from: message.data)
            let shown = sent.facts.map { fact -> String in fact.kind }
            if policy.summaries {
                // A workout's name says that it was done, which is logged.
                XCTAssertFalse(shown.contains(CoachFactKind.workoutName.rawValue))
                XCTAssertFalse(shown.contains(CoachFactKind.finishedWorkout.rawValue))
                XCTAssertTrue(shown.contains(CoachFactKind.run.rawValue))
                continue
            }
            XCTAssertEqual(sent.facts, [], "\(policy.allowed)")
            XCTAssertFalse(message.hasSummaries, "\(policy.allowed)")
            for turn in sent.turns { XCTAssertTrue(turn.withheld.contains("summaries")) }
            let text = String(decoding: message.data, as: UTF8.self)
            for secret in ["5437", "171", "142", "Thu 3 Dec", "Mon 7 Dec", "\"running\""] {
                XCTAssertFalse(text.contains(secret), secret)
            }
        }
        let names = turns[1].facts.filter { fact -> Bool in fact.kind == .workoutName }
        XCTAssertEqual(names.count, 2)
        for name in names { XCTAssertEqual(name.classes, [.plan, .logged, .words, .summaries]) }
    }

    func testWithoutItNothingIsRead() throws {
        let athlete = try CoachAthlete()
        try addRun(athlete, day: 6, metres: 4_000, heartRate: 150)
        XCTAssertNil(try athlete.read().summaries)
        XCTAssertNil(try athlete.phone.coachRead(timeZone: CoachAthlete.utc, nowMs: athlete.nowMs).summaries)
        XCTAssertNotNil(try read(athlete).summaries)
        // A call on what was read without it is refused, and gives nothing.
        for call in [CoachCall.getRuns(weeks: 2), .getWorkoutFigures(weeks: 2)] {
            let result = CoachTools.run(call, number: 1, read: try athlete.read(), given: [:])
            XCTAssertFalse(result.isValid, "\(call)")
            XCTAssertEqual(result.facts, [], "\(call)")
        }
        // The rest is read as before.
        var withSummaries = try read(athlete)
        withSummaries.summaries = nil
        XCTAssertEqual(withSummaries, try athlete.read())
    }

    /// The engine refuses a call of a tool it did not offer: an invalid turn, no fact, and the class is withheld. It
    /// does not read them either.
    func testTheEngineRefusesTheToolsWithoutIt() async throws {
        let athlete = try CoachAthlete()
        try addRun(athlete, day: 6, metres: 4_000, heartRate: 150)
        let statements = try observe(athlete)
        let seen = ToolsSeen(ScriptedProvider([
            .say { _ -> String in Say.calls(Self.runs, Self.workouts) },
            .say { sent -> String in
                guard sent.turns.count == 2, sent.turns.allSatisfy({ turn -> Bool in
                    !turn.isValid && turn.facts.isEmpty && turn.withheld.contains("summaries")
                        && turn.withheld.contains("health")
                }) else { throw CoachProviderError.unavailable }
                return Say.answer(Say.words("Done."))
            },
        ]))
        let outcome = await athlete.engine(seen).ask(Self.question)
        guard case .answer = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertFalse(statements.all.isEmpty, "the store was read")
        XCTAssertEqual(summaryReads(statements), [])
        let tools = await seen.tools
        XCTAssertEqual(tools, [Self.plainTools, Self.plainTools])
        let messages = await seen.messages
        for message in messages {
            for secret in CoachSecrets.health + ["4000", "150", "Sun 6 Dec", "bpm", "s/km", "\"run\""] {
                XCTAssertFalse(message.contains(secret), secret)
            }
        }
        // The observer sees a read of them.
        _ = try read(athlete)
        XCTAssertEqual(summaryReads(statements).count, 3, "the runs, and the figures of each of two workouts")
    }

    /// A policy with the summaries that did not come through the owner's consent reads and sends nothing.
    func testTheEngineAloneCannotHaveThem() async throws {
        let athlete = try CoachAthlete()
        let statements = try observe(athlete)
        let provider = ScriptedProvider([.say { _ -> String in Say.calls(Self.runs) }])
        let outcome = await athlete.engine(provider, policy: CoachDesk.withSummaries).ask(Self.question)
        XCTAssertEqual(outcome.result, .failed(.cancelled))
        let count = await provider.messages.count
        XCTAssertEqual(count, 0)
        XCTAssertEqual(summaryReads(statements), [])
    }

    /// With it, on the way through the owner's consent, the same calls give the summaries.
    func testTheDeskGivesThemWithIt() async throws {
        let phone = try CoachPhone()
        let access = try summariesOn(phone)
        let seen = ToolsSeen(ScriptedProvider([
            .say { _ -> String in Say.calls(Self.runs, Self.workouts) },
            .say { sent -> String in
                guard sent.turns.count == 2, sent.turns.allSatisfy({ turn -> Bool in
                    turn.isValid && !turn.facts.isEmpty && turn.withheld == ["health"]
                }) else { throw CoachProviderError.unavailable }
                return Say.answer(Say.words("You did"), Say.fact(try sent.id(.distance, "5437 m")), Say.words("."))
            },
        ]))
        let desk = phone.desk(PaidProvider(inner: seen), access)
        let result = await desk.open(Self.question, on: phone.athlete.phone).run().result
        guard case .answer(let answer) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(answer.text.contains("5437 m (Thu 3 Dec, Running, distance)"), answer.text)
        let tools = await seen.tools
        XCTAssertEqual(tools.first, CoachTool.allCases)
    }

    /// The coach on, with a key and money left, in a build that offers the switch: still nothing until it is on.
    func testTheDeskOffersNothingUntilTheSwitchIsOn() async throws {
        let phone = try CoachPhone()
        let access = offering(phone)
        try CoachPhone.turnOn(access, Self.info)
        XCTAssertEqual(access.state(for: Self.info).summaries, .off)
        let off = try await ask(phone, access)
        guard case .answer = off.result else { return XCTFail("\(off.result)") }
        XCTAssertEqual(off.tools, [Self.plainTools, Self.plainTools])
        for message in off.messages {
            for secret in CoachSecrets.health + ["bpm", "s/km", "finished workout"] {
                XCTAssertFalse(message.contains(secret), secret)
            }
        }
        // On, it is all there.
        try access.allowSummaries(Self.info)
        let on = try await ask(phone, access)
        guard case .answer = on.result else { return XCTFail("\(on.result)") }
        XCTAssertEqual(on.tools.first, CoachTool.allCases)
        XCTAssertTrue(on.messages.last?.contains("\"value\":\"5437 m\"") ?? false)
        XCTAssertTrue(on.messages.last?.contains("\"kind\":\"finished workout\"") ?? false)
    }

    // MARK: CS-T2 only the approved fields, exactly

    /// Thu 3 Dec, 33 min, 5,437 m and 171 bpm from `CoachAthlete`, and Sun 6 Dec without distance or heart rate.
    func testTheRunsAreExactlyThese() throws {
        let athlete = try CoachAthlete()
        let added = try addRun(athlete, day: 6, minutes: 30)
        let text = try sent(.getRuns(weeks: 2), try read(athlete))
        let expected = """
            {"question":"How was my week?","turns":[{"call":{"tool":"get_runs","weeks":2},"facts":[\
            {"id":"1-s-1","kind":"run","sport":"running","value":"Sun 6 Dec"},\
            {"about":"1-s-1","id":"1-s-2","kind":"distance","sport":"running","value":"not known"},\
            {"about":"1-s-1","id":"1-s-3","kind":"duration","sport":"running","value":"1800 s"},\
            {"about":"1-s-1","id":"1-s-4","kind":"pace","sport":"running","value":"not known"},\
            {"about":"1-s-1","id":"1-s-5","kind":"average heart rate","sport":"running","value":"not known"},\
            {"id":"1-s-6","kind":"run","sport":"running","value":"Thu 3 Dec"},\
            {"about":"1-s-6","id":"1-s-7","kind":"distance","sport":"running","value":"5437 m"},\
            {"about":"1-s-6","id":"1-s-8","kind":"duration","sport":"running","value":"1980 s"},\
            {"about":"1-s-6","id":"1-s-9","kind":"pace","sport":"running","value":"364 s/km"},\
            {"about":"1-s-6","id":"1-s-10","kind":"average heart rate","sport":"running","value":"171 bpm"}\
            ],"isValid":true,"withheld":["health"]}]}
            """
        XCTAssertEqual(text, expected)
        let runs = try XCTUnwrap(try read(athlete).summaries?.runs?.runs)
        XCTAssertEqual(runs.count, 2)
        for run in runs { XCTAssertFalse(text.contains(run.healthUUID.uuidString)) }
        XCTAssertFalse(text.contains(added.uuidString))
        // Never a source, a device, a time of day, energy, a place, a route, a count or a ledger's answer.
        for never in [
            "Source", "source", "com.example", "Made-up watch", "09:", "12:", "377", "433", "kcal", "energy", "indoor",
            "outdoor", "route", "same", "duplicate", "decision", "sample", "maximum", "2 runs", "\"runs\"",
        ] {
            XCTAssertFalse(text.contains(never), never)
        }
    }

    /// Mon 30 Nov and Mon 7 Dec, both Short. The watch sent figures of 7 Dec, and of 30 Nov only energy.
    func testTheWorkoutFiguresAreExactlyThese() throws {
        let athlete = try CoachAthlete()
        let ids = try workoutIDs(athlete)
        XCTAssertEqual(ids.count, 2)
        try addFigures(athlete, ids[0], seconds: nil, heartRate: nil)
        try addFigures(athlete, ids[1], seconds: 2_400, heartRate: 141.6)
        let text = try sent(.getWorkoutFigures(weeks: 2), try read(athlete))
        let expected = """
            {"question":"How was my week?","turns":[{"call":{"tool":"get_workout_figures","weeks":2},"facts":[\
            {"id":"1-ls-1","kind":"finished workout","sport":"gym","value":"Mon 7 Dec"},\
            {"about":"1-ls-1","id":"1-plws-1","kind":"workout name","sport":"gym","value":"Short"},\
            {"about":"1-ls-1","id":"1-ls-2","kind":"duration","sport":"gym","value":"2400 s"},\
            {"about":"1-ls-1","id":"1-ls-3","kind":"average heart rate","sport":"gym","value":"142 bpm"},\
            {"id":"1-ls-4","kind":"finished workout","sport":"gym","value":"Mon 30 Nov"},\
            {"about":"1-ls-4","id":"1-plws-2","kind":"workout name","sport":"gym","value":"Short"},\
            {"about":"1-ls-4","id":"1-ls-5","kind":"duration","sport":"gym","value":"not known"},\
            {"about":"1-ls-4","id":"1-ls-6","kind":"average heart rate","sport":"gym","value":"not known"}\
            ],"isValid":true,"withheld":["health"]}]}
            """
        XCTAssertEqual(text, expected)
        for never in ids + ["288", "kcal", "energy", "12:", "Press", "kg", "2 workouts", "\"workouts\""] {
            XCTAssertFalse(text.contains(never), never)
        }
    }

    /// A day is the owner's: 23:30 in UTC on Sunday is Monday two hours east.
    func testADayIsInTheOwnersTimeZone() throws {
        let athlete = try CoachAthlete()
        try addRun(athlete, day: 6, hour: 23, minute: 30, minutes: 20, metres: 3_000)
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 7_200))
        XCTAssertEqual(values(.getRuns(weeks: 2), try read(athlete), .run), ["Sun 6 Dec", "Thu 3 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 2), try read(athlete, timeZone: east), .run), ["Mon 7 Dec", "Thu 3 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 1), try read(athlete, timeZone: east), .run), ["Mon 7 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 1), try read(athlete), .run), [])
    }

    /// The rows are of the days the period names: from its first Monday to the Monday after it, which is not in it.
    func testBothToolsKeepToTheirWeeks() throws {
        let athlete = try CoachAthlete()
        // Two weeks from Wed 9 Dec are Mon 30 Nov to Sun 13 Dec.
        try addRun(athlete, day: -1, hour: 23, minute: 50, minutes: 5, metres: 1_000)
        try addRun(athlete, day: 0, hour: 0, minute: 10, minutes: 5, metres: 1_001)
        try addRun(athlete, day: 13, hour: 23, minute: 30, minutes: 5, metres: 1_002)
        try addRun(athlete, day: 14, hour: 0, minute: 10, minutes: 5, metres: 1_003)
        let utc = try read(athlete)
        XCTAssertEqual(values(.getRuns(weeks: 2), utc, .run), ["Sun 13 Dec", "Thu 3 Dec", "Mon 30 Nov"])
        XCTAssertEqual(values(.getRuns(weeks: 2), utc, .distance), ["1002 m", "5437 m", "1001 m"])

        // Sun 13 Dec at 23:30 in UTC is the Monday after two hours east, and Sun 29 Nov at 22:30 is the first Monday.
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 7_200))
        let late = CoachWorkoutFigures(
            workoutID: UUID(), startedAtMs: CoachAthlete.monday.adding(13).utcMs + 1_410 * CoachAthlete.minuteMs,
            libraryWorkoutID: nil, figures: nil)
        let early = CoachWorkoutFigures(
            workoutID: UUID(), startedAtMs: CoachAthlete.monday.adding(-1).utcMs + 1_350 * CoachAthlete.minuteMs,
            libraryWorkoutID: nil, figures: nil)
        let real = utc.summaries?.workouts ?? []
        XCTAssertEqual(real.count, 2)
        let inUTC = read(utc, workouts: [late] + real + [early])
        XCTAssertEqual(
            values(.getWorkoutFigures(weeks: 2), inUTC, .finishedWorkout), ["Sun 13 Dec", "Mon 7 Dec", "Mon 30 Nov"])
        let inEast = read(try read(athlete, timeZone: east), workouts: [late] + real + [early])
        XCTAssertEqual(
            values(.getWorkoutFigures(weeks: 2), inEast, .finishedWorkout), ["Mon 7 Dec", "Mon 30 Nov", "Mon 30 Nov"])
        // Two hours east, Sun 29 Nov at 23:50 in UTC is in, and Sun 13 Dec at 23:30 is not.
        XCTAssertEqual(
            values(.getRuns(weeks: 2), try read(athlete, timeZone: east), .distance), ["5437 m", "1001 m", "1000 m"])
    }

    /// 1 to 12 weeks, this week included; at most 60 rows of each, the newest.
    func testWeeksAndCaps() throws {
        let athlete = try CoachAthlete()
        let read = try self.read(athlete)
        for weeks in [0, 13, -1] {
            for call in [CoachCall.getRuns(weeks: weeks), .getWorkoutFigures(weeks: weeks)] {
                let result = CoachTools.run(call, number: 1, read: read, given: [:])
                XCTAssertFalse(result.isValid, "\(call)")
                XCTAssertEqual(result.facts, [], "\(call)")
            }
        }
        // None in the weeks: no rows, and nothing else either.
        let none = CoachTools.run(.getRuns(weeks: 1), number: 1, read: read, given: [:])
        XCTAssertTrue(none.isValid)
        XCTAssertEqual(none.facts, [])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 1), read, .finishedWorkout), ["Mon 7 Dec"])
        XCTAssertEqual(CoachTools.mostRuns, 60)
        XCTAssertEqual(CoachTools.mostWorkoutFigures, 60)

        try addManyRuns(athlete)
        let many = try self.read(athlete)
        let days = values(.getRuns(weeks: 12), many, .run)
        XCTAssertEqual(days.count, 60)
        XCTAssertEqual(days.first, "Thu 3 Dec")
        XCTAssertEqual(days.last, BlockText.day(CoachAthlete.monday.adding(-68)))
        XCTAssertEqual(values(.getRuns(weeks: 12), many, .distance).count, 60)
        XCTAssertEqual(CoachTools.run(.getRuns(weeks: 12), number: 1, read: many, given: [:]).facts.count, 300)

        // 61 finished workouts, as the store would give them.
        let workouts = (0..<61).map { index -> CoachWorkoutFigures in
            CoachWorkoutFigures(
                workoutID: UUID(), startedAtMs: CoachAthlete.noon(7) - Int64(index) * 60 * CoachAthlete.minuteMs,
                libraryWorkoutID: nil,
                figures: SessionFigures(durationSeconds: 600, averageHeartRate: 120, activeKilocalories: nil))
        }
        let figures = self.read(many, workouts: workouts)
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), figures, .finishedWorkout).count, 60)
        XCTAssertEqual(CoachTools.run(.getWorkoutFigures(weeks: 2), number: 1, read: figures, given: [:]).facts.count, 240)
        let names = values(.getWorkoutFigures(weeks: 2), figures, .workoutName)
        XCTAssertEqual(names, Array(repeating: "not known", count: 60))
    }

    // MARK: Room for the answer

    /// Both tools at their most in one round, names that take six bytes a character, the longest question and a turn
    /// before: the message stays inside the engine's limit with room to spare, and keeps the newest rows of each.
    func testTheSummariesLeaveRoomForTheAnswer() throws {
        let name = String(repeating: "\u{01}", count: 60)
        let athlete = try CoachAthlete(CoachSetup(short: name))
        try addManyRuns(athlete)
        let workouts = (0..<60).map { index -> CoachWorkoutFigures in
            CoachWorkoutFigures(
                workoutID: UUID(), startedAtMs: CoachAthlete.noon(7) - Int64(index) * 60 * CoachAthlete.minuteMs,
                libraryWorkoutID: athlete.shortID,
                figures: SessionFigures(durationSeconds: 3_600, averageHeartRate: 155.2, activeKilocalories: nil))
        }
        let read = self.read(try self.read(athlete), workouts: workouts)
        let limits = CoachLimits()
        XCTAssertEqual(CoachEngine.summaryMargin, 2_000, "room for a refusal and the calls of a later round")
        let question = String(repeating: "\"", count: limits.questionBytes)
        let turns = [
            CoachTools.run(.getTrainingSummary(weeks: 12), number: 1, read: read, given: [:]),
            CoachTools.run(.getRuns(weeks: 12), number: 2, read: read, given: [:]),
            CoachTools.run(.getWorkoutFigures(weeks: 12), number: 3, read: read, given: [:]),
        ]
        let policy = CoachDesk.withSummaries
        let whole = try CoachGate.message(question: question, turns: turns, policy: policy)
        XCTAssertGreaterThan(whole.data.count, limits.messageBytes, "it would not fit whole")

        let fitted = try CoachEngine.fitted(
            turns, from: 1, question: question, refusal: nil, policy: policy, limit: limits.messageBytes)
        let message = try CoachGate.message(question: question, turns: fitted, policy: policy)
        XCTAssertLessThanOrEqual(message.data.count, limits.messageBytes - CoachEngine.summaryMargin)
        XCTAssertEqual(fitted[0], turns[0], "another tool keeps all it has")
        for index in [1, 2] {
            let kept = fitted[index].facts
            XCTAssertGreaterThan(CoachTools.rows(fitted[index]), 0)
            XCTAssertLessThan(CoachTools.rows(fitted[index]), 60)
            // The newest, whole rows: the first facts as they were.
            XCTAssertEqual(kept, Array(turns[index].facts.prefix(kept.count)))
            XCTAssertNotEqual(kept.last?.kind, .run)
            XCTAssertNotEqual(kept.last?.kind, .finishedWorkout)
        }
        XCTAssertEqual(fitted[1].facts.first?.value, .day(CoachAthlete.monday.adding(3)))
        XCTAssertEqual(fitted[2].facts.first?.value, .day(CoachAthlete.monday.adding(7)))
        XCTAssertEqual(CoachTools.rows(fitted[1]), CoachTools.rows(fitted[2]), "the same room for each")
        // What fits whole stays whole.
        let small = [turns[0], CoachTools.newest(turns[1], rows: 2), CoachTools.newest(turns[2], rows: 2)]
        XCTAssertEqual(
            try CoachEngine.fitted(
                small, from: 1, question: Self.question, refusal: nil, policy: policy, limit: limits.messageBytes),
            small)
    }

    /// In a conversation: with less room, the answer still comes, after the newest rows.
    func testAConversationKeepsRoomForTheAnswer() async throws {
        let phone = try CoachPhone()
        try addManyRuns(phone.athlete)
        let access = try summariesOn(phone)
        let seen = ToolsSeen(ScriptedProvider([
            .say { _ -> String in Say.calls(Self.allRuns, Self.allWorkouts) },
            .say { _ -> String in Say.answer(Say.words("Done.")) },
        ]))
        let limits = CoachLimits(messageBytes: 9_000)
        let desk = phone.desk(LimitedProvider(inner: PaidProvider(inner: seen), limits: limits), access)
        let result = await desk.open(Self.question, on: phone.athlete.phone).run().result
        guard case .answer = result else { return XCTFail("\(result)") }
        let messages = await seen.messages
        XCTAssertEqual(messages.count, 2)
        let last = try XCTUnwrap(messages.last)
        XCTAssertLessThanOrEqual(last.utf8.count, limits.messageBytes - CoachEngine.summaryMargin)
        XCTAssertTrue(last.contains("\"value\":\"Thu 3 Dec\""))
        XCTAssertTrue(last.contains("\"value\":\"Mon 7 Dec\""))
        XCTAssertFalse(last.contains("\"value\":\"\(BlockText.day(CoachAthlete.monday.adding(-70)))\""), "the oldest")
    }

    // MARK: CS-T3 the order of the consents

    func testTheSecondConsentSitsUnderTheFirst() throws {
        let phone = try CoachPhone()
        let info = Self.info
        let access = offering(phone)
        let key = try XCTUnwrap(CoachKey(CoachPhone.keyText))
        // Not before the first one, with a key.
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertThrowsError(try access.allowSummaries(info))
        try access.allow(info)
        XCTAssertThrowsError(try access.allowSummaries(info))
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        try access.save(key, for: info)
        try access.setLimit(CoachPhone.limit)
        // Off by default.
        XCTAssertEqual(access.state(for: info).summaries, .off)
        XCTAssertNil(access.summaryGrant(for: info))
        try access.allowSummaries(info)
        XCTAssertEqual(access.state(for: info).summaries, .on)
        XCTAssertNotNil(access.summaryGrant(for: info))
        XCTAssertEqual(try stored(phone).summaries, CoachSummariesConsent(info))
        XCTAssertEqual(try stored(phone).summaries?.text, CoachText.summariesVersion)

        // Turned off, it is gone with the first one, and the first one given again leaves it off.
        try access.turnOff()
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertNil(access.summaryGrant(for: info))
        try CoachPhone.turnOn(access, info)
        XCTAssertEqual(access.state(for: info).summaries, .off)

        // The first one given again for the same provider leaves it off too.
        try access.allowSummaries(info)
        try access.allow(info)
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(access.state(for: info).summaries, .off)

        // The switch turned off, also for the next launch.
        try access.allowSummaries(info)
        try access.stopSummaries()
        XCTAssertEqual(access.state(for: info).summaries, .off)
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(offering(phone).state(for: info).summaries, .off)
        try access.allowSummaries(info)
        XCTAssertEqual(offering(phone).state(for: info).summaries, .on)
    }

    func testAnotherProviderEndsIt() throws {
        let phone = try CoachPhone()
        let info = Self.info
        let other = CoachProviderInfo(id: "other", name: "Other AI")
        let access = try summariesOn(phone)
        try CoachPhone.turnOn(access, other)
        XCTAssertEqual(access.state(for: other).summaries, .off)
        XCTAssertNil(access.summaryGrant(for: other))
        XCTAssertNil(access.summaryGrant(for: info))
        // Not for the one before either, once it is back.
        try CoachPhone.turnOn(access, info)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        // A stored consent for another provider counts for none.
        var record = try stored(phone)
        record.summaries = CoachSummariesConsent(other)
        try store(record, phone)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        XCTAssertNil(access.summaryGrant(for: info))
    }

    func testARemovedKeyEndsIt() throws {
        let phone = try CoachPhone()
        let info = Self.info
        let access = try summariesOn(phone)
        // The Keychain lost it, as on another phone. Once that is seen, the second consent is gone on storage too.
        try phone.vault.remove()
        XCTAssertEqual(access.state(for: info).step, .key)
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertNil(access.summaryGrant(for: info))
        XCTAssertThrowsError(try access.allowSummaries(info))
        try access.save(try XCTUnwrap(CoachKey(CoachPhone.keyText)), for: info)
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        // Another key where there was one leaves it on.
        try access.allowSummaries(info)
        try access.save(try XCTUnwrap(CoachKey("made-up-key-two")), for: info)
        XCTAssertEqual(access.state(for: info).summaries, .on)
    }

    /// A Keychain that cannot be read is no missing key: nothing is taken away, and nothing is sent either.
    func testAKeychainThatCannotBeReadEndsNothing() throws {
        let phone = try CoachPhone()
        let access = try summariesOn(phone)
        phone.vault.fail(true)
        XCTAssertNil(access.summaryGrant(for: Self.info))
        XCTAssertEqual(access.state(for: Self.info).step, .notRead)
        XCTAssertNotNil(try stored(phone).summaries)
        phone.vault.fail(false)
        XCTAssertEqual(access.state(for: Self.info).summaries, .on)
        XCTAssertNotNil(access.summaryGrant(for: Self.info))
    }

    /// Turning it off is kept, or it shows that it was not, can be tried again, and is off all the same: here, and
    /// after a relaunch too.
    func testATurnOffThatCannotBeWrittenStaysOff() throws {
        let phone = try CoachPhone()
        _ = try summariesOn(phone)
        let drive = Drive()
        let access = offering(phone, drive.calls)
        XCTAssertEqual(access.state(for: Self.info).summaries, .on)
        drive.fail(true)
        XCTAssertThrowsError(try access.stopSummaries())
        XCTAssertNotNil(try stored(phone).summaries, "still on permanent storage")
        XCTAssertEqual(access.state(for: Self.info).summaries, .notStopped)
        XCTAssertNil(access.summaryGrant(for: Self.info))
        // A relaunch: the write that did not end leaves it in doubt, so it is off.
        let relaunched = offering(phone)
        XCTAssertNil(relaunched.summaryGrant(for: Self.info))
        XCTAssertEqual(relaunched.state(for: Self.info).summaries, .notStopped)
        XCTAssertEqual(relaunched.state(for: Self.info).step, .ready, "the first consent stays")
        // Tried again, it is kept.
        drive.fail(false)
        try access.stopSummaries()
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(offering(phone).state(for: Self.info).summaries, .off)
        XCTAssertNil(offering(phone).summaryGrant(for: Self.info))
        // Only the owner turns it on again.
        try access.allowSummaries(Self.info)
        XCTAssertNotNil(offering(phone).summaryGrant(for: Self.info))
    }

    /// A second consent that cannot be read is off; the first one and the money stay.
    func testASecondConsentThatCannotBeReadIsOff() throws {
        let phone = try CoachPhone()
        _ = try summariesOn(phone)
        let text = try String(contentsOf: phone.fileURL, encoding: .utf8)
        let place = try XCTUnwrap(text.range(of: "\"summaries\":"))
        try Data((String(text[..<place.lowerBound]) + "\"summaries\":\"broken\"}").utf8).write(to: phone.fileURL)
        let access = offering(phone)
        XCTAssertEqual(access.state(for: Self.info).step, .ready)
        XCTAssertEqual(access.state(for: Self.info).limit, CoachPhone.limit)
        XCTAssertEqual(access.state(for: Self.info).summaries, .off)
        XCTAssertNil(access.summaryGrant(for: Self.info))
    }

    /// Each consent has its own text and version. Another text of either asks again.
    func testEachTextHasItsOwnVersion() throws {
        XCTAssertEqual(CoachText.summariesVersion, 1)
        XCTAssertEqual(CoachText.consentVersion, 2)
        XCTAssertEqual(CoachText.summariesTitle, "Runs and workout summaries")
        XCTAssertEqual(CoachText.summariesSentTitle, "Sent")
        XCTAssertEqual(CoachText.summariesNeverTitle, "Never sent")
        XCTAssertEqual(CoachText.summariesSent, [
            "Runs: day, distance, duration, pace, average heart rate", "Workouts: day, name, duration, average heart rate",
        ])
        XCTAssertEqual(CoachText.summariesNever, ["Routes", "Raw heart rate", "Sleep or HRV"])
        XCTAssertEqual(CoachText.summariesNote, "What is sent can't be taken back. Turn this off at any time.")
        // The first consent's text sends no run, and names the second one where it says what is never sent.
        for line in CoachText.sent { XCTAssertFalse(line.lowercased().contains("run"), line) }
        XCTAssertEqual(
            CoachText.never.first, "Apple Health, runs and heart rate, unless you turn on Runs and workout summaries")

        let phone = try CoachPhone()
        let info = Self.info
        let access = try summariesOn(phone)
        // An earlier text of the second one: asked again, and the first one stays.
        var record = try stored(phone)
        record.summaries = CoachSummariesConsent(info, text: CoachText.summariesVersion - 1)
        try store(record, phone)
        XCTAssertEqual(access.state(for: info).step, .ready)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        XCTAssertNil(access.summaryGrant(for: info))
        // The first one of version 1, before F5-04c: both are asked again.
        try access.allowSummaries(info)
        let now = "\"text\":\(CoachText.consentVersion)"
        let text = try String(contentsOf: phone.fileURL, encoding: .utf8)
        let first = try XCTUnwrap(text.range(of: now))
        try Data(text.replacingCharacters(in: first, with: "\"text\":1").utf8).write(to: phone.fileURL)
        XCTAssertNotNil(try stored(phone).summaries, "the second one is still stored")
        XCTAssertEqual(try stored(phone).consent?.text, 1)
        XCTAssertEqual(access.state(for: info).step, .consent)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertNil(access.summaryGrant(for: info))
        // Given again, the first one leaves the second one off.
        try access.allow(info)
        XCTAssertEqual(access.state(for: info).step, .ready)
        XCTAssertEqual(access.state(for: info).summaries, .off)
    }

    /// Turned off between the tap and the conversation, also if turned on again: nothing of them is read or sent.
    func testTurningItOffBeforeTheConversationEndsIt() async throws {
        for isOnAgain in [false, true] {
            let phone = try CoachPhone()
            let access = try summariesOn(phone)
            let statements = try observe(phone.athlete)
            let inner = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Done.")) }])
            let conversation = phone.desk(PaidProvider(inner: inner), access).open(Self.question, on: phone.athlete.phone)
            try access.stopSummaries()
            if isOnAgain { try access.allowSummaries(Self.info) }
            let result = await conversation.run().result
            XCTAssertEqual(result, .failed(.cancelled), "\(isOnAgain)")
            let count = await inner.messages.count
            XCTAssertEqual(count, 0, "\(isOnAgain)")
            XCTAssertEqual(summaryReads(statements), [], "\(isOnAgain)")
        }
    }

    /// Turned off between two messages, also if turned on again: the conversation sends nothing more.
    func testTurningItOffDuringTheConversationEndsIt() async throws {
        for isOnAgain in [false, true] {
            let phone = try CoachPhone()
            let access = try summariesOn(phone)
            let inner = ScriptedProvider([
                .say { _ -> String in
                    try access.stopSummaries()
                    if isOnAgain { try access.allowSummaries(Self.info) }
                    return Say.calls(Self.runs)
                },
                .say { _ -> String in Say.answer(Say.words("Done.")) },
            ])
            let desk = phone.desk(PaidProvider(inner: inner), access)
            let result = await desk.open(Self.question, on: phone.athlete.phone).run().result
            XCTAssertEqual(result, .failed(.cancelled), "\(isOnAgain)")
            let count = await inner.messages.count
            XCTAssertEqual(count, 1, "\(isOnAgain)")
            // A conversation that begins now has them only if they are on.
            let plain = await phone.desk(PaidProvider(inner: ScriptedProvider([
                .say { _ -> String in Say.answer(Say.words("Done.")) },
            ])), access).open(Self.question, on: phone.athlete.phone).run().result
            guard case .answer = plain else { return XCTFail("\(plain)") }
        }
    }

    /// The meter looks at the message itself: one with anything of the summaries needs a grant that still holds.
    func testAMessageWithSummariesNeedsAGrantThatHolds() throws {
        let phone = try CoachPhone()
        let access = try summariesOn(phone)
        let with = try CoachGate.message(question: Self.question, turns: [], policy: CoachDesk.withSummaries)
        let without = try CoachGate.message(question: Self.question, turns: [], policy: CoachDesk.policy)
        XCTAssertTrue(with.hasSummaries)
        XCTAssertFalse(without.hasSummaries)
        func pass(_ message: CoachOutgoing, _ grant: CoachSummaryGrant?) -> Bool {
            (try? access.pass(
                access.turn, for: Self.info, sending: message, grant: grant,
                most: { () -> CoachMoney in CoachMoney(millionths: 1) },
                start: { _ -> any CoachPaidCall in NoCall() })) != nil
        }
        let grant = try XCTUnwrap(access.summaryGrant(for: Self.info))
        XCTAssertTrue(pass(with, grant))
        XCTAssertFalse(pass(with, nil))
        XCTAssertTrue(pass(without, nil))
        try access.stopSummaries()
        try access.allowSummaries(Self.info)
        XCTAssertFalse(pass(with, grant), "an earlier grant")
        XCTAssertTrue(pass(with, try XCTUnwrap(access.summaryGrant(for: Self.info))))
    }

    // MARK: CS-T4 hidden while the build does not offer it

    func testNotOfferedItIsHiddenAndOffWhateverIsStored() async throws {
        let phone = try CoachPhone()
        let info = Self.info
        _ = try summariesOn(phone)
        XCTAssertNotNil(try stored(phone).summaries)
        // As the app makes it while `CoachSummaries.isOffered` is false.
        let access = CoachAccess(support: phone.support, vault: phone.vault)
        XCTAssertFalse(access.offersSummaries)
        XCTAssertFalse(phone.access().offersSummaries)
        XCTAssertEqual(access.state(for: info).step, .ready)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertNil(access.summaryGrant(for: info))
        XCTAssertThrowsError(try access.allowSummaries(info))
        let asked = try await ask(phone, access)
        guard case .answer = asked.result else { return XCTFail("\(asked.result)") }
        XCTAssertEqual(asked.tools, [Self.plainTools, Self.plainTools])
        for message in asked.messages {
            for secret in CoachSecrets.health + ["bpm", "finished workout"] {
                XCTAssertFalse(message.contains(secret), secret)
            }
        }
        // Offered, the switch is there and works.
        XCTAssertEqual(offering(phone).state(for: info).summaries, .on)
        let on = try await ask(phone, offering(phone))
        XCTAssertEqual(on.tools.first, CoachTool.allCases)
    }

    /// The app's switch: off in this build, and wired to the access and the screen.
    func testTheAppDoesNotOfferItYet() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..")
            .standardizedFileURL
        let apps = package.appendingPathComponent("../../Apps/iOS").standardizedFileURL
        let constant = try String(contentsOf: apps.appendingPathComponent("CoachSummaries.swift"), encoding: .utf8)
        let code = constant.split(separator: "\n").map { line -> String in line.trimmingCharacters(in: .whitespaces) }
            .filter { line -> Bool in !line.isEmpty && !line.hasPrefix("//") }
        XCTAssertEqual(code, ["enum CoachSummaries {", "static let isOffered = false", "}"])
        let model = try String(contentsOf: apps.appendingPathComponent("CoachModel.swift"), encoding: .utf8)
        let wired = "support: support, vault: KeychainCoachVault(), offersSummaries: CoachSummaries.isOffered)"
        XCTAssertTrue(model.contains(wired))
        XCTAssertEqual(model.components(separatedBy: "CoachAccess(").count, 2, "one access")
        XCTAssertTrue(model.contains("try desk.access.allowSummaries(desk.info)"))
        XCTAssertTrue(model.contains("try desk.access.stopSummaries()"))
        let views = try String(contentsOf: apps.appendingPathComponent("CoachViews.swift"), encoding: .utf8)
        XCTAssertTrue(views.contains("if coach.screen.access.summaries != .hidden { CoachSummariesSection(coach: coach) }"))
        XCTAssertTrue(views.contains("get: { coach.screen.access.summaries == .on },"))
        XCTAssertTrue(views.contains("set: { isOn in coach.setSummaries(isOn) })"))
        XCTAssertTrue(views.contains("Button(CoachText.notTurnedOff) { coach.setSummaries(false) }"))
        for name in [
            "summariesSent", "summariesNever", "summariesNote", "summariesTitle", "summariesSentTitle",
            "summariesNeverTitle",
        ] {
            XCTAssertTrue(views.contains("CoachText.\(name),") || views.contains("CoachText.\(name))"), name)
        }
    }

    // MARK: CS-T5 only the runs that count

    func testOnlyRunsThatCountAreSent() throws {
        let athlete = try CoachAthlete()
        // Sat 5 Dec: two recordings of one run, not answered. Health's own one counts.
        try addRun(athlete, day: 5, minutes: 35, metres: 6_000, heartRate: 160, bundle: "com.apple.example")
        try addRun(athlete, day: 5, minutes: 35, metres: 6_100, heartRate: 161)
        // Tue 8 Dec: two runs that the owner said are the same one. The first counts.
        let morning = try addRun(athlete, day: 8, hour: 7, minutes: 25, metres: 4_000)
        let evening = try addRun(athlete, day: 8, hour: 18, minutes: 25, metres: 4_100)
        try athlete.phone.settleRunPair(RunPair(morning, evening), as: .same, nowMs: athlete.nowMs)

        let read = try self.read(athlete)
        let stored = try XCTUnwrap(read.summaries?.runs)
        let ledger = RunLedger(runs: stored.runs, decisions: stored.decisions)
        XCTAssertEqual(stored.runs.count, 5)
        XCTAssertEqual(ledger.countedRuns.count, 3)
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .run), ["Tue 8 Dec", "Sat 5 Dec", "Thu 3 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .distance), ["4000 m", "6000 m", "5437 m"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .averageHeartRate), ["not known", "160 bpm", "171 bpm"])
        let text = try sent(.getRuns(weeks: 2), read)
        for never in ["6100", "4100", "161 bpm"] { XCTAssertFalse(text.contains(never), never) }
        // As the run screens count them.
        let counted = Set(ledger.countedRuns.map { run -> Int64? in run.distanceMeters })
        XCTAssertEqual(counted, [4_000, 6_000, 5_437])
    }

    /// Runs that cannot be read: not known, and nothing of them.
    func testRunsThatCannotBeReadAreNotKnown() throws {
        let athlete = try CoachAthlete(CoachSetup(hasBrokenRun: true))
        let read = try self.read(athlete)
        XCTAssertNil(read.summaries?.runs)
        let facts = CoachTools.run(.getRuns(weeks: 2), number: 1, read: read, given: [:]).facts
        XCTAssertEqual(facts.map { fact -> CoachValue in fact.value }, [.notKnown])
        XCTAssertEqual(facts.first?.kind, .runCount)
        // The workouts are there all the same.
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .finishedWorkout), ["Mon 7 Dec", "Mon 30 Nov"])
    }

    /// Every finished workout, also one without a set, with what the watch sent about it.
    func testAWorkoutWithoutASetHasItsFigures() throws {
        let athlete = try CoachAthlete()
        let started = try athlete.start(day: 8)
        try athlete.finish(started, minutes: 25)
        let ids = try workoutIDs(athlete)
        XCTAssertEqual(ids.count, 3)
        let id = try XCTUnwrap(ids.last)
        XCTAssertEqual(UUID(uuidString: id), started.workoutID)
        try addFigures(athlete, id, seconds: 1_500, heartRate: 120)
        let read = try self.read(athlete)
        XCTAssertEqual(
            values(.getWorkoutFigures(weeks: 2), read, .finishedWorkout), ["Tue 8 Dec", "Mon 7 Dec", "Mon 30 Nov"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .duration), ["1500 s", "not known", "not known"])
        XCTAssertEqual(
            values(.getWorkoutFigures(weeks: 2), read, .averageHeartRate), ["120 bpm", "not known", "not known"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .workoutName), ["Short", "Short", "Short"])
    }

    // MARK: CS-T6 missing stays missing

    func testAMissingMeasureIsNeverZero() throws {
        let athlete = try CoachAthlete(CoachSetup(runDays: []))
        // Distance without time; 0.6 s over 2 km, a pace that rounds to 0; time alone; 0.4 s over 10 m, a time that
        // rounds to 0 with a pace that would not.
        try addRun(athlete, day: 2, minutes: 0.4 / 60, metres: 10)
        try addRun(athlete, day: 4, minutes: nil, metres: 3_000, heartRate: 140)
        try addRun(athlete, day: 5, minutes: 0.6 / 60, metres: 2_000)
        try addRun(athlete, day: 6, minutes: 30)
        let ids = try workoutIDs(athlete)
        try addFigures(athlete, ids[0], seconds: 0, heartRate: nil)
        try addFigures(athlete, ids[1], seconds: nil, heartRate: 130.4)
        let read = try self.read(athlete)

        XCTAssertEqual(values(.getRuns(weeks: 2), read, .distance), ["not known", "2000 m", "3000 m", "10 m"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .duration), ["1800 s", "1 s", "not known", "not known"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .pace), Array(repeating: "not known", count: 4))
        XCTAssertEqual(
            values(.getRuns(weeks: 2), read, .averageHeartRate), ["not known", "not known", "140 bpm", "not known"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .duration), ["not known", "not known"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .averageHeartRate), ["130 bpm", "not known"])
        for call in [CoachCall.getRuns(weeks: 2), .getWorkoutFigures(weeks: 2)] {
            for fact in CoachTools.run(call, number: 1, read: read, given: [:]).facts {
                XCTAssertFalse(fact.value.text.hasPrefix("0 "), "\(fact.kind)")
            }
        }
        // A workout of a version whose library workout is gone has no name.
        let renamed = self.read(read, workouts: (read.summaries?.workouts ?? []).map { item -> CoachWorkoutFigures in
            CoachWorkoutFigures(
                workoutID: item.workoutID, startedAtMs: item.startedAtMs, libraryWorkoutID: UUID(), figures: item.figures)
        })
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), renamed, .workoutName), ["not known", "not known"])
    }
}
