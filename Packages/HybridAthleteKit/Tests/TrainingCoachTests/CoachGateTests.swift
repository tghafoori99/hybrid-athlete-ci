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

    /// Other runs, no run, a run more, other planned minutes, no planned run, and rows that cannot be read.
    private let otherRunning = [
        CoachSetup(runDays: []), CoachSetup(runMinutes: 41), CoachSetup(runDays: [3, 4]), CoachSetup(runDays: [3, 9]),
        CoachSetup(runDays: [3, 8, 9]), CoachSetup(plannedRun: 19), CoachSetup(plannedRun: nil),
        CoachSetup(hasBrokenRun: true),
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
                XCTAssertEqual(try message(read, policy), usual, "\(policy.allowed), \(setup)")
            }
        }
    }

    private struct Talk {
        let messages: [Data]
        let outcome: CoachOutcome
    }

    /// Everything that was sent when a provider looks at all it can and then says `reply`, again if it is refused.
    private func talk(
        _ athlete: CoachAthlete, _ policy: CoachPolicy = .forTests,
        _ reply: @escaping @Sendable (SentMessage) throws -> String
    ) async -> Talk {
        let provider = ScriptedProvider([
            .say { _ -> String in Say.calls(Say.block, Say.summary(12), Say.review) }, .say(reply),
        ])
        let outcome = await athlete.engine(provider, policy: policy).ask("Can you change my week?")
        return Talk(messages: await provider.messages, outcome: outcome)
    }

    fileprivate static func saturday(_ sent: SentMessage) throws -> String { try sent.id(.session, sport: .gym, on: "Sat 12 Dec") }

    private let replies: [@Sendable (SentMessage) throws -> String] = [
        { sent -> String in try Say.change("Like this.", sent, Say.move(try CoachGateTests.saturday(sent), to: "wednesday")) },
        { sent -> String in try Say.change("Like this.", sent, Say.move(try CoachGateTests.saturday(sent), to: "thursday")) },
        { sent -> String in try Say.change("Like this.", sent, Say.move(try CoachGateTests.saturday(sent), to: "saturday")) },
        { sent -> String in
            try Say.change("Like this.", sent, Say.takeOut(try sent.id(.session, sport: .bjj, on: "Tue 15 Dec")))
        },
        { _ -> String in Say.answer(Say.words("It was"), Say.fact("1-ph-1")) },
        { sent -> String in Say.answer(Say.words("It was"), Say.fact(try sent.id(.load, sport: .gym))) },
    ]

    /// What a conversation came to on the phone: the days that change, "answer", or why there is none.
    private func result(_ athlete: CoachAthlete, _ outcome: CoachOutcome) -> String {
        switch outcome.result {
        case .answer(let answer):
            guard let proposal = answer.proposal else { return "answer" }
            return CoachEvaluation.changes(proposal, athlete).sorted { one, other -> Bool in one.key < other.key }
                .map { day, sessions -> String in "\(day): \(sessions.joined(separator: " + "))" }.joined(separator: ", ")
        case .noAnswer(let reason): return "\(reason)"
        case .failed(let failure): return failure.rawValue
        }
    }

    private struct Expected {
        let messages: Int
        /// One per athlete.
        let results: [String]
    }

    /// Every reply to every athlete: the same bytes for all of them, as many messages as expected, and each its result.
    private func compare(
        _ athletes: [CoachAthlete], _ replies: [@Sendable (SentMessage) throws -> String], _ expected: [Expected]
    ) async {
        XCTAssertEqual(replies.count, expected.count)
        for (index, (reply, expected)) in zip(replies, expected).enumerated() {
            XCTAssertEqual(expected.results.count, athletes.count)
            var usual: [Data]?
            for (number, (athlete, result)) in zip(athletes, expected.results).enumerated() {
                let talk = await self.talk(athlete, .forTests, reply)
                let name = "reply \(index), athlete \(number)"
                XCTAssertEqual(talk.messages.count, expected.messages, name)
                XCTAssertEqual(talk.messages, usual ?? talk.messages, name)
                usual = talk.messages
                XCTAssertEqual(self.result(athlete, talk.outcome), result, name)
            }
        }
    }

    private static let refusedStep = "\(CoachNoAnswer.refused(.notPossible))"
    private static let refusedFact = "\(CoachNoAnswer.refused(.unknownFact))"
    private static let trained = "\(CoachNoAnswer.changeDoesNotFit(.touchesTraining))"
    private static let tooMuch = "\(CoachNoAnswer.changeDoesNotFit(.hardLimit))"
    private static let notRead = CoachFailure.storeNotRead.rawValue

    /// Also which answers are asked for again does not depend on a run. The results on the phone do.
    func testAConversationIsTheSameWhateverWasRun() async throws {
        let athletes = try ([CoachSetup()] + otherRunning).map { setup -> CoachAthlete in try CoachAthlete(setup) }
        let count = athletes.count
        // The usual one; no run; a longer one; one more on the day after; one today, which takes the place of
        // tomorrow's; the same with one yesterday; a shorter plan; none; rows that cannot be read.
        let today = "9: optional Short, 12: "
        let tomorrow = "10: core run of 23 + optional Short, 12: "
        let trained = Self.trained
        await compare(athletes, replies, [
            Expected(messages: 2, results: [today, today, today, today, trained, trained, today, today, Self.notRead]),
            Expected(messages: 2, results: [
                tomorrow, tomorrow, tomorrow, tomorrow, trained, trained, "10: core run of 19 + optional Short, 12: ",
                "10: optional Short, 12: ", Self.notRead,
            ]),
            Expected(messages: 3, results: [String](repeating: Self.refusedStep, count: count)),
            Expected(messages: 2, results: [String](repeating: "15: ", count: count - 1) + [Self.notRead]),
            Expected(messages: 3, results: [String](repeating: Self.refusedFact, count: count)),
            Expected(messages: 2, results: [String](repeating: "answer", count: count)),
        ])
    }

    /// F5-01 drafts one run a week from 10 minutes, and two from 40. The provider gets the same bytes for both, for no
    /// running at all and for rows of Health that cannot be read. What is decided on the phone does differ.
    func testAConversationIsTheSameWhateverABlockWasDraftedFrom() async throws {
        let few = try CoachAthlete(CoachSetup(draftedFrom: 10))
        let many = try CoachAthlete(CoachSetup(draftedFrom: 40))
        let none = try CoachAthlete(CoachSetup(runDays: [], draftedFrom: 0))
        let broken = try CoachAthlete(CoachSetup(draftedFrom: 40, hasBrokenRun: true))
        let runs = try [few, many, none].map { athlete -> Int in
            try athlete.facts().block.plan.days[7..<14].joined().filter { session -> Bool in session.runMinutes > 0 }.count
        }
        XCTAssertEqual(runs, [1, 2, 0])

        let thursday: @Sendable (SentMessage) throws -> String = { sent -> String in
            try Say.change("Like this.", sent, Say.takeOut(try sent.id(.session, sport: .bjj, on: "Thu 10 Dec")))
        }
        let moved = "10: core BJJ + core Long, 12: "
        await compare([few, many, none, broken], replies + [thursday], [
            Expected(messages: 2, results: [
                "9: core run of 10 + core Long, 12: ", "9: core run of 20 + core Long, 12: ", "9: core Long, 12: ",
                Self.notRead,
            ]),
            Expected(messages: 2, results: [moved, Self.tooMuch, moved, Self.notRead]),
            Expected(messages: 3, results: [String](repeating: Self.refusedStep, count: 4)),
            Expected(messages: 2, results: ["15: ", "15: ", "15: ", Self.notRead]),
            Expected(messages: 3, results: [String](repeating: Self.refusedFact, count: 4)),
            Expected(messages: 2, results: [String](repeating: "answer", count: 4)),
            // The run of that day stays.
            Expected(messages: 2, results: ["10: ", "10: core run of 20", "10: ", Self.notRead]),
        ])
    }

    /// Whether there is a block is the plan's. Without that class a change cannot be used to find out.
    func testAConversationWithoutThePlanIsTheSameWithoutABlock() async throws {
        let active = try CoachAthlete(CoachSetup(today: 14))
        let ended = try CoachAthlete(CoachSetup(today: 14))
        XCTAssertTrue(try ended.phone.endBlock(ended.blockID, timeZone: CoachAthlete.utc, nowMs: CoachAthlete.noon(13)))
        XCTAssertNotNil(try active.read().block)
        XCTAssertNil(try ended.read().block)
        let guess: @Sendable (SentMessage) throws -> String = { _ -> String in
            Say.change("Like this.", version: "1-p-2", Say.takeOut("1-p-30"))
        }
        for allowed: Set<CoachPolicy.Allowed> in [[.words], [.words, .logged]] {
            let policy = CoachPolicy(allowing: allowed)
            let one = await talk(active, policy, guess)
            let other = await talk(ended, policy, guess)
            XCTAssertEqual(one.messages, other.messages)
            XCTAssertEqual(one.messages.count, 3)
            XCTAssertEqual(one.outcome, other.outcome)
            XCTAssertEqual(one.outcome.result, .noAnswer(.refused(.unknownFact)))
        }
        // No step, and a version that is not given: also then the block is not looked at.
        let nothing = await talk(ended, .forTests) { _ -> String in
            "{\"answer\":[{\"words\":\"Well.\"}],\"change\":{\"version\":\"1-p-99\",\"steps\":[]}}"
        }
        XCTAssertEqual(nothing.outcome.result, .noAnswer(.refused(.unknownFact)))
    }

    func testEveryFactHasTheClassesOfWhatItIsMadeFrom() throws {
        for setup in [CoachSetup(), CoachSetup(today: 14), CoachSetup(draftedFrom: 40)] + otherRunning {
            for turn in turns(try CoachAthlete(setup).read(), .forTests) {
                let tool = turn.call.tool
                for fact in turn.facts {
                    XCTAssertFalse(fact.classes.isEmpty)
                    XCTAssertTrue(fact.classes.isSubset(of: tool.classes), "\(fact.kind) of \(tool)")
                    XCTAssertFalse(fact.classes.contains(.health))
                    XCTAssertNotEqual(fact.sport, .running, "\(fact.kind) of \(tool)")
                    if case .text = fact.value { XCTAssertTrue(fact.classes.contains(.words), "\(fact.kind)") }
                    // Which block it is about and which days count follow from the plan.
                    if tool == .getBlockReview { XCTAssertTrue(fact.classes.contains(.plan), "\(fact.kind)") }
                    // A total over all sports would have the runs in it.
                    if tool == .getTrainingSummary { XCTAssertEqual(fact.sport == nil, fact.kind == .exercise) }
                }
            }
        }
    }

    /// Health is withheld whatever there is and whatever the policy allows; the rest follows from the policy.
    func testWhatIsWithheldIsSaidByAFixedRule() throws {
        for setup in [CoachSetup(), CoachSetup(runDays: []), CoachSetup(hasPlan: false)] {
            let data = try message(try CoachAthlete(setup).read(), .forTests)
            for turn in try JSONDecoder().decode(SentMessage.self, from: data).turns {
                XCTAssertEqual(turn.withheld, ["health"], turn.call.tool)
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
