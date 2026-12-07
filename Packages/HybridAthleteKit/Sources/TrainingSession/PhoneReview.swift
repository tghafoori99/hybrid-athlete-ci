import Foundation
import TrainingStore

// F5-05: a block review as values. The views only lay these out. Every figure is worked out again from the read;
// what is not known is a dash or is said in words, never 0 (R6). The words are in `ReviewText`.

public struct PhoneReviewSport: Equatable, Sendable {
    public let sport: Sport
    /// "7 of 9"; a dash when it is not known or no core session was planned.
    public let core: String
    /// "2 optional · 1 extra". Nil without any.
    public let besides: String?
    public let accessibilityText: String

    static func make(_ review: SportReview) -> PhoneReviewSport {
        let hasCore = review.isKnown && review.corePlanned > 0
        let besides = ReviewText.besides(optional: review.optionalDone, extra: review.extra)
        var spoken = [ProgressText.sport(review.sport)]
        if !review.isKnown { spoken.append(ReviewText.runsUnknown) }
        if hasCore { spoken.append(ReviewText.coreSessions(review.coreDone, review.corePlanned)) }
        if let besides { spoken.append(besides) }
        return PhoneReviewSport(
            sport: review.sport,
            core: hasCore ? ReviewText.part(review.coreDone, review.corePlanned) : PhoneText.dash,
            besides: besides, accessibilityText: spoken.joined(separator: ", "))
    }
}

public struct PhoneReviewWeek: Equatable, Identifiable, Sendable {
    public let number: Int
    public let marks: [ReviewMark]
    public let isLighter: Bool
    /// "Week 2, Gym done, Running missed".
    public let accessibilityText: String

    public var id: Int { number }

    static func make(_ week: ReviewWeek) -> PhoneReviewWeek {
        let name = ReviewText.week(week.number)
        let marks = week.marks.map { mark -> String in
            "\(ProgressText.sport(mark.sport)) \(ReviewText.state(mark))"
        }
        return PhoneReviewWeek(
            number: week.number, marks: week.marks, isLighter: week.isLighter,
            accessibilityText: ([week.isLighter ? "\(name), \(ReviewText.lighterWeek)" : name] + marks)
                .joined(separator: ", "))
    }
}

public struct PhoneReviewLift: Equatable, Identifiable, Sendable {
    public let id: LiftID
    /// With the equipment when two exercises share a name, as in Progress.
    public let title: String
    /// "28 kg each × 8 → 30 kg each × 8".
    public let sets: String
    public let change: LiftChange
    /// "up", or "up · lighter week".
    public let changeText: String
    /// "Reps in reserve 3 → 1", or that they were not recorded.
    public let reserve: String
    public let accessibilityText: String

    static func make(_ lift: LiftReview, title: String) -> PhoneReviewLift {
        let first = ProgressText.set(lift.first.weightGrams, lift.first.reps, lift.id.loadConvention)
        let last = ProgressText.set(lift.last.weightGrams, lift.last.reps, lift.id.loadConvention)
        let word = ReviewText.change(lift.change)
        let isLighter = lift.first.isInLighterWeek || lift.last.isInLighterWeek
        let change = isLighter ? "\(word) · \(ReviewText.lighterWeek)" : word
        let reserve = ReviewText.reserve(lift.first.rir, lift.last.rir)
        return PhoneReviewLift(
            id: lift.id, title: title, sets: ReviewText.from(first, to: last), change: lift.change, changeText: change,
            reserve: reserve,
            accessibilityText: [title, ReviewText.spokenFrom(first, to: last), change, reserve].joined(separator: ", "))
    }
}

public struct PhoneRunWeek: Equatable, Identifiable, Sendable {
    public let number: Int
    /// Nil when no run of the week has a time.
    public let minutes: Int64?
    public let planned: Int64
    /// "58 of 70 min".
    public let text: String
    public let accessibilityText: String

    public var id: Int { number }

    static func make(_ week: ReviewWeek) -> PhoneRunWeek {
        let totals = week.training.totals(.running)
        let minutes = totals.sessions == 0 ? 0 : totals.minutes
        let text = ReviewText.runMinutes(minutes, planned: week.plannedRunMinutes, withoutTime: totals.withoutMinutes)
        return PhoneRunWeek(
            number: week.number, minutes: minutes, planned: week.plannedRunMinutes, text: text,
            accessibilityText: "\(ReviewText.week(week.number)), \(text)")
    }
}

public struct PhoneReviewRunning: Equatable, Sendable {
    public let weeks: [PhoneRunWeek]
    /// The end of the bars' one scale.
    public let mostMinutes: Int64
    public let longest: String
    public let pace: String

    static func make(_ review: BlockReview) -> PhoneReviewRunning {
        let weeks = review.weeks.map { week -> PhoneRunWeek in PhoneRunWeek.make(week) }
        let most = weeks.map { week -> Int64 in max(week.minutes ?? 0, week.planned) }.max() ?? 0
        return PhoneReviewRunning(
            weeks: weeks, mostMinutes: max(1, most), longest: ReviewText.longestRun(review.running),
            pace: ReviewText.pace(review.running.pace))
    }
}

/// Something this block was to try.
public struct PhoneFollowUp: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sport: Sport
    public let words: String
    public let measure: String
    /// "8 of 12 → 9 of 10", or `Not enough to tell`.
    public let result: String
    public let answer: FollowUpAnswer?
    /// What can be answered. Once the next block has begun, `Try again` can neither be given nor taken back.
    public let choices: [FollowUpAnswer]
    public let accessibilityText: String

    static func make(
        _ line: TryNextLine, before: BlockReview?, now: BlockReview, answer: FollowUpAnswer?, isFixed: Bool
    ) -> PhoneFollowUp {
        var choices = FollowUpAnswer.allCases
        if isFixed { choices = answer == .again ? [] : [.keep, .drop] }
        let draft = line.draft
        let measure = ReviewText.measure(draft.measure, exerciseName: draft.exerciseName)
        var result = ReviewText.notEnough
        var spoken = ReviewText.notEnough
        if let earlier = before?.figure(draft.measure, sport: draft.sport),
           let later = now.figure(draft.measure, sport: draft.sport)
        {
            result = ReviewText.from(ReviewText.figure(earlier), to: ReviewText.figure(later))
            spoken = ReviewText.spokenFrom(ReviewText.figure(earlier), to: ReviewText.figure(later))
        }
        return PhoneFollowUp(
            id: line.id, sport: draft.sport, words: draft.words, measure: measure, result: result, answer: answer,
            choices: choices,
            accessibilityText: [ProgressText.sport(draft.sport), draft.words, measure, spoken].joined(separator: ", "))
    }
}

/// A stored line as it is shown, in the review and in the set-up of the next block.
public struct PhoneTryNext: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sport: Sport
    public let words: String
    public let measure: String
    /// It was added in this review, so it can be taken back here.
    public let canRemove: Bool

    static func make(_ line: TryNextLine, canRemove: Bool) -> PhoneTryNext {
        PhoneTryNext(
            id: line.id, sport: line.draft.sport, words: line.draft.words,
            measure: ReviewText.measure(line.draft.measure, exerciseName: line.draft.exerciseName), canRemove: canRemove)
    }

    /// What was to be tried, for the set-up of the next block.
    public static func reminder(_ answers: BlockReviewAnswers, nowMs: Int64, clock: PhoneClock) -> [PhoneTryNext] {
        answers.reminder(on: TrainingDay(nowMs, timeZone: clock.calendar.timeZone)).map { line -> PhoneTryNext in
            PhoneTryNext.make(line, canRemove: false)
        }
    }
}

/// Something the app offers to try. Nothing is stored before a tap (R7).
public struct PhoneReviewCandidate: Equatable, Sendable {
    public let draft: TryNextDraft
    /// "3 of 8 core sessions done".
    public let fact: String

    static func make(_ candidate: ReviewCandidate) -> PhoneReviewCandidate {
        var fact = ReviewText.coreSessions(candidate.sport.coreDone, candidate.sport.corePlanned)
        if let lift = candidate.lift {
            let name = DisplayText.exerciseName(lift.id.exerciseKey, planned: lift.name)
            let shown = PhoneReviewLift.make(lift, title: name)
            fact = "\(name): \(shown.sets), \(shown.changeText)"
        }
        return PhoneReviewCandidate(
            draft: TryNextDraft(
                sport: candidate.sport.sport, words: ReviewText.candidate(candidate.rule), measure: candidate.measure,
                exerciseName: candidate.lift?.name),
            fact: fact)
    }
}

/// One choice of what to look at again.
public struct PhoneMeasure: Hashable, Sendable {
    public let measure: ReviewMeasure
    public let exerciseName: String?

    init(_ measure: ReviewMeasure, exerciseName: String? = nil) {
        self.measure = measure
        self.exerciseName = exerciseName
    }

    public var title: String { ReviewText.measure(measure, exerciseName: exerciseName) }
}

/// A line the owner writes. A value only.
public struct PhoneTryNextForm: Equatable, Sendable {
    public var words = ""
    public private(set) var sport: Sport = .gym
    public var measure = PhoneMeasure(.coreSessions)
    private let lifts: [PhoneMeasure]

    init(_ lifts: [PhoneMeasure]) {
        self.lifts = lifts
    }

    /// Those that fit the sport.
    public var measures: [PhoneMeasure] {
        let core = PhoneMeasure(.coreSessions)
        switch sport {
        case .gym: return [core] + lifts
        case .running: return [core, PhoneMeasure(.weeklyRunMinutes), PhoneMeasure(.longestRun)]
        case .bjj: return [core]
        }
    }

    public mutating func choose(_ sport: Sport) {
        self.sport = sport
        if !measures.contains(measure) { measure = PhoneMeasure(.coreSessions) }
    }

    public var draft: TryNextDraft {
        TryNextDraft(sport: sport, words: words, measure: measure.measure, exerciseName: measure.exerciseName)
    }
}

public struct PhoneReviewDecisions: Equatable, Sendable {
    /// In the owner's words. Nil without one: then there is no question.
    public let goal: String?
    public let goalAnswer: GoalAnswer?
    public let lines: [PhoneTryNext]
    /// Those not added yet. None when no line can be added.
    public let candidates: [PhoneReviewCandidate]
    /// Nil when no line can be added: there is no room, or the next block has begun.
    public let form: PhoneTryNextForm?
    public let isClosed: Bool
    public let canPlanNext: Bool
}

public struct PhoneReview: Equatable, Sendable {
    /// More exercises are behind `All`.
    public static let shownLifts = 5

    public let blockID: UUID
    public let name: String
    /// "7 Dec – 3 Jan": the days counted.
    public let dates: String
    /// "3 whole weeks", or that the block was ended early. Nil for a block that went to its end.
    public let note: String?
    /// What this block was to try, first on the screen.
    public let tried: [PhoneFollowUp]
    public let sports: [PhoneReviewSport]
    public let weeks: [PhoneReviewWeek]
    public let lifts: [PhoneReviewLift]
    /// Nil without a planned or a done run, and when running is not known.
    public let running: PhoneReviewRunning?
    /// Runs were planned or done, and running is not known.
    public let runsAreUnknown: Bool
    /// Nil without a session.
    public let load: PhoneWeekPart?
    /// What stands in the place of `load`.
    public let noLoad: String
    /// Nil while the block runs.
    public let decisions: PhoneReviewDecisions?

    /// Nil while no whole week is over.
    public static func make(_ read: BlockReviewRead, nowMs: Int64, clock: PhoneClock) -> PhoneReview? {
        let timeZone = clock.calendar.timeZone
        let today = TrainingDay(nowMs, timeZone: timeZone)
        guard let review = read.review(today: today, timeZone: timeZone) else { return nil }
        let before = read.reviewBefore(today: today, timeZone: timeZone)
        let blockID = read.block.id
        let answers = read.answers
        let hasRuns = review.sports.contains { sport -> Bool in sport.sport == .running }
        let load = PhoneWeekPart.make(
            review.weeks.map { week -> TrainingWeek in week.training }, runsConnected: review.runsAreKnown, nowMs: nowMs,
            clock: clock,
            describe: { totals -> String in ReviewText.coverage(totals, runsAreKnown: review.runsAreKnown) },
            notConnected: ReviewText.notKnown)
        let isFixed = answers.blocks.nextHasBegun(after: blockID, on: today)
        let titles = liftTitles(review.lifts)
        var note: String?
        if review.isSoFar { note = ReviewText.wholeWeeks(review.weeks.count) }
        if review.isEndedEarly { note = ReviewText.endedEarly(review.lastDay) }
        return PhoneReview(
            blockID: blockID, name: review.name, dates: ReviewText.dates(read.block.startDay, review.lastDay), note: note,
            tried: answers.due(in: blockID).map { line -> PhoneFollowUp in
                PhoneFollowUp.make(
                    line, before: before, now: review, answer: answers.followUp(line.id, in: blockID), isFixed: isFixed)
            },
            sports: review.sports.map { sport -> PhoneReviewSport in PhoneReviewSport.make(sport) },
            weeks: review.weeks.map { week -> PhoneReviewWeek in PhoneReviewWeek.make(week) },
            lifts: zip(review.lifts, titles).map { lift, title -> PhoneReviewLift in
                PhoneReviewLift.make(lift, title: title)
            },
            running: hasRuns && review.runsAreKnown ? PhoneReviewRunning.make(review) : nil,
            runsAreUnknown: hasRuns && !review.runsAreKnown, load: load.empty == nil ? load : nil,
            noLoad: review.runsAreKnown ? ReviewText.noSessions : ReviewText.noOtherSessions,
            decisions: review.isSoFar ? nil : decisions(review, answers, isFixed: isFixed, today: today))
    }

    static func liftTitles(_ lifts: [LiftReview]) -> [String] {
        let names = lifts.map { lift -> String in DisplayText.exerciseName(lift.id.exerciseKey, planned: lift.name) }
        return zip(lifts, names).map { lift, name -> String in
            let isShared = names.filter { other -> Bool in other == name }.count > 1
            return isShared ? "\(name) · \(PhoneWords.equipmentName(lift.id.equipmentKey))" : name
        }
    }

    private static func decisions(
        _ review: BlockReview, _ answers: BlockReviewAnswers, isFixed: Bool, today: TrainingDay
    ) -> PhoneReviewDecisions {
        let blockID = review.block.id
        let openLines = answers.openLines(after: blockID)
        let canAdd = !isFixed && openLines.count < BlockReviewAnswers.maximumLines
        let offered = review.candidates.map { item -> PhoneReviewCandidate in PhoneReviewCandidate.make(item) }
            .filter { item -> Bool in !openLines.contains { line -> Bool in line.draft.isSame(as: item.draft) } }
        let lifts = review.lifts.map { lift -> PhoneMeasure in
            PhoneMeasure(.bestSet(lift.id), exerciseName: lift.name)
        }
        return PhoneReviewDecisions(
            goal: review.goal, goalAnswer: answers.goal(blockID),
            lines: openLines.map { line -> PhoneTryNext in
                PhoneTryNext.make(line, canRemove: !isFixed && line.blockID == blockID)
            },
            candidates: canAdd ? offered : [], form: canAdd ? PhoneTryNextForm(lifts) : nil,
            isClosed: answers.isClosed(blockID), canPlanNext: answers.blocks.isNewest(blockID, on: today))
    }
}

// MARK: Around the review

/// A block that is over, in `Past blocks` and as the row to review now.
public struct PhonePastBlock: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// "7 Dec – 3 Jan".
    public let dates: String
    public let isClosed: Bool

    public var accessibilityText: String {
        (isClosed ? [name, dates, ReviewText.closed] : [name, dates]).joined(separator: ", ")
    }

    static func make(_ block: ReviewBlock) -> PhonePastBlock {
        PhonePastBlock(
            id: block.id, name: block.name, dates: ReviewText.dates(block.startDay, block.lastDay),
            isClosed: block.isClosed)
    }
}

/// What Plan and the week view show of reviews.
public struct PhoneReviews: Equatable, Sendable {
    public let toReview: PhonePastBlock?
    /// The running block, once a whole week of it is over.
    public let soFar: UUID?
    /// Newest first.
    public let past: [PhonePastBlock]

    public static func make(_ blocks: ReviewBlocks, nowMs: Int64, clock: PhoneClock) -> PhoneReviews {
        let today = TrainingDay(nowMs, timeZone: clock.calendar.timeZone)
        return PhoneReviews(
            toReview: blocks.toReview(on: today).map { block -> PhonePastBlock in PhonePastBlock.make(block) },
            soFar: blocks.soFar(on: today)?.id,
            past: blocks.past(on: today).map { block -> PhonePastBlock in PhonePastBlock.make(block) })
    }
}

/// The owner's taps. Each stores at most one row and returns why nothing could be stored, or nil (R7).
public enum ReviewTap {
    public static func answer(
        _ answer: ReviewAnswer, in blockID: UUID, on store: AppDatabase?, timeZone: TimeZone = .current,
        nowMs: Int64 = WallClock.nowMs()
    ) -> String? {
        guard let store else { return ReviewText.notSaved }
        do {
            try store.answerReview(blockID, answer, timeZone: timeZone, nowMs: nowMs)
            return nil
        } catch {
            return ReviewText.reason(error)
        }
    }

    public static func add(
        _ draft: TryNextDraft, after blockID: UUID, on store: AppDatabase?, timeZone: TimeZone = .current,
        nowMs: Int64 = WallClock.nowMs()
    ) -> String? {
        guard let store else { return ReviewText.notSaved }
        do {
            try store.addTryNext(draft, after: blockID, timeZone: timeZone, nowMs: nowMs)
            return nil
        } catch {
            return ReviewText.reason(error)
        }
    }
}
