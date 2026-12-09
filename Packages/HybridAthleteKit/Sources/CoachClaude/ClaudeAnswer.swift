import Foundation
import TrainingCoach
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// F5-04b: what came back, as the engine's values. Every failure is one of `CoachProviderError`, which carries no text:
// nothing the service says is shown or kept (shared/error-codes.md: branch on the status, never on the message). A
// failure that provably cost nothing comes as `CoachUncharged`, and the meter gives the reservation back.

enum ClaudeAnswer {
    /// No connection was made, so nothing was sent.
    static func isUnconnected(_ code: URLError.Code) -> Bool {
        switch code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    static func read(_ data: Data?, _ response: URLResponse?, _ error: (any Error)?) -> ClaudeCall.Outcome {
        Result { () throws -> CoachPaidReply in try reply(data, response, error) }
    }

    static func reply(_ data: Data?, _ response: URLResponse?, _ error: (any Error)?) throws -> CoachPaidReply {
        if let error {
            if let failed = error as? URLError {
                if failed.code == .cancelled { throw CancellationError() }
                // A response or any byte of one: the service was reached, and can have charged.
                let isReached = response != nil || !(data ?? Data()).isEmpty
                if !isReached, isUnconnected(failed.code) { throw CoachUncharged(CoachProviderError.unavailable) }
            }
            // The connection broke or timed out: what was sent can have been paid for.
            throw CoachProviderError.unavailable
        }
        guard let response = response as? HTTPURLResponse, let data else { throw CoachProviderError.noAnswer }
        try check(response.statusCode)
        return try reply(data)
    }

    /// The status alone. Those that the service refuses before any work cost nothing.
    static func check(_ status: Int) throws {
        switch status {
        case 200...299: return
        // The key is wrong, revoked, or not allowed to do this.
        case 401, 403: throw CoachUncharged(CoachProviderError.refusedKey)
        // Busy, overloaded, or the account's own spending cap.
        case 429, 529: throw CoachUncharged(CoachProviderError.rateLimited)
        // No credit left: the same words as busy, as approved, and the reservation stays.
        case 402: throw CoachProviderError.rateLimited
        // A request the service did not take.
        case 400, 404, 413: throw CoachUncharged(CoachProviderError.noAnswer)
        default: throw CoachProviderError.noAnswer
        }
    }

    /// A body of a status in 200 to 299. The stop reason is read before anything else of it.
    static func reply(_ data: Data) throws -> CoachPaidReply {
        let decoder = JSONDecoder()
        guard let stop = try? decoder.decode(Stop.self, from: data) else { throw CoachProviderError.noAnswer }
        // Also when the fallback model declined too.
        if stop.reason == "refusal" { throw CoachProviderError.declined }
        if stop.reason == "max_tokens" { throw CoachProviderError.tooLong }
        guard stop.reason == "end_turn" else { throw CoachProviderError.noAnswer }
        guard let body = try? decoder.decode(Body.self, from: data) else { throw CoachProviderError.noAnswer }
        let texts = body.content.filter { block -> Bool in block.type == "text" }
            .map { block -> String in block.text ?? "" }
        // Anything but one text is no reply the engine can read, and it says so: a broken message.
        let text = texts.count == 1 ? texts[0] : ""
        let fellBack = body.content.contains { block -> Bool in block.type == "fallback" }
        let usage = (try? decoder.decode(Used.self, from: data))?.usage
        let cost = usage.flatMap { used -> CoachMoney? in
            ClaudePrices.cost(of: used, model: body.model, fellBack: fellBack)
        }
        return CoachPaidReply(data: unwrap(Data(text.utf8)), cost: cost)
    }

    /// The bytes of the object under `reply`, exactly as Claude wrote them, so that the engine's size check sees them
    /// all. Anything but strict JSON of one object with that one key is empty, which the engine reads as a broken
    /// message. Whether the bytes are a `CoachReply` is the engine's to judge.
    static func unwrap(_ text: Data) -> Data {
        ClaudeStrictJSON.reply(in: text) ?? Data()
    }

    private struct Stop: Decodable {
        let reason: String?

        private enum Key: String, CodingKey {
            case reason = "stop_reason"
        }

        init(from decoder: any Decoder) throws {
            reason = try decoder.container(keyedBy: Key.self).decodeIfPresent(String.self, forKey: .reason)
        }
    }

    private struct Body: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }

        /// The model that wrote the message: the fallback's after a refusal.
        let model: String?
        let content: [Block]
    }

    private struct Used: Decodable {
        let usage: ClaudeUsage?
    }
}

/// A strict reader of JSON as RFC 8259 has it, for the text Claude writes. Foundation's reader lets through text that
/// is not JSON, such as a comma before a closing bracket, and keeps one of two equal keys.
struct ClaudeStrictJSON {
    /// Deep enough for any reply, and no deeper.
    static let deepest = 64

    private let bytes: [UInt8]
    private var at = 0

    private init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// The bytes of the object under the one key `reply` of the one object in the text, exactly as written. Nil for
    /// anything else: other JSON, another key, `reply` twice, or a value that is no object.
    static func reply(in text: Data) -> Data? {
        var reader = ClaudeStrictJSON([UInt8](text))
        guard let range = reader.wrapper() else { return nil }
        return Data(reader.bytes[range])
    }

    private mutating func wrapper() -> Range<Int>? {
        space()
        guard take(UInt8(ascii: "{")) else { return nil }
        var reply: Range<Int>?
        repeat {
            space()
            guard let key = name() else { return nil }
            // Compared as read, so that an escaped `reply` is the same key.
            guard key == "reply", reply == nil else { return nil }
            space()
            guard take(UInt8(ascii: ":")) else { return nil }
            space()
            let start = at
            guard peek == UInt8(ascii: "{"), value(depth: 1) else { return nil }
            reply = start..<at
            space()
        } while take(UInt8(ascii: ","))
        guard take(UInt8(ascii: "}")) else { return nil }
        space()
        guard at == bytes.count else { return nil }
        return reply
    }

    /// A string, as its text.
    private mutating func name() -> String? {
        let start = at
        guard string() else { return nil }
        let quoted = Data(bytes[start..<at])
        return try? JSONDecoder().decode(String.self, from: quoted)
    }

    private mutating func value(depth: Int) -> Bool {
        guard depth <= Self.deepest, let first = peek else { return false }
        switch first {
        case UInt8(ascii: "{"): return object(depth: depth)
        case UInt8(ascii: "["): return array(depth: depth)
        case UInt8(ascii: "\""): return string()
        case UInt8(ascii: "t"): return word("true")
        case UInt8(ascii: "f"): return word("false")
        case UInt8(ascii: "n"): return word("null")
        default: return number()
        }
    }

    private mutating func object(depth: Int) -> Bool {
        at += 1
        space()
        if take(UInt8(ascii: "}")) { return true }
        repeat {
            space()
            guard string() else { return false }
            space()
            guard take(UInt8(ascii: ":")) else { return false }
            space()
            guard value(depth: depth + 1) else { return false }
            space()
        } while take(UInt8(ascii: ","))
        return take(UInt8(ascii: "}"))
    }

    private mutating func array(depth: Int) -> Bool {
        at += 1
        space()
        if take(UInt8(ascii: "]")) { return true }
        repeat {
            space()
            guard value(depth: depth + 1) else { return false }
            space()
        } while take(UInt8(ascii: ","))
        return take(UInt8(ascii: "]"))
    }

    private mutating func string() -> Bool {
        guard take(UInt8(ascii: "\"")) else { return false }
        while let byte = peek {
            at += 1
            if byte == UInt8(ascii: "\"") { return true }
            if byte == UInt8(ascii: "\\") {
                guard let escaped = peek else { return false }
                at += 1
                if escaped == UInt8(ascii: "u") {
                    for _ in 0..<4 {
                        guard let digit = peek, Self.isHex(digit) else { return false }
                        at += 1
                    }
                } else {
                    guard Self.escapes.contains(escaped) else { return false }
                }
            } else {
                // No control character unescaped.
                guard byte >= 0x20 else { return false }
            }
        }
        return false
    }

    private static let escapes: Set<UInt8> = Set("\"\\/bfnrt".utf8)

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F"))
    }

    private mutating func number() -> Bool {
        _ = take(UInt8(ascii: "-"))
        if !take(UInt8(ascii: "0")) {
            guard digits() else { return false }
        }
        if take(UInt8(ascii: ".")) {
            guard digits() else { return false }
        }
        if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
            at += 1
            if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { at += 1 }
            guard digits() else { return false }
        }
        return true
    }

    private mutating func digits() -> Bool {
        let start = at
        while let byte = peek, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") { at += 1 }
        return at > start
    }

    private mutating func word(_ text: String) -> Bool {
        for byte in text.utf8 {
            guard take(byte) else { return false }
        }
        return true
    }

    private var peek: UInt8? { at < bytes.count ? bytes[at] : nil }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        at += 1
        return true
    }

    private mutating func space() {
        while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { at += 1 }
    }
}
