import Foundation
import TrainingStore

// UI2-4: the block review's DONE WEEK BY WEEK (`docs/design/screens-v2.md` section 6, S10) as values: one ring per week
// of the block, its done load against its planned load (`ReviewWeekLoad`). The views only draw these; the words are in
// `ReviewText`.

/// One week's ring: done in Quiet, now in white, a week still to come dashed.
public struct PhoneReviewRing: Equatable, Identifiable, Sendable {
    public let number: Int
    public let kind: ReviewWeekLoad.Kind
    /// "W1", or "Now".
    public let label: String
    /// The arc, as a fraction of the circle: done ÷ planned, clamped at 1. Nil draws no arc.
    public let fraction: Double?
    public let isLighter: Bool
    /// "Week 1, load 1,520 AU of 1,500 AU planned".
    public let accessibilityText: String

    public var id: Int { number }

    public static func make(_ week: ReviewWeekLoad) -> PhoneReviewRing {
        PhoneReviewRing(
            number: week.number, kind: week.kind,
            label: week.kind == .now ? ReviewText.now : ReviewText.shortWeek(week.number), fraction: week.fraction,
            isLighter: week.isLighter, accessibilityText: ReviewText.ring(week))
    }

    /// The rings of the review on screen. `library` is the plan's read, nil when it failed: then no week has a planned
    /// load, and no ring has an arc.
    public static func all(
        _ read: BlockReviewRead, library: PlanLibrary?, efforts: TypicalEffort = .defaults, nowMs: Int64,
        clock: PhoneClock
    ) -> [PhoneReviewRing] {
        read.weekLoads(
            nowMs: nowMs, timeZone: clock.calendar.timeZone, efforts: efforts,
            gymMinutes: PlannedLoad.gymMinutes(library)
        ).map { week -> PhoneReviewRing in PhoneReviewRing.make(week) }
    }
}
