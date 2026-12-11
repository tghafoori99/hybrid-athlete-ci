import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-3: the Log BJJ sheet of design v2 (S07): − and + on the minutes, the four soreness toggles and the line above
/// Save. Nothing here stores anything: Save is `BJJDraft.save` as built. Synthetic values only.
final class PhoneBJJSheetTests: XCTestCase {
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000

    func testMinusAndPlusStepFiveMinutes() {
        var draft = BJJDraft(nowMs: noon)
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "5")
        XCTAssertEqual(draft.sparringText, "", "only the part tapped")
        draft.classText = "45"
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "50")
        draft.step(.sparring, up: true)
        draft.step(.sparring, up: true)
        XCTAssertEqual(draft.sparringText, "10")
        XCTAssertEqual(draft.classText, "50", "only the part tapped")
        draft.step(.sparring, up: false)
        XCTAssertEqual(draft.sparringText, "5")
        XCTAssertEqual(draft.text(.sparring), "5")
        XCTAssertEqual(draft.text(.lesson), "50")
        // 50 + 5 = 55 minutes.
        XCTAssertEqual(draft.totalMinutes, Int64(55))
    }

    func testMinusNeverGoesBelowNoneAndNoneIsEmpty() {
        var draft = BJJDraft(nowMs: noon)
        draft.step(.lesson, up: false)
        XCTAssertEqual(draft.classText, "")
        draft.sparringText = "5"
        draft.step(.sparring, up: false)
        XCTAssertEqual(draft.sparringText, "")
        draft.sparringText = "3"
        draft.step(.sparring, up: false)
        XCTAssertEqual(draft.sparringText, "", "3 − 5 stops at none")
    }

    func testPlusNeverGoesAboveTheMostASessionCanHave() {
        var draft = BJJDraft(nowMs: noon)
        draft.classText = "298"
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "300")
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "300")
        XCTAssertEqual(BJJEntry.maximumMinutes, Int64(300))
    }

    func testWhatIsNotWholeMinutesStaysForSaveToRefuse() {
        var draft = BJJDraft(nowMs: noon)
        draft.classText = "4.5"
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "4.5")
        draft.sparringText = "-5"
        draft.step(.sparring, up: false)
        XCTAssertEqual(draft.sparringText, "-5")
        draft.classText = " 40 "
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "45")
    }

    func testMinusAndPlusDoNothingOnMinutesNoPartCanHave() {
        for typed in ["\(Int64.max)", "600", "301", "not a number"] {
            var draft = BJJDraft(nowMs: noon)
            draft.classText = typed
            draft.sparringText = typed
            draft.step(.lesson, up: true)
            draft.step(.sparring, up: true)
            XCTAssertEqual(draft.classText, typed, "+ on \(typed)")
            XCTAssertEqual(draft.sparringText, typed, "+ on \(typed)")
            draft.step(.lesson, up: false)
            draft.step(.sparring, up: false)
            XCTAssertEqual(draft.classText, typed, "− on \(typed)")
            XCTAssertEqual(draft.sparringText, typed, "− on \(typed)")
        }
        var draft = BJJDraft(nowMs: noon)
        draft.classText = "300"
        draft.step(.lesson, up: false)
        XCTAssertEqual(draft.classText, "295", "300 is a part's most, so it steps")
        draft.classText = "0"
        draft.step(.lesson, up: true)
        XCTAssertEqual(draft.classText, "5", "0 steps")
    }

    func testASorenessToggleChoosesOrClears() {
        var draft = BJJDraft(nowMs: noon)
        XCTAssertNil(draft.soreness)
        draft.tapSoreness(.light)
        XCTAssertEqual(draft.soreness, .light)
        draft.tapSoreness(.strong)
        XCTAssertEqual(draft.soreness, .strong)
        draft.tapSoreness(.strong)
        XCTAssertNil(draft.soreness, "a tap on the chosen one clears it: not given")
    }

    /// Fix round 1, finding 9: one line above Save, "60 min · effort 3 · load 180", and the sum beside the effort
    /// picker, "Load 180 = 3 × 60 min" (spec section 4), each said once.
    func testTheLineAboveSaveSaysMinutesEffortAndLoadOnceAndThePickerShowsTheSum() {
        var draft = BJJDraft(nowMs: noon)
        var line = PhoneBJJSaveLine.make(draft)
        XCTAssertEqual(line.text, "– · effort – · load –")
        XCTAssertEqual(line.accessibilityText, "no minutes, no effort")
        XCTAssertNil(EffortText.loadLine(effort: draft.effort, minutes: draft.totalMinutes), "no minutes, no sum")
        draft.classText = "45"
        draft.sparringText = "15"
        line = PhoneBJJSaveLine.make(draft)
        XCTAssertEqual(line.text, "60 min · effort – · load –")
        XCTAssertEqual(line.accessibilityText, "60 min, no effort, no load until effort is rated")
        XCTAssertEqual(EffortText.loadLine(effort: draft.effort, minutes: draft.totalMinutes), "Load: rate effort")
        draft.tapEffort(3)
        line = PhoneBJJSaveLine.make(draft)
        // 60 × 3 = 180.
        XCTAssertEqual(line.text, "60 min · effort 3 · load 180")
        XCTAssertEqual(line.accessibilityText, "60 min, effort 3, load 180")
        XCTAssertEqual(EffortText.loadLine(effort: draft.effort, minutes: draft.totalMinutes), "Load 180 = 3 × 60 min")
        draft.classText = "200"
        draft.sparringText = "100"
        draft.tapEffort(3)
        draft.tapEffort(10)
        // 300 × 10 = 3,000.
        XCTAssertEqual(PhoneBJJSaveLine.make(draft).text, "300 min · effort 10 · load 3,000")
        draft.sparringText = "x"
        XCTAssertEqual(
            PhoneBJJSaveLine.make(draft).text, "– · effort 10 · load –", "no load for minutes no session can have")
    }
}
