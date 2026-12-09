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
                if isUnconnected(failed.code) { throw CoachUncharged(CoachProviderError.unavailable) }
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

    /// The object under `reply`, from an object with that one key, as JSON again. Anything else is empty, which the
    /// engine reads as a broken message. Whether it is a `CoachReply` is the engine's to judge.
    static func unwrap(_ text: Data) -> Data {
        guard let wrapper = (try? JSONSerialization.jsonObject(with: text)) as? [String: Any],
              wrapper.keys.sorted() == ["reply"], let reply = wrapper["reply"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
        else { return Data() }
        return data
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
