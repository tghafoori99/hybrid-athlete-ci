import Foundation
import TrainingCoach

// F5-04b: what a message can cost, and what it did cost. Every rate in one place, in millionths of a US dollar per
// million tokens, so that each is a whole number: $4 per million tokens is 4_000_000, $0.20 is 200_000.
//
// Sources, from the Claude API reference: input and output of both models as approved (D-F5-01), and also in
// shared/model-migration.md. Claude Opus 5.5's cache writes ($5, five minutes) and reads ($0.20):
// shared/model-migration.md, "What carries over unchanged from Claude Opus 5". Claude Opus 4.8's cache writes (1.25
// times input, five minutes): shared/prompt-caching.md, "Economics". Its cache reads (0.1 times input on every model
// not named otherwise): shared/model-migration.md, the pricing of Claude Fable 5.1. US-only inference costs 1.1 times
// every rate: shared/google-cloud-anthropic-managed.md, "the same 1.1x multiplier as on the Claude API".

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

/// A reply's `usage`.
struct ClaudeUsage: Decodable, Sendable {
    let tokens: ClaudeTokens
    /// Where it ran, which sets the price: "global" or "us".
    let geography: String?
    /// It has `iterations`: more than one attempt, or a record of them, which this package does not price.
    let hasAttempts: Bool

    private enum Key: String, CodingKey {
        case geography = "inference_geo"
        case iterations
    }

    init(from decoder: any Decoder) throws {
        tokens = try ClaudeTokens(from: decoder)
        let values = try decoder.container(keyedBy: Key.self)
        geography = try? values.decodeIfPresent(String.self, forKey: .geography)
        hasAttempts = values.contains(.iterations)
    }
}

enum ClaudePrices {
    static let opus = ClaudeRates(
        model: ClaudeRequest.model, input: 4_000_000, output: 20_000_000, cacheWrite: 5_000_000, cacheRead: 200_000)
    static let fallback = ClaudeRates(
        model: ClaudeRequest.fallback, input: 5_000_000, output: 25_000_000, cacheWrite: 6_250_000, cacheRead: 500_000)
    /// Every model a request can run on. After a refusal the fallback runs in the same request, and both can be paid.
    static let all = [opus, fallback]
    /// Each rate times this, in tenths: 1.0 where it ran anywhere, 1.1 where it ran only in the US.
    static let geographies: [String: Int64] = ["global": 10, "us": 11]
    /// The highest of them, for the most.
    static let highestGeography: Int64 = 11
    /// Tokens of a request beyond its bytes: roles, the schema as the model sees it, and the like. Generous.
    static let overhead: Int64 = 4_096
    /// More of one kind in one reply is no count to trust.
    static let mostTokens: Int64 = 10_000_000

    /// Every model's whole attempt: the input as many tokens as it has bytes, all at its highest input rate, and
    /// `max_tokens` of output, everything at the highest geography. Never below what a reply can cost. F5-04c: with the
    /// fixed part of a body with this message's tools.
    static func most(for message: CoachOutgoing) -> CoachMoney {
        let input = Int64(message.data.count) + ClaudeRequest.fixedSize(of: message) + overhead
        var parts: Int64 = 0
        for rates in all {
            let highest = max(rates.input, rates.cacheWrite, rates.cacheRead)
            parts += input * highest + ClaudeRequest.maxTokens * rates.output
        }
        return money(parts, tenths: highestGeography)
    }

    /// Only for one attempt on the requested model, with every count and its geography. Anything else, a fallback
    /// above all, is nil: then the meter keeps the most it could cost.
    static func cost(of usage: ClaudeUsage, model: String?, fellBack: Bool) -> CoachMoney? {
        guard !fellBack, !usage.hasAttempts else { return nil }
        guard let model, isRequested(model) else { return nil }
        guard let tenths = usage.geography.flatMap({ name -> Int64? in geographies[name] }) else { return nil }
        guard let parts = price(usage.tokens, at: opus) else { return nil }
        return money(parts, tenths: tenths)
    }

    /// The requested model's own name, or the same with its date: "claude-opus-5-5-20261101".
    static func isRequested(_ model: String) -> Bool {
        model == opus.model || isSnapshot(model, of: opus.model)
    }

    /// Part of a millionth counts as a whole one.
    static func money(_ parts: Int64, tenths: Int64) -> CoachMoney {
        CoachMoney(millionths: (parts * tenths + 9_999_999) / 10_000_000)
    }

    private static func isSnapshot(_ model: String, of name: String) -> Bool {
        guard model.hasPrefix(name + "-") else { return false }
        let date = model.dropFirst(name.count + 1)
        return date.count == 8 && date.allSatisfy { sign -> Bool in sign.isASCII && sign.isNumber }
    }

    /// In millionths of a dollar times a million. Every count is needed: one that is missing is not known.
    private static func price(_ tokens: ClaudeTokens, at rates: ClaudeRates) -> Int64? {
        guard let input = tokens.input, let output = tokens.output, let written = tokens.cacheWrite,
              let read = tokens.cacheRead
        else { return nil }
        let counts = [input, output, written, read]
        guard counts.allSatisfy({ count -> Bool in count >= 0 && count <= mostTokens }) else { return nil }
        return input * rates.input + output * rates.output + written * rates.cacheWrite + read * rates.cacheRead
    }
}
