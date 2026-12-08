import Foundation

// F5-04a: the owner's key for a provider. It goes from the secure field to the Keychain, and from there to the provider
// with each message. No text shows it: not a description, a dump or an error (T8).

public struct CoachKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let longest = 500

    private let secret: String

    /// What was typed or pasted, without the space around it. Nil for what cannot be a key: nothing, a space or a line
    /// break inside, a sign that is not ASCII, or far too much.
    public init?(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPlain = text.utf8.allSatisfy { byte -> Bool in byte > 32 && byte < 127 }
        guard !text.isEmpty, text.utf8.count <= Self.longest, isPlain else { return nil }
        secret = text
    }

    /// For the Keychain and the provider only. Never for a text.
    public func reveal() -> String { secret }

    public var description: String { "a key" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Where the key is: the Keychain, for this device only.
public protocol CoachKeyVault: Sendable {
    /// Nil only when there is none. It throws when that is not known.
    func load() throws -> CoachKey?
    /// In the place of an earlier one.
    func save(_ key: CoachKey) throws
    /// Also when there is none.
    func remove() throws
}
