import Foundation

// F2 brief A, watch item 4 as amended on 2 December: the rest countdown and the end-of-rest buzz.
// Everything is computed from the stored rest deadline and a clock reading passed in, so it is
// right after the app is closed, killed or relaunched. The app only renders and plays.

public enum RestClock {
    /// Whole seconds left, rounded up, never negative: zero exactly from the deadline on.
    public static func remainingSeconds(deadlineMs: Int64, nowMs: Int64) -> Int64 {
        let left = deadlineMs - nowMs
        guard left > 0 else { return 0 }
        return (left + 999) / 1000
    }

    /// The share of the rest still to run, for the ring: 1 at the start, 0 at the deadline.
    public static func remainingFraction(deadlineMs: Int64, nowMs: Int64, restSeconds: Int64) -> Double {
        guard restSeconds > 0 else { return 0 }
        let total = restSeconds * 1000
        let left = min(max(deadlineMs - nowMs, 0), total)
        return Double(left) / Double(total)
    }

    /// "1:30", or "Rest over" from the deadline on.
    public static func label(deadlineMs: Int64, nowMs: Int64) -> String {
        let seconds = remainingSeconds(deadlineMs: deadlineMs, nowMs: nowMs)
        return seconds == 0 ? "Rest over" : DisplayText.clock(seconds)
    }
}


public enum NotificationPermission: String, Sendable, CaseIterable {
    case notDetermined, granted, denied
}

/// One rest as the store holds it: the logged set it follows (its live attempt) and when it ends.
/// A new set, a re-log after a void, or a finish gives another rest or none, so a key names exactly
/// one rest and a new rest never inherits an earlier one's skip.
public struct RestKey: Codable, Hashable, Sendable {
    public let attemptID: UUID
    public let deadlineMs: Int64

    public init(attemptID: UUID, deadlineMs: Int64) {
        self.attemptID = attemptID
        self.deadlineMs = deadlineMs
    }
}

/// Durable memory of the last rest the person skipped, so a relaunch neither buzzes it nor brings
/// it back to the front. One record is enough: a later rest has another key. The watch app keeps
/// it in `UserDefaults`; host tests use `MemorySkippedRestStore`.
public protocol SkippedRestStore: AnyObject {
    func load() -> RestKey?
    func save(_ rest: RestKey)
}

/// Fix round 4 (a), round 5 (c): durable memory of the rests something buzzed for (the app or
/// the system), the last `RestAlerts.claimLimit` of them, so one rest is announced once, also
/// across a relaunch, and a stale callback can never push out a newer claim and make an
/// announced rest eligible again. The watch app keeps them in `UserDefaults`; host tests use
/// `MemoryBuzzedRestStore`.
public protocol BuzzedRestStore: AnyObject {
    func load() -> [RestKey]
    func save(_ rests: [RestKey])
}

public final class MemoryBuzzedRestStore: BuzzedRestStore {
    private var value: [RestKey]

    public init(_ value: [RestKey] = []) {
        self.value = value
    }

    public func load() -> [RestKey] { value }
    public func save(_ rests: [RestKey]) { value = rests }
}

/// F3-07a fix round 4 (1): durable record of when a workout session took the rest buzz, nil
/// while the notification has it. A rest that came due after it, unclaimed, when a process
/// starts came due while no process owned it. Fix round 5 (3): also the rest waiting for the
/// first moment something can announce it (`unowned`). The watch app keeps both in
/// `UserDefaults`; host tests use `MemorySessionOwnership`.
public protocol SessionOwnershipStore: AnyObject {
    func load() -> Int64?
    func save(_ sinceMs: Int64?)
    func loadUnowned() -> RestKey?
    func saveUnowned(_ rest: RestKey?)
}

public final class MemorySessionOwnership: SessionOwnershipStore {
    private var value: Int64?
    private var unowned: RestKey?

    public init(_ value: Int64? = nil) {
        self.value = value
    }

    public func load() -> Int64? { value }
    public func save(_ sinceMs: Int64?) { value = sinceMs }
    public func loadUnowned() -> RestKey? { unowned }
    public func saveUnowned(_ rest: RestKey?) { unowned = rest }
}

public final class MemorySkippedRestStore: SkippedRestStore {
    private var value: RestKey?

    public init(_ value: RestKey? = nil) {
        self.value = value
    }

    public func load() -> RestKey? { value }
    public func save(_ rest: RestKey) { value = rest }
}

/// A local notification for the end of a rest, as the scheduler holds it.
public struct ScheduledRestAlert: Equatable, Sendable {
    public let identifier: String
    /// The absolute time it fires: the stored deadline.
    public let fireAtMs: Int64
    /// The set the rest follows. Nil for a request this version did not write.
    public let attemptID: UUID?
    /// F3-07a fix round 2 (N1): delivered at once, not at `fireAtMs` (the rest's end has passed).
    public let immediate: Bool

    public init(identifier: String, fireAtMs: Int64, attemptID: UUID? = nil, immediate: Bool = false) {
        self.identifier = identifier
        self.fireAtMs = fireAtMs
        self.attemptID = attemptID
        self.immediate = immediate
    }

    /// The one alert for this rest, under the fixed identifier.
    public init(rest: RestKey) {
        self.init(identifier: RestAlerts.identifier, fireAtMs: rest.deadlineMs, attemptID: rest.attemptID)
    }

    /// The rest this alert announces, if it carries one.
    public var rest: RestKey? {
        attemptID.map { RestKey(attemptID: $0, deadlineMs: fireAtMs) }
    }
}

/// One hand-over of an alert to the system. The adapter reports its outcome with the same value,
/// so a late result for an earlier hand-over is recognised and ignored.
public struct RestAlertRequest: Equatable, Sendable {
    public let alert: ScheduledRestAlert
    public let generation: Int
}

/// What the app's notification adapter does. A fake stands in for it in host tests. The adapter
/// reports the outcome of each `schedule` through `WatchSession.restAlertScheduleResult`.
public protocol RestAlertScheduler: AnyObject {
    /// Adds the alert with an absolute-date trigger at `fireAtMs`, replacing any pending alert
    /// with the same identifier.
    func schedule(_ request: RestAlertRequest)
    /// Removes pending and delivered alerts with these identifiers.
    func cancel(identifiers: [String])
}

/// A scheduler that does nothing, for a session without notifications.
final class NoRestAlertScheduler: RestAlertScheduler {
    func schedule(_ request: RestAlertRequest) {}
    func cancel(identifiers: [String]) {}
}

/// Whether a notification is scheduled for the end of a rest, chosen by the notification
/// setting. Fix round 4 (a): one buzz per rest in both modes, by the app (in front since before
/// the deadline) or by the system's notification, whichever decides first (`claimBuzz`).
public enum RestBuzz: Equatable, Sendable {
    /// Notifications are allowed: the scheduled notification is the buzz when the app is not in
    /// front.
    case notification
    /// Notifications are not allowed: no notification is scheduled; the in-app haptic at zero,
    /// while the app is active, is the only buzz.
    case inApp
}

/// Keeps the end-of-rest buzz in step with the store, as decided by the coordinator on 2 December
/// (fix round 2): one mechanism, chosen by the notification setting (`RestBuzz`); at most one
/// notification pending, under one fixed identifier, for the stored rest; withdrawn before a
/// command that may replace or clear the rest and put back from the store when it completes; a
/// skipped rest is never announced. The setting is re-read on launch and every return, and a read
/// or a hand-over that has been overtaken by a newer one is ignored.
public final class RestAlerts {
    public static let identifier = "hybrid.rest-over"
    /// F3-07a fix round 2 (N1): the identifier of an announcement delivered at once when a
    /// workout session stopped after the rest's end. Following the stored rest never removes it.
    public static let nowIdentifier = "hybrid.rest-over.now"
    /// The keys under which the notification carries the rest it was scheduled for.
    public static let deadlineKey = "restDeadlineMs"
    public static let attemptKey = "restAttemptID"
    public static let deniedHint = "Turn on notifications to be buzzed when rest ends"

    private let scheduler: any RestAlertScheduler
    private let skippedStore: any SkippedRestStore
    private let buzzedStore: any BuzzedRestStore
    /// F3-07a fix round 4 (1): when a workout session took the buzz, durably.
    private let ownershipStore: any SessionOwnershipStore
    private let asksForPermission: Bool
    public private(set) var permission: NotificationPermission
    private var askedForPermission = false
    /// Reads of the setting started, and the newest one applied.
    private var readsStarted = 0
    private var readApplied = 0
    /// F3-08: the rest that the notification was last matched to, also when that meant none was needed.
    public private(set) var followed: RestKey?
    /// Hand-overs to the scheduler, and the latest one, whose outcome is awaited or known.
    private var handOvers = 0
    private var lastHanded: RestAlertRequest?
    /// The system refused the alert that should be pending. Cleared when one is accepted.
    public private(set) var schedulingProblem: String?
    /// F3-07a fix round 1 (4): a workout session runs. The app is then the only buzz, in every
    /// scene, so no rest notification is scheduled; when the session stops, the stored rest's
    /// notification is scheduled again at once, as in build 8.
    public private(set) var sessionRunning = false
    /// F3-07a fix rounds 2 and 3 (N1): an announcement made at once. `announcement` is the
    /// hand-over awaiting the system's answer: the rest is not announced yet. Once the system
    /// accepts it, or it is handed to the app, the rest is announced (claimed); `announcedNow`
    /// then presents once when it is handed to the app.
    private var announcement: RestAlertRequest?
    private var announcedNow: RestKey?

    public init(
        scheduler: any RestAlertScheduler, permission: NotificationPermission = .notDetermined,
        skipped: any SkippedRestStore = MemorySkippedRestStore(),
        buzzed: any BuzzedRestStore = MemoryBuzzedRestStore(),
        ownership: any SessionOwnershipStore = MemorySessionOwnership()
    ) {
        self.scheduler = scheduler
        self.permission = permission
        skippedStore = skipped
        buzzedStore = buzzed
        ownershipStore = ownership
        asksForPermission = true
    }

    private init(inertWith scheduler: any RestAlertScheduler) {
        self.scheduler = scheduler
        permission = .notDetermined
        skippedStore = MemorySkippedRestStore()
        buzzedStore = MemoryBuzzedRestStore()
        ownershipStore = MemorySessionOwnership()
        asksForPermission = false
    }

    /// For a session without notifications: nothing is scheduled and nothing is asked; the
    /// in-app haptic is the buzz.
    static func inert() -> RestAlerts {
        RestAlerts(inertWith: NoRestAlertScheduler())
    }

    /// The alert that should be pending: one at the stored rest's end if notifications are
    /// allowed, the rest is still ahead, was not skipped and has not buzzed (fix round 5, d);
    /// otherwise none.
    public static func desired(
        rest: RestKey?, nowMs: Int64, permission: NotificationPermission, skipped: RestKey?,
        claimed: [RestKey] = [], sessionRunning: Bool = false
    ) -> ScheduledRestAlert? {
        guard !sessionRunning else { return nil }
        guard permission == .granted, let rest, rest.deadlineMs > nowMs else { return nil }
        guard skipped != rest else { return nil }
        guard !claimed.contains(rest) else { return nil }
        return ScheduledRestAlert(rest: rest)
    }

    /// F3-07a fix round 1 (4): the session started or stopped running. The caller then follows
    /// the stored rest, which withdraws or schedules its notification.
    public func setSessionRunning(_ running: Bool) {
        sessionRunning = running
    }

    /// F3-07a fix round 4 (1): when a workout session took the buzz, as kept across processes;
    /// nil while the notification has it.
    public var sessionOwnedSinceMs: Int64? {
        get { ownershipStore.load() }
        set { ownershipStore.save(newValue) }
    }

    /// F3-07a fix round 5 (3): the rest waiting to be announced, as kept across processes.
    public var unownedRest: RestKey? {
        get { ownershipStore.loadUnowned() }
        set { ownershipStore.saveUnowned(newValue) }
    }

    /// The one mechanism that announces the end of a rest now.
    public var buzz: RestBuzz {
        if sessionRunning { return .inApp }
        return permission == .granted ? .notification : .inApp
    }

    public func isSkipped(_ rest: RestKey) -> Bool {
        skippedStore.load() == rest
    }

    /// What the rest screen says about the buzz: a scheduling failure first, then that
    /// notifications are off.
    public var hint: String? {
        if let schedulingProblem { return schedulingProblem }
        return permission == .denied ? Self.deniedHint : nil
    }

    /// Called when a workout start commits. True once, and only while the person has not
    /// answered: the app asks then, never at launch.
    public func shouldAskForPermission() -> Bool {
        guard asksForPermission, permission == .notDetermined, !askedForPermission else { return false }
        askedForPermission = true
        return true
    }

    /// Starts a read of the notification setting. The number goes back with its result.
    public func beginRead() -> Int {
        readsStarted += 1
        return readsStarted
    }

    /// The result of read `read`. False, and nothing changes, when a read started later has
    /// already been applied: an older answer never overwrites a newer one.
    public func applyRead(_ read: Int, permission: NotificationPermission) -> Bool {
        guard read > readApplied else { return false }
        readApplied = read
        self.permission = permission
        return true
    }

    /// After every completed command: one alert for the stored rest, or none.
    public func follow(rest: RestKey?, nowMs: Int64) {
        followed = rest
        if let alert = Self.desired(
            rest: rest, nowMs: nowMs, permission: permission, skipped: skippedStore.load(), claimed: buzzedStore.load(),
            sessionRunning: sessionRunning)
        {
            hand(alert)
        } else {
            withdraw()
        }
    }

    /// Before a log, a void or a finish starts: the current rest's notification is removed at
    /// once, so it cannot fire for a rest the command replaces or clears. `follow` puts back what
    /// the store holds when the command completes.
    public func withdraw() {
        scheduler.cancel(identifiers: [Self.identifier])
        lastHanded = nil
        schedulingProblem = nil
    }

    /// F3-07a fix round 2 (N2), round 3 (N1): a workout session takes the buzz. The rest's
    /// notification is removed, pending and delivered. An announcement the system has not
    /// accepted yet is taken back, and its rest is returned for the app to buzz now.
    public func takeOwnership() -> RestKey? {
        withdraw()
        guard let rest = announcement?.alert.rest else { return nil }
        announcement = nil
        scheduler.cancel(identifiers: [Self.nowIdentifier])
        return rest
    }

    /// F3-07a fix round 2 (N1): `rest`, whose end has passed, is announced by the system at once,
    /// under its own identifier. It is not announced until the system accepts it.
    public func announceNow(_ rest: RestKey) {
        handOvers += 1
        let request = RestAlertRequest(
            alert: ScheduledRestAlert(
                identifier: Self.nowIdentifier, fireAtMs: rest.deadlineMs, attemptID: rest.attemptID, immediate: true),
            generation: handOvers)
        announcement = request
        scheduler.schedule(request)
    }

    /// F3-07a fix round 3 (N1): the system's answer to an announcement. Accepted, its rest is
    /// announced (claimed) and presents once when handed to the app. Refused, its rest is
    /// returned for the app to buzz now. Nil for any other hand-over.
    public func announcementResult(_ request: RestAlertRequest, failure: String?) -> RestKey? {
        guard request == announcement, let rest = request.alert.rest else { return nil }
        announcement = nil
        guard failure == nil else { return rest }
        _ = claimBuzz(rest)
        announcedNow = rest
        return nil
    }

    /// True once for the rest announced at once, when its notification is handed to the app:
    /// accepted before, or handed over before the system's answer arrived (then claimed now).
    public func takeAnnouncedNow(_ rest: RestKey) -> Bool {
        if announcedNow == rest {
            announcedNow = nil
            return true
        }
        guard announcement?.alert.rest == rest else { return false }
        announcement = nil
        _ = claimBuzz(rest)
        return true
    }

    /// On launch and on every return to the foreground, given what the system holds: afterwards
    /// exactly the desired alert is pending, or none. An alert the system refused earlier is
    /// handed over again here.
    public func reconcile(rest: RestKey?, nowMs: Int64, pending: [ScheduledRestAlert]) {
        followed = rest
        let wanted = Self.desired(
            rest: rest, nowMs: nowMs, permission: permission, skipped: skippedStore.load(), claimed: buzzedStore.load(),
            sessionRunning: sessionRunning)
        var keep = false
        if let wanted {
            keep = pending.filter { alert -> Bool in alert.identifier == wanted.identifier } == [wanted]
        }
        var stale: [String] = []
        // An announcement delivered at once (fix round 2, N1) is never stale: it is for a claimed rest.
        for alert in pending where alert.identifier != Self.nowIdentifier && !(keep && alert.identifier == wanted?.identifier) {
            if !stale.contains(alert.identifier) { stale.append(alert.identifier) }
        }
        if !stale.isEmpty {
            scheduler.cancel(identifiers: stale)
        }
        if let wanted {
            if !keep { hand(wanted) }
        } else {
            lastHanded = nil
            schedulingProblem = nil
        }
    }

    /// The adapter's report on a hand-over: nil when the system accepted it. Only the latest
    /// hand-over counts; a late report for an earlier one is ignored.
    public func scheduleResult(_ request: RestAlertRequest, failure: String?) {
        guard request == lastHanded else { return }
        if let failure {
            schedulingProblem = "The end-of-rest buzz could not be scheduled: \(failure)"
        } else {
            schedulingProblem = nil
        }
    }

    /// Fix round 4 (a): one buzz per rest. The first to decide (the app at zero, or the system's
    /// notification handed to the app) takes it, whatever the notification permission; the record
    /// is durable, so a relaunch never buzzes the same rest again. Never for a skipped rest.
    public func claimBuzz(_ rest: RestKey) -> Bool {
        guard !isSkipped(rest) else { return false }
        return Self.claim(rest, in: buzzedStore)
    }

    /// Something has already buzzed for `rest`.
    public func hasBuzzed(_ rest: RestKey) -> Bool {
        buzzedStore.load().contains(rest)
    }

    /// Fix round 5 (c): how many claimed rests are kept.
    public static let claimLimit = 32

    /// Adds `rest` to the claimed rests, keeping the newest `claimLimit`; false when it is there.
    static func claim(_ rest: RestKey, in store: any BuzzedRestStore) -> Bool {
        var claims = store.load()
        guard !claims.contains(rest) else { return false }
        claims.append(rest)
        store.save(Array(claims.suffix(claimLimit)))
        return true
    }

    /// Fix round 5 (b): a rest notification handed to the app when there is no session (the
    /// store did not open). Presented, and claimed, when the notification carries a rest that was
    /// neither skipped nor claimed; otherwise presented with nothing.
    public static func presentationWithoutSession(
        _ rest: RestKey?, skipped: any SkippedRestStore, buzzed: any BuzzedRestStore
    ) -> Set<ForegroundPresentation> {
        guard let rest, skipped.load() != rest, claim(rest, in: buzzed) else { return [] }
        return systemPresentation
    }

    /// "Skip rest": this rest is not announced, now or after a relaunch.
    public func skip(_ rest: RestKey) {
        skippedStore.save(rest)
        withdraw()
    }

    private func hand(_ alert: ScheduledRestAlert) {
        handOvers += 1
        let request = RestAlertRequest(alert: alert, generation: handOvers)
        lastHanded = request
        scheduler.schedule(request)
    }
}

/// F3-01b (W3, until F3-07): how a rest notification is presented while the app is in front.
public enum ForegroundPresentation: String, Sendable, CaseIterable {
    case sound, banner, list
}

extension RestAlerts {
    /// Fix round 4 (a): how a rest notification handed to the app while it is frontmost (wrist up,
    /// or wrist down and inactive) is presented when nothing has buzzed for that rest yet: as build
    /// 5 did, which buzzed on the owner's watch. A banner when the rest is over is accepted. When
    /// the app has already buzzed for it, it is presented with nothing.
    public static let systemPresentation: Set<ForegroundPresentation> = [.banner, .list, .sound]
}

/// Fix round 4 (c): the model's tick loop and scene phase, as last reported to the session, kept
/// with each switch and buzz decision for Diagnostics.
public struct RestTickState: Equatable, Sendable {
    public var scenePhase: String
    public var tickRunning: Bool
    public var lastTickMs: Int64?

    public init(scenePhase: String, tickRunning: Bool, lastTickMs: Int64?) {
        self.scenePhase = scenePhase
        self.tickRunning = tickRunning
        self.lastTickMs = lastTickMs
    }

    /// "scene active · tick running · last tick 1 s before".
    public func describe(atMs: Int64, word: String) -> String {
        let tick = lastTickMs.map { "last tick \(RestTickReport.seconds(atMs - $0)) \(word)" } ?? "no tick yet"
        return "scene \(scenePhase) · " + (tickRunning ? "tick running" : "tick stopped") + " · " + tick
    }
}

/// Fix round 4 (a, c): who decided the buzz for a rest, when, and the tick state at that moment.
public struct RestBuzzDecision: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        /// The app played `.notification` at its switch and removed the system's request.
        case app
        /// The system's notification was handed to the app and presented with sound.
        case system
        /// The rest ended while the app was not in front: the notification was the buzz.
        case notInFront = "not in front"
        /// F3-07a fix round 4 (2): the system refused the announcement made at once, with no
        /// session and the app not active. Not announced yet: it waits for the next moment
        /// something can announce it.
        case refused = "refused, waiting"
        /// Fix round 5 (3): the session stopped after the rest's end with the app away and
        /// notifications off. Not announced yet: it waits likewise.
        case waiting = "waiting"
    }

    public let rest: RestKey
    public let source: Source
    public let atMs: Int64
    public let state: RestTickState

    public init(rest: RestKey, source: Source, atMs: Int64, state: RestTickState) {
        self.rest = rest
        self.source = source
        self.atMs = atMs
        self.state = state
    }
}

/// Fix round 3 (b): what brought the entry to the front at the end of a rest, and when; fix
/// round 4 (c): with the tick state at that moment.
public struct RestSwitch: Equatable, Sendable {
    public enum Route: String, Equatable, Sendable {
        /// The model's one-second tick.
        case tick
        /// The rest view's own countdown reached 0.
        case zero
        /// A read of the store after the deadline.
        case read
    }

    public let route: Route
    public let atMs: Int64
    public let state: RestTickState

    public init(route: Route, atMs: Int64, state: RestTickState) {
        self.route = route
        self.atMs = atMs
        self.state = state
    }
}

/// Fix round 3 (b), round 4 (c): the watch's Diagnostics lines for the end of a rest. The tick
/// state now, then the last switch and the last buzz decision, each with the tick state at that
/// moment; on the device this tells which route failed and why.
public struct RestTickReport: Equatable, Sendable {
    public let now: RestTickState
    public let lastSwitch: RestSwitch?
    public let lastBuzz: RestBuzzDecision?

    public init(now: RestTickState, lastSwitch: RestSwitch?, lastBuzz: RestBuzzDecision?) {
        self.now = now
        self.lastSwitch = lastSwitch
        self.lastBuzz = lastBuzz
    }

    /// Three lines: "Now: scene active · tick running · last tick 0 s ago", "Switch: tick, 12 s
    /// ago; then scene active · …", "Buzz: app, 12 s ago; then scene active · …".
    public func line(nowMs: Int64) -> String {
        var lines = ["Now: " + now.describe(atMs: nowMs, word: "ago")]
        if let lastSwitch {
            lines.append("Switch: \(lastSwitch.route.rawValue), \(Self.seconds(nowMs - lastSwitch.atMs)) ago; then "
                + lastSwitch.state.describe(atMs: lastSwitch.atMs, word: "before"))
        } else {
            lines.append("Switch: none yet")
        }
        if let lastBuzz {
            lines.append("Buzz: \(lastBuzz.source.rawValue), \(Self.seconds(nowMs - lastBuzz.atMs)) ago; then "
                + lastBuzz.state.describe(atMs: lastBuzz.atMs, word: "before"))
        } else {
            lines.append("Buzz: none yet")
        }
        return lines.joined(separator: "\n")
    }

    static func seconds(_ ms: Int64) -> String {
        "\(max(0, ms) / 1_000) s"
    }
}
