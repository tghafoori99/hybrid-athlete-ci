import Foundation

// F5-04b: a JSON value that is built in code and encoded with sorted keys, so that a body is the same bytes every time.

enum ClaudeJSON: Encodable, Equatable, Sendable {
    case string(String)
    case integer(Int64)
    case bool(Bool)
    case array([ClaudeJSON])
    case object([String: ClaudeJSON])

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(_ name: String) {
            stringValue = name
        }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) { return nil }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .string(let text):
            var value = encoder.singleValueContainer()
            try value.encode(text)
        case .integer(let number):
            var value = encoder.singleValueContainer()
            try value.encode(number)
        case .bool(let flag):
            var value = encoder.singleValueContainer()
            try value.encode(flag)
        case .array(let items):
            var values = encoder.unkeyedContainer()
            for item in items { try values.encode(item) }
        case .object(let members):
            var values = encoder.container(keyedBy: Key.self)
            for (name, member) in members { try values.encode(member, forKey: Key(name)) }
        }
    }

    /// With sorted keys and plain slashes.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
