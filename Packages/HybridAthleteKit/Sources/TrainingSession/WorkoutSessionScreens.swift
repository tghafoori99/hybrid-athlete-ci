import Foundation
import TrainingStore

// F3-07a: what the watch's screens show of the workout session and Health (screens v1: W1, W3,
// W4, W9 and W10), as values computed from `WorkoutSessionStatus`. The views draw these and
// decide nothing. A figure is shown only once it was read (S6); Diagnostics carry no heart-rate
// or energy value (S5).

/// W3's right column: the heart rate while a session runs, otherwise the rest note ("Buzz may be
/// late", or the rest-alert hint).
public enum RestCorner: Equatable, Sendable {
    case heartRate(String)
    case note(String)
}

/// A caution notice (W1, W3). Fix round 5 (5): a few words and an icon on screen; the sentence
/// that explains it is its VoiceOver label. F3-07c (R2): with `restartsHeartRate` it is a button.
public struct SessionNotice: Equatable, Sendable {
    public let text: String
    /// W1's Health notice offers "How to allow".
    public let showsHowToAllow: Bool
    /// An SF Symbol name.
    public let icon: String
    public let spoken: String
    /// A tap brings the heart rate back (`WorkoutSessionController.restartHeartRate`).
    public let restartsHeartRate: Bool

    public init(
        text: String, showsHowToAllow: Bool, icon: String = "exclamationmark.triangle.fill", spoken: String? = nil,
        restartsHeartRate: Bool = false
    ) {
        self.text = text
        self.showsHowToAllow = showsHowToAllow
        self.icon = icon
        self.spoken = spoken ?? text
        self.restartsHeartRate = restartsHeartRate
    }

    /// Fix round 5 (5): W3's rest note as the screen shows it. The note's own sentence is spoken.
    public static func rest(_ note: String) -> SessionNotice {
        if note == RestAlerts.deniedHint {
            // Fix round 6 (3): names the setting to change.
            return SessionNotice(text: "Notifications off", showsHowToAllow: false, icon: "bell.slash", spoken: note)
        }
        if note.hasPrefix("The end-of-rest buzz could not be scheduled") {
            return SessionNotice(text: "Buzz not set", showsHowToAllow: false, icon: "bell.slash", spoken: note)
        }
        if note == "Buzz may be late" {
            return SessionNotice(text: "May be late", showsHowToAllow: false, icon: "bell", spoken: note)
        }
        return SessionNotice(text: note, showsHowToAllow: false, icon: "bell", spoken: note)
    }
}

/// One figure of the summary's block (W9).
public struct SummaryMetric: Equatable, Sendable {
    public let value: String
    public let label: String
    public let accessibilityLabel: String
    /// Fix round 5 (5): drawn before the value (the heart, in the pulse colour).
    public let glyph: String?

    public init(value: String, label: String, accessibilityLabel: String, glyph: String? = nil) {
        self.value = value
        self.label = label
        self.accessibilityLabel = accessibilityLabel
        self.glyph = glyph
    }
}

/// The summary's Health line (W9): `In Health` with a tick; Caution `Not in Health` and `Try
/// again`; or `Saving…`. Fix round 5 (5): the reason (`detail`) is spoken, not shown. Fix round 6
/// (3): not saved because Health access is off, and still off: Caution `Health off` and `How to
/// allow`, since trying again cannot help.
public struct HealthLine: Equatable, Sendable {
    public let text: String
    public let detail: String?
    public let isSaved: Bool
    public let isCaution: Bool
    public let offersRetry: Bool
    public let showsHowToAllow: Bool

    public init(
        text: String, detail: String?, isSaved: Bool, isCaution: Bool, offersRetry: Bool, showsHowToAllow: Bool = false
    ) {
        self.text = text
        self.detail = detail
        self.isSaved = isSaved
        self.isCaution = isCaution
        self.offersRetry = offersRetry
        self.showsHowToAllow = showsHowToAllow
    }

    /// `accessOff`: Health access is off now.
    public init?(_ state: HealthLineState?, accessOff: Bool = false) {
        switch state {
        case nil:
            return nil
        case .saving?:
            self.init(text: "Saving…", detail: nil, isSaved: false, isCaution: false, offersRetry: false)
        case .saved?:
            self.init(text: "In Health", detail: nil, isSaved: true, isCaution: false, offersRetry: false)
        case .notSaved(let reason)? where accessOff && reason == SessionError.accessOff.message:
            self.init(
                text: WorkoutSessionStatus.healthOffNotice, detail: reason, isSaved: false, isCaution: true,
                offersRetry: false, showsHowToAllow: true)
        case .notSaved(let reason)?:
            self.init(
                text: "Not in Health", detail: reason.isEmpty ? nil : reason, isSaved: false, isCaution: true,
                offersRetry: true)
        }
    }

    /// VoiceOver: "Saved to Health", "Not saved to Health yet. Health access is off.".
    public var spoken: String {
        if isSaved { return "Saved to Health" }
        if showsHowToAllow { return "Not saved to Health. Health access is off." }
        if offersRetry { return "Not saved to Health yet." + (detail.map { " \($0)" } ?? "") }
        return "Saving to Health"
    }
}

extension WorkoutSessionStatus {
    /// W1's notice when Health access is off; fix round 5 (5): the sentence is spoken.
    public static let healthOffNotice = "Health off"
    public static let healthOffSpoken = "Health access is off. No heart rate, and the rest buzz can be late."

    /// "132", or "– –" before the first reading, without a session or without Health access.
    public var heartRateText: String {
        guard isRunning, let heartRate else { return DisplayText.dash }
        return Self.whole(heartRate)
    }

    /// Active kilocalories, "214", or "– –" in the same cases.
    public var energyText: String {
        guard isRunning, let activeKilocalories else { return DisplayText.dash }
        return Self.whole(activeKilocalories)
    }

    /// "Heart rate 132 beats per minute", "Heart rate, no reading".
    public var heartRateAccessibilityLabel: String {
        let text = heartRateText
        return text == DisplayText.dash ? "Heart rate, no reading" : "Heart rate \(text) beats per minute"
    }

    /// "214 active kilocalories", "Active kilocalories, no reading".
    public var energyAccessibilityLabel: String {
        let text = energyText
        return text == DisplayText.dash ? "Active kilocalories, no reading" : "\(text) active kilocalories"
    }

    /// W3: the heart rate replaces `Buzz may be late` only while a session runs.
    public func restCorner(restNote: String) -> RestCorner {
        isRunning ? .heartRate(heartRateText) : .note(restNote)
    }

    /// W1, with no workout running: the Health notice when access is off.
    public var todayNotice: SessionNotice? {
        access == .off
            ? SessionNotice(text: Self.healthOffNotice, showsHowToAllow: true, icon: "heart.slash", spoken: Self.healthOffSpoken)
            : nil
    }

    /// W3, during `workoutID`: the platform's reason when its session did not start or stopped,
    /// while no session runs. The workout goes on. F3-07c: none while the heart rate is being
    /// brought back (R1, R2); after another workout session it is the restart button (R2).
    public func workoutNotice(for workoutID: UUID?) -> SessionNotice? {
        guard let workoutID, !isRunning, !isRestarting, lastErrorWorkoutID == workoutID, let error = lastError else {
            return nil
        }
        let reason = error.message.isEmpty ? "\(error.domain) \(error.code)" : error.message
        // Fix round 5 (5): a few words on screen; the platform's reason is spoken.
        if error.isAnotherWorkout {
            return SessionNotice(
                text: "Restart heart rate", showsHowToAllow: false, icon: "arrow.clockwise",
                spoken: "Restart heart rate. Another workout session started, so this one stopped: \(reason) Logging goes on.",
                restartsHeartRate: true)
        }
        return SessionNotice(
            text: "No session", showsHowToAllow: false,
            spoken: "The workout session is not running: \(reason) Logging goes on.")
    }

    /// F3-07c (R2): the restart button is on offer for `workoutID`.
    public func offersRestart(for workoutID: UUID) -> Bool {
        workoutNotice(for: workoutID)?.restartsHeartRate ?? false
    }

    /// W10 Diagnostics: the session's state, its start or error, recovery and the Health save
    /// state. Operations, states, error domains, codes and times only: never a reading and never
    /// the platform's free text, which could carry one (S5; fix round 1, 12).
    public func diagnosticsLines(nowMs: Int64) -> [String] {
        var lines: [String] = []
        var session = "Session: \(phase.word)"
        if isRunning || phase.isEnding, let since = sessionSinceMs {
            session += " · since \(Self.ago(nowMs, since))"
        }
        session += " · recovered " + (recovered ? "yes" : "no")
        session += " · starts \(sessionStarts)"
        lines.append(session)
        lines.append("Recovery: " + Self.recoveryWord(recovery))
        if let error = lastError, let at = lastErrorAtMs {
            let another = error.isAnotherWorkout ? " · another workout" : ""
            lines.append("Session error: \(lastErrorOperation ?? "session") · \(error.codeText)\(another) · \(Self.ago(nowMs, at))")
        }
        if let operation = lastOperationFailure, let error = lastOperationError, let at = lastOperationAtMs {
            lines.append("Health step failed: \(operation) · \(error.codeText) · \(Self.ago(nowMs, at))")
        }
        if let event = lastSystemEvent, let at = lastSystemEventAtMs {
            lines.append("System: \(event) · \(Self.ago(nowMs, at))")
        }
        lines.append("Health access: " + Self.accessWord(access))
        switch lastSaveState {
        case nil: lines.append("Health save: none yet")
        case .pending?: lines.append("Health save: pending")
        case .saved?: lines.append("Health save: saved")
        case .notSaved?: lines.append("Health save: not saved" + (lastSaveError.map { " · \($0.codeText)" } ?? ""))
        }
        if recordProblem {
            lines.append("Health record: not written")
        }
        // Fix round 5 (2): the session log, oldest first.
        for entry in sessionLog {
            let number = entry.number == 0 ? "–" : "#\(entry.number)"
            lines.append("\(number) \(entry.event) · \(Self.ago(nowMs, entry.atMs))")
        }
        return lines
    }

    static func recoveryWord(_ recovery: RecoveryState) -> String {
        switch recovery {
        case .unknown: return "not asked"
        case .asking: return "asking"
        case .confirmedNone: return "none found"
        case .indeterminate(let error): return "unresolved · \(error.codeText)"
        case .recovered: return "recovered"
        }
    }

    static func accessWord(_ access: HealthAccess) -> String {
        switch access {
        case .notDetermined: return "not asked"
        case .allowed: return "allowed"
        case .off: return "off"
        }
    }

    static func ago(_ nowMs: Int64, _ atMs: Int64) -> String {
        "\(max(0, nowMs - atMs) / 1_000) s ago"
    }

    static func whole(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return DisplayText.dash }
        return "\(Int64(value.rounded()))"
    }

    /// W9's block: duration, average heart rate, active kilocalories and sets. Duration from the
    /// session's builder at its end, else from the stored start and finish; heart rate and energy
    /// only from the builder; `– –` where a value does not exist (S6).
    public static func summaryMetrics(
        _ metrics: HealthWorkoutMetrics?, storedDuration: String, sets: Int
    ) -> [SummaryMetric] {
        let duration = metrics?.durationSeconds.map(DisplayText.elapsed) ?? storedDuration
        let heart = metrics?.averageHeartRate.map(whole) ?? DisplayText.dash
        let energy = metrics?.activeKilocalories.map(whole) ?? DisplayText.dash
        return [
            SummaryMetric(
                value: duration, label: "Duration",
                accessibilityLabel: duration == DisplayText.dash ? "Duration, none" : "Duration \(duration)"),
            SummaryMetric(
                value: heart, label: "Avg",
                accessibilityLabel: heart == DisplayText.dash
                    ? "Average heart rate, none" : "Average heart rate \(heart) beats per minute",
                glyph: "heart.fill"),
            SummaryMetric(
                value: energy, label: "Active kcal",
                accessibilityLabel: energy == DisplayText.dash ? "Active kilocalories, none" : "\(energy) active kilocalories"),
            SummaryMetric(value: "\(sets)", label: "Sets", accessibilityLabel: "\(sets) sets"),
        ]
    }
}

extension SessionPhase {
    var isEnding: Bool {
        if case .ending = self { return true }
        return false
    }
}
