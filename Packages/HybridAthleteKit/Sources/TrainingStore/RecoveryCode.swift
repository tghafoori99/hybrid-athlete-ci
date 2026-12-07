import Foundation

// F3-05: the code that opens a backup. Made at random on the phone, never by the owner.

/// 27 random symbols of 5 bits (135 bits) and a check symbol, shown in groups of four.
///
/// The symbols leave out I, L, O and U, which are easily misread. The check symbol is no secret and
/// protects nothing: it tells a typing mistake from a wrong file. It finds every single wrong symbol
/// and every two symbols that changed places.
///
/// The code never appears in a description, so it cannot reach a log or Diagnostics by accident.
public struct RecoveryCode: Equatable, Sendable {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    static let secretSymbols = 27

    private let symbols: String

    /// What the owner typed or pasted. Case, spaces and dashes do not matter; O counts as 0, I and L as
    /// 1. Nil when it is not a whole code or its check symbol does not fit.
    public init?(_ text: String) {
        var values: [Int] = []
        var symbols = ""
        for character in text.uppercased() {
            if character.isWhitespace || character == "-" || character == "\u{2013}" || character == "\u{2014}" { continue }
            let symbol: Character
            switch character {
            case "O": symbol = "0"
            case "I", "L": symbol = "1"
            default: symbol = character
            }
            guard let value = Self.alphabet.firstIndex(of: symbol) else { return nil }
            values.append(value)
            symbols.append(symbol)
        }
        guard values.count == Self.secretSymbols + 1, Self.remainder(values) == 0 else { return nil }
        self.symbols = symbols
    }

    /// A new code from `cipher`'s random bytes. A byte has 8 times as many values as there are symbols,
    /// so every symbol is equally likely.
    public static func make(with cipher: any BackupCipher) throws -> RecoveryCode {
        let random = try cipher.randomBytes(secretSymbols)
        guard random.count == secretSymbols else { throw BackupProblem.failed }
        var values = random.map { byte -> Int in Int(byte) % alphabet.count }
        values.append(timesX(remainder(values)))
        guard let code = RecoveryCode(String(values.map { value -> Character in alphabet[value] })) else {
            throw BackupProblem.failed
        }
        return code
    }

    /// "ABCD-EFGH-…": for the owner's eyes, the clipboard and the Keychain only.
    public var text: String {
        var text = ""
        for (index, symbol) in symbols.enumerated() {
            if index > 0, index % 4 == 0 { text.append("-") }
            text.append(symbol)
        }
        return text
    }

    /// What the key is derived from: the random symbols, without the check symbol.
    var secret: Data { Data(symbols.prefix(Self.secretSymbols).utf8) }

    /// The symbols as a polynomial over the field of 32 elements, at its generator x. 0 for a whole code.
    private static func remainder(_ values: [Int]) -> Int {
        values.reduce(0) { sum, value -> Int in timesX(sum) ^ value }
    }

    /// Times x, modulo x^5 + x^2 + 1.
    private static func timesX(_ value: Int) -> Int {
        let doubled = value << 1
        return doubled > 31 ? doubled ^ 0b100101 : doubled
    }
}

extension RecoveryCode: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "RecoveryCode(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}
