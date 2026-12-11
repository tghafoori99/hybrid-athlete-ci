import Foundation
import XCTest
@testable import CoachClaude
@testable import TrainingCoach

extension JSONValue {
    fileprivate subscript(_ key: String) -> JSONValue? {
        if case .object(let members) = self { return members[key] }
        return nil
    }

    fileprivate var items: [JSONValue] {
        if case .array(let items) = self { return items }
        return []
    }

    fileprivate var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }
}

/// F5-04c, CS-T1 at the request: Claude is offered `get_runs` and `get_workout_figures` only with a message whose policy
/// allows the summaries. Without them the body is F5-04b's, byte for byte.
final class ClaudeSummariesTests: XCTestCase {
    private static let first = CoachPolicy(allowing: Set(CoachPolicy.Allowed.allCases))
    private static let second = CoachPolicy(allowing: Set(CoachPolicy.Allowed.allCases), summaries: true)
    private static let names = ["get_runs", "get_workout_figures"]

    private static func message(_ policy: CoachPolicy) throws -> CoachOutgoing {
        try CoachGate.message(question: "How was my week?", turns: [], policy: policy)
    }

    /// The system blocks and the tools that a call can name.
    private static func offered(_ message: CoachOutgoing) throws -> (systems: [JSONValue], tools: [String]) {
        let body = try JSONValue(try ClaudeRequest.body(message))
        let reply = body["output_config"]?["format"]?["schema"]?["properties"]?["reply"]
        let calls = reply?["anyOf"]?.items.first?["properties"]?["calls"]?["items"]?["anyOf"]?.items ?? []
        let tools = calls.compactMap { call -> String? in call["properties"]?["tool"]?["const"]?.text }
        return (systems: body["system"]?.items ?? [], tools: tools)
    }

    func testWithoutTheSecondConsentNeitherToolIsOffered() throws {
        let policies = [CoachPolicy(), Self.first] + CoachPolicy.Allowed.allCases.map { item -> CoachPolicy in
            CoachPolicy(allowing: [item])
        }
        for policy in policies {
            let message = try Self.message(policy)
            XCTAssertEqual(message.tools, ClaudeRequest.plainTools, "\(policy.allowed)")
            let body = try ClaudeRequest.body(message)
            let text = String(decoding: body, as: UTF8.self)
            for name in Self.names { XCTAssertFalse(text.contains(name), name) }
            XCTAssertEqual(body, try ClaudeRequest.body(text: String(decoding: message.data, as: UTF8.self)))
            let offered = try Self.offered(message)
            XCTAssertEqual(offered.tools, [
                "get_training_block", "get_training_summary", "get_exercise_history", "get_block_review",
                "get_equipment_options", "check_session_fits",
            ])
            XCTAssertEqual(offered.systems.map { block -> String? in block["text"]?.text }, [ClaudeRequest.system])
        }
        XCTAssertEqual(ClaudeRequest.plainTools.count, 6)
    }

    func testWithItBothAreOfferedAndDescribed() throws {
        let message = try Self.message(Self.second)
        XCTAssertEqual(message.tools, CoachTool.allCases)
        let offered = try Self.offered(message)
        XCTAssertEqual(Array(offered.tools.suffix(2)), Self.names)
        XCTAssertEqual(offered.tools.count, 8)
        XCTAssertEqual(offered.systems.count, 2)
        // The first block is F5-04b's, with its cache mark. The second one is stable, has no mark and names both tools.
        XCTAssertEqual(offered.systems.first?["text"]?.text, ClaudeRequest.system)
        XCTAssertEqual(offered.systems.first?["cache_control"]?["type"]?.text, "ephemeral")
        XCTAssertEqual(offered.systems.last?["text"]?.text, ClaudeRequest.summariesSystem)
        XCTAssertNil(offered.systems.last?["cache_control"])
        for name in Self.names { XCTAssertTrue(ClaudeRequest.summariesSystem.contains("- \(name), with weeks"), name) }
        // F5-04c R5: what is left out when a message has no room, and how to have it.
        XCTAssertTrue(ClaudeRequest.summariesSystem.contains("The newest rows come first."))
        XCTAssertTrue(ClaudeRequest.summariesSystem.contains("ask for fewer weeks to give older ones room"))
        // Each takes weeks and nothing else.
        let body = try JSONValue(try ClaudeRequest.body(message))
        let reply = body["output_config"]?["format"]?["schema"]?["properties"]?["reply"]
        let calls = reply?["anyOf"]?.items.first?["properties"]?["calls"]?["items"]?["anyOf"]?.items ?? []
        for call in calls.suffix(2) {
            XCTAssertEqual(call["required"], JSONValue.array([.string("tool"), .string("weeks")]))
            XCTAssertEqual(call["properties"]?["weeks"]?["type"]?.text, "integer")
        }
        // The user turn is still the gate's message.
        XCTAssertEqual(body["messages"]?.items.first?["content"]?.text, String(decoding: message.data, as: UTF8.self))
    }

    /// Money: the most counts the longer body, so it is never below what a reply can cost.
    func testTheMostCountsTheLongerBody() throws {
        let plain = try Self.message(Self.first)
        let with = try Self.message(Self.second)
        XCTAssertEqual(plain.data, with.data, "the same message of the gate")
        XCTAssertEqual(ClaudeRequest.fixedSize(of: plain), ClaudeRequest.fixedBytes)
        let longer = Int64(try ClaudeRequest.body(text: "", tools: CoachTool.allCases).count)
        XCTAssertEqual(ClaudeRequest.summaryFixedBytes, longer)
        XCTAssertEqual(ClaudeRequest.fixedSize(of: with), longer)
        XCTAssertGreaterThan(longer, ClaudeRequest.fixedBytes)
        XCTAssertGreaterThan(ClaudePrices.most(for: with), ClaudePrices.most(for: plain))
    }
}
