import Foundation
import TrainingCoach
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// F5-04b: what came back, as the engine's values. Every failure is one of `CoachProviderError`, which carries no text:
// nothing the service says is shown or kept (shared/error-codes.md: branch on the status, never on the message).

enum ClaudeAnswer {
    static func read(_ data: Data?, _ response: URLResponse?, _ error: (any Error)?) -> ClaudeCall.Outcome {
        Result { () throws -> CoachPaidReply in try reply(data, response, error) }
    }

    static func reply(_ data: Data?, _ response: URLResponse?, _ error: (any Error)?) throws -> CoachPaidReply {
        if let error {
            if let stopped = error as? URLError, stopped.code == .cancelled { throw CancellationError() }
            // No network, or the connection broke.
            throw CoachProviderError.unavailable
        }
        guard let response = response as? HTTPURLResponse, let data else { throw CoachProviderError.noAnswer }
        try check(response.statusCode)
        return try reply(data)
    }

    /// The status alone.
    static func check(_ status: Int) throws {
        switch status {
        case 200...299: return
        // The key is wrong, revoked, or not allowed to do this.
        case 401, 403: throw CoachProviderError.refusedKey
        // Busy, overloaded, the account's own spending cap, or no credit left.
        case 402, 429, 529: throw CoachProviderError.rateLimited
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
        let usage = (try? decoder.decode(Used.self, from: data))?.usage
        let cost = usage.flatMap { used -> CoachMoney? in ClaudePrices.cost(of: used, model: body.model) }
        return CoachPaidReply(data: unwrap(Data(text.utf8)), cost: cost)
    }

    /// The bytes of the object under `reply`, exactly as written, from `{"reply": {...}}` with nothing else in it.
    /// Anything else is empty, which the engine reads as a broken message. Whether those bytes are a `CoachReply` is
    /// the engine's to judge.
    static func unwrap(_ text: Data) -> Data {
        let bytes = [UInt8](text)
        var at = 0
        func space() {
            while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
        }
        func take(_ expected: [UInt8]) -> Bool {
            guard bytes.count - at >= expected.count, Array(bytes[at..<(at + expected.count)]) == expected else {
                return false
            }
            at += expected.count
            return true
        }
        space()
        guard take(Array("{".utf8)) else { return Data() }
        space()
        guard take(Array("\"reply\"".utf8)) else { return Data() }
        space()
        guard take(Array(":".utf8)) else { return Data() }
        space()
        let start = at
        guard let end = objectEnd(bytes, from: start) else { return Data() }
        at = end
        space()
        guard take(Array("}".utf8)) else { return Data() }
        space()
        guard at == bytes.count else { return Data() }
        return Data(bytes[start..<end])
    }

    /// Just past the object that begins at `start`, counting brackets outside strings. Nil if none begins there or it
    /// does not end.
    private static func objectEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "{") else { return nil }
        var depth = 0
        var inString = false
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if byte == UInt8(ascii: "\\") {
                    index += 1
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                depth += 1
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return nil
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
