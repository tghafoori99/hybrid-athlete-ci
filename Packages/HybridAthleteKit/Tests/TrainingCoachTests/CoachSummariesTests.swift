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

/// F5-04c: the second consent, for summaries of runs and workouts. CS-T1 to CS-T6.
final class CoachSummariesTests: XCTestCase {
    private static let question = "How was my week?"
    private static let runs = "{\"tool\":\"get_runs\",\"weeks\":2}"
    private static let workouts = "{\"tool\":\"get_workout_figures\",\"weeks\":2}"
    private static let plainTools: [CoachTool] = [
        .getTrainingBlock, .getTrainingSummary, .getExerciseHistory, .getBlockReview, .getEquipmentOptions,
        .checkSessionFits,
    ]

    // MARK: Made-up runs and figures

    /// One run of Health, `minutes` long from `hour` on that day, in UTC.
    @discardableResult
    private func addRun(
        _ athlete: CoachAthlete, day: Int, hour: Int64 = 9, minutes: Double? = 30, metres: Double? = nil,
        heartRate: Double? = nil, bundle: String = "com.example.two"
    ) throws -> UUID {
        let id = UUID()
        let startMs = CoachAthlete.monday.adding(day).utcMs + hour * 60 * CoachAthlete.minuteMs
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
    private func offering(_ phone: CoachPhone) -> CoachAccess {
        let time = phone.time
        return CoachAccess(
            file: DurableFile(phone.fileURL), vault: phone.vault, nowMs: { () -> Int64 in time.now },
            offersSummaries: true)
    }

    private func stored(_ phone: CoachPhone) throws -> CoachAccess.Record {
        try JSONDecoder().decode(CoachAccess.Record.self, from: try Data(contentsOf: phone.fileURL))
    }

    private func store(_ record: CoachAccess.Record, _ phone: CoachPhone) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(record).write(to: phone.fileURL)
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

    /// The engine refuses a call of a tool it did not offer: an invalid turn, no fact, and the class is withheld.
    func testTheEngineRefusesTheToolsWithoutIt() async throws {
        let athlete = try CoachAthlete()
        try addRun(athlete, day: 6, metres: 4_000, heartRate: 150)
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
        let tools = await seen.tools
        XCTAssertEqual(tools, [Self.plainTools, Self.plainTools])
        let messages = await seen.messages
        for message in messages {
            for secret in CoachSecrets.health + ["4000", "150", "Sun 6 Dec", "bpm", "s/km", "\"run\""] {
                XCTAssertFalse(message.contains(secret), secret)
            }
        }
    }

    /// With it, the same calls give the summaries.
    func testTheEngineGivesThemWithIt() async throws {
        let athlete = try CoachAthlete()
        let seen = ToolsSeen(ScriptedProvider([
            .say { _ -> String in Say.calls(Self.runs, Self.workouts) },
            .say { sent -> String in
                guard sent.turns.count == 2, sent.turns.allSatisfy({ turn -> Bool in
                    turn.isValid && !turn.facts.isEmpty && turn.withheld == ["health"]
                }) else { throw CoachProviderError.unavailable }
                return Say.answer(Say.words("You did"), Say.fact(try sent.id(.distance, "5437 m")), Say.words("."))
            },
        ]))
        let outcome = await athlete.engine(seen, policy: CoachDesk.withSummaries).ask(Self.question)
        guard case .answer(let answer) = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertTrue(answer.text.contains("5437 m (Thu 3 Dec, Running, distance)"), answer.text)
        let tools = await seen.tools
        XCTAssertEqual(tools.first, CoachTool.allCases)
    }

    /// The coach on, with a key and money left, in a build that offers the switch: still nothing until it is on.
    func testTheDeskOffersNothingUntilTheSwitchIsOn() async throws {
        let phone = try CoachPhone()
        let access = offering(phone)
        try CoachPhone.turnOn(access, CoachProviderInfo(id: "made-up", name: "Made-up AI"))
        XCTAssertEqual(access.state(for: CoachProviderInfo(id: "made-up", name: "Made-up AI")).summaries, .off)
        let off = try await ask(phone, access)
        guard case .answer = off.result else { return XCTFail("\(off.result)") }
        XCTAssertEqual(off.tools, [Self.plainTools, Self.plainTools])
        for message in off.messages {
            for secret in CoachSecrets.health + ["bpm", "s/km", "finished workout"] {
                XCTAssertFalse(message.contains(secret), secret)
            }
        }
        // On, it is all there.
        try access.allowSummaries(CoachProviderInfo(id: "made-up", name: "Made-up AI"))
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
            {"id":"1-s-1","kind":"runs","period":"30 Nov – 13 Dec","sport":"running","value":"2 runs"},\
            {"id":"1-s-2","kind":"run","sport":"running","value":"Sun 6 Dec"},\
            {"about":"1-s-2","id":"1-s-3","kind":"distance","sport":"running","value":"not known"},\
            {"about":"1-s-2","id":"1-s-4","kind":"duration","sport":"running","value":"1800 s"},\
            {"about":"1-s-2","id":"1-s-5","kind":"pace","sport":"running","value":"not known"},\
            {"about":"1-s-2","id":"1-s-6","kind":"average heart rate","sport":"running","value":"not known"},\
            {"id":"1-s-7","kind":"run","sport":"running","value":"Thu 3 Dec"},\
            {"about":"1-s-7","id":"1-s-8","kind":"distance","sport":"running","value":"5437 m"},\
            {"about":"1-s-7","id":"1-s-9","kind":"duration","sport":"running","value":"1980 s"},\
            {"about":"1-s-7","id":"1-s-10","kind":"pace","sport":"running","value":"364 s/km"},\
            {"about":"1-s-7","id":"1-s-11","kind":"average heart rate","sport":"running","value":"171 bpm"}\
            ],"isValid":true,"withheld":["health"]}]}
            """
        XCTAssertEqual(text, expected)
        let runs = try XCTUnwrap(try read(athlete).summaries?.runs?.runs)
        XCTAssertEqual(runs.count, 2)
        for run in runs { XCTAssertFalse(text.contains(run.healthUUID.uuidString)) }
        XCTAssertFalse(text.contains(added.uuidString))
        // Never a source, a device, a time of day, energy, a place, a route or a ledger's answer.
        for never in [
            "Source", "source", "com.example", "Made-up watch", "09:", "12:", "377", "433", "kcal", "energy", "indoor",
            "outdoor", "route", "same", "duplicate", "decision", "sample", "maximum",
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
            {"id":"1-ls-1","kind":"workouts","period":"30 Nov – 13 Dec","sport":"gym","value":"2 workouts"},\
            {"id":"1-ls-2","kind":"finished workout","sport":"gym","value":"Mon 7 Dec"},\
            {"about":"1-ls-2","id":"1-pws-1","kind":"workout name","sport":"gym","value":"Short"},\
            {"about":"1-ls-2","id":"1-ls-3","kind":"duration","sport":"gym","value":"2400 s"},\
            {"about":"1-ls-2","id":"1-ls-4","kind":"average heart rate","sport":"gym","value":"142 bpm"},\
            {"id":"1-ls-5","kind":"finished workout","sport":"gym","value":"Mon 30 Nov"},\
            {"about":"1-ls-5","id":"1-pws-2","kind":"workout name","sport":"gym","value":"Short"},\
            {"about":"1-ls-5","id":"1-ls-6","kind":"duration","sport":"gym","value":"not known"},\
            {"about":"1-ls-5","id":"1-ls-7","kind":"average heart rate","sport":"gym","value":"not known"}\
            ],"isValid":true,"withheld":["health"]}]}
            """
        XCTAssertEqual(text, expected)
        for never in ids + ["288", "kcal", "energy", "12:", "Press", "kg"] { XCTAssertFalse(text.contains(never), never) }
    }

    /// A day is the owner's: 23:30 in UTC on Sunday is Monday two hours east.
    func testADayIsInTheOwnersTimeZone() throws {
        let athlete = try CoachAthlete()
        try addRun(athlete, day: 6, hour: 23, minutes: 20, metres: 3_000)
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 7_200))
        XCTAssertEqual(values(.getRuns(weeks: 2), try read(athlete), .run), ["Sun 6 Dec", "Thu 3 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 2), try read(athlete, timeZone: east), .run), ["Mon 7 Dec", "Thu 3 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 1), try read(athlete, timeZone: east), .run), ["Mon 7 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 1), try read(athlete), .run), [])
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
        XCTAssertEqual(values(.getRuns(weeks: 1), read, .runCount), ["0 runs"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 1), read, .workoutCount), ["1 workout"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 1), read, .finishedWorkout), ["Mon 7 Dec"])
        XCTAssertEqual(CoachTools.mostRuns, 60)
        XCTAssertEqual(CoachTools.mostWorkoutFigures, 60)

        // 61 more runs, one a day from Mon 21 Sep, the first day of 12 weeks.
        let samples = (0..<61).map { day -> HealthRunSample in
            let startMs = CoachAthlete.monday.adding(day - 70).utcMs + 7 * 60 * CoachAthlete.minuteMs
            return HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: "Other source", sourceBundle: "com.example.two",
                device: nil, startedAtMs: startMs, endedAtMs: startMs + 20 * CoachAthlete.minuteMs, durationSeconds: 1_200,
                distanceMeters: 3_000, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        }
        try athlete.phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([3])), nowMs: 1)
        let many = try self.read(athlete)
        XCTAssertEqual(values(.getRuns(weeks: 12), many, .runCount), ["62 runs"])
        let days = values(.getRuns(weeks: 12), many, .run)
        XCTAssertEqual(days.count, 60)
        XCTAssertEqual(days.first, "Thu 3 Dec")
        XCTAssertEqual(days.last, BlockText.day(CoachAthlete.monday.adding(-68)))
        XCTAssertEqual(values(.getRuns(weeks: 12), many, .distance).count, 60)

        // 61 finished workouts, as the store would give them.
        var figures = many
        let workouts = (0..<61).map { index -> CoachWorkoutFigures in
            CoachWorkoutFigures(
                workoutID: UUID(), startedAtMs: CoachAthlete.noon(7) - Int64(index) * 60 * CoachAthlete.minuteMs,
                libraryWorkoutID: nil,
                figures: SessionFigures(durationSeconds: 600, averageHeartRate: 120, activeKilocalories: nil))
        }
        figures.summaries = CoachSummaryRead(runs: many.summaries?.runs, workouts: workouts)
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), figures, .workoutCount), ["61 workouts"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), figures, .finishedWorkout).count, 60)
        let names = values(.getWorkoutFigures(weeks: 2), figures, .workoutName)
        XCTAssertEqual(names, Array(repeating: "not known", count: 60))
        // Money: each of them at its most is well inside one message of the engine's limits, which stay as they were.
        XCTAssertLessThan(try sent(.getRuns(weeks: 12), many).utf8.count, CoachLimits().messageBytes / 2)
        XCTAssertLessThan(try sent(.getWorkoutFigures(weeks: 2), figures).utf8.count, CoachLimits().messageBytes / 2)
    }

    // MARK: CS-T3 the order of the consents

    func testTheSecondConsentSitsUnderTheFirst() throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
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
        XCTAssertFalse(access.summaries(for: info))
        try access.allowSummaries(info)
        XCTAssertEqual(access.state(for: info).summaries, .on)
        XCTAssertTrue(access.summaries(for: info))
        XCTAssertEqual(try stored(phone).summaries, CoachSummariesConsent(info))
        XCTAssertEqual(try stored(phone).summaries?.text, CoachText.summariesVersion)

        // Turned off, it is gone with the first one, and the first one given again leaves it off.
        try access.turnOff()
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertFalse(access.summaries(for: info))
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
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        let other = CoachProviderInfo(id: "other", name: "Other AI")
        let access = offering(phone)
        try CoachPhone.turnOn(access, info)
        try access.allowSummaries(info)
        try CoachPhone.turnOn(access, other)
        XCTAssertEqual(access.state(for: other).summaries, .off)
        XCTAssertFalse(access.summaries(for: other))
        XCTAssertFalse(access.summaries(for: info))
        // Not for the one before either, once it is back.
        try CoachPhone.turnOn(access, info)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        // A stored consent for another provider counts for none.
        var record = try stored(phone)
        record.summaries = CoachSummariesConsent(other)
        try store(record, phone)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        XCTAssertFalse(access.summaries(for: info))
    }

    func testARemovedKeyEndsIt() throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        let access = offering(phone)
        try CoachPhone.turnOn(access, info)
        try access.allowSummaries(info)
        // The Keychain lost it, as on another phone.
        try phone.vault.remove()
        XCTAssertEqual(access.state(for: info).step, .key)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertFalse(access.summaries(for: info))
        XCTAssertThrowsError(try access.allowSummaries(info))
        try access.save(try XCTUnwrap(CoachKey(CoachPhone.keyText)), for: info)
        XCTAssertNil(try stored(phone).summaries)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        // Another key where there was one leaves it on.
        try access.allowSummaries(info)
        try access.save(try XCTUnwrap(CoachKey("made-up-key-two")), for: info)
        XCTAssertEqual(access.state(for: info).summaries, .on)
    }

    /// Each consent has its own text and version. Another text of either asks again.
    func testEachTextHasItsOwnVersion() throws {
        XCTAssertEqual(CoachText.summariesVersion, 1)
        XCTAssertEqual(CoachText.consentVersion, 1)
        XCTAssertEqual(CoachText.summariesTitle, "Runs and workout summaries")
        XCTAssertEqual(CoachText.summariesSent, [
            "Runs: day, distance, duration, pace, average heart rate", "Workouts: day, name, duration, average heart rate",
        ])
        XCTAssertEqual(CoachText.summariesNever, ["Routes", "Raw heart rate", "Sleep or HRV"])
        XCTAssertEqual(CoachText.summariesNote, "What is sent can't be taken back. Turn this off at any time.")
        // The first consent's text does not name them as sent.
        for line in CoachText.sent { XCTAssertFalse(line.lowercased().contains("run"), line) }

        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        let access = offering(phone)
        try CoachPhone.turnOn(access, info)
        try access.allowSummaries(info)
        // An earlier text of the second one: asked again, and the first one stays.
        var record = try stored(phone)
        record.summaries = CoachSummariesConsent(info, text: CoachText.summariesVersion - 1)
        try store(record, phone)
        XCTAssertEqual(access.state(for: info).step, .ready)
        XCTAssertEqual(access.state(for: info).summaries, .off)
        XCTAssertFalse(access.summaries(for: info))
        // An earlier text of the first one: both are asked again.
        try access.allowSummaries(info)
        let now = "\"text\":\(CoachText.consentVersion)"
        let text = try String(contentsOf: phone.fileURL, encoding: .utf8)
        let first = try XCTUnwrap(text.range(of: now))
        try Data(text.replacingCharacters(in: first, with: "\"text\":0").utf8).write(to: phone.fileURL)
        XCTAssertNotNil(try stored(phone).summaries, "the second one is still stored")
        XCTAssertEqual(try stored(phone).consent?.text, 0)
        XCTAssertEqual(access.state(for: info).step, .consent)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertFalse(access.summaries(for: info))
    }

    /// Turned off during a conversation that has them, no further message of it goes.
    func testTurningItOffEndsAConversationThatHasThem() async throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        let access = offering(phone)
        try CoachPhone.turnOn(access, info)
        try access.allowSummaries(info)
        let inner = ScriptedProvider([
            .say { _ -> String in
                try access.stopSummaries()
                return Say.calls(Self.runs)
            },
            .say { _ -> String in Say.answer(Say.words("Done.")) },
        ])
        let desk = phone.desk(PaidProvider(inner: inner), access)
        let result = await desk.open(Self.question, on: phone.athlete.phone).run().result
        XCTAssertEqual(result, .failed(.cancelled))
        let count = await inner.messages.count
        XCTAssertEqual(count, 1)
        // Nor one with them that begins after.
        XCTAssertThrowsError(try access.pass(
            access.turn, for: info, summaries: true, most: { () -> CoachMoney in CoachMoney(millionths: 1) },
            start: { _ -> any CoachPaidCall in NoCall() }))
        // A conversation without them goes on as before.
        let plain = await phone.desk(PaidProvider(inner: ScriptedProvider([
            .say { _ -> String in Say.answer(Say.words("Done.")) },
        ])), access).open(Self.question, on: phone.athlete.phone).run().result
        guard case .answer = plain else { return XCTFail("\(plain)") }
    }

    // MARK: CS-T4 hidden while the build does not offer it

    func testNotOfferedItIsHiddenAndOffWhateverIsStored() async throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        try CoachPhone.turnOn(offering(phone), info)
        try offering(phone).allowSummaries(info)
        XCTAssertNotNil(try stored(phone).summaries)
        // As the app makes it while `CoachSummaries.isOffered` is false.
        let access = CoachAccess(support: phone.support, vault: phone.vault)
        XCTAssertFalse(access.offersSummaries)
        XCTAssertFalse(phone.access().offersSummaries)
        XCTAssertEqual(access.state(for: info).step, .ready)
        XCTAssertEqual(access.state(for: info).summaries, .hidden)
        XCTAssertFalse(access.summaries(for: info))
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
        for name in ["summariesSent", "summariesNever", "summariesNote", "summariesTitle"] {
            XCTAssertTrue(views.contains("CoachText.\(name)"), name)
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
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .runCount), ["3 runs"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .run), ["Tue 8 Dec", "Sat 5 Dec", "Thu 3 Dec"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .distance), ["4000 m", "6000 m", "5437 m"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .averageHeartRate), ["not known", "160 bpm", "171 bpm"])
        let text = try sent(.getRuns(weeks: 2), read)
        for never in ["6100", "4100", "161 bpm"] { XCTAssertFalse(text.contains(never), never) }
        // As the run screens count them.
        let counted = Set(ledger.countedRuns.map { run -> Int64? in run.distanceMeters })
        XCTAssertEqual(counted, [4_000, 6_000, 5_437])
    }

    /// Runs that cannot be read: not known how many, and nothing of them.
    func testRunsThatCannotBeReadAreNotKnown() throws {
        let athlete = try CoachAthlete(CoachSetup(hasBrokenRun: true))
        let read = try self.read(athlete)
        XCTAssertNil(read.summaries?.runs)
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .runCount), ["not known"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .run), [])
        // The workouts are there all the same.
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .workoutCount), ["2 workouts"])
    }

    // MARK: CS-T6 missing stays missing

    func testAMissingMeasureIsNeverZero() throws {
        let athlete = try CoachAthlete(CoachSetup(runDays: []))
        // Distance without time, a moment with a distance, and time alone.
        try addRun(athlete, day: 4, minutes: nil, metres: 3_000, heartRate: 140)
        try addRun(athlete, day: 5, minutes: 0.003, metres: 1_000)
        try addRun(athlete, day: 6, minutes: 30)
        let ids = try workoutIDs(athlete)
        try addFigures(athlete, ids[0], seconds: 0, heartRate: nil)
        try addFigures(athlete, ids[1], seconds: nil, heartRate: 130.4)
        let read = try self.read(athlete)

        XCTAssertEqual(values(.getRuns(weeks: 2), read, .distance), ["not known", "1000 m", "3000 m"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .duration), ["1800 s", "not known", "not known"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .pace), ["not known", "not known", "not known"])
        XCTAssertEqual(values(.getRuns(weeks: 2), read, .averageHeartRate), ["not known", "not known", "140 bpm"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .duration), ["not known", "not known"])
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), read, .averageHeartRate), ["130 bpm", "not known"])
        for call in [CoachCall.getRuns(weeks: 2), .getWorkoutFigures(weeks: 2)] {
            for fact in CoachTools.run(call, number: 1, read: read, given: [:]).facts {
                XCTAssertFalse(fact.value.text.hasPrefix("0 "), "\(fact.kind)")
            }
        }
        // A workout of a version whose library workout is gone has no name.
        var renamed = read
        renamed.summaries = CoachSummaryRead(
            runs: read.summaries?.runs,
            workouts: (read.summaries?.workouts ?? []).map { item -> CoachWorkoutFigures in
                CoachWorkoutFigures(
                    workoutID: item.workoutID, startedAtMs: item.startedAtMs, libraryWorkoutID: UUID(),
                    figures: item.figures)
            })
        XCTAssertEqual(values(.getWorkoutFigures(weeks: 2), renamed, .workoutName), ["not known", "not known"])
    }
}
