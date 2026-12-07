import Foundation
import TrainingStore

// F3-07b, the phone: "Start on watch" on Today (P1), and the figures and Health access the watch
// sent. Plain values; the app passes taps, the clocks and the store, and draws the result.

/// One wish to start a workout on the watch: ready, asking, no answer, started. It says started
/// only once the watch's own start record is committed in this phone's store (B1); nothing the
/// system or the link reports moves it there.
///
/// The wish itself is in the phone's store (`makeStartRequest`), so it outlives this value, the
/// timeout and the app: a later tap for the same workout continues it until its start arrives.
public struct PhoneStartAsk: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case ready
        /// "Starting on watch…".
        case asking
        /// No start record after `answerMs`. One that arrives later still counts.
        case noAnswer
        /// The workout is in the phone's store and open: Today shows it.
        case started
    }

    /// How long the phone waits before it says there is no answer.
    public static let answerMs: Int64 = 10_000

    public private(set) var phase = Phase.ready
    /// The wish being asked: a start for any of its requests counts, also one made before a
    /// relaunch.
    private var askID: UUID?
    /// When the last request was made, on the monotonic clock.
    private var askedAtMs: Int64 = 0
    /// F5-01: the workout that was asked for.
    private var workoutID: UUID?

    public init() {}

    /// A request was made and its start has not been seen.
    public var isWaiting: Bool { phase == .asking || phase == .noAnswer }

    /// F5-01: the workout this start is for, also after an edit of it: `Try again` is for no other one.
    public var openWorkoutID: UUID? { phase == .ready ? nil : workoutID }

    /// `Start on watch` or `Try again`: the request to send, already in `store`. Nil while one is
    /// being asked or the workout runs, so a second tap makes none (B2). If it cannot be stored it
    /// throws, and there is nothing to send.
    public mutating func begin(
        plannedSessionID: UUID, store: AppDatabase, wallMs: Int64, monotonicMs: Int64
    ) throws -> StartRequest? {
        switch phase {
        case .asking, .started: return nil
        case .ready, .noAnswer: break
        }
        let workout = try store.workoutToStart(plannedSessionID)
        let request = try store.makeStartRequest(plannedSessionID: plannedSessionID, nowMs: wallMs)
        workoutID = workout
        askID = request.askID
        askedAtMs = monotonicMs
        phase = .asking
        return request
    }

    /// True when "No answer" appears now: 10 s after the request, with no start record.
    public mutating func checkAnswer(monotonicMs: Int64) -> Bool {
        guard phase == .asking, monotonicMs - askedAtMs >= Self.answerMs else { return false }
        phase = .noAnswer
        return true
    }

    /// The phone's store may have changed. True when the start has been seen now: the record of
    /// one of these requests is committed, or a workout started on the watch itself is open. If the
    /// workout was archived instead, there is nothing to try again and the phone is ready (F5-01).
    public mutating func settle(with store: AppDatabase) throws -> Bool {
        let isOpen = try store.activeWorkoutID() != nil
        if phase == .started, !isOpen { phase = .ready }
        guard isWaiting else { return false }
        var seen = isOpen
        if !seen, let askID { seen = try store.hasCommittedStart(askID: askID) }
        guard seen else {
            if let workoutID, try !store.canStillStart(workoutID) { phase = .ready }
            return false
        }
        // Started and finished before the phone heard of either: Today shows the finished workout.
        phase = isOpen ? .started : .ready
        return true
    }

    /// The app came to the front: a "No answer" from a request that is no longer fresh is old news.
    /// Only the banner goes; the wish stays in the store.
    public mutating func cameToFront(monotonicMs: Int64) {
        if phase == .noAnswer, monotonicMs - askedAtMs > StartRequest.freshMs { phase = .ready }
    }
}

/// The start button of the next-up card, and the banner above it.
public struct PhoneStartButton: Equatable, Sendable {
    public let title: String
    /// A spinner instead of the watch glyph.
    public let isAsking: Bool
    public let isEnabled: Bool
    /// `Try again` is grey: the banner says what else to do.
    public let isProminent: Bool
    public let banner: PhoneBanner?

    /// `planWaiting`: the watch has not said that it holds the plan as it is now (F3-02). It starts
    /// no older version, so that is then what to say. `workoutName`: the workout on the card. The
    /// watch may have another one ready, so `Start` there is no advice without it.
    public static func make(
        _ ask: PhoneStartAsk, link: PhoneLinkState, planWaiting: Bool = false, workoutName: String
    ) -> PhoneStartButton {
        switch ask.phase {
        case .ready:
            let hasWatch = link != .noWatchApp
            return PhoneStartButton(
                title: PhoneNextUpCard.startTitle, isAsking: false, isEnabled: hasWatch, isProminent: hasWatch, banner: nil)
        case .asking, .started:
            return PhoneStartButton(
                title: "Starting on watch…", isAsking: true, isEnabled: false, isProminent: false, banner: nil)
        case .noAnswer:
            let banner = planWaiting
                ? PhoneBanner(
                    tone: .caution, title: "Plan not on the watch yet", detail: "Open the watch app, then try again.")
                : PhoneBanner(
                    tone: .caution, title: "No answer from the watch",
                    detail: "Choose \(workoutName) on the watch, or try again.")
            return PhoneStartButton(
                title: "Try again", isAsking: false, isEnabled: true, isProminent: false, banner: banner)
        }
    }
}

extension Array where Element == PhoneMetric {
    /// Duration, heart rate and energy of a finished workout as the watch sent them; each stays a
    /// dash until it is here, and for good if the watch had none (B4).
    func received(_ workout: PhoneWorkoutRead) -> [PhoneMetric] {
        guard workout.finishedAtMs != nil, let figures = workout.figures else { return self }
        let values: [String?] = [
            figures.durationSeconds.map { seconds -> String in DisplayText.elapsed(seconds) },
            figures.averageHeartRate.map { rate -> String in WorkoutSessionStatus.whole(rate) + " bpm" },
            figures.activeKilocalories.map { energy -> String in WorkoutSessionStatus.whole(energy) + " kcal" },
        ]
        return zip(self, values).map { metric, value -> PhoneMetric in
            guard let value else { return metric }
            return PhoneMetric(label: metric.label, value: value)
        }
    }
}

extension ReportedHealthAccess {
    /// P6: "Allowed", "Off"; "Not known" before any report.
    public static func text(_ access: ReportedHealthAccess?) -> String {
        switch access {
        case .allowed?: return "Allowed"
        case .off?: return "Off"
        case nil: return "Not known"
        }
    }
}
