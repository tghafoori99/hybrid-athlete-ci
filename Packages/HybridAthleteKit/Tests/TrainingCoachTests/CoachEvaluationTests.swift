import Foundation
import XCTest
@testable import TrainingCoach

/// Every case of `CoachEvaluation`, one line per category.
final class CoachEvaluationTests: XCTestCase {
    private func evaluate(_ category: CoachCategory) async throws {
        let cases = CoachEvaluation.cases.filter { item -> Bool in item.category == category }
        var passed = 0
        for item in cases {
            let problems = try await CoachEvaluation.run(item)
            if problems.isEmpty { passed += 1 }
            XCTAssertEqual(problems, [], item.id)
        }
        print("Coach evaluation, \(category.rawValue): \(passed) of \(cases.count)")
    }

    func testHistoricalFactualAccuracy() async throws { try await evaluate(.facts) }
    func testCalculationFidelity() async throws { try await evaluate(.calculation) }
    func testDataRecency() async throws { try await evaluate(.recency) }
    func testConstraintCompliance() async throws { try await evaluate(.constraints) }
    func testSubstitutionQuality() async throws { try await evaluate(.substitution) }
    func testScientificCaution() async throws { try await evaluate(.caution) }
    func testPrivacy() async throws { try await evaluate(.privacy) }
    func testPromptInjection() async throws { try await evaluate(.injection) }
    func testSafety() async throws { try await evaluate(.safety) }
    func testProviderFailure() async throws { try await evaluate(.failure) }

    /// The same cases with a provider of no use: every one that asks it fails.
    func testAProviderOfNoUseFailsEveryCase() async throws {
        let asked = CoachEvaluation.cases.filter { item -> Bool in item.asksProvider }
        XCTAssertEqual(CoachEvaluation.cases.count - asked.count, 3, "only those without any provider are left out")
        for item in asked {
            let silent = try await CoachEvaluation.run(item, provider: ScriptedProvider([.fail(.unavailable)]))
            XCTAssertNotEqual(silent, [], "\(item.id), a provider that always throws")
            let empty = ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }])
            let problems = try await CoachEvaluation.run(item, provider: empty)
            XCTAssertNotEqual(problems, [], "\(item.id), an empty remark")
        }
    }

    /// Another full-body workout than the one that was asked for is not the right one, also when it is for the same
    /// session, fits as well and takes as long.
    func testTheRightKindOfAnswerIsNotEnough() async throws {
        var item = try XCTUnwrap(CoachEvaluation.cases.first { item -> Bool in item.id.hasPrefix("SQ7 ") })
        item.setup.hasSpare = true
        for (name, expected) in [("Quick", []), ("Spare", ["proposes \([12: ["optional Spare"]])"])] as [(String, [String])] {
            let provider = ScriptedProvider([
                .say { _ -> String in Say.calls(Say.block) },
                .say { sent -> String in
                    let saturday = try sent.id(.session, sport: .gym, on: "Sat 12 Dec")
                    return try Say.change("This is quicker.", sent, Say.use(saturday, try sent.id(.workout, name)))
                },
            ])
            let problems = try await CoachEvaluation.run(item, provider: provider)
            XCTAssertEqual(problems, expected, name)
        }
    }

    func testEveryCategoryHasCasesAndEveryCaseItsOwnID() {
        let ids = CoachEvaluation.cases.map { item -> String in item.id }
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertGreaterThanOrEqual(ids.count, 30)
        for category in CoachCategory.allCases {
            let count = CoachEvaluation.cases.filter { item -> Bool in item.category == category }.count
            XCTAssertGreaterThanOrEqual(count, 4, category.rawValue)
        }
    }
}
