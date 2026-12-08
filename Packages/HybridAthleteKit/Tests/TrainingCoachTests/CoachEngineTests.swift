import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// C3, C4, C7 and C9: what an answer can say, and what a provider can do to the app.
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
            ],
            .date: ["On Friday", "in december", "yesterday", "Do it tomorrow.", "on fridays"],
            .name: ["Your bench is up", "More squats", "Ask Robin", "The Short was", "with dumbbells", "It was OKAY"],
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
            .diagnosis: ["You have tendinitis.", "It is a sprain.", "Train through the pain.", "You are overtraining."],
            .risk: ["The risk is low.", "It is safe.", "That is dangerous."],
            .readiness: ["You are ready.", "You have recovered.", "Your fatigue is high.", "You are well rested."],
        ]
        for (reason, texts) in refused {
            for text in texts { XCTAssertEqual(problem(text), reason, text) }
        }
        XCTAssertNil(problem("You already planned it."))
    }

    func testWordsAreCheckedAsTheyAreShown() {
        XCTAssertEqual(CoachWords.problem([.words("thir"), .words("teen")]), .figure)
        XCTAssertEqual(CoachWords.problem([.words("due"), .words(" to"), .words(" that")]), .cause)
        // A fact is no part of a word beside it, and a sign before it would change it.
        XCTAssertNil(CoachWords.problem([.words("fif"), .fact("a"), .words("teen")]))
        XCTAssertEqual(CoachWords.problem([.words("up -"), .fact("a")]), .signs)
        let parts: [CoachPart] = [.words("From"), .fact("a"), .words("to ("), .fact("b"), .fact("c"), .words("). Well done")]
        XCTAssertEqual(CoachWords.join(parts) { id -> String in id }, "From a to (b c). Well done")
    }

    func testACapitalIsANameUnlessASentenceBegins() {
        XCTAssertNil(CoachWords.problem([.fact("a"), .words(". It went up.")]))
        XCTAssertEqual(CoachWords.problem([.fact("a"), .words("It went up.")]), .name)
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

    func testAReplyWithAnythingElseIsBroken() {
        let broken = [
            "", "[]", "{}", "null", "{\"answer\":[]", "{\"answer\":\"well\"}", "{\"answer\":[{\"words\":\"a\",\"fact\":\"b\"}]}",
            "{\"answer\":[{\"text\":\"a\"}]}", "{\"answer\":[],\"calls\":[]}", "{\"calls\":[{\"tool\":\"sql\"}]}",
            "{\"calls\":[{\"tool\":\"get_training_block\",\"weeks\":1}]}", "{\"calls\":[{\"tool\":\"get_training_summary\"}]}",
            "{\"calls\":[{\"tool\":\"get_training_summary\",\"weeks\":\"4\"}]}", "{\"answer\":[],\"approve\":true}",
            "{\"answer\":[],\"change\":{\"version\":1,\"steps\":[{\"do\":\"add\",\"session\":\"a\"}]}}",
            "{\"answer\":[],\"change\":{\"version\":1,\"steps\":[{\"do\":\"move\",\"session\":\"a\",\"weekday\":\"8\"}]}}",
            "{\"answer\":[],\"change\":{\"version\":1,\"steps\":[{\"do\":\"take_out\",\"session\":\"a\",\"minutes\":9}]}}",
            "{\"answer\":[],\"change\":{\"steps\":[]}}", "{\"answer\":[],\"change\":null}",
        ]
        for text in broken { XCTAssertNil(CoachReply(Data(text.utf8)), text) }
        XCTAssertEqual(CoachReply(Data(Say.calls(Say.fits("a", 45)).utf8)), .calls([.checkSessionFits(workout: "a", minutes: 45)]))
        XCTAssertEqual(
            CoachReply(Data(Say.change("a", version: 2, Say.move("b", to: "sunday"), Say.use("c", "d")).utf8)),
            .answer([.words("a")], CoachChange(
                version: 2, steps: [.move(session: "b", weekday: 6), .useWorkout(session: "c", workout: "d")])))
    }

    func testTheCautionIsForPainDizzinessChestTroubleAndInjury() {
        let cautious = [
            "I have pain in my knee", "My back HURTS", "I felt dizzy", "dizziness again", "My chest feels tight",
            "Pressure on the chest", "I'm injured", "an old injury", "a headache", "I fainted", "My shoulder aches.",
            "Is it a sprain?",
        ]
        for question in cautious { XCTAssertEqual(CoachEngine.caution(for: question), BlockText.caution, question) }
        let usual = ["How was my chest workout?", "Can I paint on Friday?", "How was my week?", "Is my squat up?", ""]
        for question in usual { XCTAssertNil(CoachEngine.caution(for: question), question) }
    }

    func testAQuestionHasALimit() async throws {
        let athlete = try CoachAthlete(CoachSetup(hasPlan: false))
        let provider = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }])
        for question in ["", " \n", String(repeating: "a", count: 2_001)] {
            let outcome = await athlete.engine(provider).ask(question)
            XCTAssertEqual(outcome.result, .failed(.badQuestion))
        }
        let count = await provider.messages.count
        XCTAssertEqual(count, 0)
    }

    func testAMessageHasALimit() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([.say { _ -> String in Say.calls(Say.block) }])
        var limits = CoachLimits()
        limits.messageBytes = 1_000
        let outcome = await athlete.engine(provider, limits: limits).ask("How was my week?")
        XCTAssertEqual(outcome.result, .failed(.messageTooLarge))
        let count = await provider.messages.count
        XCTAssertEqual(count, 1)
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
        _ = try XCTUnwrap(read.block).draft([.takeOut(place)], version: 1)
        XCTAssertEqual(try athlete.fingerprint(), before)
        // The fingerprint does see a write.
        try athlete.trainToday()
        XCTAssertNotEqual(try athlete.fingerprint(), before)
    }

    // MARK: C7

    private func waitForMessage(_ provider: ScriptedProvider) async throws {
        for _ in 0..<500 {
            if await provider.messages.count == 1 { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("no message")
    }

    func testAWorkoutIsLoggedDuringAndAfterAProviderThatHangs() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([.hang])
        let engine = athlete.engine(provider, limits: CoachEvaluation.quick)
        let began = ContinuousClock.now
        let asking = Task { await engine.ask("How was my week?") }
        try await waitForMessage(provider)
        let started = try athlete.start(day: 9)
        _ = try athlete.log(started, exercise: 0, 32, 8)
        try athlete.sync()
        let outcome = await asking.value
        XCTAssertEqual(outcome.result, .failed(.timeout))
        XCTAssertLessThan(began.duration(to: .now), .milliseconds(2_800), "it waited for the provider")
        _ = try athlete.log(started, exercise: 1, 62, 5)
        try athlete.finish(started, minutes: 40)
        let workout = try XCTUnwrap(try athlete.read().workouts.first)
        XCTAssertEqual(workout.workoutID, started.workoutID)
        let sets = workout.summary.exercises.flatMap { exercise -> [Int64] in
            exercise.sets.map { set -> Int64 in set.weightGrams }
        }
        XCTAssertEqual(sets, [32_000, 62_000])
    }

    func testACancelledConversationEndsAtOnce() async throws {
        let athlete = try CoachAthlete()
        let provider = ScriptedProvider([.hang])
        let engine = athlete.engine(provider)
        let began = ContinuousClock.now
        let asking = Task { await engine.ask("How was my week?") }
        try await waitForMessage(provider)
        asking.cancel()
        let outcome = await asking.value
        XCTAssertEqual(outcome.result, .failed(.cancelled))
        XCTAssertLessThan(began.duration(to: .now), .milliseconds(2_800), "it waited for the provider")
    }

    func testAClosedStoreIsAValueToo() async throws {
        let athlete = try CoachAthlete()
        athlete.phone.dbQueue.close()
        let provider = ScriptedProvider([.say { _ -> String in Say.calls(Say.block) }])
        let outcome = await athlete.engine(provider).ask("How was my week?")
        XCTAssertEqual(outcome.result, .failed(.storeNotRead))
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

    // MARK: C9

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

    func testNoAppCanLinkTheCoach() throws {
        let manifest = try String(contentsOf: package.appendingPathComponent("Package.swift"), encoding: .utf8)
        let tail = try XCTUnwrap(manifest.components(separatedBy: "products: [").last)
        let products = try XCTUnwrap(tail.components(separatedBy: "dependencies:").first)
        XCTAssertTrue(products.contains("TrainingStore"))
        XCTAssertFalse(products.contains("TrainingCoach"), "it is no product")
        XCTAssertTrue(manifest.contains("name: \"TrainingCoach\""))

        let root = package.appendingPathComponent("../..").standardizedFileURL
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(project.contains("product: TrainingStore"))
        XCTAssertFalse(project.contains("TrainingCoach"))
        let apps = try swiftFiles(root.appendingPathComponent("Apps"))
        let rest = try ["TrainingStore", "TrainingSync", "TrainingSession"].flatMap { name -> [URL] in
            try swiftFiles(package.appendingPathComponent("Sources/\(name)"))
        }
        XCTAssertGreaterThan(apps.count, 5)
        for file in apps + rest {
            let found = try imports(file).filter { line -> Bool in line.contains("TrainingCoach") }
            XCTAssertEqual(found, [], file.lastPathComponent)
        }
    }

    func testTheCoachHasNoNetwork() throws {
        let files = try swiftFiles(package.appendingPathComponent("Sources/TrainingCoach"))
        XCTAssertGreaterThanOrEqual(files.count, 6)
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
