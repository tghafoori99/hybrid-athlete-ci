import Foundation
import TrainingStore

// F5-03: what a provider can say. Either calls of the six tools, or an answer, which can carry one change to the
// block. Anything else, also a key too many, is a broken message. F5-04c: two more tools, which the engine refuses
// unless the gate offers them.
//
//   {"calls":[{"tool":"get_training_summary","weeks":4}]}
//   {"answer":[{"words":"Your best set was"},{"fact":"2-l-3"}],
//    "change":{"version":"1-p-2","steps":[{"do":"move","session":"1-p-9","weekday":"friday"}]}}
//
// Two more parts of an answer are written by the app:
//
//   {"remark":"which_period"}
//   {"replace":"2-pw-1","with":"2-pw-2"}

/// What a provider can say in the app's own words.
public enum CoachRemark: String, CaseIterable, Codable, Sendable {
    case whichExercise = "which_exercise"
    case whichPeriod = "which_period"
    case howManyMinutes = "how_many_minutes"
    case cannotAssess = "cannot_assess"

    public var text: String {
        switch self {
        case .whichExercise: return "Which exercise do you mean?"
        case .whichPeriod: return "Which days or weeks do you mean?"
        case .howManyMinutes: return "How many minutes do you have?"
        case .cannotAssess: return "I cannot assess this. Please see a professional."
        }
    }
}

enum CoachPart: Equatable, Sendable {
    case words(String)
    /// The ID of a fact.
    case fact(String)
    case remark(CoachRemark)
    /// The IDs of an exercise and of the one that takes its place.
    case replacement(of: String, with: String)
}

/// A change to the active block, in IDs of facts.
struct CoachChange: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case move(session: String, weekday: Int)
        case takeOut(session: String)
        case useWorkout(session: String, workout: String)
    }

    /// The fact with the block version it was made from.
    let version: String
    let steps: [Step]
}

enum CoachReply: Equatable, Sendable {
    case calls([CoachCall])
    case answer([CoachPart], CoachChange?)

    /// Nil for a broken message.
    init?(_ data: Data) {
        guard let wire = try? JSONDecoder().decode(CoachWireReply.self, from: data) else { return nil }
        self = wire.reply
    }
}

/// A call as it is written in both directions.
struct CoachWireCall: Codable {
    private enum Key: String, CodingKey {
        case tool, weeks, exercise, workout, minutes
    }

    let call: CoachCall

    init(_ call: CoachCall) {
        self.call = call
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        let tool = try values.decode(CoachTool.self, forKey: .tool)
        switch tool {
        case .getTrainingBlock:
            try CoachKeys.expect(["tool"], decoder)
            call = .getTrainingBlock
        case .getTrainingSummary:
            try CoachKeys.expect(["tool", "weeks"], decoder)
            call = .getTrainingSummary(weeks: try values.decode(Int.self, forKey: .weeks))
        case .getExerciseHistory:
            try CoachKeys.expect(["tool", "exercise"], decoder)
            call = .getExerciseHistory(exercise: try values.decode(String.self, forKey: .exercise))
        case .getBlockReview:
            try CoachKeys.expect(["tool"], decoder)
            call = .getBlockReview
        case .getEquipmentOptions:
            try CoachKeys.expect(["tool", "exercise"], decoder)
            call = .getEquipmentOptions(exercise: try values.decode(String.self, forKey: .exercise))
        case .checkSessionFits:
            try CoachKeys.expect(["tool", "workout", "minutes"], decoder)
            call = .checkSessionFits(
                workout: try values.decode(String.self, forKey: .workout),
                minutes: try values.decode(Int64.self, forKey: .minutes))
        case .getRuns:
            try CoachKeys.expect(["tool", "weeks"], decoder)
            call = .getRuns(weeks: try values.decode(Int.self, forKey: .weeks))
        case .getWorkoutFigures:
            try CoachKeys.expect(["tool", "weeks"], decoder)
            call = .getWorkoutFigures(weeks: try values.decode(Int.self, forKey: .weeks))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(call.tool, forKey: .tool)
        switch call {
        case .getTrainingBlock, .getBlockReview: break
        case .getTrainingSummary(weeks: let weeks), .getRuns(weeks: let weeks), .getWorkoutFigures(weeks: let weeks):
            try values.encode(weeks, forKey: .weeks)
        case .getExerciseHistory(exercise: let id), .getEquipmentOptions(exercise: let id):
            try values.encode(id, forKey: .exercise)
        case .checkSessionFits(workout: let id, minutes: let minutes):
            try values.encode(id, forKey: .workout)
            try values.encode(minutes, forKey: .minutes)
        }
    }
}

private enum CoachKeys {
    private struct Name: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) { return nil }
    }

    /// Throws unless the object has exactly these keys.
    static func expect(_ keys: Set<String>, _ decoder: any Decoder) throws {
        let found = try names(decoder)
        guard found == keys else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "other keys"))
        }
    }

    static func names(_ decoder: any Decoder) throws -> Set<String> {
        let keys = try decoder.container(keyedBy: Name.self).allKeys
        return Set(keys.map { key -> String in key.stringValue })
    }
}

private struct CoachWireReply: Decodable {
    private enum Key: String, CodingKey {
        case calls, answer, change
    }

    let reply: CoachReply

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        let names = try CoachKeys.names(decoder)
        if names.contains("calls") {
            try CoachKeys.expect(["calls"], decoder)
            let calls = try values.decode([CoachWireCall].self, forKey: .calls)
            reply = .calls(calls.map { item -> CoachCall in item.call })
        } else {
            try CoachKeys.expect(names.contains("change") ? ["answer", "change"] : ["answer"], decoder)
            let parts = try values.decode([CoachWirePart].self, forKey: .answer)
            var change: CoachChange?
            if names.contains("change") { change = try values.decode(CoachWireChange.self, forKey: .change).change }
            reply = .answer(parts.map { item -> CoachPart in item.part }, change)
        }
    }
}

private struct CoachWirePart: Decodable {
    private enum Key: String, CodingKey {
        case words, fact, remark, replace, with
    }

    let part: CoachPart

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        if values.contains(.words) {
            try CoachKeys.expect(["words"], decoder)
            part = .words(try values.decode(String.self, forKey: .words))
        } else if values.contains(.remark) {
            try CoachKeys.expect(["remark"], decoder)
            part = .remark(try values.decode(CoachRemark.self, forKey: .remark))
        } else if values.contains(.replace) {
            try CoachKeys.expect(["replace", "with"], decoder)
            part = .replacement(
                of: try values.decode(String.self, forKey: .replace), with: try values.decode(String.self, forKey: .with))
        } else {
            try CoachKeys.expect(["fact"], decoder)
            part = .fact(try values.decode(String.self, forKey: .fact))
        }
    }
}

private struct CoachWireChange: Decodable {
    private enum Key: String, CodingKey {
        case version, steps
    }

    let change: CoachChange

    init(from decoder: any Decoder) throws {
        try CoachKeys.expect(["version", "steps"], decoder)
        let values = try decoder.container(keyedBy: Key.self)
        let steps = try values.decode([CoachWireStep].self, forKey: .steps)
        change = CoachChange(
            version: try values.decode(String.self, forKey: .version),
            steps: steps.map { item -> CoachChange.Step in item.step })
    }
}

private struct CoachWireStep: Decodable {
    private enum Key: String, CodingKey {
        case kind = "do"
        case session, weekday, workout
    }

    private enum Kind: String, Decodable {
        case move
        case takeOut = "take_out"
        case useWorkout = "use_workout"
    }

    /// In the order of `TrainingDay.weekday`.
    private enum Weekday: String, Decodable, CaseIterable {
        case monday, tuesday, wednesday, thursday, friday, saturday, sunday
    }

    let step: CoachChange.Step

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        let session = try values.decode(String.self, forKey: .session)
        switch try values.decode(Kind.self, forKey: .kind) {
        case .move:
            try CoachKeys.expect(["do", "session", "weekday"], decoder)
            let weekday = try values.decode(Weekday.self, forKey: .weekday)
            step = .move(session: session, weekday: Weekday.allCases.firstIndex(of: weekday) ?? 0)
        case .takeOut:
            try CoachKeys.expect(["do", "session"], decoder)
            step = .takeOut(session: session)
        case .useWorkout:
            try CoachKeys.expect(["do", "session", "workout"], decoder)
            step = .useWorkout(session: session, workout: try values.decode(String.self, forKey: .workout))
        }
    }
}
