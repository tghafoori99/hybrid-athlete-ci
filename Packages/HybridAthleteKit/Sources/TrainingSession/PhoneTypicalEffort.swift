import Foundation
import TrainingStore

// UI2-5, decision D-V2-01: Settings, `Typical effort`. The five efforts the plan's load is worked out with, each 1 to
// 10 on the effort picker, and `Reset to defaults`. The words and the rules of the screen; the app passes taps.

public enum TypicalEffortText {
    public static let title = "Typical effort"
    public static let reset = "Reset to defaults"
    /// The Settings row, when every one is its default.
    public static let defaults = "Defaults"
    /// The Settings row, when one or more was changed.
    public static let own = "Your own"
    public static let footer = "Planned load is minutes × these. A lighter week takes each one lower."
    public static let notSaved = "Not saved. Try again."
    public static let couldNotRead = "Could not read the typical efforts"

    public static func name(_ kind: PlannedPart.Kind) -> String {
        switch kind {
        case .gym: return "Gym"
        case .easyRun: return "Easy run"
        case .longRun: return "Long run"
        case .bjjClass: return "BJJ class"
        case .bjjSparring: return "BJJ sparring"
        }
    }

    /// "Default 6", under a value that is not its default.
    public static func defaultValue(_ effort: Int64) -> String { "Default \(effort)" }
}

extension TypicalEffort {
    /// The effort of one kind of session.
    public subscript(_ kind: PlannedPart.Kind) -> Int64 {
        get {
            switch kind {
            case .gym: return gym
            case .easyRun: return easyRun
            case .longRun: return longRun
            case .bjjClass: return bjjClass
            case .bjjSparring: return bjjSparring
            }
        }
        set {
            switch kind {
            case .gym: gym = newValue
            case .easyRun: easyRun = newValue
            case .longRun: longRun = newValue
            case .bjjClass: bjjClass = newValue
            case .bjjSparring: bjjSparring = newValue
            }
        }
    }
}

/// The `Typical effort` screen as a value.
public struct PhoneTypicalEffort: Equatable, Sendable {
    public struct Row: Equatable, Identifiable, Sendable {
        public let kind: PlannedPart.Kind
        /// "Gym", "BJJ sparring".
        public let name: String
        public let effort: Int64
        /// "Default 6" when the effort is not its default; nil when it is.
        public let defaultValue: String?

        public var id: String { name }
    }

    /// The order of the screen: gym, then running, then BJJ.
    public static let kinds: [PlannedPart.Kind] = [.gym, .easyRun, .longRun, .bjjClass, .bjjSparring]

    public let efforts: TypicalEffort
    public let rows: [Row]
    /// `Reset to defaults` can change something.
    public let canReset: Bool
    /// The value of the Settings row: "Defaults" or "Your own".
    public let summary: String

    public static func make(_ efforts: TypicalEffort) -> PhoneTypicalEffort {
        let rows = kinds.map { kind -> Row in
            let effort = efforts[kind]
            let standard = TypicalEffort.defaults[kind]
            return Row(
                kind: kind, name: TypicalEffortText.name(kind), effort: effort,
                defaultValue: effort == standard ? nil : TypicalEffortText.defaultValue(standard))
        }
        let isDefault = efforts == .defaults
        return PhoneTypicalEffort(
            efforts: efforts, rows: rows, canReset: !isDefault,
            summary: isDefault ? TypicalEffortText.defaults : TypicalEffortText.own)
    }

    /// What a tap on `value` for `kind` stores, or nil when it stores nothing: a tap on the chosen value keeps it, as a
    /// typical effort cannot be empty, and a value outside 1 to 10 is none.
    public func tapped(_ kind: PlannedPart.Kind, _ value: Int64) -> TypicalEffort? {
        guard TypicalEffort.range.contains(value), efforts[kind] != value else { return nil }
        var next = efforts
        next[kind] = value
        return next
    }
}
