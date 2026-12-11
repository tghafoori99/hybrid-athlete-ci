import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// UI2-5 fix rounds 1 and 2 (rule V5): once the summaries are not on, no answer whose conversation had their grant stays
/// on the Coach tab, and a question still being answered is ended. Whether it had the grant is what `desk.open` gave its
/// conversation, not what the screen last read. What the coach may read or send is the F5 tests'; this is only what the
/// screen keeps.
final class CoachSummariesScreenTests: XCTestCase {
    private static let question = "How far did I run this week? (synthetic)"
    private let provider = CoachProviderInfo(id: "made-up", name: "Made-up AI")

    private func access(_ summaries: CoachSummariesState) -> CoachAccessState {
        CoachAccessState(step: .ready, spent: .zero, limit: CoachPhone.limit, canTurnOff: true, summaries: summaries)
    }

    private func screen(_ summaries: CoachSummariesState) -> CoachScreen {
        var screen = CoachScreen(provider: provider, access: access(summaries))
        screen.question = Self.question
        return screen
    }

    /// A conversation as `desk.open` returns it, with or without the grant. It is never run here.
    private func conversation(hasGrant: Bool) -> CoachConversation {
        CoachConversation(question: Self.question, engine: nil, hasSummaryGrant: hasGrant)
    }

    private func answer(_ words: String, _ proposal: CoachProposal? = nil) -> CoachOutcome {
        CoachOutcome(
            caution: nil,
            result: .answer(CoachAnswer(parts: [.words(words)], text: words, proposal: proposal, isStale: false)))
    }

    /// Asked with the grant, answered, then the summaries are not on any more: the answer goes, and stays gone.
    func testTurningSummariesOffAfterTheAnswerTakesItAway() throws {
        for after in [CoachSummariesState.off, .notStopped, .hidden] {
            var screen = screen(.on)
            let asked = try XCTUnwrap(screen.ask())
            screen.opened(conversation(hasGrant: true), for: asked.id)
            XCTAssertEqual(screen.exchange?.mayHoldSummaries, true)
            screen.arrived(answer("You ran 12.4 km."), for: asked.id)
            XCTAssertFalse(screen.update(access(.on)))
            XCTAssertNotNil(screen.exchange?.reply, "shown while they are on")
            XCTAssertFalse(screen.update(access(after)), "no question was being answered")
            XCTAssertNil(screen.exchange, "gone when the summaries are \(after)")
            XCTAssertFalse(screen.isAsking)
            screen.update(access(.on))
            XCTAssertNil(screen.exchange, "it does not come back")
        }
    }

    /// Turned off while the question is being answered: the app is told to end the call, what arrives for it is not
    /// shown, and the question stays in the field to ask again.
    func testTurningSummariesOffWhileAskingEndsItAndShowsNothing() throws {
        var screen = screen(.on)
        let asked = try XCTUnwrap(screen.ask())
        screen.opened(conversation(hasGrant: true), for: asked.id)
        XCTAssertTrue(screen.update(access(.off)), "the call is to end, as with Stop")
        XCTAssertNil(screen.exchange)
        XCTAssertFalse(screen.isAsking)
        screen.arrived(answer("You ran 12.4 km."), for: asked.id)
        XCTAssertNil(screen.exchange, "nothing shown for it")
        XCTAssertEqual(screen.question, Self.question)
    }

    /// The screen last read them as off, but the conversation got the grant when it was opened: it goes when they are
    /// read as not on again.
    func testWithTheGrantItGoesAlsoWhenTheScreenHadThemOff() throws {
        var screen = screen(.off)
        let asked = try XCTUnwrap(screen.ask())
        XCTAssertEqual(asked.mayHoldSummaries, false, "not decided by the screen")
        screen.opened(conversation(hasGrant: true), for: asked.id)
        screen.arrived(answer("You ran 12.4 km."), for: asked.id)
        XCTAssertNotNil(screen.exchange?.reply)
        XCTAssertFalse(screen.update(access(.off)))
        XCTAssertNil(screen.exchange)
    }

    /// Answered without the grant, with a change to approve: turning the summaries on and then off leaves it, and
    /// Approve still approves it.
    func testAProposalAnsweredWithoutTheGrantStaysWhenTheyGoOnAndOff() async throws {
        let phone = try CoachPhone()
        let found = try await phone.askForChange().proposal
        let proposal = try XCTUnwrap(found)
        var screen = screen(.off)
        screen.question = "Move my Saturday workout to Friday."
        let asked = try XCTUnwrap(screen.ask())
        screen.opened(conversation(hasGrant: false), for: asked.id)
        screen.arrived(answer("Like this.", proposal), for: asked.id)
        XCTAssertTrue(screen.canApprove(proposal.id))

        XCTAssertFalse(screen.update(access(.on)))
        XCTAssertEqual(screen.exchange?.mayHoldSummaries, false, "turning them on does not mark it")
        XCTAssertFalse(screen.update(access(.off)))
        XCTAssertNotNil(screen.exchange?.reply)
        XCTAssertTrue(screen.canApprove(proposal.id), "Approve stays")
        XCTAssertEqual(screen.approve(proposal.id, on: phone.athlete.phone, now: phone.now()), .approved)
    }

    /// `desk.open` says whether the conversation it opens has the grant: only while the second consent is given.
    func testTheDeskSaysWhetherAConversationHasTheGrant() throws {
        let phone = try CoachPhone()
        let time = phone.time
        let access = CoachAccess(
            file: DurableFile(phone.fileURL), vault: phone.vault, nowMs: { () -> Int64 in time.now },
            offersSummaries: true)
        let desk = phone.desk(PaidProvider(inner: ScriptedProvider([ScriptStep]())), access)
        try CoachPhone.turnOn(access, desk.info)
        XCTAssertFalse(desk.open(Self.question, on: nil).hasSummaryGrant, "not given")
        try access.allowSummaries(desk.info)
        XCTAssertTrue(desk.open(Self.question, on: nil).hasSummaryGrant, "given")
        try access.stopSummaries()
        XCTAssertFalse(desk.open(Self.question, on: nil).hasSummaryGrant, "taken back")
    }

    /// Opened for another question: nothing is marked.
    func testOnlyItsOwnConversationMarksAnExchange() throws {
        var screen = screen(.on)
        let asked = try XCTUnwrap(screen.ask())
        screen.opened(conversation(hasGrant: true), for: asked.id + 1)
        XCTAssertEqual(screen.exchange?.mayHoldSummaries, false)
    }

    /// Without the grant an answer stays as before, through every refresh.
    func testWithoutTheGrantTheAnswerStays() throws {
        for state in [CoachSummariesState.hidden, .off, .on] {
            var screen = screen(state)
            let asked = try XCTUnwrap(screen.ask())
            screen.opened(conversation(hasGrant: false), for: asked.id)
            screen.arrived(answer("Well."), for: asked.id)
            for next in [CoachSummariesState.on, .off, .notStopped, .hidden] {
                XCTAssertFalse(screen.update(access(next)))
            }
            XCTAssertEqual(screen.exchange?.reply?.parts, [CoachShownPart(voice: .ai, text: "Well.")], "\(state)")
        }
    }
}
