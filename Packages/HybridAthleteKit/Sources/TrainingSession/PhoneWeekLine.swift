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

    /// Today's row while a workout runs on the watch, which is always gym: the node and its words are the live
    /// workout's, and never "Free". What is done or planned today stays beside it, with its own load; the live
    /// workout's load stays out until Progress counts it, when it is finished. `isPlanned`: the live workout is the
    /// block's gym session of today that the row already names, so its title stays.
    func live(_ workout: PhoneLiveWorkout, isPlanned: Bool) -> PhoneLineDay {
        let chip = PhoneLiveCard.chip
        let name = workout.title
        // Only a free day has nothing on the right.
        if trailing.isEmpty {
            return PhoneLineDay(
                day: day, sport: .gym, state: .toDo, isToday: isToday, isLater: isLater, weekday: weekday, date: date,
                title: name, trailing: chip, accessibilityText: "Today, \(name), \(chip)")
        }
        let liveSport = Sport.gym
        return PhoneLineDay(
            day: day, sport: liveSport, state: .toDo, isToday: isToday, isLater: isLater, weekday: weekday,
            date: date, title: isPlanned ? title : "\(title) + \(name)", trailing: "\(trailing) · \(chip)",
            accessibilityText: isPlanned ? "\(accessibilityText), \(chip)" : "\(accessibilityText), \(name), \(chip)")
    }
}

/// UI2-1: the workout running on the watch, as far as Today's week line needs it: which plan it was started from, and
/// its name.
public struct PhoneLiveWorkout: Equatable, Sendable {
    /// The plan the start carried. Nil when it carried none.
    public let plannedSessionID: UUID?
    /// The plan's name. Nil when the start carried none.
    public let name: String?

    public init(plannedSessionID: UUID?, name: String?) {
        self.plannedSessionID = plannedSessionID
        self.name = name
    }

    /// Its own name, or "Gym".
    public var title: String { name ?? ProgressText.sport(.gym) }

    /// The workout Today shows as in progress. Nil when none is.
    public static func make(_ today: PhoneToday, read: PhoneStoreRead) -> PhoneLiveWorkout? {
        guard case .inProgress(let card) = today.main else { return nil }
        let workout = read.workouts.first { item -> Bool in item.workoutID == card.workoutID }
        return PhoneLiveWorkout(plannedSessionID: workout?.plannedSessionID, name: workout?.planName)
    }
}

/// What one of today's block sessions adds to the week (V1): "about +315" on screen, and the sum it comes from for
/// VoiceOver.
public struct PhoneSessionLoad: Equatable, Sendable {
    /// "about +315".
    public let text: String
    /// "about 315: 45 min at typical effort 7"; for BJJ both parts, class and sparring.
    public let accessibilityText: String

    static func make(_ parts: [PlannedPart]) -> PhoneSessionLoad {
        let load = parts.reduce(Int64(0)) { sum, part -> Int64 in sum + part.load }
        // A part without minutes adds nothing; it is said only when no part has any.
        let timed = parts.filter { part -> Bool in part.minutes > 0 }
        let said = timed.isEmpty ? Array(parts.prefix(1)) : timed
        let sums = said.map { part -> String in
            "\(part.minutes) min\(name(part.kind)) at typical effort \(part.effort)"
        }
        return PhoneSessionLoad(
            text: RingText.about(load),
            accessibilityText: "about \(RingText.number(load)): \(sums.joined(separator: ", "))")
    }

    private static func name(_ kind: PlannedPart.Kind) -> String {
        switch kind {
        case .bjjClass: return " class"
        case .bjjSparring: return " sparring"
        case .gym, .easyRun, .longRun: return ""
        }
    }
}

/// Today's week part: the ring, the week line and what each of today's sessions adds.
public struct PhoneTodayWeek: Equatable, Sendable {
    /// Nil when a part of the training could not be read: a ring without one of the sports would look complete.
    public let ring: PhoneWeekRing?
    /// Seven rows, oldest first: the block's week of today, or the last seven days. Empty when neither can be read.
    public let days: [PhoneLineDay]
    /// What each of today's block sessions adds, in the order of `PhoneBlock.today`. Empty without a block, and when
    /// the plan could not be read: no "about +0".
    public let todayLoads: [PhoneSessionLoad]
    /// "Week 2 of 6", "Starts Mon 14 Dec". Nil without a block.
    public let blockLine: String?
    /// A Quiet note when a read failed: the block's ("Could not read the block"), which is not the same as no block,
    /// or the plan's, which leaves the block without a planned load. The done load stays.
    public let note: String?

    /// `blocks` and `block` are the same read, nil when it failed; `library` is nil when it could not be read;
    /// `sessions` are Progress's (`PhoneProgress.sessions`). `live`: the workout that runs on the watch now. The typical
    /// efforts are the ones of the block read (UI2-5, D-V2-01): without a read there is no block, and so no plan.
    public static func make(
        _ blocks: BlockStoreRead?, block: PhoneBlock?, library: PlanLibrary?, sessions: [SportSession]?,
        live: PhoneLiveWorkout? = nil, nowMs: Int64, clock: PhoneClock
    ) -> PhoneTodayWeek {
        // A failed read: there is no active block either, so the defaults never plan anything.
        let efforts = blocks?.efforts ?? .defaults
        let calendar = clock.calendar
        let today = TrainingDay(nowMs, timeZone: calendar.timeZone)
        let active = blocks?.active(on: today)
        let gymMinutes = PlannedLoad.gymMinutes(library)
        var note: String?
        if blocks == nil {
            note = BlockText.couldNotRead
        } else if active != nil, gymMinutes == nil {
            note = RingText.planNotRead
        }
        let plan = gymMinutes.flatMap { minutes -> PlannedWeek? in
            PlannedLoad.week(
                active, moves: blocks?.moves ?? [], nowMs: nowMs, calendar: calendar, efforts: efforts,
                gymMinutes: minutes)
        }
        let ring = sessions.flatMap { list -> PhoneWeekRing? in
            TrainingWeek.weeks(list, count: 1, nowMs: nowMs, calendar: calendar).last
                .map { week -> PhoneWeekRing in PhoneWeekRing.make(week, plan: plan) }
        }
        var todayLoads: [PhoneSessionLoad] = []
        if let active, let gymMinutes {
            todayLoads = PlannedLoad.dayParts(today, block: active, efforts: efforts, gymMinutes: gymMinutes)
                .map { parts -> PhoneSessionLoad in PhoneSessionLoad.make(parts) }
        }
        var days: [PhoneLineDay] = []
        let week = block?.weeks.first { item -> Bool in item.days.contains { day -> Bool in day.isToday } }
        // The row keeps its title only when the live workout is the block's session of today that it names.
        let todayRows = week?.days.first { day -> Bool in day.isToday }?.sessions ?? []
        let isPlanned = todayRows.contains { row -> Bool in
            row.plannedSessionID != nil && row.plannedSessionID == live?.plannedSessionID
        }
        if let week {
            days = week.days.map { day -> PhoneLineDay in PhoneLineDay.make(day, today: today) }
        } else if blocks != nil, let sessions {
            // Only a read that found no block shows the last seven days in its place.
            days = (0..<7).map { offset -> PhoneLineDay in
                PhoneLineDay.make(today.adding(offset - 6), sessions: sessions, today: today, timeZone: calendar.timeZone)
            }
        }
        if let live {
            days = days.map { day -> PhoneLineDay in day.isToday ? day.live(live, isPlanned: isPlanned) : day }
        }
        return PhoneTodayWeek(ring: ring, days: days, todayLoads: todayLoads, blockLine: block?.line, note: note)
    }
}
