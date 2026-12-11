import Foundation
import GRDB
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// T3, T6, T7, T9 and T10: the Coach tab as a value, and the approval of what it proposes.
final class CoachScreenTests: XCTestCase {
    private static let question = "How was my week?"
    private static let cautious = "My elbow hurts. Move my Saturday workout to Friday."

    /// Set up, with a question in the field.
    private func readyScreen(_ question: String = CoachScreenTests.question) -> CoachScreen {
        var screen = CoachScreen(
            provider: CoachProviderInfo(id: "made-up", name: "Made-up AI"),
            access: CoachAccessState(step: .ready, spent: .zero, limit: CoachPhone.limit, canTurnOff: true))
        screen.question = question
        return screen
    }

    private func answer(_ parts: [CoachAnswerPart], _ proposal: CoachProposal? = nil, isStale: Bool = false) -> CoachOutcome {
        let pieces = parts.map { part -> CoachWords.Piece in
            if case .words(let words) = part { return CoachWords.Piece(isWords: true, text: words) }
            return CoachWords.Piece(isWords: false, text: part.text)
        }
        return CoachOutcome(
            caution: nil,
            result: .answer(CoachAnswer(
                parts: parts, text: CoachWords.join(pieces), proposal: proposal, isStale: isStale)))
    }

    private func versions(_ athlete: CoachAthlete) throws -> [BlockVersion] {
        try athlete.phone.dbQueue.read { db -> [BlockVersion] in try BlockRecords.blocks(db).first?.versions ?? [] }
    }

    // MARK: Asking

    func testOneQuestionAtATime() {
        var screen = readyScreen("")
        XCTAssertEqual(screen.examples, CoachText.examples)
        XCTAssertFalse(screen.canAsk)
        XCTAssertNil(screen.ask())
        screen.question = "  \n"
        XCTAssertNil(screen.ask())
        screen.question = Self.question
        XCTAssertEqual(screen.examples, [])
        XCTAssertTrue(screen.canAsk)
        XCTAssertEqual(screen.ask()?.question, Self.question)
        XCTAssertTrue(screen.isAsking)
        XCTAssertNil(screen.ask(), "the first one is open")
        screen.question = ""
        XCTAssertEqual(screen.examples, [])
    }

    func testAnAnswerMakesRoomForTheNextQuestion() throws {
        var screen = readyScreen()
        let asked = try XCTUnwrap(screen.ask())
        screen.arrived(answer([.words("Well.")]), for: asked.id)
        XCTAssertFalse(screen.isAsking)
        XCTAssertEqual(screen.question, "")
        XCTAssertEqual(screen.exchange?.question, Self.question)
        XCTAssertEqual(screen.exchange?.reply?.parts, [CoachShownPart(voice: .ai, text: "Well.")])
        XCTAssertNil(screen.exchange?.reply?.note)
        screen.question = "And the week before?"
        let next = try XCTUnwrap(screen.ask())
        XCTAssertNotEqual(next.id, asked.id)
        XCTAssertEqual(next.question, "And the week before?", "nothing of the first one")
        XCTAssertNil(screen.exchange?.reply)
    }

    /// A remark that asks something back, a failure or old records: the owner completes the question or asks it again.
    func testTheQuestionStaysUntilItIsAnswered() throws {
        let cases: [(outcome: CoachOutcome, stays: Bool)] = [
            (answer([.remark(.whichExercise)]), true), (answer([.words("Well."), .remark(.whichPeriod)]), true),
            (answer([.remark(.howManyMinutes)]), true), (answer([.remark(.cannotAssess)]), false),
            (answer([.words("Well.")], isStale: true), true),
            (CoachOutcome(caution: nil, result: .failed(.timeout)), true),
            (CoachOutcome(caution: nil, result: .noAnswer(.refused(.figure))), true),
        ]
        for item in cases {
            var screen = readyScreen()
            let asked = try XCTUnwrap(screen.ask())
            screen.arrived(item.outcome, for: asked.id)
            XCTAssertEqual(screen.question, item.stays ? Self.question : "", "\(item.outcome)")
            XCTAssertFalse(screen.isAsking)
        }
    }

    func testStopKeepsTheQuestion() throws {
        var screen = readyScreen()
        let asked = try XCTUnwrap(screen.ask())
        screen.stop()
        XCTAssertNil(screen.exchange)
        XCTAssertEqual(screen.question, Self.question)
        screen.arrived(answer([.words("Well.")]), for: asked.id)
        XCTAssertNil(screen.exchange, "it was stopped")
        let next = try XCTUnwrap(screen.ask())
        screen.arrived(answer([.words("Well.")]), for: asked.id)
        XCTAssertTrue(screen.isAsking, "that was the answer to the first one")
        screen.arrived(answer([.words("Well.")]), for: next.id)
        screen.stop()
        XCTAssertNotNil(screen.exchange?.reply, "there is nothing to stop any more")
    }

    /// T3.
    func testNothingIsShownAfterTurningOff() throws {
        var screen = readyScreen()
        let asked = try XCTUnwrap(screen.ask())
        screen.turnOff()
        screen.arrived(answer([.words("Well.")]), for: asked.id)
        XCTAssertNil(screen.exchange)
        XCTAssertEqual(screen.question, "")
        // On again, with another question.
        screen.question = "What is planned?"
        let next = try XCTUnwrap(screen.ask())
        screen.arrived(answer([.words("Well.")]), for: asked.id)
        XCTAssertNil(screen.exchange?.reply)
        screen.arrived(answer([.words("Well.")]), for: next.id)
        XCTAssertNotNil(screen.exchange?.reply)
        screen.turnOff()
        XCTAssertNil(screen.exchange, "an answer goes too")
    }

    // MARK: Words of the app

    /// With another text the owner has to be asked again, so the two change together.
    func testTheConsentTextHasItsVersion() {
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        let text = [CoachText.recipient(info), CoachText.sentTitle] + CoachText.sent + [CoachText.neverTitle]
            + CoachText.never + [CoachText.hint, CoachText.allow]
        XCTAssertEqual(text, [
            "Goes to Made-up AI, an AI service", "Sent", "Your plan", "Your gym and BJJ logs",
            "Your question, goal and names exactly as typed, also about health", "Never sent from your records",
            "Apple Health, runs and heart rate, unless you turn on Runs and workout summaries", "BJJ notes",
            "Your plan can still hint that you run, for example by the day a change begins or by what counts as done.",
            "Allow",
        ])
        XCTAssertEqual(CoachText.consentVersion, 2)
        XCTAssertEqual(
            CoachText.keyMeaning(info), "Kept on this phone. Only used to sign in to Made-up AI. Never shown again.")
        XCTAssertEqual(CoachDesk.policy, .forTests, "one consent is for everything that can be allowed")
    }

    func testEveryFailureHasOneShortSentence() {
        var texts = CoachFailure.allCases.map { failure -> String in CoachText.problem(failure) }
        texts.append(CoachText.problem(.refused(.figure)))
        texts.append(CoachText.problem(.changeDoesNotFit(.touchesTraining)))
        for text in texts {
            XCTAssertLessThanOrEqual(text.count, 80, text)
            XCTAssertTrue(text.hasSuffix("."), text)
        }
        // The three that were too large have the same one.
        XCTAssertEqual(Set(texts).count, texts.count - 2)
    }

    func testTheBudget() {
        func text(_ spent: Int64, _ limit: Int64?) -> String {
            CoachText.budget(CoachAccessState(
                step: .ready, spent: CoachMoney(millionths: spent),
                limit: limit.map { amount -> CoachMoney in CoachMoney(millionths: amount) }, canTurnOff: true))
        }
        XCTAssertEqual(text(0, nil), "You can ask once there is a limit.")
        XCTAssertEqual(text(31_000, 5_000_000), "$0.04 of $5 this month")
        XCTAssertEqual(text(5_000_000, 5_000_000), "Limit reached this month")
    }

    // MARK: T7

    /// The caution is there before anything is sent, also without a set-up.
    func testTheCautionIsShownAtOnce() throws {
        var off = CoachScreen(
            provider: CoachProviderInfo(id: "made-up", name: "Made-up AI"),
            access: CoachAccessState(step: .consent, spent: .zero, limit: nil, canTurnOff: false))
        off.question = Self.cautious
        XCTAssertEqual(off.caution, BlockText.caution)
        XCTAssertNil(off.ask())
        var screen = readyScreen(Self.cautious)
        XCTAssertEqual(screen.caution, BlockText.caution)
        XCTAssertEqual(try XCTUnwrap(screen.ask()).caution, BlockText.caution)
        XCTAssertNil(screen.caution, "once")
        XCTAssertNil(readyScreen().caution)
    }

    /// The engine takes no change after a caution. Whatever it would give, the screen has none either.
    func testAfterACautionThereIsNothingToApprove() async throws {
        let phone = try CoachPhone()
        let found = try await phone.askForChange().proposal
        let proposal = try XCTUnwrap(found)
        let outcome = answer([.words("Like this.")], proposal)
        for (question, isOffered) in [(Self.question, true), (Self.cautious, false)] {
            var screen = readyScreen(question)
            let asked = try XCTUnwrap(screen.ask())
            screen.arrived(outcome, for: asked.id)
            XCTAssertEqual(screen.exchange?.reply?.proposal != nil, isOffered)
            XCTAssertEqual(screen.canApprove(proposal.id), isOffered)
            guard !isOffered else { continue }
            let before = try phone.athlete.fingerprint()
            XCTAssertEqual(
                screen.approve(proposal.id, on: phone.athlete.phone, now: phone.now()), .refused(CoachText.changed))
            XCTAssertEqual(try phone.athlete.fingerprint(), before)
        }
        let asked = try await phone.ask(Self.cautious, [
            .say { _ -> String in Say.calls(Say.block) },
            .say { sent -> String in
                let saturday = try sent.id(.session, sport: .gym, on: "Sat 12 Dec")
                return try Say.change("Like this.", sent, Say.move(saturday, to: "friday"))
            },
        ])
        XCTAssertNil(asked.exchange?.reply?.proposal)
        XCTAssertEqual(asked.exchange?.caution, BlockText.caution)
    }

    /// A change is on the screen, and then the owner types about pain.
    func testACautionInTheFieldHidesTheChange() async throws {
        let phone = try CoachPhone()
        var screen = try await phone.askForChange()
        let id = try XCTUnwrap(screen.proposal).id
        XCTAssertTrue(screen.canApprove(id))
        screen.question = "My elbow hurts."
        XCTAssertNotNil(screen.caution)
        XCTAssertNil(screen.proposal)
        XCTAssertFalse(screen.canApprove(id))
        let before = try phone.athlete.fingerprint()
        XCTAssertNotEqual(screen.approve(id, on: phone.athlete.phone, now: phone.now()), .approved)
        XCTAssertEqual(try phone.athlete.fingerprint(), before)
        screen.question = ""
        XCTAssertTrue(screen.canApprove(id))
    }

    // MARK: T9

    /// Each piece is whose it is, and together they are the text that was checked.
    func testAFactLooksLikeAFactAndWordsDoNot() throws {
        let athlete = try CoachAthlete()
        let facts = CoachTools.run(.getTrainingSummary(weeks: 2), number: 1, read: try athlete.read(), given: [:]).facts
        let press = try XCTUnwrap(facts.first { fact -> Bool in fact.kind == .exercise && fact.value.text == "Press" })
        let squat = try XCTUnwrap(facts.first { fact -> Bool in fact.kind == .exercise && fact.value.text == "Squat" })
        let parts: [CoachAnswerPart] = [
            .words("You did"), .fact(press), .words("("), .fact(squat), .words("). Well"), .words(" done."),
            .remark(.whichPeriod), .words("Or"), .replacement(of: press, with: squat), .words("."),
        ]
        let outcome = answer(parts)
        guard case .answer(let whole) = outcome.result else { return XCTFail("\(outcome)") }
        let shown = CoachShownPart.parts(whole)
        XCTAssertEqual(
            shown.map { part -> String in part.text }.joined(),
            "You did Press (Squat). Well done. Which days or weeks do you mean? Or Squat instead of Press.")
        XCTAssertEqual(shown.map { part -> String in part.text }.joined(), whole.text)
        XCTAssertEqual(
            shown.map { part -> CoachShownPart.Voice in part.voice },
            [.ai, .record, .ai, .record, .ai, .ai, .app, .ai, .app, .ai])
        for (part, own) in zip(shown, parts) {
            if case .fact(let fact) = own {
                XCTAssertEqual(part.text.trimmingCharacters(in: .whitespaces), fact.shown)
            } else {
                XCTAssertNotEqual(part.voice, .record)
            }
        }
        XCTAssertEqual(CoachShownPart.spoken(Array(shown.prefix(5))), [
            CoachShownPart(voice: .ai, text: "You did"), CoachShownPart(voice: .record, text: "Press"),
            CoachShownPart(voice: .record, text: "Squat"), CoachShownPart(voice: .ai, text: "Well"),
        ])
        XCTAssertEqual(
            CoachShownPart.Voice.allCases.map { voice -> String in voice.rawValue }, ["AI", "Your records", "App"])
        // Also with nothing between two facts.
        let close = answer([.fact(press), .words(""), .fact(squat)])
        guard case .answer(let both) = close.result else { return XCTFail("\(close)") }
        XCTAssertEqual(both.text, "Press Squat")
        XCTAssertEqual(CoachShownPart.parts(both).map { part -> String in part.text }, ["Press", "", " Squat"])
    }

    /// The checks let these words through, and they sound like the label of a fact. They are one element, of the AI.
    func testWordsCannotSoundLikeAFact() throws {
        let words = "Fine. Your records: steady."
        XCTAssertNil(CoachWords.problem([.words(words)]))
        var screen = readyScreen()
        let asked = try XCTUnwrap(screen.ask())
        screen.arrived(answer([.words(words)]), for: asked.id)
        XCTAssertEqual(screen.exchange?.reply?.spoken, [CoachShownPart(voice: .ai, text: words)])
    }

    /// A name can begin with a sign that becomes one with the space before it.
    func testANameCanBeginWithAnySign() throws {
        let athlete = try CoachAthlete(CoachSetup(press: "\u{0301}Press"))
        let facts = CoachTools.run(.getTrainingSummary(weeks: 2), number: 1, read: try athlete.read(), given: [:]).facts
        let press = try XCTUnwrap(facts.first { fact -> Bool in fact.kind == .exercise && fact.value.text.hasSuffix("Press") })
        let outcome = answer([.words("You did"), .fact(press), .words("well")])
        guard case .answer(let whole) = outcome.result else { return XCTFail("\(outcome)") }
        let shown = CoachShownPart.parts(whole)
        XCTAssertEqual(shown.map { part -> String in part.text }.joined(), whole.text)
        XCTAssertEqual(shown.first?.text, "You did")
        XCTAssertEqual(shown.last?.text, " well")
    }

    func testAnAnswerFromOldRecordsSaysSo() throws {
        var screen = readyScreen()
        let asked = try XCTUnwrap(screen.ask())
        screen.arrived(answer([.words("Well.")], isStale: true), for: asked.id)
        XCTAssertEqual(screen.exchange?.reply?.note, CoachAnswer.staleText)
    }

    // MARK: T6

    func testTheReviewHasTheLinesOfASuggestion() async throws {
        let phone = try CoachPhone()
        let screen = try await phone.askForChange()
        let proposal = try XCTUnwrap(screen.exchange?.reply?.proposal)
        XCTAssertEqual(proposal.change.question, "Change Fri 11 Dec and Sat 12 Dec?")
        XCTAssertEqual(proposal.change.lines, [
            PhoneSuggestionLine(title: "Fri 11 Dec", before: "Free", after: "Short · About 37 min"),
            PhoneSuggestionLine(title: "Sat 12 Dec", before: "Short · About 37 min", after: "Free"),
        ])
        XCTAssertEqual(proposal.change.workouts.map { workout -> String in workout.name }, ["Short"])
        XCTAssertEqual(proposal.change.workouts.first?.detail, "About 37 min")
        XCTAssertEqual(
            proposal.change.workouts.first?.exercises.map { line -> String in line.title }, ["Press", "Squat", "Pull"])
        var plan = proposal.before
        for day in [11, 12, 19] { plan.days[day] = [BlockSession(.bjj(classMinutes: 60, sparringMinutes: 0))] }
        let many = PhoneBlockChange(from: proposal.before, to: plan, library: try phone.athlete.phone.planLibrary())
        XCTAssertEqual(many.question, "Change 3 days?")
        XCTAssertEqual(many.lines.count, 3, "also one of a later week")
    }

    /// The same workout on two days, and a commitment on one of them. Without that word a swap would read as no change.
    func testASwapOfACommitmentIsInTheReview() throws {
        let athlete = try CoachAthlete()
        let before = try athlete.facts().block.plan
        var after = before
        after.days[14] = before.days[19]
        after.days[19] = before.days[14]
        let change = PhoneBlockChange(from: before, to: after, library: try athlete.phone.planLibrary())
        XCTAssertEqual(change.lines, [
            PhoneSuggestionLine(
                title: "Mon 14 Dec", before: "Short · About 37 min", after: "Short · About 37 min · Optional"),
            PhoneSuggestionLine(
                title: "Sat 19 Dec", before: "Short · About 37 min · Optional", after: "Short · About 37 min"),
        ])
    }

    func testAnApprovedChangeIsTheOneOnTheScreen() async throws {
        let phone = try CoachPhone()
        let athlete = phone.athlete
        var screen = try await phone.askForChange()
        let proposal = try XCTUnwrap(screen.proposal)
        XCTAssertEqual(try versions(athlete).count, 1)
        let untouched = try athlete.fingerprint()
        XCTAssertEqual(
            screen.approve(UUID(), on: athlete.phone, now: phone.now()), .refused(CoachText.changed), "another review")
        XCTAssertEqual(try athlete.fingerprint(), untouched)
        XCTAssertEqual(screen.approve(proposal.id, on: athlete.phone, now: phone.now()), .approved)
        XCTAssertNil(screen.exchange?.reply?.proposal)
        XCTAssertEqual(screen.exchange?.reply?.isApproved, true)
        let stored = try versions(athlete)
        XCTAssertEqual(stored.map { version -> Int64 in version.number }, [1, 2])
        XCTAssertEqual(stored.last?.id, proposal.draft.versionID)
        XCTAssertEqual(stored.last?.effectiveDay, proposal.draft.effectiveDay)
        XCTAssertEqual(try athlete.facts().block.plan, proposal.draft.plan)
        XCTAssertEqual(try athlete.facts().moves, [], "an ordinary version")
        let answers = try athlete.phone.dbQueue.read { db -> Int? in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM block_suggestion_answer")
        }
        XCTAssertEqual(answers, 0)

        // A second tap, on the screen and on the change itself.
        let before = try athlete.fingerprint()
        XCTAssertEqual(screen.approve(proposal.id, on: athlete.phone, now: phone.now()), .approved)
        XCTAssertEqual(proposal.approve(on: athlete.phone, now: phone.now()), .approved)
        XCTAssertEqual(try athlete.fingerprint(), before)
    }

    /// The same steps are possible or not, and come to the same plan or not. Only an equal change is stored.
    func testWhatChangedSinceIsRefused() async throws {
        let cases: [(name: String, days: Int, change: (CoachAthlete) throws -> Void)] = [
            ("training today", 0, { athlete -> Void in try athlete.trainToday() }),
            ("a mark", 0, { athlete -> Void in
                try athlete.phone.markBlockDay(
                    CoachAthlete.monday.adding(11), as: .cannotTrain, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
            }),
            ("another version", 0, { athlete -> Void in
                let facts = try athlete.facts()
                let place = BlockSessionPlace(day: CoachAthlete.monday.adding(19), index: 0)
                let draft = try facts.draft([.takeOut(place)], of: athlete.blockID, version: 1)
                try athlete.phone.approveBlock(draft, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
            }),
            ("the workout's sets", 0, { athlete -> Void in
                let library = try athlete.phone.planLibrary()
                let short = library.workouts.first { workout -> Bool in workout.id == athlete.shortID }
                var details = try XCTUnwrap(short?.details)
                details.lines[0].workingSets = 2
                try athlete.phone.saveWorkout(details, nowMs: 30)
            }),
            ("the block's end", 0, { athlete -> Void in
                try athlete.phone.endBlock(athlete.blockID, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
            }),
            ("the next day", 1, { _ -> Void in }),
        ]
        for item in cases {
            let phone = try CoachPhone()
            var screen = try await phone.askForChange()
            let id = try XCTUnwrap(screen.proposal).id
            try item.change(phone.athlete)
            let before = try phone.athlete.fingerprint()
            XCTAssertEqual(
                screen.approve(id, on: phone.athlete.phone, now: phone.now(item.days)), .refused(CoachText.changed),
                item.name)
            XCTAssertEqual(try phone.athlete.fingerprint(), before, item.name)
            XCTAssertEqual(screen.exchange?.reply?.isApproved, false, item.name)
            XCTAssertFalse(screen.canApprove(id), item.name)
        }
    }

    /// A day is marked, the change is refused, and the mark is taken away again. The owner was told to ask again.
    func testARefusedChangeDoesNotComeBack() async throws {
        let phone = try CoachPhone()
        let athlete = phone.athlete
        var screen = try await phone.askForChange()
        let id = try XCTUnwrap(screen.proposal).id
        func mark(_ mark: BlockDayMark?) throws {
            try athlete.phone.markBlockDay(
                CoachAthlete.monday.adding(11), as: mark, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
        }
        try mark(.cannotTrain)
        XCTAssertEqual(screen.approve(id, on: athlete.phone, now: phone.now()), .refused(CoachText.changed))
        try mark(nil)
        XCTAssertNil(screen.proposal)
        XCTAssertEqual(screen.approve(id, on: athlete.phone, now: phone.now()), .refused(CoachText.changed))
        XCTAssertEqual(try versions(athlete).count, 1)
    }

    func testNotNowStoresNothing() async throws {
        let phone = try CoachPhone()
        var screen = try await phone.askForChange()
        let before = try phone.athlete.fingerprint()
        let id = try XCTUnwrap(screen.proposal).id
        XCTAssertEqual(screen.approve(id, on: nil, now: phone.now()), .refused(BlockText.notSaved))
        XCTAssertTrue(screen.canApprove(id), "nothing changed, so it can be tried again")
        screen.decline()
        XCTAssertNil(screen.proposal)
        XCTAssertEqual(screen.approve(id, on: phone.athlete.phone, now: phone.now()), .refused(CoachText.changed))
        XCTAssertEqual(try phone.athlete.fingerprint(), before)
    }

    /// A missed session was planned again. After the coach's change of another one the review still counts it once.
    func testTheReviewCountsEveryCommitmentOnce() async throws {
        let phone = try CoachPhone(CoachSetup(hasRecords: false))
        let athlete = phone.athlete
        let suggestion = try XCTUnwrap(BlockSuggestions.next(try athlete.facts()))
        XCTAssertEqual(suggestion.rule, .missedSession)
        try athlete.phone.approveSuggestion(suggestion, now: phone.now())
        func gym() throws -> SportReview {
            let review = try athlete.read(today: 14).review
            return try XCTUnwrap(review?.sports.first { item -> Bool in item.sport == .gym })
        }
        XCTAssertEqual(try gym().corePlanned, 2)
        var screen = try await phone.askForChange()
        let id = try XCTUnwrap(screen.proposal).id
        XCTAssertEqual(screen.approve(id, on: athlete.phone, now: phone.now()), .approved)
        XCTAssertEqual(try versions(athlete).count, 3)
        XCTAssertEqual(try gym().corePlanned, 2)
        XCTAssertEqual(try gym().optionalDone, 0)
        // The optional session that moved is done on its new day: once, and as nothing else.
        let started = try athlete.start(day: 11)
        _ = try athlete.log(started, exercise: 0, 30, 8)
        try athlete.finish(started, minutes: 40)
        let after = try gym()
        XCTAssertEqual([after.corePlanned, after.coreDone, after.optionalDone, after.extra], [2, 0, 1, 0])
    }

    // MARK: T10

    /// What the app shows of the training, and of the plan.
    private struct Shown: Equatable {
        let progress: PhoneProgress?
        let block: PhoneBlock?
        let library: PlanLibrary
    }

    private func shown(_ athlete: CoachAthlete) throws -> Shown {
        let clock = PhoneClock(timeZone: CoachAthlete.utc)
        let phone = athlete.phone
        let library = try phone.planLibrary()
        return Shown(
            progress: PhoneProgress.make(
                try phone.phoneStoreRead(), runs: PhoneRuns(try phone.healthRunsRead()), bjj: try phone.bjjSessions(),
                efforts: try phone.sessionEfforts(), nowMs: athlete.nowMs, clock: clock),
            block: PhoneBlock.make(
                try phone.trainingBlocks(timeZone: CoachAthlete.utc, nowMs: athlete.nowMs), library: library,
                nowMs: athlete.nowMs, clock: clock),
            library: library)
    }

    /// The coach is busy, then out of time, then off. Meanwhile a workout is logged, and nothing else changes.
    func testTrainingGoesOnWhateverTheCoachDoes() async throws {
        let phone = try CoachPhone()
        let athlete = phone.athlete
        let clock = StillClock()
        let hangs = Signal()
        let inner = ScriptedProvider([.hang], onHang: { hangs.give() })
        let desk = phone.desk(PaidProvider(inner: inner), pace: clock.pace)
        let bytes = try athlete.fingerprint()
        let before = try shown(athlete)
        try CoachPhone.turnOn(desk.access, desk.info)
        let conversation = desk.open(Self.question, on: athlete.phone)
        // The clock below moves on by the usual limit; under a longer one the conversation would never end.
        guard conversation.engine?.limits == CoachLimits() else {
            return XCTFail("the conversation has \(String(describing: conversation.engine?.limits))")
        }
        let asking = Task { () -> CoachOutcome in
            let outcome = await conversation.run()
            hangs.give()
            return outcome
        }
        await hangs.wait()
        XCTAssertEqual(try athlete.fingerprint(), bytes, "busy")
        XCTAssertEqual(try shown(athlete), before)
        let started = try athlete.start(day: 9)
        _ = try athlete.log(started, exercise: 0, 32, 8)
        try athlete.sync()

        clock.pass(CoachLimits().time)
        let outcome = await asking.value
        XCTAssertEqual(outcome.result, .failed(.timeout))
        _ = try athlete.log(started, exercise: 1, 62, 5)
        try athlete.sync()

        try desk.access.turnOff()
        try athlete.finish(started, minutes: 40)
        inner.release.give()
        let workout = try XCTUnwrap(try athlete.phone.phoneStoreRead().workouts.first { workout -> Bool in
            workout.workoutID == started.workoutID
        })
        let sets = workout.summary.exercises.flatMap { exercise -> [Int64] in
            exercise.sets.map { set -> Int64 in set.weightGrams }
        }
        XCTAssertEqual(sets, [32_000, 62_000])
        let after = try shown(athlete)
        XCTAssertNotNil(after.progress)
        XCTAssertNotEqual(after.progress, before.progress)
        XCTAssertNotNil(after.block)
        XCTAssertEqual(after.library, before.library)
    }
}
