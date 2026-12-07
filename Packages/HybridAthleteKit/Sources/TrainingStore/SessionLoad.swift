import Foundation

// F4-03: session load and BJJ per week. Pure functions of what the owner logged. F4-04 builds on them.

/// Effort times minutes (`docs/research-handover.md` 4.7), in arbitrary units: not calories, and not a
/// measure of damage. Equal loads from two sports are not the same strain.
public struct SessionLoad: Equatable, Sendable {
    /// The method and its version. A changed calculation gets a new one.
    public static let method = "load.session_rpe.v1"

    /// The minutes a load is worked out for: at most a day.
    public static let minuteRange: ClosedRange<Int64> = 1...1_440

    /// Arbitrary units.
    public let value: Int64
    public let method: String

    /// Nil without effort (J2), and for minutes or an effort no session can have.
    public static func make(minutes: Int64, effort: Int64?) -> SessionLoad? {
        guard let effort, (1...10).contains(effort), minuteRange.contains(minutes) else { return nil }
        return SessionLoad(value: effort * minutes, method: method)
    }
}

/// One week of BJJ.
public struct BJJWeek: Equatable, Sendable {
    /// The start of the week in the calendar given.
    public let weekStartMs: Int64
    public let sessions: Int
    /// Class and sparring together.
    public let minutes: Int64
    public let sparringMinutes: Int64
    /// The sum over the sessions with an effort, by `SessionLoad.method`. Nil when none has one (J2).
    public let load: Int64?
    /// How many of `sessions` lack an effort, so a load can say what it covers.
    public let withoutEffort: Int

    /// BJJ per week, newest week first. A session belongs to the week it started in; a week without one
    /// is left out.
    public static func weeks(_ sessions: [BJJSession], calendar: Calendar) -> [BJJWeek] {
        var byWeek: [Int64: [BJJEntry]] = [:]
        for session in sessions {
            let started = Date(timeIntervalSince1970: Double(session.entry.startedAtMs) / 1000)
            guard let week = calendar.dateInterval(of: .weekOfYear, for: started) else { continue }
            byWeek[Int64((week.start.timeIntervalSince1970 * 1000).rounded()), default: []].append(session.entry)
        }
        return byWeek.keys.sorted(by: >).map { weekStartMs -> BJJWeek in
            let entries = byWeek[weekStartMs] ?? []
            let loads = entries.compactMap { entry -> Int64? in entry.load?.value }
            return BJJWeek(
                weekStartMs: weekStartMs, sessions: entries.count,
                minutes: entries.map { entry -> Int64 in entry.totalMinutes }.reduce(0, +),
                sparringMinutes: entries.map { entry -> Int64 in entry.sparringMinutes }.reduce(0, +),
                load: loads.isEmpty ? nil : loads.reduce(0, +),
                withoutEffort: entries.filter { entry -> Bool in entry.effort == nil }.count)
        }
    }
}
