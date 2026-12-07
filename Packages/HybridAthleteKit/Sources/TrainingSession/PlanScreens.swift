import Foundation
import TrainingStore

// F3-02: what the phone's Plan tab shows (screens v1, P4 and P5), as plain values and text. The
// SwiftUI views draw these and pass edits to the store's commands; every wording is checked on a
// host.

/// The line about the watch under the workouts.
public struct PlanWatchLine: Equatable, Sendable {
    public let text: String
    /// Nothing waits: a tick. Otherwise an hourglass.
    public let isUpToDate: Bool

    /// Nil until the phone has made a plan: the watch has nothing to get.
    public static func make(_ library: PlanLibrary) -> PlanWatchLine? {
        guard library.revision > 0 else { return nil }
        let waiting = library.waitingChanges
        guard waiting > 0 else { return PlanWatchLine(text: "The watch has all changes.", isUpToDate: true) }
        return PlanWatchLine(
            text: PhoneWords.plural(waiting, "change", "changes") + " waiting to reach the watch.", isUpToDate: false)
    }
}

/// One body area of the exercise list.
public struct PlanExerciseGroup: Equatable, Sendable, Identifiable {
    public let area: BodyArea
    public let exercises: [LibraryExercise]

    public var id: BodyArea { area }

    /// The exercises not archived whose name or equipment has every word of `search`, by body area.
    public static func make(_ library: PlanLibrary, search: String = "") -> [PlanExerciseGroup] {
        let words = search.lowercased().split(whereSeparator: { character -> Bool in character.isWhitespace })
            .map { word -> String in String(word) }
        return BodyArea.allCases.compactMap { area -> PlanExerciseGroup? in
            let found = library.exercises.filter { exercise -> Bool in
                guard !exercise.isArchived, exercise.details.bodyArea == area else { return false }
                let text = "\(exercise.details.name) \(PlanWords.equipment(exercise.details.equipment))".lowercased()
                return words.allSatisfy { word -> Bool in text.contains(word) }
            }
            return found.isEmpty ? nil : PlanExerciseGroup(area: area, exercises: found)
        }
    }
}

public enum PlanWords {
    public static func equipment(_ kind: EquipmentKind) -> String {
        switch kind {
        case .dumbbells: return "Dumbbells"
        case .barbell: return "Barbell"
        case .curlBar: return "Curl bar"
        case .smithMachine: return "Smith machine"
        case .plateMachine: return "Plate machine"
        case .stackMachine: return "Stack machine"
        case .cable: return "Cable"
        case .bodyweight: return "Bodyweight"
        case .other: return "Other"
        }
    }

    public static func bodyArea(_ area: BodyArea) -> String {
        area.rawValue.prefix(1).uppercased() + area.rawValue.dropFirst()
    }

    /// What is entered for a convention: the second line of its row in the picker.
    public static func entered(_ convention: LoadConvention) -> String {
        switch convention {
        case .perDumbbell: return "One dumbbell"
        case .total: return "The whole load"
        case .barTotal: return "Bar plus plates"
        case .machinePlates: return "The plates loaded"
        case .machineStack: return "The pin weight"
        case .bodyweightPlus: return "Added weight only"
        }
    }

    /// Under `Counted as`: the watch's unit line and what volume does.
    public static func loadFooter(_ convention: LoadConvention) -> String {
        let shows = "The watch shows \(DisplayText.unitLine(convention))."
        switch convention {
        case .perDumbbell: return "\(shows) Volume counts both dumbbells."
        case .barTotal: return "\(shows) Volume counts bar and plates."
        case .machinePlates, .machineStack: return "\(shows) Volume counts within this exercise only."
        case .total, .bodyweightPlus: return "\(shows) Volume is not computed for this load."
        }
    }

    /// Under the picker of conventions.
    public static let conventionFooter =
        "Loads are compared only within one exercise on one kind of equipment. A machine load is never turned into a free-weight load."
    public static let lockedFooter = "It has history, so equipment and counting stay. Add a new exercise for other equipment."
    public static let noHistory = "No history yet. The first time, the watch asks you to set the weight."

    /// "Dumbbells · kg each · 2 kg steps".
    public static func libraryLine(_ details: ExerciseDetails) -> String {
        "\(equipment(details.equipment)) · \(PhoneWords.unitWords(details.loadConvention)) · "
            + "\(DisplayText.kilograms(details.loadStepGrams)) steps"
    }

    /// "Dumbbell bench press, dumbbells, kilograms per dumbbell, 2 kilogram steps".
    public static func spoken(_ details: ExerciseDetails) -> String {
        "\(details.name), \(equipment(details.equipment).lowercased()), \(DisplayText.spokenUnit(details.loadConvention)), "
            + "\(DisplayText.decimal(details.loadStepGrams, scale: 1000)) kilogram steps"
    }

    /// "6 exercises · 14 sets"; a workout without exercises is not sent to the watch.
    public static func summary(_ workout: WorkoutDetails) -> String {
        guard !workout.lines.isEmpty else { return "No exercises yet" }
        let sets = workout.lines.reduce(Int64(0)) { total, line -> Int64 in total + line.workingSets }
        return PhoneWords.plural(Int64(workout.lines.count), "exercise", "exercises") + " · "
            + PhoneWords.plural(sets, "set", "sets")
    }

    /// "3 sets · 8–12 reps · rest 2:00", with "1 warm-up · " in front when there is one.
    public static func line(_ line: WorkoutLine) -> String {
        let warmups = line.warmupSets > 0 ? PhoneWords.plural(line.warmupSets, "warm-up", "warm-ups") + " · " : ""
        return "\(warmups)\(PhoneWords.plural(line.workingSets, "set", "sets")) · "
            + "\(PhoneWords.repRange(line.repTargetLow, line.repTargetHigh)) reps · rest \(DisplayText.clock(line.restSeconds))"
    }

    /// "You confirmed, Sat 28 Nov", or "Not checked". Never "available".
    public static func confirmed(_ exercise: LibraryExercise, at gym: Gym, clock: PhoneClock) -> String {
        guard let found = exercise.confirmations.first(where: { item -> Bool in item.gymID == gym.id }) else {
            return "Not checked"
        }
        return "You confirmed, \(clock.day(found.confirmedAtMs))"
    }

    /// The last five workouts with this exercise on this equipment, counted the same way: "Wed 2
    /// Dec", "28 kg × 10, 9". Nothing from other equipment or another way of counting is here.
    public static func lastTimes(_ details: ExerciseDetails, _ read: PhoneStoreRead, clock: PhoneClock) -> [PhoneLine] {
        var lines: [PhoneLine] = []
        for workout in read.workouts where lines.count < 5 {
            for performed in workout.exercises
            where performed.exerciseKey == details.id && performed.equipmentKey == details.equipment.rawValue
                && performed.loadConvention == details.loadConvention
            {
                let summary = workout.summary.exercises.first { item -> Bool in
                    item.performedExerciseID == performed.performedExerciseID
                }
                guard let sets = summary?.sets, !sets.isEmpty else { continue }
                lines.append(PhoneLine(title: clock.day(workout.startedAtMs), detail: PhoneWords.sets(sets)))
                break
            }
        }
        return lines
    }

    /// The step as its field shows it: "2", "2.5".
    public static func stepText(_ grams: Int64) -> String {
        String(DisplayText.kilograms(grams).dropLast(3))
    }

    public static let stepNotANumber = "Type the step in kg, like 2.5."

    /// A step typed in kilograms, with a point or a comma, as grams. Nil when it is not a number of
    /// whole grams. Range and sign are the store's to refuse.
    public static func grams(_ text: String) -> Int64? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let negative = cleaned.hasPrefix("-")
        let parts = (negative ? String(cleaned.dropFirst()) : cleaned)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts[0].count <= 6,
              parts.allSatisfy({ part -> Bool in part.allSatisfy { digit -> Bool in ("0"..."9").contains(digit) } }),
              let whole = Int64(parts[0].isEmpty ? "0" : String(parts[0]))
        else { return nil }
        var fraction: Int64 = 0
        if parts.count == 2 {
            guard parts[1].count <= 3, !(parts[0].isEmpty && parts[1].isEmpty) else { return nil }
            let padded = String(parts[1]) + String(repeating: "0", count: 3 - parts[1].count)
            fraction = Int64(padded) ?? 0
        } else if parts[0].isEmpty {
            return nil
        }
        let grams = whole * 1000 + fraction
        return negative ? -grams : grams
    }

    /// The short reason an edit was refused.
    public static func reason(_ error: any Error) -> String {
        if case .invalid(let reason)? = error as? StoreError { return reason }
        return "Not saved. Try again."
    }

    /// The built-in workouts not in the list yet, to start from.
    public static func startingWorkouts(_ library: PlanLibrary) -> [WorkoutDetails] {
        StarterLibrary.workouts.filter { starter -> Bool in
            !library.workouts.contains { workout -> Bool in workout.id == starter.id }
        }
    }
}
