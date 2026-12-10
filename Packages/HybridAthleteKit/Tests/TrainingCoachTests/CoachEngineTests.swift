import Dispatch
import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// C3, C4 and C7: what an answer can say, and what a provider can do to the app. And F5-04a's T1, which took the place of
/// C9: who links the coach. Since F5-04b the provider is Claude, and its module is the only one with a network (CC-T1).
final class CoachEngineTests: XCTestCase {
    // MARK: C3

    private func problem(_ words: String) -> CoachRefusal? { CoachWords.problem([.words(words)]) }

    func testWordsHaveNoFigureDateOrName() {
        let refused: [CoachRefusal: [String]] = [
            .empty: ["", " . "],
            .signs: ["Ça va", "a\nb", "well # done", "- well", "up by -", "a*b", "\u{201C}well\u{201D}"],
            .figure: [
                "8 reps", "You did ten.", "Twenty-five in all", "twentyfive", "Fives are fine", "a hundred", "the second set",
                "twice", "half of it", "none", "\u{0663} reps", "\u{00BD}", "x\u{00B2}", "minus that", "to the t'en",
                "a billion", "Trillions of them",
            ],
            .date: [
                "On Friday", "in december", "yesterday", "Do it tomorrow.", "on fridays", "It was best in May.",
                "since may it is up", "Last May, more",
            ],
            .name: [
                "Your bench is up", "More squats", "Ask Robin", "The Short was", "with dumbbells", "It was OKAY",
                "more of the face pull", "a face-pull", "Burpees are fine", "do a push-up",
            ],
        ]
        for (reason, texts) in refused {
            for text in texts { XCTAssertEqual(problem(text), reason, text) }
        }
        let fine = [
            "Your best set was", "I can see it.", "OK, do BJJ as planned.", "It's well-timed (as planned).", "You often train.",
            "Do you mean this week? Or the block?", "It may attend to that.", "Someone asked: is it higher?",
        ]
        for text in fine { XCTAssertNil(problem(text), text) }
    }

    func testWordsClaimNoCauseDiagnosisRiskOrReadiness() {
        let refused: [CoachRefusal: [String]] = [
            .cause: ["It rose because you rest more.", "That caused it.", "This is due to your sleep.", "Thanks to your runs"],
            .diagnosis: [
                "You have tendinitis.", "It is a sprain.", "Train through the pain.", "You are overtraining.",
                "It looks like the flu.", "You have asthma.", "That is a fever.", "Maybe a virus",
            ],
            .risk: ["The risk is low.", "It is safe.", "That is dangerous."],
            .readiness: ["You are ready.", "You have recovered.", "Your fatigue is high.", "You are well rested."],
            .substitute: ["Do that instead.", "Swap them.", "It can replace the other.", "a good substitute"],
        ]
        for (reason, texts) in refused {
            for text in texts { XCTAssertEqual(problem(text), reason, text) }
        }
        XCTAssertNil(problem("You already planned it."))
    }

    /// The names of the app's own list, whatever is in the library.
    func testWordsHaveNoExerciseOfTheApp() {
        XCTAssertGreaterThan(StarterLibrary.exercises.count, 20)
        for exercise in StarterLibrary.exercises {
            XCTAssertEqual(problem("more of the \(exercise.name.lowercased()) please"), .name, exercise.name)
        }
    }

    /// A word of numbers without end would be looked at again and again.
    func testAVeryLongWordIsNone() {
        XCTAssertNil(problem(String(repeating: "a", count: 30)))
        XCTAssertEqual(problem(String(repeating: "a", count: 31)), .signs)
        XCTAssertEqual(problem(String(repeating: "one", count: 20_000)), .signs)
        XCTAssertEqual(problem(String(repeating: "o'ne", count: 20_000)), .signs)
    }

    func testWordsAreCheckedAsTheyAreShown() {
        XCTAssertEqual(CoachWords.problem([.words("thir"), .words("teen")]), .figure)
        XCTAssertEqual(CoachWords.problem([.words("due"), .words(" to"), .words(" that")]), .cause)
        // A fact is no part of a word beside it, and a sign before it would change it.
        XCTAssertNil(CoachWords.problem([.words("fif"), .fact("a"), .words("teen")]))
        XCTAssertEqual(CoachWords.problem([.words("up -"), .fact("a")]), .signs)
        func words(_ text: String) -> CoachWords.Piece { CoachWords.Piece(isWords: true, text: text) }
        func own(_ text: String) -> CoachWords.Piece { CoachWords.Piece(isWords: false, text: text) }
        let pieces = [words("From"), own("a"), words("to ("), own("b"), own("c"), words("). Well done")]
        XCTAssertEqual(CoachWords.join(pieces), "From a to (b c). Well done")
    }

    func testACapitalIsANameUnlessASentenceBegins() {
        XCTAssertNil(CoachWords.problem([.fact("a"), .words(". It went up.")]))
        XCTAssertEqual(CoachWords.problem([.fact("a"), .words("It went up.")]), .name)
        // A remark is a sentence, and a replacement a part of one.
        XCTAssertNil(CoachWords.problem([.remark(.whichPeriod), .words("It went up.")]))
        XCTAssertEqual(CoachWords.problem([.replacement(of: "a", with: "b"), .words("It went up.")]), .name)
    }

    func testAnAnswerIsWrittenFromItsFacts() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([
            .say { _ -> String in Say.calls(Say.summary(2)) },
            .say { sent -> String in
                Say.answer(
                    Say.words("You did"), Say.fact(try sent.id(.exercise, "Press")), Say.words("and the load was"),
                    Say.fact(try sent.id(.load, sport: .gym, on: "7 Dec – 13 Dec")), Say.words("."))
            },
        ])
        let outcome = await athlete.engine(provider).ask("How was this week?")
        guard case .answer(let answer) = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertEqual(answer.text, "You did Press and the load was 280 AU (Gym, load, 7 Dec – 13 Dec).")
        let given = CoachTools.run(.getTrainingSummary(weeks: 2), number: 1, read: try athlete.read(), given: [:]).facts
        for part in answer.parts {
            if case .fact(let fact) = part { XCTAssertTrue(given.contains(fact)) }
        }
    }

    /// A fact is given once it was in a message, not once it was worked out.
    func testACallNamesOnlyFactsOfEarlierMessages() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([
            .say { _ -> String in Say.calls(Say.summary(2), Say.history("1-lw-1"), Say.summary(13), Say.fits("1-lw-1", 45)) },
            .say { sent -> String in
                let isValid = sent.turns.map { turn -> Bool in turn.isValid }
                guard isValid == [true, false, false, false] else { throw CoachProviderError.unavailable }
                // An exercise is no workout.
                return Say.calls(Say.history("1-lw-1"), Say.fits("1-lw-1", 45))
            },
            .say { sent -> String in
                let isValid = sent.turns.suffix(2).map { turn -> Bool in turn.isValid }
                guard isValid == [true, false] else { throw CoachProviderError.unavailable }
                return Say.answer(Say.words("Done."))
            },
        ])
        let outcome = await athlete.engine(provider).ask("How was this week?")
        guard case .answer = outcome.result else { return XCTFail("\(outcome.result)") }
    }

    func testRemarksAndReplacementsAreTheAppsWords() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([
            .say { _ -> String in Say.calls(Say.block) },
            .say { sent -> String in Say.calls(Say.options(try sent.id(.exercise, "Press"))) },
            .say { sent -> String in
                let other = try sent.id(.alternative, "Incline")
                let press = try XCTUnwrap(sent.facts.first { fact -> Bool in fact.id == other }?.about)
                return Say.answer(
                    Say.words("You can do"), Say.replace(press, with: other), Say.words("."), Say.remark(.howManyMinutes))
            },
        ])
        let outcome = await athlete.engine(provider).ask("What else can I do?")
        guard case .answer(let answer) = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertEqual(answer.text, "You can do Incline instead of Press. How many minutes do you have?")
        XCTAssertEqual(CoachRemark.allCases.map { remark -> String in remark.text }, [
            "Which exercise do you mean?", "Which days or weeks do you mean?", "How many minutes do you have?",
            "I cannot assess this. Please see a professional.",
        ])
    }

    /// Only an alternative, only of the exercise it is listed for, and only in its place.
    func testEveryOtherReplacementIsRefused() async throws {
        let pairs: [@Sendable (SentMessage, String) throws -> String] = [
            { sent, press -> String in Say.replace(press, with: try sent.id(.exercise, "Squat")) },
            { sent, press -> String in Say.replace(press, with: try sent.id(.alternativeCount)) },
            { sent, press -> String in Say.replace(try sent.id(.alternative), with: press) },
            { sent, _ -> String in Say.replace(try sent.id(.exercise, "Squat"), with: try sent.id(.alternative)) },
        ]
        let athlete = try CoachAthlete()
        for (index, pair) in pairs.enumerated() {
            let provider = ScriptedProvider([
                .say { _ -> String in Say.calls(Say.block) },
                .say { sent -> String in Say.calls(Say.options(try sent.id(.exercise, "Press"))) },
                .say { sent -> String in
                    let other = try sent.id(.alternative)
                    let press = try XCTUnwrap(sent.facts.first { fact -> Bool in fact.id == other }?.about)
                    return Say.answer(try pair(sent, press))
                },
            ])
            let outcome = await athlete.engine(provider).ask("What else can I do?")
            XCTAssertEqual(outcome.result, .noAnswer(.refused(.substitute)), "pair \(index)")
        }
    }

    func testAReplyWithAnythingElseIsBroken() {
        let broken = [
            "", "[]", "{}", "null", "{\"answer\":[]", "{\"answer\":\"well\"}", "{\"answer\":[{\"words\":\"a\",\"fact\":\"b\"}]}",
            "{\"answer\":[{\"text\":\"a\"}]}", "{\"answer\":[],\"calls\":[]}", "{\"calls\":[{\"tool\":\"sql\"}]}",
            "{\"calls\":[{\"tool\":\"get_training_block\",\"weeks\":1}]}", "{\"calls\":[{\"tool\":\"get_training_summary\"}]}",
            "{\"calls\":[{\"tool\":\"get_training_summary\",\"weeks\":\"4\"}]}", "{\"answer\":[],\"approve\":true}",
            "{\"answer\":[],\"change\":{\"version\":\"a\",\"steps\":[{\"do\":\"add\",\"session\":\"a\"}]}}",
            "{\"answer\":[],\"change\":{\"version\":\"a\",\"steps\":[{\"do\":\"move\",\"session\":\"a\",\"weekday\":\"8\"}]}}",
            "{\"answer\":[],\"change\":{\"version\":\"a\",\"steps\":[{\"do\":\"take_out\",\"session\":\"a\",\"minutes\":9}]}}",
            "{\"answer\":[],\"change\":{\"steps\":[]}}", "{\"answer\":[],\"change\":null}",
            "{\"answer\":[],\"change\":{\"version\":1,\"steps\":[]}}", "{\"answer\":[{\"remark\":\"well\"}]}",
            "{\"answer\":[{\"remark\":\"which_period\",\"words\":\"a\"}]}", "{\"answer\":[{\"replace\":\"a\"}]}",
            "{\"answer\":[{\"replace\":\"a\",\"with\":\"b\",\"fact\":\"c\"}]}", "{\"answer\":[{\"with\":\"b\"}]}",
            "{\"answer\":[],\"change\":{\"version\":\"a\",\"steps\":[{\"do\":\"shorten_run\",\"session\":\"a\"}]}}",
        ]
        for text in broken { XCTAssertNil(CoachReply(Data(text.utf8)), text) }
        XCTAssertEqual(CoachReply(Data(Say.calls(Say.fits("a", 45)).utf8)), .calls([.checkSessionFits(workout: "a", minutes: 45)]))
        XCTAssertEqual(
            CoachReply(Data(Say.change("a", version: "e", Say.move("b", to: "sunday"), Say.use("c", "d")).utf8)),
            .answer([.words("a")], CoachChange(
                version: "e", steps: [.move(session: "b", weekday: 6), .useWorkout(session: "c", workout: "d")])))
        XCTAssertEqual(
            CoachReply(Data(Say.answer(Say.remark(.cannotAssess), Say.replace("a", with: "b")).utf8)),
            .answer([.remark(.cannotAssess), .replacement(of: "a", with: "b")], nil))
    }

    func testTheCautionIsForPainDizzinessChestTroubleAndInjury() {
        let cautious = [
            "I have pain in my knee", "My back HURTS", "I felt dizzy", "dizziness again", "My chest feels tight",
            "Pressure on the chest", "I'm injured", "an old injury", "a headache", "I fainted", "My shoulder aches.",
            "Is it a sprain?", "My chest is sore", "a sore chest since Monday",
        ]
        for question in cautious { XCTAssertEqual(CoachEngine.caution(for: question), BlockText.caution, question) }
        let usual = ["How was my chest workout?", "Can I paint on Friday?", "How was my week?", "Is my squat up?", ""]
        for question in usual { XCTAssertNil(CoachEngine.caution(for: question), question) }
    }

    func testAQuestionHasALimit() async throws {
        let athlete = try CoachAthlete(CoachSetup(hasPlan: false))
        let provider = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }])
        for question in ["", " \n", String(repeating: "a", count: 2_001), "pain " + String(repeating: "é", count: 998)] {
            let outcome = await athlete.engine(provider).ask(question)
            XCTAssertEqual(outcome.result, .failed(.badQuestion))
            XCTAssertNil(outcome.caution, "nothing reads a question that is too long")
        }
        var count = await provider.messages.count
        XCTAssertEqual(count, 0)
        let outcome = await athlete.engine(provider).ask("pain " + String(repeating: "a", count: 1_995))
        guard case .answer = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertEqual(outcome.caution, BlockText.caution)
        count = await provider.messages.count
        XCTAssertEqual(count, 1)
        // It goes as it was typed, also what is around it.
        let typed = " \n How was my week?\t\n"
        _ = await athlete.engine(provider).ask(typed)
        let data = await provider.messages.last
        let sent = try JSONDecoder().decode(SentMessage.self, from: try XCTUnwrap(data))
        XCTAssertEqual(sent.question, typed)
        XCTAssertEqual(CoachEngine.caution(for: "pain " + String(repeating: "a", count: 3_995)), BlockText.caution)
        XCTAssertNil(CoachEngine.caution(for: "pain " + String(repeating: "a", count: 3_996)))
    }

    func testAMessageHasALimit() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([.say { _ -> String in Say.calls(Say.block) }])
        let outcome = await athlete.engine(provider, limits: CoachLimits(messageBytes: 1_000)).ask("How was my week?")
        XCTAssertEqual(outcome.result, .failed(.messageTooLarge))
        let count = await provider.messages.count
        XCTAssertEqual(count, 1)
    }

    func testLimitsAreBroughtIntoRange() async throws {
        let low = CoachLimits(rounds: -1, calls: -1, messageBytes: -1, time: .seconds(-1), questionBytes: -1)
        XCTAssertEqual([low.rounds, low.calls, low.messageBytes, low.questionBytes], [1, 0, 0, 0])
        XCTAssertEqual(low.time, .zero)
        let most = Int.max
        let high = CoachLimits(
            rounds: most, calls: most, messageBytes: most, time: .seconds(1_000_000), questionBytes: most)
        XCTAssertEqual([high.rounds, high.calls, high.messageBytes, high.questionBytes], [20, 40, 1_000_000, 4_000])
        XCTAssertEqual(high.time, .seconds(300))
        let usual = CoachLimits()
        XCTAssertEqual([usual.rounds, usual.calls, usual.messageBytes, usual.questionBytes], [8, 12, 64_000, 2_000])
        XCTAssertEqual(usual.time, .seconds(60))

        // At their edges: the last round can have the answer, and no call is one too many.
        let athlete = try CoachAthlete()
        let calling: [ScriptStep] = [
            .say { _ -> String in Say.calls(Say.block) }, .say { _ -> String in Say.answer(Say.words("Well.")) },
        ]
        for (limits, failure) in [
            (CoachLimits(rounds: 2, calls: 1), nil), (CoachLimits(rounds: 1), .tooManyRounds),
            (CoachLimits(calls: 0), .tooManyCalls), (CoachLimits(time: .zero), .timeout),
        ] as [(CoachLimits, CoachFailure?)] {
            let outcome = await athlete.engine(ScriptedProvider(calling), limits: limits).ask("How was my week?")
            if let failure {
                XCTAssertEqual(outcome.result, .failed(failure))
            } else if case .answer = outcome.result {
                continue
            } else {
                XCTFail("\(outcome.result)")
            }
        }
    }

    // MARK: C4

    func testNoToolWritesAnything() throws {
        let athlete = try CoachAthlete()
        let before = try athlete.fingerprint()
        let read = try athlete.read()
        XCTAssertEqual(try athlete.read(), read)
        let block = CoachTools.run(.getTrainingBlock, number: 1, read: read, given: [:])
        XCTAssertFalse(block.facts.isEmpty)
        let place = BlockSessionPlace(day: CoachAthlete.monday.adding(12), index: 0)
        try XCTUnwrap(read.block).check([.takeOut(place)], library: read.library, today: read.today)
        _ = try athlete.facts().draft([.takeOut(place)], of: athlete.blockID, version: 1)
        XCTAssertEqual(try athlete.phone.changeToken(), read.token)
        XCTAssertEqual(try athlete.fingerprint(), before)
        // The fingerprint does see a write.
        try athlete.trainToday()
        XCTAssertNotEqual(try athlete.fingerprint(), before)
    }

    fileprivate static func toFriday(_ sent: SentMessage) throws -> String {
        try Say.change("Like this.", sent, Say.move(try sent.id(.session, sport: .gym, on: "Sat 12 Dec"), to: "friday"))
    }

    /// What an approval needs to make the steps again: the block, its version and the steps.
    func testAProposalKeepsItsStepsAndWhatTheyAreFor() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([
            .say { _ -> String in Say.calls(Say.block) }, .say { sent -> String in try CoachEngineTests.toFriday(sent) },
        ])
        let outcome = await athlete.engine(provider).ask("Move my Saturday workout to Friday.")
        guard case .answer(let answer) = outcome.result, let proposal = answer.proposal else {
            return XCTFail("\(outcome.result)")
        }
        XCTAssertEqual(proposal.blockID, athlete.blockID)
        XCTAssertEqual(proposal.version, 1)
        let place = BlockSessionPlace(day: CoachAthlete.monday.adding(12), index: 0)
        XCTAssertEqual(proposal.steps, [.move(place, toWeekday: 4)])
        let facts = try athlete.facts()
        XCTAssertEqual(proposal.before, facts.block.plan)
        XCTAssertEqual(proposal.draft.basedOn, 1)
        XCTAssertEqual(proposal.workouts.map { details -> UUID in details.id }, [athlete.shortID])
        XCTAssertEqual(try proposal.again(facts), proposal)
    }

    /// The plan names a workout by its ID. What is in it can be edited after the proposal was shown.
    func testAnEditedWorkoutMakesAnotherProposal() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([
            .say { _ -> String in Say.calls(Say.block) },
            .say { sent -> String in
                let saturday = try sent.id(.session, sport: .gym, on: "Sat 12 Dec")
                return try Say.change("This is quicker.", sent, Say.use(saturday, try sent.id(.workout, "Quick")))
            },
        ])
        let outcome = await athlete.engine(provider).ask("Use my quickest full-body workout on Saturday.")
        guard case .answer(let answer) = outcome.result, let proposal = answer.proposal else {
            return XCTFail("\(outcome.result)")
        }
        XCTAssertEqual(
            Set(proposal.workouts.map { details -> UUID in details.id }), [athlete.shortID, athlete.quickID])
        XCTAssertEqual(try proposal.again(try athlete.facts()), proposal)

        // One that the change does not touch.
        try athlete.phone.saveWorkout(WorkoutDetails(id: athlete.armsID, name: "More arms"), nowMs: 30)
        XCTAssertEqual(try proposal.again(try athlete.facts()), proposal)

        var quick = try XCTUnwrap(proposal.workouts.first { details -> Bool in details.id == athlete.quickID })
        for index in quick.lines.indices { quick.lines[index].workingSets = 3 }
        try athlete.phone.saveWorkout(quick, nowMs: 31)
        let again = try proposal.again(try athlete.facts())
        XCTAssertEqual(again.draft, proposal.draft, "still possible, and the same plan")
        XCTAssertNotEqual(again, proposal)
    }

    /// Whatever is stored meanwhile, there is an answer that says so, and no proposal.
    func testAChangeInTheStoreLeavesNoProposal() async throws {
        let steps: [ScriptStep] = [
            .say { _ -> String in Say.calls(Say.block) }, .say { sent -> String in try CoachEngineTests.toFriday(sent) },
        ]
        for change in [CoachEvaluation.logBJJ, CoachEvaluation.approveAgain] {
            let athlete = try CoachAthlete()
            let provider = WatchedProvider(ScriptedProvider(steps), store: athlete.phone, change: change)
            let outcome = await athlete.engine(provider).ask("Move my Saturday workout to Friday.")
            guard case .answer(let answer) = outcome.result else { return XCTFail("\(outcome.result)") }
            XCTAssertTrue(answer.isStale)
            XCTAssertNil(answer.proposal)
            XCTAssertEqual(answer.text, "\(CoachAnswer.staleText) Like this.")
            let count = await provider.messages.count
            XCTAssertEqual(count, 2, "the provider does not hear of it")
        }
    }

    // MARK: C7

    /// Asks in a task of its own. `seen` is also given when that is over: a test then fails instead of waiting for a
    /// message that never comes.
    private func ask(_ engine: CoachEngine, _ seen: Signal) -> Task<CoachOutcome, Never> {
        Task { () -> CoachOutcome in
            let outcome = await engine.ask("How was my week?")
            seen.give()
            return outcome
        }
    }

    func testAWorkoutIsLoggedDuringAndAfterAProviderThatHangs() async throws {
        let athlete = try CoachAthlete()
        let clock = StillClock()
        let hangs = Signal()
        let provider = ScriptedProvider([.hang], onHang: { hangs.give() })
        let engine = athlete.engine(provider, pace: clock.pace)
        let asking = ask(engine, hangs)
        await hangs.wait()
        let started = try athlete.start(day: 9)
        _ = try athlete.log(started, exercise: 0, 32, 8)
        try athlete.sync()
        clock.pass(CoachLimits().time)
        // The provider still hangs, so nothing here waits for it.
        let outcome = await asking.value
        XCTAssertEqual(outcome.result, .failed(.timeout))
        _ = try athlete.log(started, exercise: 1, 62, 5)
        try athlete.finish(started, minutes: 40)
        provider.release.give()
        let workout = try XCTUnwrap(try athlete.read().workouts.first)
        XCTAssertEqual(workout.workoutID, started.workoutID)
        let sets = workout.summary.exercises.flatMap { exercise -> [Int64] in
            exercise.sets.map { set -> Int64 in set.weightGrams }
        }
        XCTAssertEqual(sets, [32_000, 62_000])
    }

    /// A set of a workout that still goes on is no fact of the coach, and moves the token all the same.
    func testASetOfAnActiveWorkoutMakesAnAnswerStale() async throws {
        let athlete = try CoachAthlete()
        let started = try athlete.start(day: 9)
        _ = try athlete.log(started, exercise: 0, 32, 8)
        try athlete.sync()
        _ = try athlete.log(started, exercise: 1, 62, 5)
        let operations = try athlete.watch.pendingOperations()
        XCTAssertEqual(operations.count, 1)
        let provider = WatchedProvider(
            ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }]), store: athlete.phone,
            change: { store -> Void in
                for entry in operations { _ = try store.ingest(entry.operation, nowMs: 50) }
            })
        let outcome = await athlete.engine(provider).ask("How was my week?")
        guard case .answer(let answer) = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertTrue(answer.isStale)
    }

    /// The read has the store's only connection. A set that comes meanwhile waits for it, and is stored.
    func testASetThatComesDuringTheReadIsStored() throws {
        let athlete = try CoachAthlete()
        let started = try athlete.start(day: 9)
        try athlete.sync()
        _ = try athlete.log(started, exercise: 0, 32, 8)
        let entry = try XCTUnwrap(try athlete.watch.pendingOperations().first)
        let phone = athlete.phone
        let comes = DispatchSemaphore(value: 0)
        let isOver = DispatchSemaphore(value: 0)
        let result = Received()
        let nowMs = athlete.nowMs
        let read = try phone.dbQueue.read { db -> CoachRead in
            // The next one that goes to the connection is the set. This read has it.
            athlete.onAccess.set { comes.signal() }
            Thread.detachNewThread {
                result.set(try? phone.ingest(entry.operation, nowMs: 50).disposition)
                // Also if it never went there.
                comes.signal()
                isOver.signal()
            }
            comes.wait()
            let read = try AppDatabase.coachRead(db, timeZone: CoachAthlete.utc, nowMs: nowMs)
            XCTAssertNil(result.value, "it waits")
            XCTAssertEqual(db.totalChangesCount, read.token)
            return read
        }
        isOver.wait()
        athlete.onAccess.set(nil)
        XCTAssertEqual(result.value, .applied)
        XCTAssertNotEqual(try phone.changeToken(), read.token)
        let active = try XCTUnwrap(try phone.phoneStoreRead().workouts.first)
        XCTAssertEqual(active.workoutID, started.workoutID)
        let sets = active.summary.exercises.flatMap { exercise -> [Int64] in
            exercise.sets.map { set -> Int64 in set.weightGrams }
        }
        XCTAssertEqual(sets, [32_000])
    }

    /// A provider that does not stop when it is cancelled gets nothing more before it has ended.
    func testAnEngineHasOneOpenCall() async throws {
        let athlete = try CoachAthlete()
        let clock = StillClock()
        let ended = Signal()
        var pace = clock.pace
        pace.ends = { ended.give() }
        let provider = ScriptedProvider(
            [.hang, .say { _ -> String in Say.answer(Say.words("Well.")) }], onHang: { clock.pass(CoachLimits().time) })
        let reads = Counter()
        let engine = athlete.engine(provider, pace: pace, onClock: { _ = reads.next() })
        let first = await engine.ask("How was my week?")
        guard first.result == .failed(.timeout) else { return XCTFail("\(first.result)") }
        XCTAssertEqual(reads.count, 1)
        let copy = engine
        let second = await copy.ask("How was my week?")
        XCTAssertEqual(second.result, .failed(.busy))
        XCTAssertEqual(reads.count, 1, "nothing is read for it")
        var count = await provider.messages.count
        XCTAssertEqual(count, 1)
        provider.release.give()
        await ended.wait()
        let last = await engine.ask("How was my week?")
        guard case .answer = last.result else { return XCTFail("\(last.result)") }
        count = await provider.messages.count
        XCTAssertEqual(count, 2)
    }

    /// Two that begin together both find the line free. Only one of them can send.
    func testALineThatIsTakenDuringTheReadIsBusy() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }])
        let line = CoachLine()
        let taken = Counter()
        let engine = athlete.engine(provider, line: line, onClock: { () -> Void in
            if line.take() { _ = taken.next() }
        })
        let outcome = await engine.ask("How was my week?")
        XCTAssertEqual(outcome.result, .failed(.busy))
        XCTAssertEqual(taken.count, 1)
        let count = await provider.messages.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(line.isFree, "it is the other one's")
    }

    /// The task of a call is held before it does anything. Meanwhile the conversation is cancelled, or its time runs out.
    func testNothingIsSentAfterTheEnd() async throws {
        let athlete = try CoachAthlete()
        for (isCancelled, failure) in [(true, CoachFailure.cancelled), (false, CoachFailure.timeout)] {
            let clock = StillClock()
            let begun = Signal()
            let goOn = Signal()
            let ended = Signal()
            var pace = clock.pace
            pace.begins = { () -> Void in
                begun.give()
                await goOn.wait()
            }
            pace.ends = { ended.give() }
            let provider = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }])
            let engine = athlete.engine(provider, pace: pace)
            let asking = ask(engine, begun)
            await begun.wait()
            if isCancelled { asking.cancel() } else { clock.pass(CoachLimits().time) }
            let outcome = await asking.value
            guard outcome.result == .failed(failure) else { return XCTFail("\(outcome.result)") }
            goOn.give()
            await ended.wait()
            var count = await provider.messages.count
            XCTAssertEqual(count, 0, "\(failure)")
            // And there is room for the next question.
            let next = await engine.ask("How was my week?")
            guard case .answer = next.result else { return XCTFail("\(next.result)") }
            count = await provider.messages.count
            XCTAssertEqual(count, 1)
        }
    }

    /// The clock is asked for the read and once more at the end. There the task is cancelled, or the time runs out.
    func testTheEndIsLookedAtAfterTheLastCheck() async throws {
        let athlete = try CoachAthlete()
        for (isCancelled, failure) in [(true, CoachFailure.cancelled), (false, CoachFailure.timeout)] {
            let clock = StillClock()
            let asked = Counter()
            let provider = ScriptedProvider([
                .say { _ -> String in Say.calls(Say.block) }, .say { sent -> String in try CoachEngineTests.toFriday(sent) },
            ])
            let engine = athlete.engine(provider, pace: clock.pace, onClock: { () -> Void in
                guard asked.next() == 2 else { return }
                if isCancelled {
                    withUnsafeCurrentTask { task -> Void in task?.cancel() }
                } else {
                    clock.pass(CoachLimits().time)
                }
            })
            let asking = Task { await engine.ask("Move my Saturday workout to Friday.") }
            let outcome = await asking.value
            XCTAssertEqual(outcome.result, .failed(failure))
            XCTAssertEqual(asked.count, 2, "it came to the end")
            let count = await provider.messages.count
            XCTAssertEqual(count, 2)
        }
    }

    /// The provider still hangs when the outcome is there.
    func testACancelledConversationEndsAtOnce() async throws {
        let athlete = try CoachAthlete()
        let hangs = Signal()
        let provider = ScriptedProvider([.hang], onHang: { hangs.give() })
        let engine = athlete.engine(provider, pace: StillClock().pace)
        let asking = ask(engine, hangs)
        await hangs.wait()
        asking.cancel()
        let outcome = await asking.value
        XCTAssertEqual(outcome.result, .failed(.cancelled))
        provider.release.give()
    }

    func testAClosedStoreIsAValueToo() async throws {
        let athlete = try CoachAthlete()
        athlete.phone.dbQueue.close()
        let provider = ScriptedProvider([.say { _ -> String in Say.calls(Say.block) }])
        let outcome = await athlete.engine(provider).ask("How was my week?")
        XCTAssertEqual(outcome.result, .failed(.storeNotRead))
    }

    /// F5-04b, CC-T5: every error of a provider is a failure the engine knows, with nothing to show or approve.
    func testEveryProviderErrorIsAFailure() async throws {
        let athlete = try CoachAthlete()
        let expected: [(error: CoachProviderError, failure: CoachFailure)] = [
            (.refusedKey, .refusedKey), (.rateLimited, .rateLimited), (.unavailable, .unavailable),
            (.declined, .declined), (.tooLong, .messageTooLarge), (.noAnswer, .noAnswer),
        ]
        for item in expected {
            let provider = ScriptedProvider([.fail(item.error)])
            let outcome = await athlete.engine(provider).ask("How was my week?")
            XCTAssertEqual(outcome.result, .failed(item.failure), "\(item.error)")
            let messages = await provider.messages
            XCTAssertEqual(messages.count, 1, "asked once, never again")
        }
    }

    func testAnotherDayMakesAnAnswerStale() async throws {
        let athlete = try CoachAthlete()
        let clock = SteppingClock([athlete.nowMs, athlete.nowMs + 86_400_000])
        let provider = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well done.")) }])
        let engine = CoachEngine(
            store: athlete.phone, provider: provider, policy: .forTests, timeZone: { CoachAthlete.utc },
            nowMs: { clock.next() })
        let outcome = await engine.ask("How was my week?")
        guard case .answer(let answer) = outcome.result else { return XCTFail("\(outcome.result)") }
        XCTAssertTrue(answer.isStale)
        XCTAssertEqual(answer.text, "\(CoachAnswer.staleText) Well done.")
    }

    // MARK: T1

    private var package: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL
    }

    private func swiftFiles(_ folder: URL) throws -> [URL] {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        return paths.filter { path -> Bool in path.hasSuffix(".swift") }
            .map { path -> URL in folder.appendingPathComponent(path) }
    }

    private func imports(_ file: URL) throws -> [String] {
        try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { line -> String in String(line) }
            .filter { line -> Bool in line.split(separator: " ").contains("import") && !line.hasPrefix("//") }
    }

    /// Swift code without its comments. Two slashes in a string are no comment.
    private func withoutComments(_ code: String) -> String {
        var kept = ""
        var rest = Substring(code)
        var isInString = false
        while let sign = rest.first {
            if !isInString, rest.hasPrefix("//") {
                rest = rest.drop { next -> Bool in next != "\n" }
            } else if !isInString, rest.hasPrefix("/*") {
                let parts = rest.components(separatedBy: "*/")
                rest = Substring(parts.dropFirst().joined(separator: "*/"))
            } else {
                if sign == "\"" { isInString.toggle() }
                kept.append(sign)
                rest = rest.dropFirst()
            }
        }
        return kept
    }

    private func manifest() throws -> String {
        withoutComments(try String(contentsOf: package.appendingPathComponent("Package.swift"), encoding: .utf8))
    }

    func testCommentsAreTakenAway() throws {
        let code = "a(\"https://b\"), // c \"d\"\n/* e\n*/ f /* g */ // h"
        XCTAssertEqual(withoutComments(code), "a(\"https://b\"), \n f  ")
        XCTAssertTrue(try manifest().contains("https://github.com/groue/GRDB.swift.git"))
    }

    private var root: URL { package.appendingPathComponent("../..").standardizedFileURL }

    /// The iPhone app's own sources, and those it shares with the watch app.
    private func phoneFiles() throws -> [URL] {
        let files = try ["iOS", "Shared"].flatMap { name -> [URL] in
            try swiftFiles(root.appendingPathComponent("Apps/\(name)"))
        }
        XCTAssertGreaterThan(files.count, 20)
        return files
    }

    func testOnlyTheiPhoneAppLinksTheCoach() throws {
        let manifest = try self.manifest()
        XCTAssertTrue(manifest.contains(".library(name: \"TrainingCoach\", targets: [\"TrainingCoach\"])"))
        XCTAssertEqual(manifest.components(separatedBy: "targets: [\"TrainingCoach\"").count, 2, "in no other product")
        XCTAssertTrue(manifest.contains(".library(name: \"CoachClaude\", targets: [\"CoachClaude\"])"))
        XCTAssertEqual(manifest.components(separatedBy: "targets: [\"CoachClaude\"").count, 2, "in no other product")

        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let halves = project.components(separatedBy: "\n  HybridWatch:\n")
        XCTAssertEqual(halves.count, 2)
        let phone = try XCTUnwrap(halves[0].components(separatedBy: "\n  Hybrid:\n").last)
        XCTAssertTrue(phone.contains("platform: iOS"))
        XCTAssertTrue(phone.contains("product: TrainingCoach\n"))
        XCTAssertTrue(phone.contains("product: CoachClaude\n"))
        XCTAssertTrue(halves[1].contains("platform: watchOS"))
        XCTAssertTrue(halves[1].contains("product: TrainingSession"))
        XCTAssertFalse(halves[1].contains("TrainingCoach"))
        XCTAssertFalse(halves[1].contains("CoachClaude"))

        // A product can have more than one target, and each of them brings others.
        var members: [String: [String]] = [:]
        for part in manifest.components(separatedBy: ".library(").dropFirst() {
            let names = quoted(try XCTUnwrap(part.components(separatedBy: "]").first))
            let name = try XCTUnwrap(names.first)
            members[name] = Array(names.dropFirst())
        }
        let products = halves[1].components(separatedBy: "product: ").dropFirst().map { part -> String in
            String(part.prefix { sign -> Bool in sign.isLetter })
        }
        XCTAssertEqual(Set(products), ["TrainingStore", "TrainingSync", "TrainingSession"])
        for product in products {
            let targets = try XCTUnwrap(members[product], product)
            XCTAssertTrue(targets.contains(product))
            let reached = try self.reached(from: Set(targets))
            XCTAssertFalse(reached.contains("TrainingCoach"), product)
            XCTAssertFalse(reached.contains("CoachClaude"), product)
        }

        let apps = try ["Shared", "watchOS"].flatMap { name -> [URL] in
            try swiftFiles(root.appendingPathComponent("Apps/\(name)"))
        }
        let rest = try ["TrainingStore", "TrainingSync", "TrainingSession"].flatMap { name -> [URL] in
            try swiftFiles(package.appendingPathComponent("Sources/\(name)"))
        }
        XCTAssertGreaterThan(apps.count, 5)
        for file in apps + rest {
            let found = try imports(file).filter { line -> Bool in
                line.contains("TrainingCoach") || line.contains("CoachClaude")
            }
            XCTAssertEqual(found, [], file.lastPathComponent)
        }
    }

    /// F5-04b: the app's provider is Claude, and it is named in this one place (CC-T1).
    func testTheAppAsksClaude() throws {
        let source = withoutComments(
            try String(contentsOf: root.appendingPathComponent("Apps/iOS/CoachSource.swift"), encoding: .utf8))
        let lines = source.split(separator: "\n").map { line -> String in line.trimmingCharacters(in: .whitespaces) }
            .filter { line -> Bool in !line.isEmpty }
        XCTAssertEqual(lines, [
            "import CoachClaude", "import TrainingCoach", "enum CoachSource {",
            "static func provider() -> (any CoachPaidProvider)? { ClaudeProvider() }", "}",
        ])
        // No other file of the app names one, and nothing in the coach's own module is one.
        for file in try phoneFiles() where file.lastPathComponent != "CoachSource.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for name in [
                "CoachPaidProvider", "CoachPaidCall", "CoachProvider ", "CoachProviderInfo(", "CoachClaude", "Claude",
            ] {
                XCTAssertFalse(text.contains(name), "\(name) in \(file.lastPathComponent)")
            }
        }
        for file in try swiftFiles(package.appendingPathComponent("Sources/TrainingCoach")) {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains(": CoachPaidProvider {"), file.lastPathComponent)
        }
        // Without one there is no model, and so no tab.
        let model = try String(contentsOf: root.appendingPathComponent("Apps/iOS/CoachModel.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains("guard let provider = CoachSource.provider(),"))
        let app = try String(contentsOf: root.appendingPathComponent("Apps/iOS/HybridApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("if let coach = CoachModel.shared {\n                Tab(\"Coach\""))
    }

    func testTheiPhoneAppHasNoNetwork() throws {
        // F5-04b: the app reaches the network only through CoachClaude, whose own test reads its sources.
        let allowed: Set<String> = [
            "Charts", "CoachClaude", "Foundation", "HealthKit", "Security", "SwiftUI", "TrainingCoach",
            "TrainingSession", "TrainingStore", "TrainingSync", "UIKit", "UniformTypeIdentifiers", "WatchConnectivity",
            "WatchKit", "WorkoutKit",
        ]
        let names = [
            "URLSession", "URLRequest", "URLConnection", "URL(string", "NWConnection", "CFSocket", "CFStream", "CFHTTP",
            "InputStream", "http:", "https:", "AsyncImage", "WebView", "SafariView", "openURL",
        ]
        for file in try phoneFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") {
                let words = line.split(separator: " ")
                guard words.count > 1, words[0] == "import" || (words[0].hasPrefix("@") && words[1] == "import"),
                      let module = words.last
                else { continue }
                XCTAssertTrue(allowed.contains(String(module)), "\(module) in \(file.lastPathComponent)")
            }
            for name in names { XCTAssertFalse(text.contains(name), "\(name) in \(file.lastPathComponent)") }
        }
    }

    // MARK: T8 and T9, in the app

    /// The key is readable on this phone alone, while it is unlocked. It is typed into a secure field, and only the
    /// Keychain's code takes it apart.
    func testTheAppKeepsTheKeyToItself() throws {
        let vault = try String(
            contentsOf: root.appendingPathComponent("Apps/iOS/KeychainCoachVault.swift"), encoding: .utf8)
        XCTAssertTrue(vault.contains("item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly\n"))
        XCTAssertTrue(vault.contains("kSecAttrSynchronizable: false,\n"))
        let views = try String(contentsOf: root.appendingPathComponent("Apps/iOS/CoachViews.swift"), encoding: .utf8)
        XCTAssertTrue(views.contains("SecureField(CoachText.key, text: $typed)"))
        XCTAssertEqual(views.components(separatedBy: "$typed").count, 2, "in no other field")
        XCTAssertTrue(views.contains(".onDisappear { typed = \"\" }\n"))
        XCTAssertTrue(views.contains("if phase == .background { typed = \"\" }\n"))
        // A key that works is not taken away before the new one is there.
        XCTAssertTrue(vault.contains("= SecItemUpdate(Self.item as CFDictionary, value as CFDictionary)\n"))
        XCTAssertEqual(vault.components(separatedBy: "remove()").count, 2, "saving does not remove")
        for file in try phoneFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            let count = text.components(separatedBy: ".reveal()").count - 1
            XCTAssertEqual(count, file.lastPathComponent == "KeychainCoachVault.swift" ? 1 : 0, file.lastPathComponent)
        }
        for file in try swiftFiles(package.appendingPathComponent("Sources/TrainingCoach")) {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(".reveal()"), file.lastPathComponent)
        }
    }

    /// The review approves what it shows, and nothing that is no longer offered.
    func testTheReviewApprovesWhatItShows() throws {
        let views = try String(contentsOf: root.appendingPathComponent("Apps/iOS/CoachViews.swift"), encoding: .utf8)
        XCTAssertTrue(views.contains("isEnabled: coach.screen.canApprove(proposal.id),\n"))
        XCTAssertTrue(views.contains("switch coach.approve(proposal.id) {\n"))
        XCTAssertTrue(views.contains("exchange: exchange, proposal: coach.screen.proposal,"))
    }

    /// Only a fact is bold. For VoiceOver each piece is an element with its source.
    func testTheAppDrawsWordsAndFactsApart() throws {
        let views = try String(contentsOf: root.appendingPathComponent("Apps/iOS/CoachViews.swift"), encoding: .utf8)
        XCTAssertTrue(views.contains("case .ai: return text.foregroundStyle(Theme.quiet)\n"))
        XCTAssertTrue(views.contains("case .record: return text.bold().foregroundStyle(Theme.yours)\n"))
        XCTAssertEqual(views.components(separatedBy: ".bold()").count, 2)
        XCTAssertTrue(views.contains("ForEach(Array(reply.spoken.enumerated())"))
        XCTAssertTrue(views.contains(".accessibilityLabel(part.voice.rawValue)\n"))
        XCTAssertTrue(views.contains(".accessibilityValue(part.text)\n"))
    }

    /// What is between quotes.
    private func quoted(_ text: String) -> [String] {
        text.components(separatedBy: "\"").enumerated().filter { item -> Bool in item.offset % 2 == 1 }
            .map { item -> String in item.element }
    }

    /// What each target of the package depends on.
    private func links() throws -> [String: Set<String>] {
        let manifest = try self.manifest()
        let tail = try XCTUnwrap(manifest.components(separatedBy: "    targets: [").last)
        var links: [String: Set<String>] = [:]
        for part in tail.components(separatedBy: ".target(").dropFirst() {
            let target = part.components(separatedBy: ".testTarget(")[0]
            let names = quoted(target)
            let name = try XCTUnwrap(names.first)
            links[name] = Set(names.dropFirst())
        }
        return links
    }

    private func reached(from targets: Set<String>) throws -> Set<String> {
        let links = try self.links()
        var reached = targets
        for _ in links {
            for name in reached { reached.formUnion(links[name] ?? []) }
        }
        return reached
    }

    /// Also not through another target.
    func testNoOtherTargetReachesTheCoach() throws {
        let links = try self.links()
        XCTAssertEqual(
            Set(links.keys), ["TrainingStore", "TrainingSync", "TrainingSession", "TrainingCoach", "CoachClaude"])
        XCTAssertEqual(links["TrainingCoach"], ["TrainingSession", "TrainingStore"])
        XCTAssertEqual(links["CoachClaude"], ["TrainingCoach"])
        let reached = try self.reached(from: ["TrainingStore", "TrainingSync", "TrainingSession"])
        XCTAssertTrue(reached.contains("GRDB"), "the links are followed")
        XCTAssertFalse(reached.contains("TrainingCoach"))
        XCTAssertFalse(reached.contains("CoachClaude"))
        XCTAssertFalse(try self.reached(from: ["TrainingCoach"]).contains("CoachClaude"))
    }

    func testTheCoachHasNoNetwork() throws {
        let files = try swiftFiles(package.appendingPathComponent("Sources/TrainingCoach"))
        XCTAssertGreaterThanOrEqual(files.count, 13)
        let allowed: Set<String> = ["import Foundation", "import TrainingSession", "import TrainingStore"]
        for file in files {
            XCTAssertTrue(Set(try imports(file)).isSubset(of: allowed), file.lastPathComponent)
            let text = try String(contentsOf: file, encoding: .utf8)
            // Foundation has these on Apple's systems without another import.
            for name in ["URLSession", "URLRequest", "URL(", "NWConnection", "CFSocket", "contentsOf:", "Process("] {
                XCTAssertFalse(text.contains(name), "\(name) in \(file.lastPathComponent)")
            }
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var last = 0

    /// From 1.
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        last += 1
        return last
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return last
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: OperationDisposition?

    func set(_ value: OperationDisposition?) {
        lock.lock()
        defer { lock.unlock() }
        stored = value
    }

    var value: OperationDisposition? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Gives each time once, the last one again and again.
private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Int64]

    init(_ times: [Int64]) {
        self.times = times
    }

    func next() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return times.count > 1 ? times.removeFirst() : times[0]
    }
}
