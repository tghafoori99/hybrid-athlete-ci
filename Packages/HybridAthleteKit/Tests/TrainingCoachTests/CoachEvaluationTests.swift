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
