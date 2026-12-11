import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// UI2-5: the short lines of the Coach tab's summaries row and of Settings' Coach row. Words only: what the coach may
/// read and send is pinned by the F5 tests, which this item leaves as they are.
final class CoachLinesTests: XCTestCase {
    private func state(
        _ step: CoachStep, limit: CoachMoney? = CoachMoney.limits[2], summaries: CoachSummariesState = .hidden
    ) -> CoachAccessState {
        CoachAccessState(step: step, spent: .zero, limit: limit, canTurnOff: true, summaries: summaries)
    }

    func testTheSummariesRowSaysItsStateAndWhatItSends() {
        XCTAssertNil(CoachText.summariesLine(.hidden), "no row without the switch")
        XCTAssertEqual(CoachText.summariesLine(.off), "Off · distance, pace, average heart rate")
        XCTAssertEqual(CoachText.summariesLine(.on), "On · distance, pace, average heart rate")
        XCTAssertEqual(CoachText.summariesLine(.notStopped), CoachText.notTurnedOff)
    }

    /// The few words name only figures that the consent's own list says are sent, and nothing it says never is.
    func testTheShortWordsAreFiguresTheConsentSends() {
        let sent = CoachText.summariesSent.joined(separator: ", ").lowercased()
        for figure in CoachText.summariesShort.components(separatedBy: ", ") {
            XCTAssertTrue(sent.contains(figure), figure)
        }
        for never in CoachText.summariesNever {
            XCTAssertFalse(CoachText.summariesShort.lowercased().contains(never.lowercased()), never)
        }
    }

    /// UI2-5 fix round 1 (finding 6): the pill names the limit also once it is reached.
    func testTheMeterNamesTheLimitAlsoWhenItIsReached() {
        let five = CoachMoney.limits[2]
        func meter(spent: Int64) -> String {
            CoachText.meter(CoachAccessState(
                step: .ready, spent: CoachMoney(millionths: spent), limit: five, canTurnOff: true))
        }
        XCTAssertEqual(meter(spent: 40_000), "$0.04 of $5 this month")
        XCTAssertEqual(meter(spent: five.millionths), "Limit reached this month · $5")
        XCTAssertEqual(meter(spent: five.millionths + 1), "Limit reached this month · $5")
        XCTAssertEqual(
            CoachText.meter(CoachAccessState(step: .limit, spent: .zero, limit: nil, canTurnOff: true)),
            CoachText.limitMeaning)
    }

    func testSettingsCoachRowSumsUpTheSetUp() {
        XCTAssertEqual(CoachMoney.limits[2].text, "$5")
        XCTAssertEqual(CoachText.settingsLine(state(.ready)), "On · $5 a month")
        XCTAssertEqual(CoachText.settingsLine(state(.ready, summaries: .off)), "On · $5 a month · summaries off")
        XCTAssertEqual(CoachText.settingsLine(state(.ready, summaries: .on)), "On · $5 a month · summaries on")
        XCTAssertEqual(
            CoachText.settingsLine(state(.ready, summaries: .notStopped)), "On · $5 a month · summaries not fully off")
        XCTAssertEqual(CoachText.settingsLine(state(.consent, limit: nil)), "Off")
        XCTAssertEqual(CoachText.settingsLine(state(.key, limit: nil)), "Not set up")
        XCTAssertEqual(CoachText.settingsLine(state(.limit, limit: nil)), "Not set up")
        XCTAssertEqual(CoachText.settingsLine(state(.notRead, limit: nil)), CoachText.notRead)
    }
}
