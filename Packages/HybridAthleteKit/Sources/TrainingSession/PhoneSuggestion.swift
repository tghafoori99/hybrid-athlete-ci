import Foundation
import TrainingStore

// F5-02: what the iPhone shows of suggestions, without SwiftUI: the card, the mark of a day, and the review. A
// suggestion is approved as it is shown or not at all; whoever wants something else edits the block.

public enum SuggestionText {
    public static let easier = "Take it easier"
    public static let notNow = "Not now"
    public static let title = "Suggestion"
    public static let laterWeeks = "Later weeks"
    static let fixedTimes = "BJJ classes have fixed times, so BJJ is left out that day."

    /// Nil: no mark.
    public static func mark(_ mark: BlockDayMark?) -> String {
        switch mark {
        case nil: return "As planned"
        case .cannotTrain?: return "Can't train"
        case .gymTime(let minutes)?: return "Gym \(minutes) min"
        }
    }
}

/// "Fri 11 Dec", what was, what will be.
public struct PhoneSuggestionLine: Equatable, Sendable {
    public let title: String
    public let before: String
    public let after: String

    public var accessibilityText: String { "\(title), was \(before), will be \(after)" }
}

/// UI2-2: one session's words in a card of the suggestion sheet, with the sport whose colour it takes. Nil sport: no
/// session, such as "Free".
public struct PhoneChangeText: Equatable, Sendable {
    public let text: String
    public let sport: Sport?
}

/// UI2-2: a line of the suggestion sheet as a card: WAS and WILL BE, one text per session. Its line has the same words,
/// joined (`PhoneSuggestionLine`).
public struct PhoneSuggestionCard: Equatable, Sendable {
    public let line: PhoneSuggestionLine
    public let was: [PhoneChangeText]
    public let willBe: [PhoneChangeText]

    /// The line in words with each session's sport said, which the sheet otherwise shows only in colour and glyph:
    /// "Mon 30 Nov, was Gym, A · About 59 min, will be Gym, A 2 · About 45 min".
    public var accessibilityText: String {
        func said(_ parts: [PhoneChangeText]) -> String {
            parts.map { part -> String in
                part.sport.map { sport -> String in PlanCardText.named(part.text, sport: sport) } ?? part.text
            }.joined(separator: ", ")
        }
        return "\(line.title), was \(said(was)), will be \(said(willBe))"
    }
}

/// One suggestion, for the card and for the review.
public struct PhoneSuggestion: Equatable, Identifiable, Sendable {
    public let suggestion: BlockSuggestion
    /// "Move Gym A to Fri?". A day of another week has its date.
    public let question: String
    public let reason: String
    public let lines: [PhoneSuggestionLine]
    /// The other days that change when running is held: those of later weeks on which no run goes.
    public let laterLines: [PhoneSuggestionLine]
    /// A shorter workout that the library does not have yet.
    public let newWorkouts: [BlockNewWorkoutLines]
    /// UI2-2: `lines` and `laterLines` as the sheet's cards, each session with its sport.
    public let cards: [PhoneSuggestionCard]
    public let laterCards: [PhoneSuggestionCard]
    /// UI2-2: the week's planned load before and after. Nil when it cannot be worked out.
    public let plannedLoad: PhoneSuggestionLoad?
    /// UI2-W: the typical efforts `plannedLoad` was worked out with. Approval is refused once the stored ones differ.
    public let typicalEfforts: TypicalEffort

    public var id: UUID { suggestion.draft.versionID }

    init(_ suggestion: BlockSuggestion, _ facts: BlockFacts) {
        let workouts = BlockWorkouts(facts.library, new: suggestion.draft.newWorkouts)
        self.suggestion = suggestion
        question = Self.question(suggestion.change, workouts, today: facts.today)
        var weeks: [BlockWeekMinutes] = []
        if case .holdRunning(let held) = suggestion.change { weeks = held }
        let all = Self.cards(suggestion.before, suggestion.draft.plan, holding: weeks, workouts, today: facts.today)
        cards = all.first
        laterCards = all.later
        lines = all.first.map { card -> PhoneSuggestionLine in card.line }
        laterLines = all.later.map { card -> PhoneSuggestionLine in card.line }
        // UI2-5: the stored typical efforts, as Plan has them once the suggestion is approved.
        plannedLoad = PhoneSuggestionLoad.make(suggestion, facts, efforts: facts.typicalEfforts)
        typicalEfforts = facts.typicalEfforts
        newWorkouts = BlockEditor(new: suggestion.draft, library: facts.library).newWorkouts
        var dropped: [BlockSession] = []
        switch suggestion.change {
        case .move(_, to: _, without: let sessions), .drop(let sessions, on: _): dropped = sessions
        case .shorterGym, .holdRunning, .easier: break
        }
        let hasBJJ = dropped.contains { session -> Bool in session.activity.sport == .bjj }
        reason = hasBJJ ? "\(suggestion.rule.reason) \(SuggestionText.fixedTimes)" : suggestion.rule.reason
    }

    private static func question(_ change: BlockSuggestionChange, _ workouts: BlockWorkouts, today: TrainingDay) -> String {
        func what(_ sessions: [BlockSession]) -> String {
            sessions.count == 1 ? workouts.title(sessions[0].activity) : "\(sessions.count) sessions"
        }
        func when(_ day: TrainingDay) -> String {
            day.monday == today.monday ? BlockText.weekday(day.weekday) : BlockText.day(day)
        }
        switch change {
        case .move(let sessions, to: let day, without: let dropped):
            return "Move \(what(sessions)) to \(when(day))\(dropped.isEmpty ? "" : ", skip \(what(dropped))")?"
        case .drop(let sessions, on: let day): return "Skip \(what(sessions)) on \(when(day))?"
        case .shorterGym(on: let day): return "Shorter gym on \(when(day))?"
        case .holdRunning(let weeks): return "Keep running at \(weeks.first?.after ?? 0) min?"
        case .easier: return "\(SuggestionText.easier)?"
        }
    }

    /// Everything that differs, by day, and with each week's total where running is held. That one changes many
    /// days, so those of later weeks are apart, but a run that goes is always in the first list. F5-04a: also for a
    /// change that is no suggestion (`PhoneBlockChange`).
    static func lines(
        _ before: BlockPlan, _ after: BlockPlan, holding weeks: [BlockWeekMinutes], _ workouts: BlockWorkouts,
        today: TrainingDay
    ) -> (first: [PhoneSuggestionLine], later: [PhoneSuggestionLine]) {
        let all = cards(before, after, holding: weeks, workouts, today: today)
        return (
            first: all.first.map { card -> PhoneSuggestionLine in card.line },
            later: all.later.map { card -> PhoneSuggestionLine in card.line })
    }

    /// `lines`, with each session's words and sport apart. UI2-2: the lines are made from these, so the two always
    /// say the same.
    static func cards(
        _ before: BlockPlan, _ after: BlockPlan, holding weeks: [BlockWeekMinutes], _ workouts: BlockWorkouts,
        today: TrainingDay
    ) -> (first: [PhoneSuggestionCard], later: [PhoneSuggestionCard]) {
        func parts(_ sessions: [BlockSession], naming optional: String = "") -> [PhoneChangeText] {
            if sessions.isEmpty { return [PhoneChangeText(text: "Free", sport: nil)] }
            return sessions.map { session -> PhoneChangeText in
                let text = "\(workouts.title(session.activity)) · \(workouts.detail(session.activity))"
                return PhoneChangeText(text: session.isCore ? text : text + optional, sport: session.activity.sport)
            }
        }
        func joined(_ parts: [PhoneChangeText]) -> String {
            parts.map { part -> String in part.text }.joined(separator: ", ")
        }
        func card(_ title: String, _ was: [PhoneChangeText], _ willBe: [PhoneChangeText]) -> PhoneSuggestionCard {
            PhoneSuggestionCard(
                line: PhoneSuggestionLine(title: title, before: joined(was), after: joined(willBe)), was: was,
                willBe: willBe)
        }
        var cards = weeks.map { item -> PhoneSuggestionCard in
            card(
                "Week \(item.week), runs", [PhoneChangeText(text: "\(item.before) min", sport: .running)],
                [PhoneChangeText(text: "\(item.after) min", sport: .running)])
        }
        var later: [PhoneSuggestionCard] = []
        for index in before.days.indices where before.days[index] != after.days[index] {
            let day = before.startDay.adding(index)
            var found = card(BlockText.day(day), parts(before.days[index]), parts(after.days[index]))
            let line = found.line
            if line.before == line.after {
                // The same training, and only what counts as a commitment differs (F5-04a).
                let optional = " · \(PhoneBlockRow.optional)"
                found = card(
                    line.title, parts(before.days[index], naming: optional),
                    parts(after.days[index], naming: optional))
            }
            if weeks.isEmpty || day.monday == today.monday || after.days[index].count < before.days[index].count {
                cards.append(found)
            } else {
                later.append(found)
            }
        }
        for week in before.efforts.indices where before.efforts[week] != after.efforts[week] {
            cards.append(card(
                "Week \(week + 1), gym", [PhoneChangeText(text: BlockText.effort(before.efforts[week]), sport: .gym)],
                [PhoneChangeText(text: BlockText.effort(after.efforts[week]), sport: .gym)]))
        }
        return (first: cards, later: later)
    }

    /// As it is shown. The clock is read by the store.
    public func approve(
        to store: AppDatabase?,
        now: () -> (ms: Int64, timeZone: TimeZone) = { (ms: WallClock.nowMs(), timeZone: TimeZone.current) }
    ) -> BlockApproveOutcome {
        guard let store else { return .refused(BlockText.notSaved) }
        do {
            try store.approveSuggestion(suggestion, typicalEfforts: typicalEfforts, now: now)
            return .approved
        } catch {
            return .refused(BlockText.reason(error))
        }
    }

    /// `Not now`. Nil once it is stored, otherwise the short reason.
    public func decline(on store: AppDatabase?, nowMs: Int64 = WallClock.nowMs()) -> String? {
        guard let store else { return BlockText.notSaved }
        do {
            try store.declineSuggestion(suggestion, nowMs: nowMs)
            return nil
        } catch {
            return BlockText.reason(error)
        }
    }
}

/// The suggestion to show and the marks, made once from one read. Nothing in it is stored.
public struct PhoneSuggestions: Equatable, Sendable {
    public let facts: BlockFacts
    /// At most one.
    public let next: PhoneSuggestion?
    /// What `Take it easier` opens. Nil: there is nothing to make easier.
    public let easier: PhoneSuggestion?

    /// The sheet's planned load is worked out with the typical efforts of `facts` (UI2-2, UI2-5).
    public init(_ facts: BlockFacts) {
        self.facts = facts
        next = BlockSuggestions.next(facts).map { found -> PhoneSuggestion in PhoneSuggestion(found, facts) }
        easier = BlockSuggestions.easier(facts).map { found -> PhoneSuggestion in PhoneSuggestion(found, facts) }
    }

    /// Made for the day it is now. Otherwise nothing is shown until the next read.
    public func isCurrent(nowMs: Int64, timeZone: TimeZone) -> Bool {
        facts.today == TrainingDay(nowMs, timeZone: timeZone)
    }

    public static let markChoices: [BlockDayMark?] =
        [nil, .cannotTrain] + BlockDayMark.gymTimes.map { minutes -> BlockDayMark? in .gymTime(minutes) }

    public func mark(on day: TrainingDay) -> BlockDayMark? {
        facts.marks.first { item -> Bool in item.day == day }?.mark
    }

    public func canMark(_ day: TrainingDay) -> Bool {
        day >= facts.today && day < facts.today.adding(BlockDayMark.dayCount)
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
