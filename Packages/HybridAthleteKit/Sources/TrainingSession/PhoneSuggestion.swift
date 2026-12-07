import Foundation
import TrainingStore

// F5-02: what the iPhone shows of suggestions, without SwiftUI: the card, the mark of a day, and what was and
// what will be in the review. The review itself is F5-01's editor, and only its `Approve` changes the plan (A1).

public enum SuggestionText {
    public static let easier = "Take it easier"
    public static let notNow = "Not now"
    public static let title = "Suggestion"

    /// Nil: no mark.
    public static func mark(_ mark: BlockDayMark?) -> String {
        switch mark {
        case nil: return "As planned"
        case .cannotTrain?: return "Can't train"
        case .gymTime(let minutes)?: return "Gym \(minutes) min"
        }
    }

    /// "Move Gym A to Fri?". A day of another week has its date.
    static func question(_ suggestion: BlockSuggestion) -> String {
        let facts = suggestion.facts
        let workouts = BlockWorkouts(facts.library)
        func what(_ sessions: [BlockSession]) -> String {
            guard sessions.count == 1 else { return "\(sessions.count) sessions" }
            return workouts.title(sessions[0].activity)
        }
        func when(_ day: TrainingDay) -> String {
            day.monday == facts.today.monday ? BlockText.weekday(day.weekday) : BlockText.day(day)
        }
        switch suggestion.change {
        case .move(let sessions, to: let day): return "Move \(what(sessions)) to \(when(day))?"
        case .drop(let sessions, on: let day): return "Skip \(what(sessions)) on \(when(day))?"
        case .shorterGym(on: let day): return "Shorter gym on \(when(day))?"
        case .holdRunning(minutes: let minutes): return "Keep running at \(minutes) min?"
        case .easier: return "\(easier)?"
        }
    }
}

/// The suggestion to show and the marks, made once from one read. Nothing in it is stored.
public struct PhoneSuggestions: Equatable, Sendable {
    public let facts: BlockFacts
    /// At most one.
    public let next: BlockSuggestion?
    /// What `Take it easier` opens. Nil: there is nothing to make easier.
    public let easier: BlockSuggestion?

    public init(_ facts: BlockFacts) {
        self.facts = facts
        next = BlockSuggestions.next(facts)
        easier = BlockSuggestions.easier(facts)
    }

    /// Made for the day it is now. Otherwise nothing is shown until the next read.
    public func isCurrent(nowMs: Int64, timeZone: TimeZone) -> Bool {
        facts.today == TrainingDay(nowMs, timeZone: timeZone)
    }

    /// The card's one line.
    public var question: String? { next.map { suggestion -> String in SuggestionText.question(suggestion) } }

    public static let markChoices: [BlockDayMark?] =
        [nil, .cannotTrain] + BlockDayMark.gymTimes.map { minutes -> BlockDayMark? in .gymTime(minutes) }

    public func mark(on day: TrainingDay) -> BlockDayMark? {
        facts.marks.first { item -> Bool in item.day == day }?.mark
    }

    public func canMark(_ day: TrainingDay) -> Bool {
        day >= facts.today && day < facts.today.adding(BlockDayMark.dayCount)
    }
}

/// "Fri 11 Dec", what was, what will be.
public struct PhoneSuggestionLine: Equatable, Sendable {
    public let title: String
    public let before: String
    public let after: String

    public var accessibilityText: String { "\(title), was \(before), will be \(after)" }
}

extension BlockEditor {
    /// "Move Gym A to Fri?". Nil for a draft that came from no suggestion.
    public var suggestionQuestion: String? {
        suggestion.map { suggestion -> String in SuggestionText.question(suggestion) }
    }

    /// What differs from the approved plan, with the owner's own edits: running by week, everything else by day.
    public var suggestionLines: [PhoneSuggestionLine] {
        guard let suggestion else { return [] }
        let approved = suggestion.facts.block.plan
        let workouts = BlockWorkouts(suggestion.facts.library, new: draft.newWorkouts)
        func text(_ sessions: [BlockSession]) -> String {
            if sessions.isEmpty { return "Free" }
            return sessions.map { session -> String in
                "\(workouts.title(session.activity)) · \(workouts.detail(session.activity))"
            }.joined(separator: ", ")
        }
        func running(_ plan: BlockPlan, _ week: Int) -> Int64 {
            plan.days[(7 * week)..<(7 * week + 7)].joined().reduce(Int64(0)) { sum, session -> Int64 in
                sum + session.runMinutes
            }
        }
        var lines: [PhoneSuggestionLine] = []
        for week in 0..<plan.weekCount {
            if suggestion.rule == .runningNotKeptUp {
                let before = running(approved, week)
                let after = running(plan, week)
                if before != after {
                    lines.append(PhoneSuggestionLine(
                        title: "Week \(week + 1)", before: "\(before) min", after: "\(after) min"))
                }
            } else {
                for index in (7 * week)..<(7 * week + 7) where approved.days[index] != plan.days[index] {
                    lines.append(PhoneSuggestionLine(
                        title: BlockText.day(plan.startDay.adding(index)), before: text(approved.days[index]),
                        after: text(plan.days[index])))
                }
            }
            if approved.efforts[week] != plan.efforts[week] {
                lines.append(PhoneSuggestionLine(
                    title: "Week \(week + 1), gym", before: BlockText.effort(approved.efforts[week]),
                    after: BlockText.effort(plan.efforts[week])))
            }
        }
        return lines
    }
}

public enum SuggestionAnswer {
    /// `Not now`. Nil once it is stored, otherwise the short reason.
    public static func decline(
        _ suggestion: BlockSuggestion, on store: AppDatabase?, nowMs: Int64 = WallClock.nowMs()
    ) -> String? {
        guard let store else { return BlockText.notSaved }
        do {
            try store.declineSuggestion(suggestion, nowMs: nowMs)
            return nil
        } catch {
            return BlockText.reason(error)
        }
    }

    /// Marks a day, or takes the mark back. Nil once it is stored, otherwise the short reason.
    public static func mark(
        _ day: TrainingDay, as mark: BlockDayMark?, on store: AppDatabase?, timeZone: TimeZone = .current,
        nowMs: Int64 = WallClock.nowMs()
    ) -> String? {
        guard let store else { return BlockText.notSaved }
        do {
            try store.markBlockDay(day, as: mark, timeZone: timeZone, nowMs: nowMs)
            return nil
        } catch {
            return BlockText.reason(error)
        }
    }
}
