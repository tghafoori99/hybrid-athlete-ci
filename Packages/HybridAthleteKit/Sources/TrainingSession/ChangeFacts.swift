import Foundation
import TrainingStore

// F3-03: what was changed in a workout, as both devices say it: an icon and a few words.

public struct ChangeFact: Equatable, Sendable {
    /// An SF Symbol.
    public let glyph: String
    public let text: String

    /// What was swapped out, skipped or left out for time. Empty for an exercise as planned.
    static func of(_ change: ExerciseChange, name: (UUID) -> String?) -> [ChangeFact] {
        var facts: [ChangeFact] = []
        if let other = change.swappedFor {
            let text = name(other).map { name -> String in "Swapped for \(name)" } ?? "Swapped"
            facts.append(ChangeFact(glyph: "arrow.triangle.2.circlepath", text: text))
        }
        if change.isSkipped { facts.append(ChangeFact(glyph: "nosign", text: "Skipped today")) }
        if change.leftOutSetCount > 0 {
            let sets = change.leftOutSetCount == 1 ? "1 set" : "\(change.leftOutSetCount) sets"
            facts.append(ChangeFact(glyph: "clock", text: "\(sets) left out for time"))
        }
        return facts
    }
}

extension PhoneExerciseBlock {
    /// The block with what was changed about its exercise (P2): "… · for Dumbbell bench press" and
    /// "… · moved to the end" in the header, the rest as rows of their own.
    func showing(_ summary: ExerciseSummary?, of workout: WorkoutSummary) -> PhoneExerciseBlock {
        guard let summary, summary.change != .none else { return self }
        let name = { (id: UUID) -> String? in
            workout.exercises.first { item -> Bool in item.performedExerciseID == id }.map { item -> String in
                DisplayText.exerciseName(item.exerciseKey, planned: item.exerciseName)
            }
        }
        var header = self.header
        if let other = summary.change.standsInFor.flatMap(name) { header += " · for \(other)" }
        if summary.change.isMoved { header += " · moved to the end" }
        let facts = ChangeFact.of(summary.change, name: name)
        // With nothing done there is nothing to total, and the facts say why.
        let nothingDone = summary.sets.isEmpty && summary.warmups.isEmpty
        var block = PhoneExerciseBlock(
            performedExerciseID: performedExerciseID, header: header, rows: rows,
            footer: nothingDone && !facts.isEmpty ? "" : self.footer)
        block.facts = facts
        return block
    }
}
