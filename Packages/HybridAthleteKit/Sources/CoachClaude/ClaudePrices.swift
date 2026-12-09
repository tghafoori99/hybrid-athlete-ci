import Foundation
import TrainingCoach

// F5-04b: what a message can cost, and what it did cost. Every rate in one place, in millionths of a US dollar per
// million tokens, so that each is a whole number: $4 per million tokens is 4_000_000, $0.20 is 200_000.
//
// Sources, from the Claude API reference: input and output of both models as approved (D-F5-01), and also in
// shared/model-migration.md. Claude Opus 5.5's cache writes ($5, five minutes) and reads ($0.20):
// shared/model-migration.md, "What carries over unchanged from Claude Opus 5". Claude Opus 4.8's cache writes (1.25
// times input, five minutes): shared/prompt-caching.md, "Economics". Its cache reads (0.1 times input on every model
// not named otherwise): shared/model-migration.md, the pricing of Claude Fable 5.1.

struct ClaudeRates: Equatable, Sendable {
    let model: String
    let input: Int64
    let output: Int64
    /// Five minutes, the only time this package asks for.
    let cacheWrite: Int64
    let cacheRead: Int64
}

/// Tokens as a reply counts them.
struct ClaudeTokens: Decodable, Equatable, Sendable {
    let input: Int64?
    let output: Int64?
    let cacheWrite: Int64?
    let cacheRead: Int64?

    private enum Key: String, CodingKey {
        case input = "input_tokens"
        case output = "output_tokens"
        case cacheWrite = "cache_creation_input_tokens"
        case cacheRead = "cache_read_input_tokens"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        input = try values.decodeIfPresent(Int64.self, forKey: .input)
        output = try values.decodeIfPresent(Int64.self, forKey: .output)
        cacheWrite = try values.decodeIfPresent(Int64.self, forKey: .cacheWrite)
        cacheRead = try values.decodeIfPresent(Int64.self, forKey: .cacheRead)
    }
}

/// A reply's `usage`. With a fallback, `iterations` has every attempt and the top level only the last one.
struct ClaudeUsage: Decodable, Sendable {
    struct Attempt: Decodable, Sendable {
        let type: String?
        let model: String?
        let tokens: ClaudeTokens

        private enum Key: String, CodingKey {
            case type, model
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            type = try values.decodeIfPresent(String.self, forKey: .type)
            model = try values.decodeIfPresent(String.self, forKey: .model)
            tokens = try ClaudeTokens(from: decoder)
        }
    }

    let tokens: ClaudeTokens
    let iterations: [Attempt]?

    private enum Key: String, CodingKey {
        case iterations
    }

    init(from decoder: any Decoder) throws {
        tokens = try ClaudeTokens(from: decoder)
        iterations = try decoder.container(keyedBy: Key.self).decodeIfPresent([Attempt].self, forKey: .iterations)
    }
}

enum ClaudePrices {
    static let opus = ClaudeRates(
        model: ClaudeRequest.model, input: 4_000_000, output: 20_000_000, cacheWrite: 5_000_000, cacheRead: 200_000)
    static let fallback = ClaudeRates(
        model: ClaudeRequest.fallback, input: 5_000_000, output: 25_000_000, cacheWrite: 6_250_000, cacheRead: 500_000)
    /// Every model a request can run on. After a refusal the fallback runs in the same request, and both can be paid.
    static let all = [opus, fallback]
    /// Tokens of a request beyond its bytes: roles, the schema as the model sees it, and the like. Generous.
    static let overhead: Int64 = 4_096
    /// More of one kind in one reply is no count to trust.
    static let mostTokens: Int64 = 10_000_000

    /// Every model's whole attempt: the input as many tokens as it has bytes, all at its highest input rate, and
    /// `max_tokens` of output. Never below what a reply can cost.
    static func most(for message: CoachOutgoing) -> CoachMoney {
        let input = Int64(message.data.count) + ClaudeRequest.fixedBytes + overhead
        var parts: Int64 = 0
        for rates in all {
            let highest = max(rates.input, rates.cacheWrite, rates.cacheRead)
            parts += input * highest + ClaudeRequest.maxTokens * rates.output
        }
        return money(parts)
    }

    /// From the reply's usage and the model of each attempt. Nil when either is missing or unknown: then the meter
    /// keeps the most it could cost.
    static func cost(of usage: ClaudeUsage, model: String?) -> CoachMoney? {
        var attempts: [(tokens: ClaudeTokens, model: String?)] = [(usage.tokens, model)]
        if let iterations = usage.iterations, !iterations.isEmpty {
            attempts = iterations.map { attempt -> (tokens: ClaudeTokens, model: String?) in
                (attempt.tokens, attempt.model ?? ranOn(attempt.type))
            }
        }
        guard attempts.count <= 4 else { return nil }
        var parts: Int64 = 0
        for attempt in attempts {
            guard let known = attempt.model.flatMap({ name -> ClaudeRates? in rates(for: name) }),
                  let part = price(attempt.tokens, at: known)
            else { return nil }
            parts += part
        }
        return money(parts)
    }

    /// The model's own name, or the same with its date: "claude-opus-5-5-20261101".
    static func rates(for model: String) -> ClaudeRates? {
        all.first { rates -> Bool in model == rates.model || isSnapshot(model, of: rates.model) }
    }

    /// Part of a millionth counts as a whole one.
    static func money(_ parts: Int64) -> CoachMoney {
        CoachMoney(millionths: (parts + 999_999) / 1_000_000)
    }

    private static func isSnapshot(_ model: String, of name: String) -> Bool {
        guard model.hasPrefix(name + "-") else { return false }
        let date = model.dropFirst(name.count + 1)
        return date.count == 8 && date.allSatisfy { sign -> Bool in sign.isASCII && sign.isNumber }
    }

    /// An attempt that does not name its model: the requested one, or after a refusal the one fallback.
    private static func ranOn(_ type: String?) -> String? {
        switch type {
        case "message"?: return ClaudeRequest.model
        case "fallback_message"?: return ClaudeRequest.fallback
        default: return nil
        }
    }

    /// In millionths of a dollar times a million.
    private static func price(_ tokens: ClaudeTokens, at rates: ClaudeRates) -> Int64? {
        guard let input = tokens.input, let output = tokens.output else { return nil }
        let written = tokens.cacheWrite ?? 0
        let read = tokens.cacheRead ?? 0
        let counts = [input, output, written, read]
        guard counts.allSatisfy({ count -> Bool in count >= 0 && count <= mostTokens }) else { return nil }
        return input * rates.input + output * rates.output + written * rates.cacheWrite + read * rates.cacheRead
    }
}
