import Foundation
import TrainingStore

// UI2-1: the week ring and its legend (`docs/design/screens-v2.md` section 4), as values. Done load is Progress's
// (`load.session_rpe.v1`, the same `TrainingWeek` sums), so the ring and Progress never disagree; planned load is
// `load.planned.v1`. Every figure is a sum the owner can check (V1); without a block nothing says "planned".

public enum RingText {
    public static let planByToday = "Plan by today"
    public static let onPlan = "On plan"
    /// The ring's footer when it has a plan (D-V2-01).
    public static let typicalEfforts = "Plan uses typical efforts"
    public static let couldNotRead = "Could not read this week's load"
    /// The block was read and the plan's workouts were not: no planned load, rather than one without the gym.
    public static let planNotRead = "Could not read the plan"
    public static let free = "Free"

    /// "1,600".
    public static func number(_ value: Int64) -> String { DisplayText.decimal(value, scale: 1) }

    /// "about +315": what a session of the plan adds.
    public static func about(_ load: Int64) -> String { "about +\(number(load))" }

    /// "gym", "running", "BJJ": inside a sentence.
    static func spokenName(_ sport: Sport) -> String {
        sport == .bjj ? ProgressText.sport(sport) : ProgressText.sport(sport).lowercased()
    }
}

/// One sport's arc, in fractions of the circle from 12 o'clock, clockwise.
public struct PhoneRingArc: Equatable, Sendable {
    public let sport: Sport
    public let start: Double
    public let length: Double
}

/// Where the ring's arcs and tick go.
public struct PhoneRingGeometry: Equatable, Sendable {
    /// Gym, then running, then BJJ; none for a sport without load. Each is its load ÷ the planned load, and together
    /// they stop at the full circle.
    public let arcs: [PhoneRingArc]
    /// Plan by today ÷ planned load. Nil without a plan.
    public let tick: Double?

    /// Without a planned load there is nothing to measure against: no arc and no tick, a full grey track.
    public static func make(done: SportLoads, planned: Int64?, byToday: Int64?) -> PhoneRingGeometry {
        guard let planned, planned > 0 else { return PhoneRingGeometry(arcs: [], tick: nil) }
        var arcs: [PhoneRingArc] = []
        var used: Int64 = 0
        for sport in Sport.allCases where done[sport] > 0 && used < planned {
            let load = min(done[sport], planned - used)
            arcs.append(PhoneRingArc(
                sport: sport, start: Double(used) / Double(planned), length: Double(load) / Double(planned)))
            used += load
        }
        let tick = byToday.map { value -> Double in min(max(Double(value) / Double(planned), 0), 1) }
        return PhoneRingGeometry(arcs: arcs, tick: tick)
    }
}

/// Done load against plan by today: Caution when behind by more than a tenth of the planned load.
public enum PhoneRingPace: Equatable, Sendable {
    case onPlan
    case behind(Int64)
    case ahead(Int64)

    public var text: String {
        switch self {
        case .onPlan: return RingText.onPlan
        case .behind(let load): return "Behind by \(RingText.number(load))"
        case .ahead(let load): return "Ahead by \(RingText.number(load))"
        }
    }

    public var isCaution: Bool {
        if case .behind = self { return true }
        return false
    }

    static func make(done: Int64, byToday: Int64, planned: Int64) -> PhoneRingPace {
        let ahead = done - byToday
        if -ahead * 10 > planned { return .behind(-ahead) }
        if ahead * 10 > planned { return .ahead(ahead) }
        return .onPlan
    }
}

/// A row of the legend: dot, name and load.
public struct PhoneRingSport: Equatable, Sendable {
    public let sport: Sport
    /// "Gym".
    public let name: String
    /// "260", or a dash when no session of the sport is rated (P2).
    public let load: String
}

/// The week ring and its legend for the week that holds today.
public struct PhoneWeekRing: Equatable, Sendable {
    /// The centre: the done load, "640", also over 100 %. A dash when no session is rated (P2), as on Progress.
    public let done: String
    /// "of 1,600". Nil without a plan.
    public let planned: String?
    public let geometry: PhoneRingGeometry
    /// Nil without a plan.
    public let pace: PhoneRingPace?
    /// Gym, running, BJJ.
    public let sports: [PhoneRingSport]
    /// "1,000". Nil without a plan.
    public let planByToday: String?
    /// "3 of 4 rated", from the same counts as Progress. Nil when every session is rated, or there is none.
    public let rated: String?
    /// Nil without a plan.
    public let footer: String?
    /// "Week load 640 of 1,600 planned: gym 260, running 200, BJJ 180. Plan by today 1,000."
    public let accessibilityLabel: String
    /// Progress's sums: the week's load and each sport's, gym, running, BJJ. Nil when none is rated.
    public let doneLoad: Int64?
    public let sportLoads: [Int64?]

    public static func make(_ week: TrainingWeek, plan: PlannedWeek?) -> PhoneWeekRing {
        let loads = Sport.allCases.map { sport -> Int64? in week.totals(sport).load }
        var done = SportLoads()
        for (sport, load) in zip(Sport.allCases, loads) { done[sport] = load ?? 0 }
        let total = week.total.load
        let sessions = week.total.sessions
        let rated = sessions > week.total.rated ? "\(week.total.rated) of \(sessions) rated" : nil
        let sports = zip(Sport.allCases, loads).map { sport, load -> PhoneRingSport in
            PhoneRingSport(
                sport: sport, name: ProgressText.sport(sport),
                load: load.map { value -> String in RingText.number(value) } ?? PhoneText.dash)
        }
        let spokenSports = zip(Sport.allCases, loads).map { sport, load -> String in
            "\(RingText.spokenName(sport)) \(load.map { value -> String in RingText.number(value) } ?? "none")"
        }.joined(separator: ", ")
        let doneText = total.map { value -> String in RingText.number(value) } ?? PhoneText.dash
        let spokenDone = total.map { value -> String in RingText.number(value) } ?? "none"
        guard let plan else {
            return PhoneWeekRing(
                done: doneText, planned: nil, geometry: PhoneRingGeometry.make(done: done, planned: nil, byToday: nil),
                pace: nil, sports: sports, planByToday: nil, rated: rated, footer: nil,
                accessibilityLabel: "Week load \(spokenDone): \(spokenSports).", doneLoad: total, sportLoads: loads)
        }
        let planned = plan.planned.total
        let byToday = plan.byToday.total
        return PhoneWeekRing(
            done: doneText, planned: "of \(RingText.number(planned))",
            geometry: PhoneRingGeometry.make(done: done, planned: planned, byToday: byToday),
            pace: PhoneRingPace.make(done: total ?? 0, byToday: byToday, planned: planned), sports: sports,
            planByToday: RingText.number(byToday), rated: rated, footer: RingText.typicalEfforts,
            accessibilityLabel: "Week load \(spokenDone) of \(RingText.number(planned)) planned: \(spokenSports). "
                + "\(RingText.planByToday) \(RingText.number(byToday)).",
            doneLoad: total, sportLoads: loads)
    }
}
