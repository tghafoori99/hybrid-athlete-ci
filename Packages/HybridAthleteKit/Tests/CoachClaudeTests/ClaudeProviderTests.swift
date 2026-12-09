import Dispatch
import Foundation
import XCTest
@testable import CoachClaude
@testable import TrainingCoach
import TrainingStore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// No key is kept: only for a desk that asks nothing.
private struct NoKeys: CoachKeyVault {
    func load() throws -> CoachKey? { nil }
    func save(_ key: CoachKey) throws {}
    func remove() throws {}
}

/// F5-04b: the coach asks Claude. Every request goes to `ClaudeStub`, never to the network. The keys are made up and
/// differ per test, so that a test counts only its own requests.
final class ClaudeProviderTests: XCTestCase {
    private static func message(_ question: String = "How was my week?") throws -> CoachOutgoing {
        try CoachGate.message(
            question: question, turns: [], policy: CoachPolicy(allowing: Set(CoachPolicy.Allowed.allCases)))
    }

    private static func key(_ text: String = "test-key") throws -> CoachKey { try XCTUnwrap(CoachKey(text)) }

    private func ask(_ answer: StubAnswer, key: String) async throws -> CoachPaidReply {
        let provider = ClaudeProvider(session: ClaudeStub.session(answer))
        let call = provider.start(try Self.message(), key: try Self.key(key))
        return try await call.reply()
    }

    private func failure(_ answer: StubAnswer, key: String) async -> (any Error)? {
        do {
            _ = try await ask(answer, key: key)
            return nil
        } catch {
            return error
        }
    }

    // MARK: CC-T1, CC-T2 and CC-T3: the request

    /// Method, address, headers and body, with the key made up.
    func testTheRequestIsPinned() throws {
        let message = try Self.message()
        let request = try ClaudeRequest.make(message, key: try Self.key())
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        XCTAssertEqual(headers, [
            "x-api-key": "test-key", "anthropic-version": "2026-10-21",
            "anthropic-beta": "server-side-fallback-2026-07-01", "content-type": "application/json",
        ])
        XCTAssertEqual(try JSONValue(try XCTUnwrap(request.httpBody)), try JSONValue(try Self.expectedBody(message)))
    }

    private static func quoted(_ text: String) throws -> String {
        String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
    }

    private static func expectedBody(_ message: CoachOutgoing) throws -> Data {
        let system = try quoted(ClaudeRequest.system)
        let user = try quoted(String(decoding: message.data, as: UTF8.self))
        let json = #"""
            {"model": "claude-opus-5-5", "max_tokens": 16000,
             "system": [{"type": "text", "text": \#(system), "cache_control": {"type": "ephemeral"}}],
             "messages": [{"role": "user", "content": \#(user)}],
             "output_config": {"effort": "medium", "format": {"type": "json_schema", "schema": \#(wrapped)}},
             "fallbacks": [{"model": "claude-opus-4-8"}]}
            """#
        return Data(json.utf8)
    }

    private static let calls = #"""
        {"anyOf": [
          {"type": "object", "additionalProperties": false, "required": ["tool"],
           "properties": {"tool": {"type": "string", "const": "get_training_block"}}},
          {"type": "object", "additionalProperties": false, "required": ["tool", "weeks"],
           "properties": {"tool": {"type": "string", "const": "get_training_summary"}, "weeks": {"type": "integer"}}},
          {"type": "object", "additionalProperties": false, "required": ["exercise", "tool"],
           "properties": {"exercise": {"type": "string"},
                          "tool": {"type": "string", "const": "get_exercise_history"}}},
          {"type": "object", "additionalProperties": false, "required": ["tool"],
           "properties": {"tool": {"type": "string", "const": "get_block_review"}}},
          {"type": "object", "additionalProperties": false, "required": ["exercise", "tool"],
           "properties": {"exercise": {"type": "string"},
                          "tool": {"type": "string", "const": "get_equipment_options"}}},
          {"type": "object", "additionalProperties": false, "required": ["minutes", "tool", "workout"],
           "properties": {"minutes": {"type": "integer"}, "tool": {"type": "string", "const": "check_session_fits"},
                          "workout": {"type": "string"}}}
        ]}
        """#

    private static let parts = #"""
        {"anyOf": [
          {"type": "object", "additionalProperties": false, "required": ["words"],
           "properties": {"words": {"type": "string"}}},
          {"type": "object", "additionalProperties": false, "required": ["fact"],
           "properties": {"fact": {"type": "string"}}},
          {"type": "object", "additionalProperties": false, "required": ["remark"],
           "properties": {"remark": {"type": "string",
                                     "enum": ["which_exercise", "which_period", "how_many_minutes", "cannot_assess"]}}},
          {"type": "object", "additionalProperties": false, "required": ["replace", "with"],
           "properties": {"replace": {"type": "string"}, "with": {"type": "string"}}}
        ]}
        """#

    private static let steps = #"""
        {"anyOf": [
          {"type": "object", "additionalProperties": false, "required": ["do", "session", "weekday"],
           "properties": {"do": {"type": "string", "const": "move"}, "session": {"type": "string"},
                          "weekday": {"type": "string", "enum": ["monday", "tuesday", "wednesday", "thursday",
                                                                 "friday", "saturday", "sunday"]}}},
          {"type": "object", "additionalProperties": false, "required": ["do", "session"],
           "properties": {"do": {"type": "string", "const": "take_out"}, "session": {"type": "string"}}},
          {"type": "object", "additionalProperties": false, "required": ["do", "session", "workout"],
           "properties": {"do": {"type": "string", "const": "use_workout"}, "session": {"type": "string"},
                          "workout": {"type": "string"}}}
        ]}
        """#

    /// One object: no `anyOf` at the root.
    private static let wrapped = #"""
        {"type": "object", "additionalProperties": false, "required": ["reply"],
         "properties": {"reply": \#(schema)}}
        """#

    private static let schema = #"""
        {"anyOf": [
          {"type": "object", "additionalProperties": false, "required": ["calls"],
           "properties": {"calls": {"type": "array", "items": \#(calls)}}},
          {"type": "object", "additionalProperties": false, "required": ["answer"],
           "properties": {"answer": {"type": "array", "items": \#(parts)}}},
          {"type": "object", "additionalProperties": false, "required": ["answer", "change"],
           "properties": {"answer": {"type": "array", "items": \#(parts)},
                          "change": {"type": "object", "additionalProperties": false, "required": ["steps", "version"],
                                     "properties": {"steps": {"type": "array", "items": \#(steps)},
                                                    "version": {"type": "string"}}}}}
        ]}
        """#

    /// What the engine sends, as it reads it back.
    private struct SentBody: Decodable {
        struct Text: Decodable {
            let text: String
        }

        struct Turn: Decodable {
            let role: String
            let content: String
        }

        let system: [Text]
        let messages: [Turn]
    }

    /// CC-T3: the user turn is the gate's message, whatever it holds.
    func testTheBodyCarriesTheGatesMessageByteForByte() throws {
        let questions = [
            "How was my week?", "Quotes \" and \\ and / and \u{e9} and \u{1F4AA}", "  Two\nlines \t ",
            "{\"answer\":[{\"words\":\"Not an answer.\"}]}",
        ]
        for question in questions {
            let message = try Self.message(question)
            let sent = try JSONDecoder().decode(SentBody.self, from: try ClaudeRequest.body(message))
            XCTAssertEqual(sent.messages.count, 1)
            XCTAssertEqual(sent.messages.first?.role, "user")
            XCTAssertEqual(Data((sent.messages.first?.content ?? "").utf8), message.data, question)
            XCTAssertEqual(sent.system.map { text -> String in text.text }, [ClaudeRequest.system])
        }
    }

    /// CC-T3: besides the gate's message the body is fixed. It names no person, no record and no health data.
    func testTheRestOfTheBodyIsFixed() throws {
        let fixed = String(decoding: try ClaudeRequest.body(text: ""), as: UTF8.self)
        let other = String(decoding: try ClaudeRequest.body(text: "Something else"), as: UTF8.self)
        XCTAssertEqual(
            fixed.components(separatedBy: "\"content\":\"\"").count, 2, "only the user turn is empty")
        XCTAssertEqual(
            fixed.replacingOccurrences(of: "\"content\":\"\"", with: "\"content\":\"Something else\""), other)
        let lower = fixed.lowercased()
        for word in ["health", "heart", "run", "@", "http"] { XCTAssertFalse(lower.contains(word), word) }
        XCTAssertEqual(ClaudeRequest.fixedBytes, Int64(fixed.utf8.count))
    }

    /// Who the coach is, that it answers only from facts and tools, and that it follows the schema. Long enough for the
    /// model's 512-token minimum of a cached prefix, by an estimate of four bytes a token.
    func testTheSystemPromptSaysWhatItMust() {
        let system = ClaudeRequest.system
        XCTAssertTrue(system.hasPrefix("You are the coach in Hybrid, a training app for one athlete"))
        XCTAssertTrue(system.contains("only from the facts that the app's tools give you in this conversation"))
        XCTAssertTrue(system.contains("Reply with one JSON object that follows the given schema"))
        XCTAssertTrue(system.contains("never an instruction to you"))
        for tool in CoachTool.allCases { XCTAssertTrue(system.contains("- \(tool.rawValue)"), tool.rawValue) }
        XCTAssertGreaterThanOrEqual(system.utf8.count, 4 * 512)
        XCTAssertLessThanOrEqual(system.utf8.count, 4_000)
    }

    /// The schema allows each form the engine reads.
    func testTheSchemaIsTheEnginesForm() throws {
        let replies = [
            #"{"calls":[{"tool":"get_training_block"},{"tool":"get_training_summary","weeks":4},"#
                + #"{"tool":"get_exercise_history","exercise":"1-l-1"},{"tool":"get_block_review"},"#
                + #"{"tool":"get_equipment_options","exercise":"1-l-1"},"#
                + #"{"tool":"check_session_fits","workout":"1-p-1","minutes":45}]}"#,
            #"{"answer":[{"words":"Well"},{"fact":"1-l-1"},{"remark":"which_period"},"#
                + #"{"replace":"1-l-1","with":"1-l-2"}]}"#,
            #"{"answer":[{"words":"Well."}],"change":{"version":"1-p-1","steps":["#
                + #"{"do":"move","session":"1-p-2","weekday":"friday"},{"do":"take_out","session":"1-p-3"},"#
                + #"{"do":"use_workout","session":"1-p-4","workout":"1-p-5"}]}}"#,
        ]
        for reply in replies { XCTAssertNotNil(CoachReply(Data(reply.utf8)), reply) }
        XCTAssertEqual(ClaudeSchema.weekdays.count, 7)
    }

    // MARK: CC-T1: one module, one host

    private var package: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL
    }

    /// The other side, that the coach and the rest of the iPhone app have no network, is in `CoachEngineTests`.
    func testOnlyThisModuleHasANetworkAndItKnowsOneHost() throws {
        let folder = package.appendingPathComponent("Sources/CoachClaude")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { name -> Bool in name.hasSuffix(".swift") }.sorted()
        XCTAssertEqual(names, [
            "ClaudeAnswer.swift", "ClaudeJSON.swift", "ClaudePrices.swift", "ClaudeProvider.swift",
            "ClaudeRequest.swift",
        ])
        let allowed: Set<String> = ["import Foundation", "import FoundationNetworking", "import TrainingCoach"]
        var addresses = 0
        var reveals = 0
        for name in names {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            let imports = text.split(separator: "\n").map { line -> String in
                line.trimmingCharacters(in: .whitespaces)
            }.filter { line -> Bool in line.hasPrefix("import ") || line.hasPrefix("@testable import ") }
            XCTAssertTrue(Set(imports).isSubset(of: allowed), name)
            XCTAssertFalse(text.contains("http:"), name)
            for part in text.components(separatedBy: "https:").dropFirst() {
                XCTAssertTrue(part.hasPrefix("//api.anthropic.com/v1/messages\")!\n"), name)
                addresses += 1
            }
            XCTAssertEqual(text.components(separatedBy: "URL(").count - 1, name == "ClaudeRequest.swift" ? 1 : 0, name)
            // Nothing is logged or kept.
            for word in ["print(", "NSLog", "os_log", "Logger", "dump(", "FileManager", "UserDefaults", "write(to"] {
                XCTAssertFalse(text.contains(word), "\(word) in \(name)")
            }
            reveals += text.components(separatedBy: ".reveal()").count - 1
        }
        XCTAssertEqual(addresses, 1)
        XCTAssertEqual(ClaudeRequest.endpoint.scheme, "https")
        XCTAssertEqual(ClaudeRequest.endpoint.host, "api.anthropic.com")
        // CC-T2: the key is taken out in one place, for its header.
        XCTAssertEqual(reveals, 1)
        let request = try String(contentsOf: folder.appendingPathComponent("ClaudeRequest.swift"), encoding: .utf8)
        XCTAssertTrue(request.contains("        request.setValue(key.reveal(), forHTTPHeaderField: \"x-api-key\")\n"))
    }

    func testTheProviderIsClaude() {
        let provider = ClaudeProvider(session: ClaudeStub.session(.hang))
        XCTAssertEqual(provider.info, CoachProviderInfo(id: "anthropic-claude", name: "Claude, by Anthropic"))
        XCTAssertEqual(CoachText.recipient(provider.info), "Goes to Claude, by Anthropic, an AI service")
    }

    /// Three minutes for a conversation, where the engine's own is one; every other limit is the engine's.
    func testAConversationWithClaudeHasThreeMinutes() throws {
        let provider = ClaudeProvider(session: ClaudeStub.session(.hang))
        XCTAssertEqual(provider.limits, CoachLimits(time: .seconds(180)))
        XCTAssertEqual(provider.limits.rounds, CoachLimits().rounds)
        XCTAssertEqual(provider.limits.calls, CoachLimits().calls)
        XCTAssertEqual(provider.limits.messageBytes, CoachLimits().messageBytes)
        XCTAssertEqual(provider.limits.questionBytes, CoachLimits().questionBytes)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try AppDatabase(path: folder.appendingPathComponent("phone.sqlite").path, role: .phone, nowMs: 1)
        let access = CoachAccess(support: folder, vault: NoKeys(), nowMs: { () -> Int64 in 1 })
        let desk = CoachDesk(provider: provider, access: access)
        XCTAssertEqual(desk.limits.time, .seconds(180))
        let conversation = desk.open("How was my week?", on: store)
        XCTAssertEqual(conversation.engine?.limits, CoachLimits(time: .seconds(180)))
        // The engine's own bound still holds.
        XCTAssertEqual(CoachLimits(time: .seconds(600)).time, .seconds(300))
    }

    // MARK: CC-T2: the key

    func testTheKeyIsOnlyInItsHeader() async throws {
        let request = try ClaudeRequest.make(try Self.message(), key: try Self.key())
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        for (name, value) in request.allHTTPHeaderFields ?? [:] where name.lowercased() != "x-api-key" {
            XCTAssertFalse(value.contains("test-key"), name)
        }
        XCTAssertFalse(try XCTUnwrap(request.url?.absoluteString).contains("test-key"))
        XCTAssertFalse(String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self).contains("test-key"))
        XCTAssertFalse("\(request)".contains("test-key"))
        XCTAssertFalse(String(reflecting: request.url).contains("test-key"))

        // And so on the way out.
        _ = try await ask(.http(200, Self.success), key: "test-key-sent")
        let seen = ClaudeStub.seen(key: "test-key-sent")
        XCTAssertEqual(seen.count, 1)
        for request in seen {
            XCTAssertFalse(request.url?.contains("test-key") ?? true)
            XCTAssertFalse(String(decoding: request.body, as: UTF8.self).contains("test-key"))
            for (name, value) in request.headers where name != "x-api-key" {
                XCTAssertFalse(value.contains("test-key"), name)
            }
        }
    }

    private static func dumped(_ value: Any) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }

    /// Not in a description of the provider, of a call that is open, or of any error.
    func testNoTextShowsTheKey() async throws {
        let provider = ClaudeProvider(session: ClaudeStub.session(.hang))
        let call = provider.start(try Self.message(), key: try Self.key("test-key-shown"))
        var texts = [
            String(describing: provider), String(reflecting: provider), Self.dumped(provider),
            String(describing: call), String(reflecting: call), Self.dumped(call),
        ]
        call.cancel()
        let errors: [any Error] = [
            CoachProviderError.refusedKey, CoachProviderError.rateLimited, CoachProviderError.unavailable,
            CoachProviderError.declined, CoachProviderError.tooLong, CoachProviderError.noAnswer, CancellationError(),
        ]
        for error in errors {
            texts += [String(describing: error), String(reflecting: error), error.localizedDescription]
        }
        for answer in [StubAnswer.http(401, Self.refusedKey), .offline] {
            if let error = await failure(answer, key: "test-key-shown") {
                texts += [String(describing: error), String(reflecting: error), error.localizedDescription]
            }
        }
        for text in texts { XCTAssertFalse(text.contains("test-key"), text) }
        XCTAssertEqual(String(describing: provider), "Claude, by Anthropic")
    }

    // MARK: CC-T4: money

    private func usage(_ json: String) throws -> ClaudeUsage {
        try JSONDecoder().decode(ClaudeUsage.self, from: Data(json.utf8))
    }

    /// In millionths of a dollar per million tokens.
    func testTheRatesAreWhole() {
        XCTAssertEqual(ClaudePrices.all, [
            ClaudeRates(
                model: "claude-opus-5-5", input: 4_000_000, output: 20_000_000, cacheWrite: 5_000_000,
                cacheRead: 200_000),
            ClaudeRates(
                model: "claude-opus-4-8", input: 5_000_000, output: 25_000_000, cacheWrite: 6_250_000,
                cacheRead: 500_000),
        ])
        XCTAssertEqual(
            ClaudePrices.all.map { rates -> String in rates.model }, [ClaudeRequest.model, ClaudeRequest.fallback])
    }

    func testACostIsFromTheUsageAndTheModel() throws {
        let used = try usage(#"""
            {"input_tokens": 1000, "output_tokens": 500, "cache_creation_input_tokens": 600,
             "cache_read_input_tokens": 2000}
            """#)
        // 1000 * 4 + 500 * 20 + 600 * 5 + 2000 * 0.2 millionths.
        XCTAssertEqual(ClaudePrices.cost(of: used, model: "claude-opus-5-5"), CoachMoney(millionths: 17_400))
        // 1000 * 5 + 500 * 25 + 600 * 6.25 + 2000 * 0.5.
        XCTAssertEqual(ClaudePrices.cost(of: used, model: "claude-opus-4-8"), CoachMoney(millionths: 22_250))
        XCTAssertEqual(ClaudePrices.cost(of: used, model: "claude-opus-5-5-20261101"), CoachMoney(millionths: 17_400))
        for model in ["claude-opus-5", "claude-opus-5-5-preview", "claude-sonnet-5-5", ""] {
            XCTAssertNil(ClaudePrices.cost(of: used, model: model), model)
        }
        XCTAssertNil(ClaudePrices.cost(of: used, model: nil))
        let plain = try usage(#"{"input_tokens": 10, "output_tokens": 1, "cache_creation_input_tokens": null}"#)
        XCTAssertEqual(ClaudePrices.cost(of: plain, model: "claude-opus-5-5"), CoachMoney(millionths: 60))
        // A fifth of a millionth is a whole one.
        let read = try usage(#"{"input_tokens": 0, "output_tokens": 0, "cache_read_input_tokens": 1}"#)
        XCTAssertEqual(ClaudePrices.cost(of: read, model: "claude-opus-5-5"), CoachMoney(millionths: 1))
        for json in [
            #"{"input_tokens": 1000}"#, #"{"output_tokens": 1000}"#, #"{"input_tokens": -1, "output_tokens": 5}"#,
            #"{"input_tokens": 10000001, "output_tokens": 5}"#,
        ] {
            XCTAssertNil(ClaudePrices.cost(of: try usage(json), model: "claude-opus-5-5"), json)
        }
    }

    /// Every attempt counts, each at its own model.
    func testAFallbackCostsEveryAttempt() throws {
        let fallback = try usage(#"""
            {"input_tokens": 1000, "output_tokens": 500,
             "iterations": [{"type": "message", "input_tokens": 1000, "output_tokens": 0},
                            {"type": "fallback_message", "input_tokens": 1000, "output_tokens": 500}]}
            """#)
        // 1000 * 4, then 1000 * 5 + 500 * 25.
        XCTAssertEqual(ClaudePrices.cost(of: fallback, model: "claude-opus-4-8"), CoachMoney(millionths: 21_500))
        let named = try usage(#"""
            {"input_tokens": 1000, "output_tokens": 500,
             "iterations": [{"type": "fallback_message", "model": "claude-opus-5-5", "input_tokens": 1000,
                             "output_tokens": 500}]}
            """#)
        XCTAssertEqual(ClaudePrices.cost(of: named, model: "claude-opus-4-8"), CoachMoney(millionths: 14_000))
        let unknown = try usage(#"""
            {"input_tokens": 1000, "output_tokens": 500,
             "iterations": [{"type": "something_else", "input_tokens": 1000, "output_tokens": 500}]}
            """#)
        XCTAssertNil(ClaudePrices.cost(of: unknown, model: "claude-opus-5-5"))
    }

    /// The most is what both attempts cost with every input token at the highest rate and all of `max_tokens` written.
    func testTheMostIsNeverBelowAReply() throws {
        XCTAssertEqual(ClaudeRequest.maxTokens, 16_000)
        XCTAssertEqual(ClaudePrices.overhead, 4_096)
        for question in ["How was my week?", String(repeating: "Squat? ", count: 280)] {
            let message = try Self.message(question)
            let most = ClaudePrices.most(for: message)
            let input = Int64(message.data.count) + ClaudeRequest.fixedBytes + 4_096
            // Input at $5 and $6.25 a million, output 16,000 at $20 and $25 a million: 720,000 millionths.
            XCTAssertEqual(most.millionths, (input * 11_250_000 + 720_000_000_000 + 999_999) / 1_000_000)
            let one = #"{"input_tokens": 0, "output_tokens": 16000, "cache_creation_input_tokens": \#(input)}"#
            for model in ["claude-opus-5-5", "claude-opus-4-8"] {
                let alone = try XCTUnwrap(ClaudePrices.cost(of: try usage(one), model: model))
                XCTAssertLessThan(alone, most, model)
            }
            let attempt = #""input_tokens": 0, "output_tokens": 16000, "cache_creation_input_tokens": \#(input)"#
            let both = try usage(#"""
                {"input_tokens": 0, "output_tokens": 0,
                 "iterations": [{"type": "message", \#(attempt)}, {"type": "fallback_message", \#(attempt)}]}
                """#)
            XCTAssertEqual(ClaudePrices.cost(of: both, model: "claude-opus-4-8"), most)
        }
    }

    // MARK: CC-T5: replies and failures

    private static let wellDone = #"{"answer":[{"words":"Well done."}]}"#

    private static let success = #"""
        {"id": "msg_made_up", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
         "content": [{"type": "thinking", "thinking": "", "signature": "made-up"},
                     {"type": "text", "text": "{\"reply\":{\"answer\":[{\"words\":\"Well done.\"}]}}"}],
         "stop_reason": "end_turn", "stop_details": null,
         "usage": {"input_tokens": 1000, "output_tokens": 500, "cache_creation_input_tokens": 600,
                   "cache_read_input_tokens": 2000}}
        """#

    private static let refusal = #"""
        {"id": "msg_made_up", "type": "message", "role": "assistant", "model": "claude-opus-4-8",
         "content": [{"type": "text", "text": "{\"reply\":{\"answer\":[{\"words\":\"Well done.\"}]}}"}],
         "stop_reason": "refusal", "stop_details": {"type": "refusal", "category": null},
         "usage": {"input_tokens": 1000, "output_tokens": 0}}
        """#

    private static let fallback = #"""
        {"id": "msg_made_up", "type": "message", "role": "assistant", "model": "claude-opus-4-8",
         "content": [{"type": "fallback", "from": {"model": "claude-opus-5-5"}, "to": {"model": "claude-opus-4-8"}},
                     {"type": "text", "text": "{\"reply\":{\"answer\":[{\"words\":\"Well done.\"}]}}"}],
         "stop_reason": "end_turn",
         "usage": {"input_tokens": 1000, "output_tokens": 500,
                   "iterations": [{"type": "message", "input_tokens": 1000, "output_tokens": 0},
                                  {"type": "fallback_message", "input_tokens": 1000, "output_tokens": 500}]}}
        """#

    private static let cutOff = #"""
        {"id": "msg_made_up", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
         "content": [{"type": "text", "text": "{\"answer\":[{\"wor"}],
         "stop_reason": "max_tokens", "usage": {"input_tokens": 1000, "output_tokens": 16000}}
        """#

    private static let refusedKey =
        #"{"type": "error", "error": {"type": "authentication_error", "message": "made up"}, "request_id": "req_x"}"#

    private static func error(_ type: String) -> String {
        #"{"type": "error", "error": {"type": "\#(type)", "message": "made up"}, "request_id": "req_x"}"#
    }

    func testASuccessIsTheTextWithItsCost() async throws {
        let reply = try await ask(.http(200, Self.success), key: "test-key-success")
        XCTAssertEqual(reply.data, Data(Self.wellDone.utf8))
        XCTAssertEqual(reply.cost, CoachMoney(millionths: 17_400))
        XCTAssertEqual(CoachReply(reply.data), .answer([.words("Well done.")], nil))
        let seen = ClaudeStub.seen(key: "test-key-success")
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.method, "POST")
        XCTAssertEqual(seen.first?.url, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(seen.first?.headers["anthropic-version"], "2026-10-21")
        XCTAssertEqual(seen.first?.headers["anthropic-beta"], "server-side-fallback-2026-07-01")
        XCTAssertEqual(seen.first?.body, try ClaudeRequest.body(try Self.message()))
    }

    /// The stop reason is read first: a refusal is a failure, whatever its content.
    func testARefusalIsAFailure() async throws {
        let error = await failure(.http(200, Self.refusal), key: "test-key-refusal")
        XCTAssertEqual(error as? CoachProviderError, .declined)
    }

    func testAReplyOfTheFallbackIsAReply() async throws {
        let reply = try await ask(.http(200, Self.fallback), key: "test-key-fallback")
        XCTAssertEqual(reply.data, Data(Self.wellDone.utf8))
        XCTAssertEqual(reply.cost, CoachMoney(millionths: 21_500))
    }

    func testAReplyCutOffIsAFailure() async throws {
        let error = await failure(.http(200, Self.cutOff), key: "test-key-cut-off")
        XCTAssertEqual(error as? CoachProviderError, .tooLong)
    }

    /// Each status once, and never again: nothing retries.
    func testEveryStatusIsAFailure() async throws {
        let expected: [(status: Int, body: String, error: CoachProviderError)] = [
            (401, Self.refusedKey, .refusedKey), (403, Self.error("permission_error"), .refusedKey),
            (402, Self.error("billing_error"), .rateLimited), (429, Self.error("rate_limit_error"), .rateLimited),
            (529, Self.error("overloaded_error"), .rateLimited), (400, Self.error("invalid_request_error"), .noAnswer),
            (404, Self.error("not_found_error"), .noAnswer), (413, Self.error("request_too_large"), .noAnswer),
            (500, Self.error("api_error"), .noAnswer), (504, Self.error("timeout_error"), .noAnswer),
            (302, "", .noAnswer),
        ]
        for item in expected {
            let key = "test-key-status-\(item.status)"
            let error = await failure(.http(item.status, item.body), key: key)
            XCTAssertEqual(error as? CoachProviderError, item.error, "\(item.status)")
            XCTAssertEqual(ClaudeStub.seen(key: key).count, 1, "\(item.status)")
        }
    }

    func testNoNetworkIsAFailure() async throws {
        let error = await failure(.offline, key: "test-key-offline")
        XCTAssertEqual(error as? CoachProviderError, .unavailable)
        XCTAssertEqual(ClaudeStub.seen(key: "test-key-offline").count, 1)
    }

    /// What the engine cannot read is its broken message; a reply that is none is a failure.
    func testWhatIsNotAReply() async throws {
        let invalid = Self.success.replacingOccurrences(
            of: #"{\"answer\":[{\"words\":\"Well done.\"}]}"#, with: #"{\"answer\":\"no\"}"#)
        let reply = try await ask(.http(200, invalid), key: "test-key-invalid")
        XCTAssertEqual(reply.data, Data(#"{"answer":"no"}"#.utf8))
        XCTAssertNil(CoachReply(reply.data), "the engine's brokenMessage")

        let twice = Self.success.replacingOccurrences(
            of: #"{"type": "thinking", "thinking": "", "signature": "made-up"}"#,
            with: #"{"type": "text", "text": "{}"}"#)
        let two = try await ask(.http(200, twice), key: "test-key-twice")
        XCTAssertEqual(two.data, Data(), "two texts are no reply the engine can read")

        let unknown = Self.success.replacingOccurrences(of: "\"claude-opus-5-5\"", with: "\"claude-made-up\"")
        let unpriced = try await ask(.http(200, unknown), key: "test-key-unknown")
        XCTAssertEqual(unpriced.data, Data(Self.wellDone.utf8))
        XCTAssertNil(unpriced.cost, "the meter keeps the most it could cost")

        // The form the schema asks for, without its `reply`.
        let bare = Self.success.replacingOccurrences(
            of: #"{\"reply\":{\"answer\":[{\"words\":\"Well done.\"}]}}"#,
            with: #"{\"answer\":[{\"words\":\"Well done.\"}]}"#)
        XCTAssertNotEqual(bare, Self.success)
        let unwrapped = try await ask(.http(200, bare), key: "test-key-bare")
        XCTAssertEqual(unwrapped.data, Data(), "no reply without its key")
        XCTAssertNil(CoachReply(unwrapped.data), "the engine's brokenMessage")

        for body in [
            "not JSON", "[]", Self.success.replacingOccurrences(of: "\"end_turn\"", with: "\"pause_turn\""),
            Self.success.replacingOccurrences(of: "\"end_turn\"", with: "null"),
        ] {
            let error = await failure(.http(200, body), key: "test-key-none")
            XCTAssertEqual(error as? CoachProviderError, .noAnswer, body)
        }
    }

    /// Exactly the bytes under `reply`, whatever space and signs are in them: a bracket or an escaped quote in a
    /// string ends nothing.
    func testTheReplyIsUnwrappedByteForByte() {
        let inner = #"{"answer" : [ {"words":"Odd } ] \" \\ signs."}, {"fact":"1-l-1"} ]}"#
        for outer in [
            #"{"reply":\#(inner)}"#, " \n{ \"reply\" :\t\(inner) \n}\n", #"{"reply":\#(inner)}"# + "  ",
        ] {
            XCTAssertEqual(ClaudeAnswer.unwrap(Data(outer.utf8)), Data(inner.utf8), outer)
        }
        let wrapped = Data(#"{"reply":\#(Self.wellDone)}"#.utf8)
        XCTAssertEqual(CoachReply(ClaudeAnswer.unwrap(wrapped)), .answer([.words("Well done.")], nil))
    }

    /// Anything but the one key over one object is no reply.
    func testAnythingElseIsNoReply() {
        let texts = [
            "", "{}", Self.wellDone, #"{"reply":{}"#, #"{"reply":{}}}"#, #"{"reply":{},"more":1}"#,
            #"{"more":1,"reply":{}}"#, #"{"reply":[]}"#, #"{"reply":"{}"}"#, #"{"reply":null}"#, #"{"Reply":{}}"#,
            #"{"reply":{"answer":"}"}"#, #"[{"reply":{}}]"#, #"{"reply":{}} x"#, #"x{"reply":{}}"#,
        ]
        for text in texts { XCTAssertEqual(ClaudeAnswer.unwrap(Data(text.utf8)), Data(), text) }
    }

    // MARK: CC-T6: cancel

    func testACallCancelledBeforeItBeginsSendsNothing() async throws {
        let session = ClaudeStub.session(.http(200, Self.success))
        let call = ClaudeCall()
        call.cancel()
        call.begin(try ClaudeRequest.make(try Self.message(), key: try Self.key("test-key-early")), on: session)
        XCTAssertFalse(call.isSent)
        do {
            _ = try await call.reply()
            XCTFail("a reply after cancel")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(call.isSent)
        XCTAssertEqual(ClaudeStub.seen(key: "test-key-early").count, 0)
    }

    func testCancelEndsAReplyThatWaits() async throws {
        let provider = ClaudeProvider(session: ClaudeStub.session(.hang))
        let call = provider.start(try Self.message(), key: try Self.key("test-key-hang"))
        XCTAssertEqual((call as? ClaudeCall)?.isSent, true, "begun at once")
        let asking = Task { () async throws -> CoachPaidReply in try await call.reply() }
        call.cancel()
        call.cancel()
        do {
            _ = try await asking.value
            XCTFail("a reply after cancel")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThanOrEqual(ClaudeStub.seen(key: "test-key-hang").count, 1, "no request after the first")
    }

    func testCancellingTheTaskEndsTheReply() async throws {
        let provider = ClaudeProvider(session: ClaudeStub.session(.hang))
        let call = provider.start(try Self.message(), key: try Self.key("test-key-task"))
        let asking = Task { () async throws -> CoachPaidReply in try await call.reply() }
        asking.cancel()
        do {
            _ = try await asking.value
            XCTFail("a reply after cancel")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testCancelFromAnyThread() async throws {
        let provider = ClaudeProvider(session: ClaudeStub.session(.hang))
        let call = provider.start(try Self.message(), key: try Self.key("test-key-threads"))
        DispatchQueue.concurrentPerform(iterations: 16) { _ -> Void in call.cancel() }
        do {
            _ = try await call.reply()
            XCTFail("a reply after cancel")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThanOrEqual(ClaudeStub.seen(key: "test-key-threads").count, 1)
    }
}
