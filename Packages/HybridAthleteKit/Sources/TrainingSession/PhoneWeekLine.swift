import Foundation
import TrainingStore

// UI2-1: the week line on Today (`docs/design/screens-v2.md` sections 4 and 6), and everything Today's week part
// shows, as values. With a block the line is the block's week of today, with the states the block worked out; without
// one it is the last seven days of training. Every row has its words for VoiceOver.

/// How a day's node is drawn. Today is drawn apart (`PhoneLineDay.isToday`), on top of its state.
public enum PhoneNodeState: Equatable, Sendable {
    /// Sport fill, the sport's glyph in its ink.
    case done
    /// Ground fill, sport outline and glyph.
    case toDo
    /// Ground fill, dashed Caution outline, Caution glyph.
    case missed
    /// Surface fill, a dash.
    case free
}

/// One row of the week line.
public struct PhoneLineDay: Equatable, Identifiable, Sendable {
    public let day: TrainingDay
    /// The node's sport. Nil on a free day.
    public let sport: Sport?
    public let state: PhoneNodeState
    public let isToday: Bool
    /// After today: the title is Quiet.
    public let isLater: Bool
    /// "Mon".
    public let weekday: String
    /// "2 Dec".
    public let date: String
    /// "Gym A", "Easy run + BJJ", "Free".
    public let title: String
    /// The state or the figure on the right: "Done", "Missed · To do", "300". Empty on a free day.
    public let trailing: String
    /// "Monday, Gym A, About 45 min, Done".
    public let accessibilityText: String

    public var id: Int64 { day.number }

    /// A day of the block's week, with the states the block worked out.
    static func make(_ day: PhoneBlockDay, today: TrainingDay) -> PhoneLineDay {
        let rows = day.sessions + day.extras
        func first(_ state: PhoneBlockState) -> PhoneBlockRow? { rows.first { row -> Bool in row.state == state } }
        var sport: Sport?
        var state = PhoneNodeState.free
        // A missed session is said first, then one still to do.
        if let row = first(.missed) {
            sport = row.sport
            state = .missed
        } else if let row = first(.toDo) {
            sport = row.sport
            state = .toDo
        } else if let row = first(.done) ?? first(.extra) {
            sport = row.sport
            state = .done
        }
        var texts: [String] = []
        for row in rows where !texts.contains(row.stateText) { texts.append(row.stateText) }
        return PhoneLineDay(
            day: day.day, sport: sport, state: state, isToday: day.day == today, isLater: day.day > today,
            weekday: day.weekday, date: day.date,
            title: rows.isEmpty ? RingText.free : rows.map { row -> String in row.title }.joined(separator: " + "),
            trailing: texts.joined(separator: " · "), accessibilityText: day.accessibilityText)
    }

    /// A day of the last seven, without a block: what was trained, and its load when rated.
    static func make(_ day: TrainingDay, sessions: [SportSession], today: TrainingDay, timeZone: TimeZone) -> PhoneLineDay {
        let ofDay = sessions.filter { session -> Bool in TrainingDay(session.startedAtMs, timeZone: timeZone) == day }
            .sorted { one, other -> Bool in one.startedAtMs < other.startedAtMs }
        let name = day == today ? "Today" : BlockText.weekdayName(day.weekday)
        let sports = Sport.allCases.filter { sport -> Bool in ofDay.contains { session -> Bool in session.sport == sport } }
        let title = ofDay.isEmpty ? RingText.free : sports.map { sport -> String in ProgressText.sport(sport) }
            .joined(separator: " + ")
        let loads = ofDay.compactMap { session -> Int64? in session.load?.value }
        var trailing = ""
        var spoken = "\(name), free"
        if !ofDay.isEmpty {
            trailing = loads.isEmpty ? "Done" : RingText.number(loads.reduce(0, +))
            spoken = "\(name), \(title), \(loads.isEmpty ? "done" : "load \(trailing)")"
        }
        return PhoneLineDay(
            day: day, sport: ofDay.first?.sport, state: ofDay.isEmpty ? .free : .done, isToday: day == today,
            isLater: day > today, weekday: BlockText.weekday(day.weekday), date: BlockText.date(day), title: title,
            trailing: trailing, accessibilityText: spoken)
    }
}

/// Today's week part: the ring, the week line and what each of today's sessions adds.
public struct PhoneTodayWeek: Equatable, Sendable {
    /// Nil when a part of the training could not be read: a ring without one of the sports would look complete.
    public let ring: PhoneWeekRing?
    /// Seven rows, oldest first: the block's week of today, or the last seven days. Empty when neither can be read.
    public let days: [PhoneLineDay]
    /// "about +315" for each of today's block sessions, in the order of `PhoneBlock.today`. Empty without a block.
    public let todayLoads: [String]
    /// "Week 2 of 6", "Starts Mon 14 Dec". Nil without a block.
    public let blockLine: String?

    /// `blocks` and `block` are the same read; `sessions` are Progress's (`PhoneProgress.sessions`).
    public static func make(
        _ blocks: BlockStoreRead?, block: PhoneBlock?, library: PlanLibrary?, sessions: [SportSession]?,
        efforts: TypicalEffort = .defaults, nowMs: Int64, clock: PhoneClock
    ) -> PhoneTodayWeek {
        let calendar = clock.calendar
        let today = TrainingDay(nowMs, timeZone: calendar.timeZone)
        let active = blocks?.active(on: today)
        let gymMinutes = PlannedLoad.gymMinutes(library)
        let plan = PlannedLoad.week(active, nowMs: nowMs, calendar: calendar, efforts: efforts, gymMinutes: gymMinutes)
        let ring = sessions.flatMap { list -> PhoneWeekRing? in
            TrainingWeek.weeks(list, count: 1, nowMs: nowMs, calendar: calendar).last
                .map { week -> PhoneWeekRing in PhoneWeekRing.make(week, plan: plan) }
        }
        let todayLoads = active.map { found -> [String] in
            PlannedLoad.day(today, block: found, efforts: efforts, gymMinutes: gymMinutes)
                .map { load -> String in RingText.about(load) }
        } ?? []
        var days: [PhoneLineDay] = []
        let week = block?.weeks.first { item -> Bool in item.days.contains { day -> Bool in day.isToday } }
        if let week {
            days = week.days.map { day -> PhoneLineDay in PhoneLineDay.make(day, today: today) }
        } else if let sessions {
            days = (0..<7).map { offset -> PhoneLineDay in
                PhoneLineDay.make(today.adding(offset - 6), sessions: sessions, today: today, timeZone: calendar.timeZone)
            }
        }
        return PhoneTodayWeek(ring: ring, days: days, todayLoads: todayLoads, blockLine: block?.line)
    }
}
