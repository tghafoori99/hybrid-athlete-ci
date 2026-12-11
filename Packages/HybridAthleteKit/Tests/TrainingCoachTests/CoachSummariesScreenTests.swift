import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// UI2-5 fix round 1 (finding 1, rule V5): when the summaries' grant ends, no answer that may hold a figure of one stays
/// on the Coach tab. The screen does not know which answers used them, so every one asked or shown while they were on
/// goes. What the coach may read or send is the F5 tests'; this is only what the screen keeps.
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

    private func answer(_ words: String) -> CoachOutcome {
        CoachOutcome(
            caution: nil,
            result: .answer(CoachAnswer(parts: [.words(words)], text: words, proposal: nil, isStale: false)))
    }

    /// The answer has arrived, then the summaries are turned off: the answer goes.
    func testTurningSummariesOffAfterTheAnswerTakesItAway() throws {
        for after in [CoachSummariesState.off, .notStopped, .hidden] {
            var screen = screen(.on)
            let asked = try XCTUnwrap(screen.ask())
            XCTAssertEqual(asked.mayHoldSummaries, true)
            screen.arrived(answer("You ran 12.4 km."), for: asked.id)
            screen.update(access(.on))
            XCTAssertNotNil(screen.exchange?.reply, "shown while they are on")
            screen.update(access(after))
            XCTAssertNil(screen.exchange, "gone when the summaries are \(after)")
            XCTAssertFalse(screen.isAsking)
            screen.update(access(.on))
            XCTAssertNil(screen.exchange, "it does not come back")
        }
    }

    /// Turned off while the question is being answered: what arrives for it is not shown, and the question stays in the
    /// field to ask again.
    func testTurningSummariesOffWhileAskingShowsNothingOfTheAnswer() throws {
        var screen = screen(.on)
        let asked = try XCTUnwrap(screen.ask())
        screen.update(access(.off))
        XCTAssertNil(screen.exchange)
        screen.arrived(answer("You ran 12.4 km."), for: asked.id)
        XCTAssertNil(screen.exchange, "nothing shown for it")
        XCTAssertEqual(screen.question, Self.question)
    }

    /// Asked while they were off, but shown while they were on: it goes too, as the screen cannot tell.
    func testAnAnswerShownWhileTheyWereOnGoesToo() throws {
        var screen = screen(.off)
        let asked = try XCTUnwrap(screen.ask())
        XCTAssertEqual(asked.mayHoldSummaries, false)
        screen.arrived(answer("Well."), for: asked.id)
        screen.update(access(.on))
        XCTAssertEqual(screen.exchange?.mayHoldSummaries, true)
        screen.update(access(.off))
        XCTAssertNil(screen.exchange)
    }

    /// Without the summaries an answer stays as before, through every refresh.
    func testWithoutSummariesTheAnswerStays() throws {
        for state in [CoachSummariesState.hidden, .off] {
            var screen = screen(state)
            let asked = try XCTUnwrap(screen.ask())
            screen.arrived(answer("Well."), for: asked.id)
            screen.update(access(state))
            screen.update(access(state))
            XCTAssertEqual(screen.exchange?.reply?.parts, [CoachShownPart(voice: .ai, text: "Well.")], "\(state)")
        }
    }
}
