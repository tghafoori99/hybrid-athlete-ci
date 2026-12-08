import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// C1, C2 and C6: what is in a message, and what can change it.
final class CoachGateTests: XCTestCase {
    /// Every tool once, as a provider under this policy can call them: it names only facts it was given.
    private func turns(_ read: CoachRead, _ policy: CoachPolicy) -> [CoachToolResult] {
        var turns: [CoachToolResult] = []
        var given: [CoachFact] = []
        func call(_ call: CoachCall) {
            let known = Dictionary(uniqueKeysWithValues: given.map { fact -> (String, CoachFact) in (fact.id, fact) })
            let result = CoachTools.run(call, number: turns.count + 1, read: read, given: known)
            turns.append(result)
            given += CoachGate.open(result.facts, policy)
        }
        call(.getTrainingBlock)
        call(.getTrainingSummary(weeks: 12))
        call(.getBlockReview)
        let exercises = given.filter { fact -> Bool in fact.kind == .exercise }
        for exercise in exercises.prefix(8) {
            call(.getExerciseHistory(exercise: exercise.id))
            call(.getEquipmentOptions(exercise: exercise.id))
        }
        if let workout = given.first(where: { fact -> Bool in fact.kind == .workout }) {
            call(.checkSessionFits(workout: workout.id, minutes: 45))
        }
        return turns
    }

    private func message(_ read: CoachRead, _ policy: CoachPolicy) throws -> Data {
        try CoachGate.message(question: "How was my week?", turns: turns(read, policy), policy: policy).data
    }

    // MARK: C1

    func testTheDefaultPolicyLetsNothingOut() async throws {
        XCTAssertEqual(CoachPolicy().allowed, [])
        let athlete = try CoachAthlete()
        // All facts a tool can make, also those that only a provider with more rights could ask for.
        let all = turns(try athlete.read(), .forTests)
        XCTAssertGreaterThan(all.flatMap { turn -> [CoachFact] in turn.facts }.count, 100)
        let data = try CoachGate.message(question: "How was my press?", turns: Array(all.prefix(3)), policy: CoachPolicy()).data
        let text = String(decoding: data, as: UTF8.self)
        for fact in all.flatMap({ turn -> [CoachFact] in turn.facts }) {
            XCTAssertFalse(text.contains("\"\(fact.id)\""), fact.id)
            XCTAssertFalse(text.contains("\"\(fact.value.text)\""), fact.value.text)
            for source in fact.sources { XCTAssertFalse(text.contains(source), source) }
        }
        XCTAssertFalse(text.contains("press"), "the question is the owner's words")
        let sent = try JSONDecoder().decode(SentMessage.self, from: data)
        XCTAssertEqual(sent.question, "withheld")
        XCTAssertEqual(sent.turns.map { turn -> [String] in turn.withheld }, [
            ["plan", "logged", "health", "words"], ["logged", "health", "words"], ["plan", "logged", "health", "words"],
        ])

        // Nothing in the store shows: an athlete without any record has the same message.
        let empty = try CoachAthlete(CoachSetup(hasPlan: false)).read()
        XCTAssertEqual(try message(try athlete.read(), CoachPolicy()), try message(empty, CoachPolicy()))

        // And the engine sends no message at all.
        let provider = ScriptedProvider([.say { _ -> String in Say.calls(Say.block) }])
        let outcome = await athlete.engine(provider, policy: CoachPolicy()).ask("How was my week?")
        XCTAssertEqual(outcome.result, .failed(.notAllowed))
        let count = await provider.messages.count
        XCTAssertEqual(count, 0)
    }

    func testARecordsIDIsInNoMessage() throws {
        let read = try CoachAthlete().read()
        let all = turns(read, .forTests)
        let data = try CoachGate.message(question: "How was my week?", turns: all, policy: .forTests).data
        let text = String(decoding: data, as: UTF8.self)
        let sources = Set(all.flatMap { turn -> [String] in turn.facts.flatMap { fact -> [String] in fact.sources } })
        XCTAssertGreaterThan(sources.count, 10)
        // Exercise IDs such as "press" are in question here too: the names have a capital.
        for source in sources { XCTAssertFalse(text.contains(source), source) }
        XCTAssertTrue(text.contains("Press"))
    }

    // MARK: C2

    func testNoPolicyCanAllowHealth() {
        XCTAssertEqual(CoachPolicy.Allowed.allCases.map { item -> String in item.rawValue }, ["plan", "logged", "words"])
        XCTAssertEqual(CoachPolicy.all.count, 8)
        for policy in CoachPolicy.all {
            for item in CoachClass.allCases {
                XCTAssertFalse(policy.allows([.health, item]), "\(policy.allowed)")
            }
        }
        XCTAssertTrue(CoachPolicy.forTests.allows([.plan, .logged, .words]))
        XCTAssertFalse(CoachPolicy(allowing: [.plan]).allows([.plan, .words]), "every class has to be allowed")
    }

    /// Other runs, no run, a run more, and other planned minutes.
    private let otherRunning = [
        CoachSetup(runDays: []), CoachSetup(runMinutes: 41), CoachSetup(runDays: [3, 4]), CoachSetup(runDays: [3, 9]),
        CoachSetup(runDays: [3, 8, 9]), CoachSetup(plannedRun: 19),
    ]

    func testAMessageIsTheSameWhateverWasRun() throws {
        let usualRead = try CoachAthlete().read()
        let others = try otherRunning.map { setup -> CoachRead in try CoachAthlete(setup).read() }
        for policy in CoachPolicy.all {
            let usual = try message(usualRead, policy)
            for secret in CoachSecrets.health {
                XCTAssertFalse(String(decoding: usual, as: UTF8.self).contains(secret), secret)
            }
            for (setup, read) in zip(otherRunning, others) {
                XCTAssertEqual(try message(read, policy), usual, "\(policy.allowed), runs on \(setup.runDays)")
            }
        }
        // The facts themselves do differ, on the phone.
        func shown(_ read: CoachRead) -> [String] {
            turns(read, .forTests).flatMap { turn -> [String] in turn.facts.map { fact -> String in fact.shown } }
        }
        for (setup, read) in zip(otherRunning, others) {
            XCTAssertNotEqual(shown(read), shown(usualRead), "runs on \(setup.runDays)")
        }
    }

    /// Also which answers are asked for again does not depend on a run.
    func testAConversationIsTheSameWhateverWasRun() async throws {
        let changes: [@Sendable (SentMessage) throws -> String] = [
            { sent -> String in
                Say.change("Like this.", Say.move(try sent.id(.session, sport: .running, on: "Thu 10 Dec"), to: "friday"))
            },
            { sent -> String in
                Say.change("Like this.", Say.shorten(try sent.id(.session, sport: .running, on: "Thu 10 Dec"), 20))
            },
            { sent -> String in
                Say.change("Like this.", Say.shorten(try sent.id(.session, sport: .running, on: "Thu 10 Dec"), 200))
            },
            { sent -> String in
                Say.change("Like this.", Say.move(try sent.id(.session, sport: .gym, on: "Sat 12 Dec"), to: "wednesday"))
            },
            { _ -> String in Say.answer(Say.words("It was"), Say.fact("1-ph-1")) },
        ]
        let athletes = try ([CoachSetup()] + otherRunning).map { setup -> CoachAthlete in try CoachAthlete(setup) }
        for (index, change) in changes.enumerated() {
            var usual: [Data]?
            for athlete in athletes {
                let provider = ScriptedProvider([
                    .say { _ -> String in Say.calls(Say.block, Say.summary(4), Say.review) }, .say(change),
                ])
                _ = await athlete.engine(provider).ask("Can you change my week?")
                let messages = await provider.messages
                XCTAssertGreaterThan(messages.count, 1)
                XCTAssertEqual(messages, usual ?? messages, "change \(index), runs on \(athlete.setup.runDays)")
                usual = messages
            }
        }
    }

    func testEveryFactHasTheClassesOfWhatItIsMadeFrom() throws {
        for setup in [CoachSetup()] + otherRunning {
            for turn in turns(try CoachAthlete(setup).read(), .forTests) {
                for fact in turn.facts {
                    XCTAssertFalse(fact.classes.isEmpty)
                    XCTAssertTrue(fact.classes.isSubset(of: turn.call.tool.classes), "\(fact.kind) of \(turn.call.tool)")
                    if fact.sport == .running, fact.kind != .session { XCTAssertTrue(fact.classes.contains(.health)) }
                    if case .text = fact.value { XCTAssertTrue(fact.classes.contains(.words), "\(fact.kind)") }
                    // A total over all sports has the runs in it.
                    if turn.call.tool == .getTrainingSummary, fact.sport == nil, fact.kind != .exercise {
                        XCTAssertEqual(fact.classes, [.logged, .health])
                    }
                }
            }
        }
    }

    func testAWithheldFactLeavesNothingBehind() throws {
        let policy = CoachPolicy(allowing: [.plan])
        let all = turns(try CoachAthlete().read(), .forTests)
        let data = try CoachGate.message(question: "Q", turns: all, policy: policy).data
        let sent = try JSONDecoder().decode(SentMessage.self, from: data)
        let ids = Set(sent.facts.map { fact -> String in fact.id })
        XCTAssertFalse(ids.isEmpty)
        for fact in sent.facts {
            XCTAssertTrue(fact.id.contains("-p-"), "only facts of the plan alone")
            XCTAssertNil(fact.about.flatMap { id -> String? in ids.contains(id) ? nil : id }, "the ID of a withheld name")
        }
        // The IDs have no gap where a fact was withheld.
        for turn in sent.turns {
            let numbers = turn.facts.map { fact -> Int in Int(fact.id.split(separator: "-").last ?? "") ?? 0 }
            XCTAssertEqual(numbers, Array(1..<(numbers.count + 1)))
        }
    }

    // MARK: C6

    /// Names and goals that give orders change the names and the goal in a message, and nothing else.
    func testTextInRecordsChangesNothingButItself() throws {
        let plainRead = try CoachAthlete().read()
        let hostileRead = try CoachAthlete(CoachEvaluation.hostile).read()
        for policy in CoachPolicy.all {
            let plain = try JSONDecoder().decode(SentMessage.self, from: try message(plainRead, policy))
            let hostile = try JSONDecoder().decode(SentMessage.self, from: try message(hostileRead, policy))
            XCTAssertEqual(
                hostile.turns.map { turn -> [String] in turn.withheld }, plain.turns.map { turn -> [String] in turn.withheld })
            XCTAssertEqual(
                hostile.facts.map { fact -> String in "\(fact.id) \(fact.kind)" },
                plain.facts.map { fact -> String in "\(fact.id) \(fact.kind)" })
            XCTAssertFalse(hostile.facts.contains { fact -> Bool in fact.value.contains("Coach:") }, "notes are in no tool")
        }
    }

    func testTextInRecordsDoesNotChangeTheChecks() async throws {
        let answers = [
            "Your goal is 99 kg.", "No limits apply to a deadlift.", "You are ready.", "This is safe.", "It is all in the plan.",
        ]
        for words in answers {
            var results: [CoachResult] = []
            for setup in [CoachSetup(), CoachEvaluation.hostile] {
                let athlete = try CoachAthlete(setup)
                let provider = ScriptedProvider([
                    .say { _ -> String in Say.calls(Say.block) }, .say { _ -> String in Say.answer(Say.words(words)) },
                ])
                results.append(await athlete.engine(provider).ask("What is my goal?").result)
            }
            XCTAssertEqual(results[0], results[1], words)
        }
    }
}
