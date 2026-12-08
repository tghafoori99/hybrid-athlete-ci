import Foundation
import TrainingStore

// F5-03: what may leave the phone. `CoachGate.message` is the only thing that can make a `CoachOutgoing`, and a
// provider is given nothing else.

/// Which data classes may go to a provider. By default none.
public struct CoachPolicy: Equatable, Sendable {
    /// What can be allowed at all. Apple Health has no value here, so no policy can allow it.
    public enum Allowed: String, CaseIterable, Hashable, Sendable {
        case plan, logged, words

        var dataClass: CoachClass {
            switch self {
            case .plan: return .plan
            case .logged: return .logged
            case .words: return .words
            }
        }
    }

    public let allowed: Set<Allowed>

    public init(allowing allowed: Set<Allowed> = []) {
        self.allowed = allowed
    }

    /// Every class has to be allowed, whatever else a value was made from.
    public func allows(_ classes: Set<CoachClass>) -> Bool {
        let open = Set(allowed.map { item -> CoachClass in item.dataClass })
        return classes.isSubset(of: open)
    }
}

/// A message for a provider. It can only be made in this file.
public struct CoachOutgoing: Equatable, Sendable {
    /// JSON with sorted keys.
    public let data: Data

    fileprivate init(_ data: Data) {
        self.data = data
    }
}

enum CoachGate {
    /// The facts a provider may have. Nothing is left of the others.
    static func open(_ facts: [CoachFact], _ policy: CoachPolicy) -> [CoachFact] {
        facts.filter { fact -> Bool in policy.allows(fact.classes) }
    }

    /// The whole conversation, from the start. `refusal` is why the last answer was not taken.
    static func message(
        question: String, turns: [CoachToolResult], refusal: CoachRefusal? = nil, policy: CoachPolicy
    ) throws -> CoachOutgoing {
        let sent = turns.map { turn -> Message.Turn in
            let facts = open(turn.facts, policy)
            let ids = Set(facts.map { fact -> String in fact.id })
            // From the tool and the policy alone, so that it is the same with and without a record. Health always is.
            let closed = CoachClass.allCases.filter { item -> Bool in
                item == .health || (turn.call.tool.classes.contains(item) && !policy.allows([item]))
            }
            return Message.Turn(
                call: CoachWireCall(turn.call), isValid: turn.isValid,
                facts: facts.map { fact -> Message.Fact in
                    Message.Fact(
                        id: fact.id, kind: fact.kind.rawValue, value: fact.value.text, sport: fact.sport?.rawValue,
                        period: fact.period?.text,
                        // Not the ID of a fact that is withheld.
                        about: fact.about.flatMap { id -> String? in ids.contains(id) ? id : nil })
                },
                withheld: closed.map { item -> String in item.rawValue })
        }
        let message = Message(
            question: policy.allows([.words]) ? question : "withheld", turns: sent, refused: refusal?.rawValue)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return CoachOutgoing(try encoder.encode(message))
    }

    private struct Message: Encodable {
        struct Fact: Encodable {
            let id: String
            let kind: String
            /// With its unit.
            let value: String
            let sport: String?
            let period: String?
            let about: String?
        }

        struct Turn: Encodable {
            let call: CoachWireCall
            let isValid: Bool
            let facts: [Fact]
            /// Health, and the classes this tool can give and the policy does not allow.
            let withheld: [String]
        }

        let question: String
        let turns: [Turn]
        let refused: String?
    }
}
