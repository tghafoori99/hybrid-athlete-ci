import Foundation

/// F5-04a: an amount in whole millionths of a US dollar, never below zero.
public struct CoachMoney: Comparable, Hashable, Sendable {
    /// A million dollars. Anything above it is brought down to it, so no sum can overflow.
    static let most: Int64 = 1_000_000_000_000

    public let millionths: Int64

    public init(millionths: Int64) {
        self.millionths = min(max(millionths, 0), Self.most)
    }

    public static let zero = CoachMoney(millionths: 0)

    /// The monthly limits to choose from.
    public static let limits: [CoachMoney] = [1, 2, 5, 10, 20, 50].map { (dollars: Int64) -> CoachMoney in
        CoachMoney(millionths: dollars * 1_000_000)
    }

    public static func < (one: CoachMoney, other: CoachMoney) -> Bool { one.millionths < other.millionths }

    public static func + (one: CoachMoney, other: CoachMoney) -> CoachMoney {
        CoachMoney(millionths: one.millionths + other.millionths)
    }

    /// "$5", "$0.04". Part of a cent counts as a whole one, so it never looks like less.
    public var text: String {
        let cents = (millionths + 9_999) / 10_000
        let rest = cents % 100
        if rest == 0 { return "$\(cents / 100)" }
        return "$\(cents / 100).\(rest < 10 ? "0" : "")\(rest)"
    }
}
