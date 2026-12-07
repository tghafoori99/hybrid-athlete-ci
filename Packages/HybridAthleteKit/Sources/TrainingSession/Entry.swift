import Foundation
import TrainingStore

// F2 brief A: the values on the watch's entry card before they are logged, and the text both
// screens show. Plain Swift, no SwiftUI, so every rule is checked on a host.

public enum EntryField: String, Sendable, CaseIterable {
    case weight, reps
}

/// Where the values on an unlogged entry came from. None of them is a logged set.
public enum EntrySource: String, Sendable, CaseIterable {
    /// The plan's suggestion, for the first set.
    case planSuggestion
    /// Copied from the last logged set of this workout.
    case lastLoggedSet
    /// Changed by the person and not logged yet.
    case adjusted
    /// The values of a set already logged, opened for correction.
    case loggedValues
    /// F3-03: from the last finished workout with the same exercise, equipment and load convention.
    case lastTime
}

/// What the crown may set. Weight moves in 0.5 kg steps from one step up to the store's limit;
/// reps move by one within the store's limits. F3-02: an exercise from the phone's library brings
/// its own step (`SetEntry.weightStepGrams`).
public enum EntryLimits {
    public static let weightStepGrams: Int64 = 500
    public static let weightGrams: ClosedRange<Int64> = weightStepGrams...SetValues.weightGramsRange.upperBound
    public static let reps: ClosedRange<Int64> = SetValues.repsRange
}

/// How a value field is drawn (screens v1, rule R3): blue while it is the app's proposal, white
/// once it is yours, a dash when there is no value yet. The words say it as well.
public enum FieldTone: String, Sendable, CaseIterable {
    case suggested, yours, missing
}

/// The values on an entry card, or in the editor for a logged set.
public struct SetEntry: Equatable, Sendable {
    public private(set) var weightGrams: Int64
    public private(set) var reps: Int64
    public private(set) var source: EntrySource
    public var focus: EntryField
    /// The fields the person changed. A correction writes only these and keeps the rest as stored.
    public private(set) var editedFields: Set<EntryField> = []
    /// F3-01b: where the values came from when the entry was made. `source` becomes `.adjusted`
    /// at the first change; this does not.
    public let origin: EntrySource
    /// F3-01b: the values the entry started from, kept beside the current ones: the suggestion,
    /// or the logged values in the editor. A field shows "was …" only when it differs from these.
    public let baselineWeightGrams: Int64
    public let baselineReps: Int64
    /// No weight yet (no history and no suggestion): drawn as a dash, and Log waits for a weight.
    public private(set) var weightMissing: Bool
    private let startedWithoutWeight: Bool
    /// F3-02: one step of the crown, from the exercise. The crown moves on whole multiples of it.
    public let weightStepGrams: Int64
    /// F3-02: the weight can go down to no added weight, shown as "BW" (bodyweight plus load only).
    public let allowsNoLoad: Bool

    public init(
        weightGrams: Int64, reps: Int64, source: EntrySource, focus: EntryField = .reps,
        weightStepGrams: Int64 = EntryLimits.weightStepGrams, allowsNoLoad: Bool = false
    ) {
        self.init(
            weightGrams: weightGrams, reps: reps, source: source, focus: focus, weightMissing: false,
            weightStepGrams: weightStepGrams, allowsNoLoad: allowsNoLoad)
    }

    init(
        weightGrams: Int64, reps: Int64, source: EntrySource, focus: EntryField, weightMissing: Bool,
        weightStepGrams: Int64 = EntryLimits.weightStepGrams, allowsNoLoad: Bool = false
    ) {
        let step = Self.clamp(weightStepGrams, 1...EntryLimits.weightGrams.upperBound)
        self.weightStepGrams = step
        self.allowsNoLoad = allowsNoLoad
        // A value is shown as it is, also below one step of a large step (a logged 3 kg with 5 kg steps).
        // F3-03: and one that was lifted is never rounded up, whatever the step is now.
        let wasLifted = source == .lastTime || source == .lastLoggedSet || source == .loggedValues
        let isExact = wasLifted && SetValues.weightGramsRange.contains(weightGrams)
        let lowest = allowsNoLoad ? 0 : isExact ? weightGrams : min(step, EntryLimits.weightGrams.lowerBound)
        let weight = Self.clamp(weightGrams, lowest...EntryLimits.weightGrams.upperBound)
        let count = Self.clamp(reps, EntryLimits.reps)
        self.weightGrams = weight
        self.reps = count
        self.source = source
        self.focus = focus
        origin = source
        baselineWeightGrams = weight
        baselineReps = count
        self.weightMissing = weightMissing
        startedWithoutWeight = weightMissing
    }

    /// An entry with reps but no weight: the weight field is highlighted and shows a dash; the
    /// crown's first turn sets the lowest step.
    public static func withoutWeight(
        reps: Int64, source: EntrySource, weightStepGrams: Int64 = EntryLimits.weightStepGrams, allowsNoLoad: Bool = false
    ) -> SetEntry {
        SetEntry(
            weightGrams: allowsNoLoad ? 0 : weightStepGrams, reps: reps, source: source, focus: .weight,
            weightMissing: true, weightStepGrams: weightStepGrams, allowsNoLoad: allowsNoLoad)
    }

    /// The lowest weight the crown reaches: one step, or no added weight where that can be logged.
    private var lowestWeightGrams: Int64 { allowsNoLoad ? 0 : weightStepGrams }

    /// What the crown may set the weight to: whole steps from the lowest up to the store's limit.
    public var weightRangeGrams: ClosedRange<Int64> {
        lowestWeightGrams...(EntryLimits.weightGrams.upperBound / weightStepGrams * weightStepGrams)
    }

    /// `steps` from the weight shown. From a weight between two steps, the first step goes to the
    /// next whole one in that direction.
    private func stepped(by steps: Int64) -> Int64 {
        let below = weightGrams / weightStepGrams
        if steps < 0, weightGrams % weightStepGrams != 0 { return (below + 1 + steps) * weightStepGrams }
        return (below + steps) * weightStepGrams
    }

    /// True while the values are a prefill the person has not changed. The screen marks them as
    /// a suggestion; they are never a logged set.
    public var isSuggestion: Bool { source == .planSuggestion || source == .lastLoggedSet || source == .lastTime }

    public var values: SetValues { SetValues(weightGrams: weightGrams, reps: reps, rir: nil) }

    /// Moves the focused field by whole steps. From no weight, any step lands on the lowest one.
    public mutating func adjust(by steps: Int64) {
        switch focus {
        case .weight:
            if weightMissing {
                setWeight(grams: lowestWeightGrams)
            } else if steps != 0 {
                setWeight(grams: stepped(by: steps))
            }
        case .reps: setReps(reps + steps)
        }
    }

    /// Sets the focused field from the crown's value: kilograms for weight, reps for reps. From
    /// no weight, the first turn lands on the lowest step.
    public mutating func setFocused(crownValue: Double) {
        guard crownValue.isFinite else { return }
        switch focus {
        case .weight:
            if weightMissing {
                setWeight(grams: lowestWeightGrams)
                return
            }
            let whole = (crownValue * 1000 / Double(weightStepGrams)).rounded()
            guard abs(whole) < 10_000_000 else { return }
            var next = Int64(whole) * weightStepGrams
            if weightGrams % weightStepGrams != 0 {
                // Between two steps, a turn always moves to a whole step in its own direction.
                let shown = focusedCrownValue
                if crownValue > shown { next = max(next, stepped(by: 1)) }
                if crownValue < shown { next = min(next, stepped(by: -1)) }
            }
            setWeight(grams: next)
        case .reps:
            let rounded = crownValue.rounded()
            guard abs(rounded) < 1_000_000 else { return }
            setReps(Int64(rounded))
        }
    }

    /// What the crown turns through for the highlighted field: kilograms or reps.
    public var crownRange: ClosedRange<Double> {
        switch focus {
        case .weight: return Double(weightRangeGrams.lowerBound) / 1000...Double(weightRangeGrams.upperBound) / 1000
        case .reps: return Double(EntryLimits.reps.lowerBound)...Double(EntryLimits.reps.upperBound)
        }
    }

    public var crownStep: Double { focus == .weight ? Double(weightStepGrams) / 1000 : 1 }

    /// The focused field's value as the crown shows it.
    public var focusedCrownValue: Double {
        switch focus {
        case .weight: return Double(weightGrams) / 1000
        case .reps: return Double(reps)
        }
    }

    public mutating func setWeight(grams: Int64) {
        let next = Self.clamp(grams, weightRangeGrams)
        if weightMissing || next != weightGrams {
            weightMissing = false
            weightGrams = next
            source = .adjusted
            editedFields.insert(.weight)
        }
    }

    public mutating func setReps(_ value: Int64) {
        let next = Self.clamp(value, EntryLimits.reps)
        if next != reps {
            reps = next
            source = .adjusted
            editedFields.insert(.reps)
        }
    }

    // MARK: Presentation (screens v1, section 3.1)

    /// The field differs from the value the entry started from (a weight set from nothing counts).
    public func isChanged(_ field: EntryField) -> Bool {
        switch field {
        case .weight: return !weightMissing && (startedWithoutWeight || weightGrams != baselineWeightGrams)
        case .reps: return reps != baselineReps
        }
    }

    /// Blue while the field equals the app's suggestion, white once it differs or when the values
    /// are logged values, a dash with no value. A suggestion is never drawn as yours (WS2).
    public func tone(_ field: EntryField) -> FieldTone {
        if field == .weight && weightMissing { return .missing }
        switch origin {
        case .planSuggestion, .lastLoggedSet: return isChanged(field) ? .yours : .suggested
        case .lastTime: return isChanged(field) ? .yours : .suggested
        case .adjusted, .loggedValues: return .yours
        }
    }

    /// "was 10", "was 28.5" for a field the person changed; nil otherwise, and nil for a weight
    /// that started from nothing (WS2: the mark is only for a changed value).
    public func wasText(_ field: EntryField) -> String? {
        guard isChanged(field) else { return nil }
        switch field {
        case .weight: return startedWithoutWeight ? nil : "was \(DisplayText.weightNumber(baselineWeightGrams))"
        case .reps: return "was \(baselineReps)"
        }
    }

    /// The number in the field: "28", "28.5", "10", or "– –" for no weight.
    public func valueText(_ field: EntryField) -> String {
        switch field {
        case .weight: return weightMissing ? DisplayText.dash : DisplayText.weightNumber(weightGrams)
        case .reps: return "\(reps)"
        }
    }

    /// The field as VoiceOver reads it: "28 kilograms per dumbbell, suggested, not logged",
    /// "9 reps, changed from 10, not logged", or in the editor "9 reps, changed from 10, not
    /// saved" and "10 reps, logged".
    public func accessibilityValue(_ field: EntryField, convention: LoadConvention, inEditor: Bool) -> String {
        var parts: [String] = []
        switch field {
        case .weight:
            if weightMissing { return "no weight yet, not logged" }
            parts.append(DisplayText.spokenWeight(weightGrams, convention))
        case .reps:
            parts.append("\(reps) reps")
        }
        if let was = wasText(field) {
            let before = String(was.dropFirst(4))
            parts.append("changed from " + (before == DisplayText.noLoad ? "bodyweight" : before))
        } else if tone(field) == .suggested {
            parts.append("suggested")
        }
        if inEditor {
            parts.append(isChanged(field) ? "not saved" : "logged")
        } else {
            parts.append("not logged")
        }
        return parts.joined(separator: ", ")
    }

    static func clamp(_ value: Int64, _ range: ClosedRange<Int64>) -> Int64 {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Text shared by the watch and the phone. Numbers are formatted from integers only.
public enum DisplayText {
    /// 28,000 g as "28 kg", 28,500 g as "28.5 kg".
    public static func kilograms(_ grams: Int64) -> String {
        "\(decimal(grams, scale: 1000)) kg"
    }

    /// Gram-reps divided by 1000: 1,512,000 as "1,512 kg·reps".
    public static func volume(_ gramReps: Int64) -> String {
        "\(decimal(gramReps, scale: 1000)) kg·reps"
    }

    /// "28 kg × 10", with "per dumbbell" left to the caller.
    public static func set(_ weightGrams: Int64, _ reps: Int64) -> String {
        "\(weight(weightGrams)) × \(reps)"
    }

    /// F3-02: a set with no added weight. The store takes one only where bodyweight is lifted.
    static let noLoad = "BW"

    /// "28 kg", or "BW".
    public static func weight(_ grams: Int64) -> String {
        grams == 0 ? noLoad : kilograms(grams)
    }

    /// "28", or "BW".
    static func weightNumber(_ grams: Int64) -> String {
        grams == 0 ? noLoad : decimal(grams, scale: 1000)
    }

    /// "28 kilograms per dumbbell", or "bodyweight".
    static func spokenWeight(_ grams: Int64, _ convention: LoadConvention) -> String {
        grams == 0 ? "bodyweight" : "\(decimal(grams, scale: 1000)) \(spokenUnit(convention))"
    }

    /// The display name of an exercise key from the synthetic plan.
    public static func exerciseName(_ key: String) -> String {
        switch key {
        case "db-bench-press": return "Dumbbell bench press"
        case "db-row": return "Dumbbell row"
        case "db-shoulder-press": return "Dumbbell shoulder press"
        default: return key
        }
    }

    /// F3-02: the name the plan version carries, or the built-in plan's name for its key.
    public static func exerciseName(_ key: String, planned: String?) -> String {
        planned ?? exerciseName(key)
    }

    /// The progression code of `strength.volume_load.v1` as a sentence. A candidate for review,
    /// never an instruction.
    public static func progression(_ code: String) -> String {
        switch code {
        case "INCOMPLETE_SESSION": return "Incomplete session: not every planned set is logged."
        case "REVIEW_MIXED_LOAD": return "Mixed weights: review before changing the load."
        case "NO_REP_TARGET": return "No rep target in the plan."
        case "REP_RANGE_TOP_NOT_MET": return "Top of the rep range not reached on every set: keep the load."
        case "CHECK_EFFORT_BEFORE_PROGRESSION": return "Top of the range reached; effort not recorded, so check it before adding load."
        case "HOLD_REVIEW_EFFORT": return "Top of the range reached close to failure: hold the load."
        case "REVIEW_CANDIDATE_INCREASE": return "Top of the range reached with reps in reserve: a load increase could be reviewed."
        default: return code
        }
    }

    /// The same for the watch's summary: one line.
    public static func shortProgression(_ code: String) -> String {
        switch code {
        case "INCOMPLETE_SESSION": return "Not all sets logged"
        case "REVIEW_MIXED_LOAD": return "Mixed weights: check"
        case "NO_REP_TARGET": return "No rep target"
        case "REP_RANGE_TOP_NOT_MET": return "Keep the weight"
        case "CHECK_EFFORT_BEFORE_PROGRESSION": return "Check effort first"
        case "HOLD_REVIEW_EFFORT": return "Near failure: hold"
        case "REVIEW_CANDIDATE_INCREASE": return "Maybe more weight"
        default: return code
        }
    }

    /// "1:30" for 90 seconds; minutes are not padded, seconds are.
    public static func clock(_ seconds: Int64) -> String {
        let value = max(0, seconds)
        let rest = value % 60
        return "\(value / 60):\(rest < 10 ? "0" : "")\(rest)"
    }

    /// A missing value (rule R7): never a zero or a sample.
    public static let dash = "– –"

    /// The unit line under the weight (screens v1, 3.1).
    public static func unitLine(_ convention: LoadConvention) -> String {
        switch convention {
        case .perDumbbell: return "KG EACH"
        case .total, .barTotal: return "KG"
        case .machinePlates: return "KG PLATES"
        case .machineStack: return "KG STACK"
        case .bodyweightPlus: return "BW + KG"
        }
    }

    /// The unit as VoiceOver says it.
    public static func spokenUnit(_ convention: LoadConvention) -> String {
        switch convention {
        case .perDumbbell: return "kilograms per dumbbell"
        case .total, .barTotal: return "kilograms"
        case .machinePlates: return "kilograms of plates"
        case .machineStack: return "kilograms on the stack"
        case .bodyweightPlus: return "bodyweight plus kilograms"
        }
    }

    /// "8–12 reps", "8 reps", or nil without a target.
    public static func repRange(_ low: Int64?, _ high: Int64?) -> String? {
        switch (low, high) {
        case (let low?, let high?) where low != high: return "\(low)–\(high) reps"
        case (let low?, _): return "\(low) reps"
        case (nil, let high?): return "\(high) reps"
        default: return nil
        }
    }

    /// Elapsed time: "12:14", or "1:02:03" from an hour on.
    public static func elapsed(_ seconds: Int64) -> String {
        let value = max(0, seconds)
        guard value >= 3600 else { return clock(value) }
        let minutes = (value / 60) % 60
        let rest = value % 60
        return "\(value / 3600):\(minutes < 10 ? "0" : "")\(minutes):\(rest < 10 ? "0" : "")\(rest)"
    }

    /// An integer divided by `scale` (a power of ten), with thousands separators and no trailing
    /// zeros: decimal(1_512_000, 1000) is "1,512"; decimal(28_500, 1000) is "28.5".
    static func decimal(_ value: Int64, scale: Int64) -> String {
        let negative = value < 0
        let magnitude = value.magnitude
        let whole = magnitude / UInt64(scale)
        let fraction = magnitude % UInt64(scale)
        var digits = String(whole)
        var grouped = ""
        while digits.count > 3 {
            grouped = "," + String(digits.suffix(3)) + grouped
            digits = String(digits.dropLast(3))
        }
        grouped = digits + grouped
        if fraction > 0 {
            let width = String(scale).count - 1
            let digitsOfFraction = String(fraction)
            var text = String(repeating: "0", count: max(0, width - digitsOfFraction.count)) + digitsOfFraction
            while text.hasSuffix("0") { text.removeLast() }
            grouped += "." + text
        }
        return (negative ? "-" : "") + grouped
    }
}
