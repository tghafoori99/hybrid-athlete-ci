import Foundation
import TrainingStore

// F3-07a (decision D-F2-01): the watch's own strength workout session, its save to Health and its
// recovery, as plain Swift. The HealthKit adapter in the watch app implements
// `WorkoutSessionDriver` and does only what it is told; every decision is here and is checked on a
// host with a fake driver. The guarantees of the brief:
//
// - S1. The store commits first. The controller is told of a start or a finish only after it
//   committed, starts a session only for the workout the store holds as active, saves to Health
//   with the stored start and finish, and never writes a workout table: no session or Health
//   outcome can block, undo or change a start, a logged set or a finish.
// - S2. At most one session: no new session while one is asked for, starting, running, ending,
//   being discarded or possibly surviving from an earlier process (recovery not settled); a
//   session reported that is not the one attached is ended unsaved.
// - S3. At most one Health workout per app workout: every save carries the workout's sync
//   identifier (its ID, version 1); one save of a workout at a time, whatever the path; a
//   recorded save is final; recovery has the first use of a session's builder.
// - S5. No heart-rate or energy value leaves the controller except to the watch's own screens:
//   Diagnostics carry operations, states, error domains, codes and times only, and nothing is
//   sent to the phone.
// - S6. A value is shown only once it was read: live values are cleared with their session.

/// Whether the watch may save workouts to Health (the share permission for workouts). Read
/// permission for heart rate and energy is never reported by the system; without it the readings
/// simply never arrive.
public enum HealthAccess: String, Equatable, Sendable {
    case notDetermined, allowed, off
}

/// One workout session, as the controller names it to the driver.
public struct SessionHandle: Hashable, Sendable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// The identifiers a Health workout carries, from the store (S3).
public struct HealthWorkoutIdentity: Equatable, Sendable {
    public let workoutID: UUID
    public let syncIdentifier: String
    public let syncVersion: Int64
    public let externalID: String

    public init(workoutID: UUID, syncIdentifier: String, syncVersion: Int64, externalID: String) {
        self.workoutID = workoutID
        self.syncIdentifier = syncIdentifier
        self.syncVersion = syncVersion
        self.externalID = externalID
    }

    init(_ record: HealthWorkoutRecord) {
        self.init(
            workoutID: record.workoutID, syncIdentifier: record.syncIdentifier, syncVersion: record.syncVersion,
            externalID: record.externalID)
    }

    /// The identity the store gives `workoutID`: the same every time, so a save made while the
    /// Health record cannot be written still carries it (fix round 1, 7).
    static func of(_ workoutID: UUID) -> HealthWorkoutIdentity {
        let identifier = AppDatabase.healthSyncIdentifier(for: workoutID)
        return HealthWorkoutIdentity(
            workoutID: workoutID, syncIdentifier: identifier, syncVersion: AppDatabase.healthSyncVersion,
            externalID: identifier)
    }
}

/// Start a session for a workout: its Health identifiers and the stored start.
public struct SessionStart: Equatable, Sendable {
    public let handle: SessionHandle
    public let identity: HealthWorkoutIdentity
    public let startedAtMs: Int64
}

/// Save a workout to Health: its identifiers and the stored start and finish.
public struct HealthSave: Equatable, Sendable {
    public let identity: HealthWorkoutIdentity
    public let startedAtMs: Int64
    public let finishedAtMs: Int64
}

/// What the platform (or the app, in domain `Hybrid`) said when something did not happen.
/// `message` is shown only on the watch's own screens; Diagnostics show the domain and code (S5).
public struct SessionError: Equatable, Sendable {
    public let domain: String
    public let code: Int
    /// The platform's own description.
    public let message: String
    /// `HKError.errorAnotherWorkoutSessionStarted`: another workout session took over.
    public let isAnotherWorkout: Bool

    public init(domain: String, code: Int, message: String, isAnotherWorkout: Bool) {
        self.domain = domain
        self.code = code
        self.message = message
        self.isAnotherWorkout = isAnotherWorkout
    }

    /// The app's own reasons.
    public static let appDomain = "Hybrid"
    public static let accessOff = SessionError(
        domain: appDomain, code: 1, message: "Health access is off.", isAnotherWorkout: false)
    public static let noSession = SessionError(
        domain: appDomain, code: 2, message: "No workout session was running.", isAnotherWorkout: false)
    public static let unfinished = SessionError(
        domain: appDomain, code: 3, message: "The save did not finish.", isAnotherWorkout: false)
    public static let sessionGone = SessionError(
        domain: appDomain, code: 4, message: "The workout session no longer exists.", isAnotherWorkout: false)
    public static let builderGone = SessionError(
        domain: appDomain, code: 5, message: "The session's workout is no longer held.", isAnotherWorkout: false)
    public static let failedWithoutError = SessionError(
        domain: appDomain, code: 6, message: "The workout session failed.", isAnotherWorkout: false)
    /// Fix round 2 (N3): a store read failed, so what the session belongs to is not known.
    public static let storeUnreadable = SessionError(
        domain: appDomain, code: 7, message: "The watch's store could not be read.", isAnotherWorkout: false)

    /// F3-07a fix round 5 (1): the adapter refused a start or a recovery because it still holds
    /// a session that has not ended.
    public static let sessionHeld = SessionError(
        domain: appDomain, code: 8, message: "A session is still open.", isAnotherWorkout: false)
    /// Fix round 5 (1): "another workout session started" while the adapter holds a newer
    /// session of this app: its own doing, not another workout.
    public static let ownNewerSession = SessionError(
        domain: appDomain, code: 9, message: "A newer session of this app took over.", isAnotherWorkout: false)

    /// "com.apple.healthkit 8": what Diagnostics show of an error.
    public var codeText: String { "\(domain) \(code)" }
}

/// F3-07a fix round 5 (1): the adapter's own rule, apart from the controller's: one workout
/// session at a time. A start is refused while the adapter holds any session that has not ended
/// (a start in progress included), and so is a recovery, which can bring another one back.
public struct OneSessionRule: Sendable {
    /// The sessions held, oldest first.
    public private(set) var held: [SessionHandle] = []

    public init() {}

    /// True, and `handle` is held from now, only when no session is held.
    public mutating func admit(_ handle: SessionHandle) -> Bool {
        guard held.isEmpty else { return false }
        held.append(handle)
        return true
    }

    /// A recovered session is held.
    public mutating func hold(_ handle: SessionHandle) {
        if !held.contains(handle) { held.append(handle) }
    }

    /// The session ended, or could not be created.
    public mutating func release(_ handle: SessionHandle) {
        held.removeAll { $0 == handle }
    }

    /// A recovery may be asked for only while nothing is held.
    public var mayRecover: Bool { held.isEmpty }

    /// `error` on `handle` as the controller should hear it: "another workout session started"
    /// while a newer session of this app is held is this app's own doing.
    public func reported(_ error: SessionError, on handle: SessionHandle) -> SessionError {
        guard error.isAnotherWorkout, let index = held.firstIndex(of: handle), index < held.count - 1 else { return error }
        return .ownNewerSession
    }
}

/// F3-07a fix round 5 (2): why a session start was asked for.
public enum SessionStartReason: String, Sendable {
    /// Start on W1, or the Health answer after it.
    case tap
    /// F3-07b: `Start on watch` on the phone, or the Health answer after it. If the app was not in
    /// front then, the session waits for it and the reason is `resume`.
    case phone
    /// The app came to the front with the workout open.
    case resume
    /// A session was released (ended, failed or discarded).
    case recheck
    /// A held recovery was resolved.
    case reconcile
    /// Recovery found nothing.
    case recovery
    /// F3-07c (R1): by itself, after another workout session stopped ours soon after a relaunch.
    case automaticRestart = "automatic restart"
    /// F3-07c (R2): the `Restart heart rate` button.
    case restartTap = "restart tap"
}

/// F3-07a fix round 5 (2): one line of the session log in Diagnostics: an event, the session's
/// number in this process (0 for none) and when. No reading.
public struct SessionLogEntry: Equatable, Sendable {
    public let number: Int
    public let event: String
    public let atMs: Int64

    public init(number: Int, event: String, atMs: Int64) {
        self.number = number
        self.event = event
        self.atMs = atMs
    }
}

/// The figures of a finished session, from the builder at its end. Nil where none exists.
public struct HealthWorkoutMetrics: Equatable, Sendable {
    public let durationSeconds: Int64?
    public let averageHeartRate: Double?
    public let activeKilocalories: Double?

    public init(durationSeconds: Int64?, averageHeartRate: Double?, activeKilocalories: Double?) {
        self.durationSeconds = durationSeconds
        self.averageHeartRate = averageHeartRate
        self.activeKilocalories = activeKilocalories
    }
}

/// How a save ended.
public enum HealthSaveResult: Equatable, Sendable {
    /// Saved. Health reports a save made while the watch is locked without the workout object,
    /// so a figure may be missing (fix round 1, 3).
    case saved(HealthWorkoutMetrics)
    /// Not saved, with the platform's error; `builderKept` when the session's builder still
    /// holds the workout, so "Try Health again" can save it with its samples.
    case notSaved(SessionError, builderKept: Bool, metrics: HealthWorkoutMetrics?)
}

/// What the driver reports, always on the main thread in the app.
public enum WorkoutSessionEvent: Equatable, Sendable {
    /// The permission question was answered (or dismissed); the controller reads the access again.
    case accessAnswered
    /// The session runs and its builder collects.
    case started(SessionHandle)
    /// The session could not be created: none exists (fix round 2, N4).
    case startFailed(SessionHandle, SessionError)
    /// A session that exists (starting or running) failed: another workout session started, or
    /// its collection did not begin. It exists until `ended` (fix round 2, N4).
    case failed(SessionHandle, SessionError)
    /// The attached session's activity changed unasked (fix round 2, 6): stopped or paused by the
    /// system (`running` false), or running again. While it is not running the app does not own
    /// the rest buzz.
    case activity(SessionHandle, running: Bool)
    /// The session ended: after `endSession`, or unasked. Until then it still exists (S2).
    case ended(SessionHandle)
    /// A state or event the system reported (paused, resumed), as the adapter's fixed word:
    /// logged in Diagnostics only.
    case systemEvent(SessionHandle, String)
    /// A step of the adapter's that did not complete (adding the identity metadata, say), for
    /// Diagnostics. `operation` is the adapter's fixed word.
    case operationFailed(SessionHandle?, operation: String, SessionError)
    /// The builder's latest readings. Nil: no reading of that kind.
    case metrics(SessionHandle, heartRate: Double?, activeKilocalories: Double?)
    /// A save finished. `handle` is the session whose builder saved, nil for a plain workout.
    case saveFinished(workoutID: UUID, handle: SessionHandle?, result: HealthSaveResult)
    /// The system's active-workout recovery returned a session; `workoutID` is the one its
    /// metadata names, nil when it names none; `running` is its native state (fix round 3, N3):
    /// only a running session owns the rest buzz.
    case recovered(SessionHandle, workoutID: UUID?, running: Bool)
    /// F3-07c fix round 1 (2): the recovery returned a session that has already ended. No `ended`
    /// follows; only its builder is left, under this handle.
    case recoveredEnded(SessionHandle, workoutID: UUID?)
    /// The recovery returned neither a session nor an error: no session survives (confirmed).
    case nothingToRecover
    /// The recovery returned an error: whether a session survives is not known.
    case recoveryFailed(SessionError)
}

/// What the watch app's HealthKit adapter does. A fake stands in for it in host tests. Every
/// outcome comes back as a `WorkoutSessionEvent`, never as a return value.
public protocol WorkoutSessionDriver: AnyObject {
    /// The share permission for workouts, read now, without asking.
    func currentAccess() -> HealthAccess
    /// Asks the person once: share workouts; read heart rate and active energy.
    func requestAccess()
    /// Creates a traditional strength training session (indoor) with its live builder and
    /// starts both at the stored start; once collection began, adds the identity's metadata.
    func startSession(_ request: SessionStart)
    /// Ends the session. With `save`, Apple's order: stop the activity at the stored finish,
    /// wait for `stopped`, end the collection, finish the workout (reports `saveFinished`), then
    /// end the session (reports `ended`). Without: ends it, discards the builder, reports `ended`.
    func endSession(_ handle: SessionHandle, save: HealthSave?)
    /// "Try Health again", or a finish after an unasked end, with the builder the session left.
    func saveWithBuilder(_ handle: SessionHandle, _ save: HealthSave)
    /// "Try Health again" without a builder: a workout from the stored start and finish, with
    /// the same identity and no samples.
    func savePlainWorkout(_ save: HealthSave)
    /// Discards a builder kept from an ended session.
    func releaseBuilder(_ handle: SessionHandle)
    /// F3-07c fix round 1 (2): lets go of a builder without discarding what it holds.
    func forgetBuilder(_ handle: SessionHandle)
    /// The system's active-workout recovery (`recoverActiveWorkoutSession`).
    func recoverSession()
    /// Fix round 5 (coordinator's ruling): the same, for the system's recovery call while a
    /// session of this app is held. The session watchOS brings back is the one it keeps.
    func recoverSystemSession()
}

extension WorkoutSessionDriver {
    public func recoverSystemSession() { recoverSession() }
}

/// Where the controller stands.
public enum SessionPhase: Equatable, Sendable {
    /// No session attached.
    case idle
    /// The permission question is open, at the first Start of `workoutID`.
    case askingAccess(UUID)
    case starting(UUID, SessionHandle)
    case running(UUID, SessionHandle)
    /// Ending (and saving `workoutID` to Health) until the driver reports `ended`.
    case ending(UUID?, SessionHandle)
    /// The system's recovery runs.
    case recovering

    /// A word for Diagnostics.
    public var word: String {
        switch self {
        case .idle: return "none"
        case .askingAccess: return "asking for Health access"
        case .starting: return "starting"
        case .running: return "running"
        case .ending: return "ending"
        case .recovering: return "recovering"
        }
    }
}

/// Whether a session from an earlier process may still exist (fix round 1, 6). Only
/// `confirmedNone` and `recovered` allow a new session.
public enum RecoveryState: Equatable, Sendable {
    /// Not asked yet, and one may exist.
    case unknown
    case asking
    /// The system confirmed that none exists, or none can (no Health access, nothing open).
    case confirmedNone
    /// The recovery returned an error: not known. No new session; asked again on the next resume.
    case indeterminate(SessionError)
    /// A recovered session was handled.
    case recovered

    public var isSettled: Bool {
        self == .confirmedNone || self == .recovered
    }
}

/// Fix round 2 (partial 7): Health saves that succeeded while the store could not record them,
/// kept apart from the store (the app keeps them in `UserDefaults`), so the next store write or a
/// relaunch records them.
public protocol UnrecordedHealthSaveStore: AnyObject {
    func load() -> [UUID]
    func save(_ workoutIDs: [UUID])
}

public final class MemoryUnrecordedHealthSaves: UnrecordedHealthSaveStore {
    private var workoutIDs: [UUID] = []

    public init() {}

    public func load() -> [UUID] { workoutIDs }
    public func save(_ workoutIDs: [UUID]) { self.workoutIDs = workoutIDs }
}

/// What the screens and Diagnostics read. Heart rate and energy are for the watch's own screens.
public struct WorkoutSessionStatus: Equatable, Sendable {
    public var phase: SessionPhase = .idle
    public var access: HealthAccess = .notDetermined
    public var recovery: RecoveryState = .unknown
    /// The live readings of the running session, nil before the first (S6).
    public var heartRate: Double?
    public var activeKilocalories: Double?
    /// When the attached session started or was recovered.
    public var sessionSinceMs: Int64?
    /// The session was recovered by the system after a relaunch.
    public var recovered = false
    /// The last time a session did not start or stopped with an error, for the workout it was for.
    public var lastError: SessionError?
    public var lastErrorOperation: String?
    public var lastErrorWorkoutID: UUID?
    public var lastErrorAtMs: Int64?
    /// The last adapter step that did not complete (Diagnostics only).
    public var lastOperationFailure: String?
    public var lastOperationError: SessionError?
    public var lastOperationAtMs: Int64?
    /// The last state or event the system reported, or what recovery did: fixed words.
    public var lastSystemEvent: String?
    public var lastSystemEventAtMs: Int64?
    /// A store write of the Health record failed (the save itself is unaffected).
    public var recordProblem = false
    /// The workout the last save was about, its state, and the error of a save not done.
    public var lastSaveWorkoutID: UUID?
    public var lastSaveState: HealthSaveState?
    public var lastSaveError: SessionError?
    /// Fix round 5 (2): the last `logLimit` session events, oldest first, and the starts asked
    /// for in this process.
    public var sessionLog: [SessionLogEntry] = []
    public var sessionStarts = 0
    /// F3-07c: 12, so a restart's whole sequence stays readable (it was 8).
    public static let logLimit = 12
    /// F3-07c (R1, R2): the heart rate is being brought back, by itself or after a tap: no notice.
    public var isRestarting = false

    public init() {}

    /// A session runs (or is paused by the system): the app keeps running with the wrist down.
    public var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }
}

public final class WorkoutSessionController {
    private let store: AppDatabase
    private let driver: any WorkoutSessionDriver
    private let unrecordedSaves: any UnrecordedHealthSaveStore
    public private(set) var status = WorkoutSessionStatus()
    /// Told when the session starts or stops running, with the time: the rest buzz follows it.
    public var onRunningChanged: ((Bool, Int64) -> Void)?
    /// The app is in front. watchOS starts a workout session only from the foreground, so a new
    /// session is started only then; the model keeps it current.
    public var isFrontmost = true

    /// The permission question was asked by this process.
    private var askedAccess = false
    /// Who asked for the last start: the reason also once Health has been answered.
    private var startReason = SessionStartReason.tap
    /// The workout the session is for while it is open in the store.
    private var openWorkoutID: UUID?
    /// A finish that committed while its session was still starting: saved once it runs.
    private var finishWhenStarted: UUID?
    /// Another workout session took over this workout's: a resume starts no new session for it.
    /// F3-07c: only `advanceRestart` does, by R1's rules or after R2's tap.
    private var takenOverWorkoutID: UUID?
    /// The session of this workout did not start, failed or ended by itself: only a resume (the
    /// app coming to the front) tries again, never an automatic start.
    private var failedWorkoutID: UUID?
    /// Builders the driver still holds for a workout whose session ended or whose save failed.
    private var keptBuilders: [UUID: SessionHandle] = [:]
    /// Workouts whose session ended unasked (no error): their builder saves at the finish.
    private var endedUnasked = Set<UUID>()
    /// Workouts whose save is running: one at a time, whatever the path (S3).
    private var savesInFlight = Set<UUID>()
    /// A recovered session of a finished workout waiting for that workout's save in flight.
    private var waitingRecovered: [UUID: (handle: SessionHandle, save: HealthSave)] = [:]
    /// Sessions being discarded: they exist until the driver reports them ended (S2).
    private var discarding = Set<SessionHandle>()
    /// Fix round 5 (ruling): the system's recovery call was followed while a session of ours
    /// was attached; its answer is awaited. No new session starts meanwhile.
    private var systemRecovery = false
    /// Fix round 6 (2): the system's call came while the launch recovery was asking. Its "none"
    /// then asks once more before any start.
    private var systemCallWhileRecovering = false
    /// Our session that failed while that answer was awaited, with its failure: displaced by the
    /// system's session, or, if none comes back, failed as reported.
    private var displaced: (
        handle: SessionHandle, error: SessionError, operation: String, workoutID: UUID, failedAtMs: Int64)?
    /// Each save asked for in this process, and states the store could not hold (fix round 1, 7).
    private var knownSaves: [UUID: HealthSave] = [:]
    private var unrecordedStates: [UUID: HealthSaveState] = [:]
    /// The stored start of each workout this process started a session for.
    private var startedAt: [UUID: Int64] = [:]
    /// The figures of each session at its end, held in memory only (S5).
    private var endMetrics: [UUID: HealthWorkoutMetrics] = [:]
    /// A recovered session held while the store could not be read (fix round 2, N3), with its
    /// latest activity, and whether it has ended since (fix round 3, N3 and N6).
    private struct HeldRecovery {
        let handle: SessionHandle
        let workoutID: UUID
        var running: Bool
        var ended = false
    }

    private var heldRecovered: HeldRecovery?
    /// The app owns the rest buzz: a session is attached and running (fix round 2, 6).
    private var ownsBuzz = false
    /// Fix round 4 (4): starting sessions whose state, last reported, is not running.
    private var startingPaused = Set<SessionHandle>()
    /// F3-07c fix round 1 (1): sessions that ended while starting: a later report does nothing.
    private var endedWhileStarting = Set<SessionHandle>()

    /// F3-07c: the open workout whose session another workout session stopped, until its heart
    /// rate is back or nothing more is to be done. Moved on only by `advanceRestart`.
    private struct Restart {
        enum Step {
            /// Ask for recovery as soon as no session of ours exists.
            case ask
            case asking
            /// Recovery's answer: none; an error; a session of this workout; any other session.
            case nothingFound, unresolved, foundOwn, foundOther
            /// The new session was asked for.
            case starting
        }

        let workoutID: UUID
        /// R1 (a), (b) and (c) hold: one new session may start by itself.
        let automatic: Bool
        /// R2: the person asked for it.
        var tapped = false
        /// The workout was finished while recovery was asked: its save waits for the answer (R3).
        var finished = false
        var step = Step.ask

        var isInProgress: Bool { (automatic || tapped) && step != .unresolved }
    }

    private var restart: Restart? {
        didSet { status.isRestarting = restart?.isInProgress ?? false }
    }

    /// R1 (a): the workout that was open when this process began.
    private let openAtLaunch: UUID?
    /// R1 (b): when each session of this process was asked for.
    private var startAskedAt: [SessionHandle: Int64] = [:]
    static let automaticRestartWindowMs: Int64 = 120_000
    /// R1 (c): the one automatic restart of this process was used.
    private var automaticRestartUsed = false

    /// Tests: the controller's store reads that decide recovery fail while this returns true.
    private let readsFail: (String) -> Bool

    public convenience init(
        store: AppDatabase, driver: any WorkoutSessionDriver,
        unrecordedSaves: any UnrecordedHealthSaveStore = MemoryUnrecordedHealthSaves(), nowMs: Int64 = WallClock.nowMs()
    ) {
        self.init(store: store, driver: driver, unrecordedSaves: unrecordedSaves, nowMs: nowMs, readsFail: { _ in false })
    }

    init(
        store: AppDatabase, driver: any WorkoutSessionDriver, unrecordedSaves: any UnrecordedHealthSaveStore,
        nowMs: Int64, readsFail: @escaping (String) -> Bool
    ) {
        self.store = store
        self.driver = driver
        self.unrecordedSaves = unrecordedSaves
        self.readsFail = readsFail
        // F3-07c (R1, a): not known after a failed read, so nothing restarts by itself then.
        openAtLaunch = readsFail("active") ? nil : (try? store.activeWorkoutID())
        status.access = driver.currentAccess()
        // Fix round 2 (partial 7): saves an earlier process could not record are recorded first.
        recordUnrecordedSaves(nowMs: nowMs)
        // A session can survive only with Health access, and only for a workout that is open or
        // whose save has not reported. Fix round 2 (N3): a read that fails leaves recovery to be
        // asked, never "none".
        guard status.access == .allowed else {
            status.recovery = .confirmedNone
            return
        }
        do {
            let open = try read("active") { try store.activeWorkoutID() }
            let pending = try read("pending") { try store.newestPendingHealthWorkout() }
            status.recovery = open != nil || pending != nil ? .unknown : .confirmedNone
        } catch {
            status.recovery = .unknown
        }
    }

    // MARK: Start, resume, finish

    /// After the workout start committed (S1). The first Start asks for Health access once; with
    /// access the session starts, without it the workout logs as before. True when a session is
    /// being asked for or started. `fromPhone` (F3-07b) only names the reason: every rule is the
    /// tap's, so such a workout restarts by itself only if it was open when the process began.
    @discardableResult
    public func workoutStarted(_ workoutID: UUID, fromPhone: Bool = false, nowMs: Int64) -> Bool {
        openWorkoutID = workoutID
        startReason = fromPhone ? .phone : .tap
        status.access = driver.currentAccess()
        if status.access == .notDetermined, !askedAccess, status.phase == .idle {
            askedAccess = true
            status.phase = .askingAccess(workoutID)
            driver.requestAccess()
            return true
        }
        return startSession(for: workoutID, nowMs: nowMs, reason: startReason)
    }

    /// The app came to the front with the workout open and no session (a relaunch, a session
    /// that ended or failed): a new session for it, once recovery has settled. Never asks, and
    /// never for a workout another workout session took over in this process.
    @discardableResult
    public func resume(_ workoutID: UUID, nowMs: Int64) -> Bool {
        openWorkoutID = workoutID
        reconcile(nowMs: nowMs)
        if restart?.workoutID == workoutID {
            // F3-07c: a restart that waited for the front goes on; an unresolved recovery is
            // asked again, as after a launch (fix round 1, 6).
            if restart?.step == .unresolved { restart?.step = .ask }
            advanceRestart(nowMs: nowMs)
            if case .starting(workoutID, _) = status.phase { return true }
            return false
        }
        guard takenOverWorkoutID != workoutID else { return false }
        status.access = driver.currentAccess()
        if case .indeterminate = status.recovery {
            beginRecovery()
            return false
        }
        // A workout whose session failed starts again only through a resume that starts it.
        guard startSession(for: workoutID, nowMs: nowMs) else { return false }
        failedWorkoutID = nil
        return true
    }

    private func startSession(for workoutID: UUID, nowMs: Int64, reason: SessionStartReason = .resume) -> Bool {
        // S2: one session at a time; nothing while one is asked for, starting, running, ending,
        // discarded or being recovered.
        guard status.phase == .idle, discarding.isEmpty else { return false }
        // Fix round 5 (ruling): nothing new while the system's session is being recovered.
        guard !systemRecovery else { return false }
        guard status.access == .allowed, isFrontmost else { return false }
        // S2: a session from an earlier process may still exist until recovery settled.
        guard status.recovery.isSettled else {
            if status.recovery == .unknown { beginRecovery() }
            return false
        }
        // S1: only for the workout the store holds as active, so a start that did not commit (or
        // a workout finished since) never gets a session.
        guard (try? store.activeWorkoutID()) == workoutID else { return false }
        guard let record = prepareRecord(workoutID, nowMs: nowMs) else { return false }
        // A builder left by an earlier session of this workout stays until the new session runs
        // (fix round 2, partial 10).
        let handle = SessionHandle()
        status.phase = .starting(workoutID, handle)
        clearReadings()
        startedAt[workoutID] = record.startedAtMs
        startAskedAt[handle] = nowMs
        status.sessionStarts += 1
        log("start (\(reason.rawValue))", handle, nowMs: nowMs)
        driver.startSession(SessionStart(handle: handle, identity: HealthWorkoutIdentity(record), startedAtMs: record.startedAtMs))
        return true
    }

    /// Fix round 1, 9: when a session is released, the open workout without a session gets one,
    /// if the app is in front and nothing stands in the way. A workout whose session failed waits
    /// for a resume.
    private func startOpenWorkout(nowMs: Int64, reason: SessionStartReason = .recheck) {
        guard status.phase == .idle, isFrontmost,
              let workoutID = try? read("active", { try store.activeWorkoutID() }),
              workoutID != takenOverWorkoutID, workoutID != failedWorkoutID
        else { return }
        status.access = driver.currentAccess()
        _ = startSession(for: workoutID, nowMs: nowMs, reason: reason)
    }

    /// After the finish committed (S1): the session ends and the workout is saved to Health with
    /// the stored start and finish. A Health record that cannot be written does not stop it: the
    /// save is made from memory (fix round 1, 7). Without a session, a builder kept from a session
    /// that ended unasked saves it; otherwise the save is recorded as not done, with the reason,
    /// and "Try Health again" can save it.
    public func workoutFinished(_ workoutID: UUID, nowMs: Int64) {
        if openWorkoutID == workoutID { openWorkoutID = nil }
        if restart?.workoutID == workoutID {
            // F3-07c (R3): nothing restarts for a finished workout. While recovery is asked, its
            // answer decides which builder saves it.
            if status.phase == .recovering { restart?.finished = true } else { restart = nil }
        }
        let save = saveFor(workoutID, nowMs: nowMs)
        switch status.phase {
        case .running(let id, let handle) where id == workoutID:
            status.phase = .ending(workoutID, handle)
            savesInFlight.insert(workoutID)
            status.lastSaveWorkoutID = workoutID
            clearReadings()
            setOwnsBuzz(false, nowMs: nowMs)
            driver.endSession(handle, save: save)
        case .starting(let id, _) where id == workoutID:
            // Saved once the session runs; until then a retry would be a second save (S3).
            finishWhenStarted = workoutID
            savesInFlight.insert(workoutID)
        case .askingAccess(let id) where id == workoutID:
            status.phase = .idle
            storeSaveState(workoutID, .notSaved(SessionError.noSession.message), nowMs: nowMs)
        case .recovering:
            // The recovery's outcome decides: a recovered session for this workout is saved.
            break
        default:
            finishWithoutSession(workoutID, save, nowMs: nowMs)
        }
    }

    /// A finish with no session of the workout running: a builder kept from its session that
    /// ended by itself saves it (fix round 1, 10); otherwise the save is recorded as not done.
    private func finishWithoutSession(_ workoutID: UUID, _ save: HealthSave, nowMs: Int64) {
        if endedUnasked.contains(workoutID), let handle = keptBuilders[workoutID], !savesInFlight.contains(workoutID) {
            savesInFlight.insert(workoutID)
            status.lastSaveWorkoutID = workoutID
            driver.saveWithBuilder(handle, save)
        } else {
            let error = notRunningError(workoutID)
            status.lastSaveError = error
            storeSaveState(workoutID, .notSaved(error.message), nowMs: nowMs)
        }
    }

    /// "Try Health again" may run for `workoutID` now: it is finished and not saved, no save of it
    /// runs, and recovery has settled (it has the first use of a surviving builder).
    public func canRetryHealthSave(_ workoutID: UUID) -> Bool {
        guard status.phase != .recovering, status.recovery.isSettled, !savesInFlight.contains(workoutID) else {
            return false
        }
        guard waitingRecovered[workoutID] == nil, heldRecovered?.workoutID != workoutID, retrySave(workoutID) != nil else {
            return false
        }
        return currentState(workoutID) != .saved
    }

    /// "Try Health again": repeats only the save, with the builder if the driver still holds it,
    /// otherwise as a plain workout from the stored start and finish (no samples).
    @discardableResult
    public func retryHealthSave(_ workoutID: UUID, nowMs: Int64) -> Bool {
        guard canRetryHealthSave(workoutID), let save = retrySave(workoutID) else { return false }
        savesInFlight.insert(workoutID)
        status.lastSaveWorkoutID = workoutID
        if let handle = keptBuilders[workoutID] {
            driver.saveWithBuilder(handle, save)
        } else {
            driver.savePlainWorkout(save)
        }
        return true
    }

    // MARK: Recovery

    /// Fix round 2 (N3, partial 7): after the store changed or the app came to the front. Saves
    /// the store could not record are recorded, and a recovered session held while the store
    /// could not be read is resolved; one that ended meanwhile has its builder saved (fix round
    /// 3, N6).
    public func reconcile(nowMs: Int64) {
        defer { advanceRestart(nowMs: nowMs) }
        recordUnrecordedSaves(nowMs: nowMs)
        guard let held = heldRecovered else { return }
        if held.ended {
            resolveEndedHeld(held, nowMs: nowMs)
        } else if status.phase == .recovering {
            recovered(held.handle, named: held.workoutID, running: held.running, nowMs: nowMs)
        }
        // Fix round 4 (5): resolved, the open workout's session start is checked again, as at `.ended`.
        if heldRecovered == nil { startOpenWorkout(nowMs: nowMs, reason: .reconcile) }
    }

    /// The system relaunched the app during a workout session (`handleActiveWorkoutRecovery`),
    /// or the app opened with a workout that may still have one: asks the driver to recover it.
    /// Nothing while a session is attached in this process.
    /// Fix round 5 (2): the system's call (`handleActiveWorkoutRecovery`), logged. The
    /// coordinator's ruling: followed also while a session of ours is attached, since the
    /// session watchOS brings back is the one it keeps (`systemRecovered`).
    public func systemAskedToRecover(nowMs: Int64) {
        switch status.phase {
        case .idle:
            log("system recovery call", nil, nowMs: nowMs)
            beginRecovery()
        case .starting, .running, .ending:
            guard !systemRecovery, status.access == .allowed else { return }
            log("system recovery call, followed", nil, nowMs: nowMs)
            systemRecovery = true
            driver.recoverSystemSession()
        case .recovering:
            log("system recovery call, waits", nil, nowMs: nowMs)
            systemCallWhileRecovering = true
        case .askingAccess:
            log("system recovery call, waits", nil, nowMs: nowMs)
        }
    }

    public func beginRecovery() {
        guard status.phase == .idle, status.recovery != .asking else { return }
        status.access = driver.currentAccess()
        guard status.access == .allowed else {
            status.recovery = .confirmedNone
            return
        }
        status.phase = .recovering
        status.recovery = .asking
        driver.recoverSession()
    }

    // MARK: Restart after another workout session (F3-07c)

    /// R2: `Restart heart rate` was tapped. Recovery is asked once no session of ours exists; a
    /// session it finds for this workout is attached, otherwise a new one starts. False, and
    /// nothing happens, when the button is not on offer: also for a second tap while this runs.
    @discardableResult
    public func restartHeartRate(_ workoutID: UUID, nowMs: Int64) -> Bool {
        guard status.offersRestart(for: workoutID), isOpen(workoutID) == true else { return false }
        log("restart tapped", nil, nowMs: nowMs)
        if restart?.workoutID == workoutID {
            if restart?.step == .unresolved { restart?.step = .ask }
            restart?.tapped = true
        } else {
            restart = Restart(workoutID: workoutID, automatic: false, tapped: true)
        }
        advanceRestart(nowMs: nowMs)
        return true
    }

    /// Nil: the store could not be read.
    private func isOpen(_ workoutID: UUID) -> Bool? {
        do {
            return try read("active") { try store.activeWorkoutID() } == workoutID
        } catch {
            return nil
        }
    }

    /// R1: a session of the open workout failed. If another workout session stopped it, recovery
    /// is asked once it has ended. Any other failure waits for a resume, as before. Fix round 1
    /// (4): if the store cannot be read now, `advanceRestart` reads it again.
    private func noteTakeover(_ error: SessionError, _ handle: SessionHandle, _ workoutID: UUID, failedAtMs: Int64) {
        restart = nil
        guard error.isAnotherWorkout, isOpen(workoutID) != false else { return }
        restart = Restart(workoutID: workoutID, automatic: mayRestartByItself(handle, workoutID, failedAtMs: failedAtMs))
    }

    /// R1 (a) to (c): a session this process started for a workout already open at launch, failed
    /// within the window, and no automatic restart used yet. By the wall clock: a change of it during the
    /// window counts as time (a known limit).
    private func mayRestartByItself(_ handle: SessionHandle, _ workoutID: UUID, failedAtMs: Int64) -> Bool {
        guard !automaticRestartUsed, workoutID == openAtLaunch, let askedAtMs = startAskedAt[handle] else { return false }
        return (0...Self.automaticRestartWindowMs).contains(failedAtMs - askedAtMs)
    }

    /// The next step of `restart`, if it can be taken now. Called after every report, resume,
    /// reconcile and tap, so each step waits for the one before it and for the front (R1, d).
    private func advanceRestart(nowMs: Int64) {
        guard let current = restart else { return }
        if current.finished {
            switch current.step {
            case .ask, .asking:
                return
            case .nothingFound, .unresolved, .foundOther:
                // As a finish just before the question: recorded as not saved, and the stopped
                // session's builder stays for `Try again`.
                restart = nil
                finishWithoutSession(current.workoutID, saveFor(current.workoutID, nowMs: nowMs), nowMs: nowMs)
            case .foundOwn, .starting:
                // The recovered session saves it.
                restart = nil
            }
            return
        }
        // S2: not while any session of ours exists or is being recovered.
        guard status.phase == .idle, discarding.isEmpty, !systemRecovery else { return }
        // Fix round 1 (4): a read that fails decides nothing; the next report or reconcile reads again.
        guard let open = isOpen(current.workoutID) else { return }
        guard open else {
            restart = nil
            return
        }
        switch current.step {
        case .ask:
            restart?.step = .asking
            log("recovery asked", nil, nowMs: nowMs)
            beginRecovery()
            // Without Health access nothing is asked and nothing can start.
            if status.phase != .recovering { restart = nil }
        case .nothingFound, .foundOwn, .foundOther:
            // By itself only after "none". `foundOwn` here: it ended before it was attached.
            guard current.tapped || (current.automatic && current.step == .nothingFound) else {
                restart = nil
                return
            }
            guard isFrontmost else { return }
            status.access = driver.currentAccess()
            let reason: SessionStartReason = current.tapped ? .restartTap : .automaticRestart
            guard startSession(for: current.workoutID, nowMs: nowMs, reason: reason) else {
                restart = nil
                return
            }
            if !current.tapped { automaticRestartUsed = true }
            takenOverWorkoutID = nil
            failedWorkoutID = nil
            restart?.step = .starting
        case .unresolved:
            // Fix round 1 (6): an error is not "none", so nothing starts. The button is back, and
            // the next resume asks again.
            if current.tapped { restart?.tapped = false }
        case .asking, .starting:
            return
        }
    }

    /// A session of `workoutID` is attached and runs: an earlier takeover is over.
    private func sessionAttached(_ workoutID: UUID) {
        if restart?.workoutID == workoutID { restart = nil }
        if takenOverWorkoutID == workoutID { takenOverWorkoutID = nil }
        // Its notice too; Diagnostics keep the error.
        if status.lastErrorWorkoutID == workoutID, status.lastError?.isAnotherWorkout == true {
            status.lastErrorWorkoutID = nil
        }
    }

    // MARK: Driver events

    public func handle(_ event: WorkoutSessionEvent, nowMs: Int64) {
        // F3-07c: after the report was handled, whichever way.
        defer { advanceRestart(nowMs: nowMs) }
        logReport(event, nowMs: nowMs)
        switch event {
        case .accessAnswered:
            status.access = driver.currentAccess()
            guard case .askingAccess(let workoutID) = status.phase else { return }
            status.phase = .idle
            // Started only if the app is still in front; otherwise the next resume starts it.
            _ = startSession(for: workoutID, nowMs: nowMs, reason: startReason)

        case .started(let handle):
            if endedWhileStarting.contains(handle) { return }
            // Fix round 3 (N5): a session already ending (it failed first) is not taken up again.
            if case .ending(_, handle) = status.phase { return }
            guard case .starting(let workoutID, handle) = status.phase else {
                // S2: a session that is not the one starting is ended unsaved.
                discard(handle)
                return
            }
            status.phase = .running(workoutID, handle)
            status.sessionSinceMs = nowMs
            status.recovered = false
            sessionAttached(workoutID)
            // Fix round 2 (partial 10): the new session runs, so a builder an earlier session of
            // this workout left gives way to it.
            if let old = keptBuilders.removeValue(forKey: workoutID), old != handle {
                driver.releaseBuilder(old)
            }
            endedUnasked.remove(workoutID)
            // Fix round 4 (4): the buzz only for a session whose state is running now.
            setOwnsBuzz(startingPaused.remove(handle) == nil, nowMs: nowMs)
            if finishWhenStarted == workoutID {
                finishWhenStarted = nil
                savesInFlight.remove(workoutID)
                workoutFinished(workoutID, nowMs: nowMs)
            }

        case .startFailed(let handle, let error):
            // Fix round 2 (N4): the session could not be created, so none exists: no wait.
            guard case .starting(let workoutID, handle) = status.phase else { return }
            status.phase = .idle
            noteError(error, operation: "start", workoutID: workoutID, nowMs: nowMs)
            noteTakeover(error, handle, workoutID, failedAtMs: nowMs)
            startDidNotRun(workoutID, nowMs: nowMs)

        case .failed(let handle, let error):
            // Fix round 2 (N4): a session that exists failed. It is ending until the driver
            // reports it ended; only then may another start (S2).
            let workoutID: UUID
            let operation: String
            switch status.phase {
            case .starting(let id, handle):
                workoutID = id
                operation = "start"
            case .running(let id, handle):
                workoutID = id
                operation = "session"
            default:
                return
            }
            status.phase = .ending(workoutID, handle)
            clearReadings()
            if let old = keptBuilders[workoutID], old != handle {
                // Fix round 2 (partial 10): the earlier session's builder holds the samples.
                driver.releaseBuilder(handle)
            } else {
                keptBuilders[workoutID] = handle
            }
            // Fix round 5 (ruling): displaced by the session the system brings back; the
            // recovery's answer decides, with no failure notice.
            if !systemRecovery {
                noteError(error, operation: operation, workoutID: workoutID, nowMs: nowMs)
                noteTakeover(error, handle, workoutID, failedAtMs: nowMs)
            } else {
                displaced = (handle, error, operation, workoutID, nowMs)
            }
            setOwnsBuzz(false, nowMs: nowMs)
            startDidNotRun(workoutID, nowMs: nowMs)

        case .activity(let handle, let running):
            // Fix round 3 (N3): during a held recovery it is recorded for when it resolves.
            if heldRecovered?.handle == handle {
                heldRecovered?.running = running
                return
            }
            // Fix round 4 (4): while starting it is recorded for `started`.
            if case .starting(_, handle) = status.phase {
                if running { startingPaused.remove(handle) } else { startingPaused.insert(handle) }
                return
            }
            // Fix round 2 (6): a session stopped or paused by the system does not own the buzz.
            guard case .running(_, handle) = status.phase else { return }
            setOwnsBuzz(running, nowMs: nowMs)

        case .ended(let handle):
            let wasDiscarded = discarding.remove(handle) != nil
            if var held = heldRecovered, held.handle == handle, !held.ended {
                // Fix round 3 (N6): the held session ended before the store could be read. Its
                // builder and the workout it names stay for the next read; the open workout
                // gets its session.
                held.ended = true
                heldRecovered = held
                status.phase = .idle
                status.recovery = .recovered
                // F3-07c (R3): the stopped session's builder gives way, as when it is attached.
                if let old = keptBuilders[held.workoutID], old != handle { driver.releaseBuilder(old) }
                keptBuilders[held.workoutID] = handle
                endedUnasked.insert(held.workoutID)
                failedWorkoutID = held.workoutID
                note("held recovered session ended", nowMs: nowMs)
                startOpenWorkout(nowMs: nowMs)
                return
            }
            switch status.phase {
            case .running(let workoutID, handle):
                // Ended unasked, without an error: the builder stays for the finish or a retry.
                status.phase = .idle
                clearReadings()
                keptBuilders[workoutID] = handle
                endedUnasked.insert(workoutID)
                failedWorkoutID = workoutID
                note("session ended by the system", nowMs: nowMs)
                setOwnsBuzz(false, nowMs: nowMs)
            case .starting(let workoutID, handle):
                startEnded(workoutID, handle, nowMs: nowMs)
            case .ending(_, handle):
                // Fix round 3 (N5): `ended` always clears the ending of its own session.
                status.phase = .idle
                startOpenWorkout(nowMs: nowMs)
            default:
                if wasDiscarded { startOpenWorkout(nowMs: nowMs) }
            }

        case .systemEvent(let handle, let what):
            guard case .running(_, handle) = status.phase else { return }
            note(what, nowMs: nowMs)

        case .operationFailed(_, let operation, let error):
            status.lastOperationFailure = operation
            status.lastOperationError = error
            status.lastOperationAtMs = nowMs

        case .metrics(let handle, let heartRate, let energy):
            // S6: only the attached, running session's readings are shown.
            guard case .running(_, handle) = status.phase else { return }
            if let heartRate { status.heartRate = heartRate }
            if let energy { status.activeKilocalories = energy }

        case .saveFinished(let workoutID, let handle, let result):
            savesInFlight.remove(workoutID)
            switch result {
            case .saved(let metrics):
                // Fix round 6 (1): a builder another session of the workout left is released.
                if let kept = keptBuilders.removeValue(forKey: workoutID), kept != handle {
                    driver.releaseBuilder(kept)
                }
                endedUnasked.remove(workoutID)
                endMetrics[workoutID] = metrics
                status.lastSaveError = nil
                storeSaveState(workoutID, .saved, nowMs: nowMs)
            case .notSaved(let error, let builderKept, let metrics):
                if builderKept, let handle {
                    keptBuilders[workoutID] = handle
                } else if keptBuilders[workoutID] == handle {
                    keptBuilders[workoutID] = nil
                }
                if let metrics { endMetrics[workoutID] = metrics }
                status.lastSaveError = error
                storeSaveState(workoutID, .notSaved(error.message), nowMs: nowMs)
            }
            // The recovered session that waited for this save was ended in `storeSaveState`.

        case .recovered(let handle, let named, let running):
            if systemRecovery {
                systemRecovery = false
                systemRecovered(handle, named: named, running: running, nowMs: nowMs)
                return
            }
            systemCallWhileRecovering = false
            guard status.phase == .recovering else {
                // S2: a session is already attached; the recovered one is ended unsaved.
                discard(handle)
                return
            }
            let isOwn = named != nil && named == restart?.workoutID
            restart?.step = isOwn ? .foundOwn : .foundOther
            recovered(handle, named: named, running: running, nowMs: nowMs)

        case .recoveredEnded(let handle, let named):
            if systemRecovery {
                // It cannot replace ours.
                systemRecovery = false
                recoveredEnded(handle, named: named, nowMs: nowMs)
                noSystemSession(nowMs: nowMs)
                return
            }
            guard status.phase == .recovering, heldRecovered?.ended ?? true else {
                letGo(handle)
                return
            }
            let saves = recoveredEnded(handle, named: named, nowMs: nowMs)
            if askAgainForSystemCall() { return }
            status.phase = .idle
            status.recovery = .recovered
            if let restarting = restart?.workoutID {
                // Of the stopped workout: no session is left, as after "none".
                restart?.step = named != restarting ? .foundOther : saves ? .foundOwn : .nothingFound
            }
            startOpenWorkout(nowMs: nowMs, reason: .recovery)

        case .nothingToRecover:
            if systemRecovery {
                systemRecovery = false
                noSystemSession(nowMs: nowMs)
                return
            }
            guard status.phase == .recovering else { return }
            if askAgainForSystemCall() { return }
            status.phase = .idle
            status.recovery = .confirmedNone
            restart?.step = .nothingFound
            startOpenWorkout(nowMs: nowMs, reason: .recovery)

        case .recoveryFailed(let error):
            if systemRecovery {
                systemRecovery = false
                noSystemSession(nowMs: nowMs)
                return
            }
            guard status.phase == .recovering else { return }
            if askAgainForSystemCall() { return }
            status.phase = .idle
            status.recovery = .indeterminate(error)
            restart?.step = .unresolved
        }
    }

    /// A recovered session (fix round 1, 1): reattached only to the open workout its metadata
    /// names; ended and saved under its own identity when the workout it names is finished and
    /// not saved; otherwise ended and discarded. Never attached to a workout it does not name.
    private func recovered(_ handle: SessionHandle, named: UUID?, running: Bool, nowMs: Int64) {
        guard let workoutID = named else {
            status.phase = .idle
            status.recovery = .recovered
            note("recovered session named no workout: discarded", nowMs: nowMs)
            discard(handle)
            return
        }
        // Fix round 2 (N3): a store that cannot be read leaves the session held and recovery
        // unresolved: no new session, no plain save, resolved at the next successful read.
        // Fix round 3 (partial N3): the save state too; a read that fails never means "save again".
        let active: UUID?
        let times: (startedAtMs: Int64, finishedAtMs: Int64?)?
        let record: HealthWorkoutRecord?
        do {
            active = try read("active") { try store.activeWorkoutID() }
            times = try read("times") { try store.workoutTimes(workoutID: workoutID) }
            record = try read("record") { try store.healthWorkout(workoutID: workoutID) }
        } catch {
            heldRecovered = HeldRecovery(handle: handle, workoutID: workoutID, running: running)
            status.phase = .recovering
            status.recovery = .indeterminate(.storeUnreadable)
            note("recovered session held: store unreadable", nowMs: nowMs)
            return
        }
        heldRecovered = nil
        status.phase = .idle
        status.recovery = .recovered
        // Recovery has the first use of the samples: an older builder of that workout gives way.
        if let old = keptBuilders.removeValue(forKey: workoutID), old != handle {
            driver.releaseBuilder(old)
        }
        if workoutID == active {
            openWorkoutID = workoutID
            status.phase = .running(workoutID, handle)
            status.recovered = true
            status.sessionSinceMs = nowMs
            clearReadings()
            _ = prepareRecord(workoutID, nowMs: nowMs)
            sessionAttached(workoutID)
            // Fix round 3 (N3): only a session in its running state owns the rest buzz.
            setOwnsBuzz(running, nowMs: nowMs)
            return
        }
        guard let times, let finishedAtMs = times.finishedAtMs else {
            note("recovered session named an unknown workout: discarded", nowMs: nowMs)
            discard(handle)
            return
        }
        let saved = record?.saveState == .saved || unrecordedStates[workoutID] == .saved
        _ = prepareRecord(workoutID, nowMs: nowMs)
        let save = HealthSave(identity: .of(workoutID), startedAtMs: times.startedAtMs, finishedAtMs: finishedAtMs)
        knownSaves[workoutID] = save
        status.recovered = true
        status.sessionSinceMs = nowMs
        status.phase = .ending(workoutID, handle)
        if savesInFlight.contains(workoutID) {
            // One save at a time (S3): this one waits for the save in flight.
            waitingRecovered[workoutID] = (handle, save)
            return
        }
        endRecovered(handle, workoutID, save, saved: saved, nowMs: nowMs)
    }

    /// Fix round 5 (coordinator's ruling): the session the system brought back while one of ours
    /// was attached. Naming the open workout, it is attached and ours is ended quietly: no save,
    /// its builder released, no failure notice. Naming a finished workout, it is saved under
    /// that workout and ours goes on. Naming none, or an unknown one (or a store that cannot be
    /// read), it is ended and ours goes on. The buzz follows the attached, running session.
    private func systemRecovered(_ handle: SessionHandle, named: UUID?, running: Bool, nowMs: Int64) {
        let ours: SessionHandle?
        switch status.phase {
        case .starting(_, let current), .running(_, let current), .ending(_, let current): ours = current
        default: ours = nil
        }
        let replaced = ours ?? displaced?.handle
        let reads: (UUID?, (startedAtMs: Int64, finishedAtMs: Int64?)?, HealthWorkoutRecord?)?
        if let named {
            reads = try? (
                read("active", { try store.activeWorkoutID() }),
                read("times", { try store.workoutTimes(workoutID: named) }),
                read("record", { try store.healthWorkout(workoutID: named) }))
        } else {
            reads = nil
        }
        guard let workoutID = named, let reads else {
            note("system's session named no workout, or the store could not be read: discarded", nowMs: nowMs)
            discard(handle)
            noSystemSession(nowMs: nowMs)
            return
        }
        let (active, times, record) = reads
        if active == workoutID {
            // F3-07c fix round 1 (3): only here is our failure the system's replacement.
            displaced = nil
            if let replaced, replaced != handle {
                log("replaced by recovered", replaced, nowMs: nowMs)
                if keptBuilders[workoutID] == replaced {
                    keptBuilders[workoutID] = nil
                    if replaced != ours { driver.releaseBuilder(replaced) }
                }
                if replaced == ours { discard(replaced) }
            }
            if let old = keptBuilders.removeValue(forKey: workoutID), old != handle {
                driver.releaseBuilder(old)
            }
            endedUnasked.remove(workoutID)
            finishWhenStarted = nil
            openWorkoutID = workoutID
            status.phase = .running(workoutID, handle)
            status.recovery = .recovered
            status.recovered = true
            status.sessionSinceMs = nowMs
            clearReadings()
            _ = prepareRecord(workoutID, nowMs: nowMs)
            sessionAttached(workoutID)
            setOwnsBuzz(running, nowMs: nowMs)
            return
        }
        guard let times, let finishedAtMs = times.finishedAtMs else {
            note("system's session named an unknown workout: discarded", nowMs: nowMs)
            discard(handle)
            noSystemSession(nowMs: nowMs)
            return
        }
        let saved = record?.saveState == .saved || unrecordedStates[workoutID] == .saved
        _ = prepareRecord(workoutID, nowMs: nowMs)
        let save = HealthSave(identity: .of(workoutID), startedAtMs: times.startedAtMs, finishedAtMs: finishedAtMs)
        knownSaves[workoutID] = save
        // It exists until it has ended: nothing starts and no recovery is asked before (S2).
        discarding.insert(handle)
        if savesInFlight.contains(workoutID) {
            waitingRecovered[workoutID] = (handle, save)
        } else {
            endRecovered(handle, workoutID, save, saved: saved, nowMs: nowMs)
        }
        noSystemSession(nowMs: nowMs)
    }

    /// F3-07c fix round 1 (2): the recovered session has already ended, so it is never attached
    /// and no end is waited for. Its builder saves the workout it names if that is finished and
    /// not saved, and stays for the finish if that is open. A builder already kept for the workout
    /// is used instead. True when a save of the named workout runs or waits.
    @discardableResult
    private func recoveredEnded(_ handle: SessionHandle, named: UUID?, nowMs: Int64) -> Bool {
        note("recovered session had already ended", nowMs: nowMs)
        guard let named else {
            letGo(handle)
            return false
        }
        let workoutID: UUID = named
        let reads: (UUID?, (startedAtMs: Int64, finishedAtMs: Int64?)?, HealthWorkoutRecord?)? = try? (
            read("active", { try store.activeWorkoutID() }),
            read("times", { try store.workoutTimes(workoutID: workoutID) }),
            read("record", { try store.healthWorkout(workoutID: workoutID) }))
        guard let (active, times, record) = reads else {
            // As a held session that ended: the next read decides (fix round 3, N6).
            if keep(handle, for: workoutID), heldRecovered == nil {
                heldRecovered = HeldRecovery(handle: handle, workoutID: workoutID, running: false, ended: true)
            }
            return false
        }
        if active == workoutID {
            if case .running(workoutID, _) = status.phase {
                letGo(handle)
            } else {
                keep(handle, for: workoutID)
            }
            return false
        }
        let saved = record?.saveState == .saved || unrecordedStates[workoutID] == .saved
        guard let times, let finishedAtMs = times.finishedAtMs, !saved else {
            letGo(handle)
            return false
        }
        _ = prepareRecord(workoutID, nowMs: nowMs)
        let save = HealthSave(identity: .of(workoutID), startedAtMs: times.startedAtMs, finishedAtMs: finishedAtMs)
        knownSaves[workoutID] = save
        keep(handle, for: workoutID)
        // S3: with a save in flight, the builder stays for `Try again`.
        guard savesInFlight.insert(workoutID).inserted else { return true }
        status.lastSaveWorkoutID = workoutID
        driver.saveWithBuilder(keptBuilders[workoutID] ?? handle, save)
        return true
    }

    /// Keeps an ended session's builder for its workout, unless one is kept already.
    @discardableResult
    private func keep(_ handle: SessionHandle, for workoutID: UUID) -> Bool {
        guard keptBuilders[workoutID] == nil else {
            letGo(handle)
            return false
        }
        keptBuilders[workoutID] = handle
        endedUnasked.insert(workoutID)
        return true
    }

    /// An ended session's builder that is not needed. While another is kept, this one may be the
    /// same session seen again, so nothing is discarded.
    private func letGo(_ handle: SessionHandle) {
        if keptBuilders.isEmpty {
            driver.releaseBuilder(handle)
        } else {
            driver.forgetBuilder(handle)
        }
    }

    /// Fix round 6 (2): the launch recovery answered with no session, but the system's call came
    /// while it was asking: a session may have come back since. One fresh recovery, still
    /// `.recovering`, so nothing starts meanwhile.
    private func askAgainForSystemCall() -> Bool {
        guard systemCallWhileRecovering else { return false }
        systemCallWhileRecovering = false
        driver.recoverSession()
        return true
    }

    /// The system's recovery call brought back nothing that replaces ours: a failure of ours
    /// meanwhile stands as reported, before any start is checked (F3-07c fix round 1, 3).
    private func noSystemSession(nowMs: Int64) {
        if let failure = displaced {
            displaced = nil
            noteError(failure.error, operation: failure.operation, workoutID: failure.workoutID, nowMs: nowMs)
            noteTakeover(failure.error, failure.handle, failure.workoutID, failedAtMs: failure.failedAtMs)
        }
        startOpenWorkout(nowMs: nowMs)
    }

    /// Fix round 6 (1): every path that settles `workoutID`'s save state (a save that finished,
    /// a start that did not run, a finish with no session) ends the recovered session that waited
    /// for it: saved with its builder unless the workout is saved by now, else discarded. It is
    /// never left collecting.
    private func endWaitingRecovered(_ workoutID: UUID, nowMs: Int64) {
        guard !savesInFlight.contains(workoutID),
              let waiting = waitingRecovered.removeValue(forKey: workoutID) else { return }
        endRecovered(waiting.handle, workoutID, waiting.save, saved: currentState(workoutID) == .saved, nowMs: nowMs)
    }

    /// Ends a recovered session of a finished workout: saved with its builder unless the
    /// workout is saved by now (before recovery, or by the save it waited for), then discarded.
    private func endRecovered(_ handle: SessionHandle, _ workoutID: UUID, _ save: HealthSave, saved: Bool, nowMs: Int64) {
        if saved {
            note("recovered session's workout already saved: discarded", nowMs: nowMs)
            driver.endSession(handle, save: nil)
            return
        }
        savesInFlight.insert(workoutID)
        status.lastSaveWorkoutID = workoutID
        driver.endSession(handle, save: save)
    }

    /// Fix round 3 (N6): a held session that ended while the store could not be read left its
    /// builder. Once the store reads, the workout it names is saved with it if finished and not
    /// saved; a saved or unknown workout's builder is released; an open one's stays for the finish.
    private func resolveEndedHeld(_ held: HeldRecovery, nowMs: Int64) {
        let times: (startedAtMs: Int64, finishedAtMs: Int64?)?
        let record: HealthWorkoutRecord?
        do {
            times = try read("times") { try store.workoutTimes(workoutID: held.workoutID) }
            record = try read("record") { try store.healthWorkout(workoutID: held.workoutID) }
        } catch {
            return
        }
        heldRecovered = nil
        guard keptBuilders[held.workoutID] == held.handle else { return }
        guard let times else {
            keptBuilders[held.workoutID] = nil
            driver.releaseBuilder(held.handle)
            return
        }
        guard let finishedAtMs = times.finishedAtMs else { return }
        if record?.saveState == .saved || unrecordedStates[held.workoutID] == .saved {
            keptBuilders[held.workoutID] = nil
            driver.releaseBuilder(held.handle)
            return
        }
        guard !savesInFlight.contains(held.workoutID) else { return }
        let save = HealthSave(identity: .of(held.workoutID), startedAtMs: times.startedAtMs, finishedAtMs: finishedAtMs)
        knownSaves[held.workoutID] = save
        _ = prepareRecord(held.workoutID, nowMs: nowMs)
        savesInFlight.insert(held.workoutID)
        status.lastSaveWorkoutID = held.workoutID
        driver.saveWithBuilder(held.handle, save)
    }

    // MARK: Reading

    /// The workout the attached session is for.
    public var currentWorkoutID: UUID? {
        switch status.phase {
        case .askingAccess(let id), .starting(let id, _), .running(let id, _): return id
        case .ending(let id, _): return id
        case .idle, .recovering: return nil
        }
    }

    /// The figures of `workoutID`'s session at its end, if this process saw it end.
    public func metrics(for workoutID: UUID) -> HealthWorkoutMetrics? {
        endMetrics[workoutID]
    }

    /// `workoutID`'s Health line for the summary: saving, saved, not saved with the reason, or nil
    /// when nothing is known of it (a workout finished before this build).
    public func healthState(for workoutID: UUID) -> HealthLineState? {
        if savesInFlight.contains(workoutID) || waitingRecovered[workoutID] != nil { return .saving }
        switch currentState(workoutID) {
        case nil: return nil
        case .saved?: return .saved
        case .notSaved(let reason)?: return .notSaved(reason)
        case .pending?:
            // Nothing is saving it now (a relaunch since, say): it is not saved yet.
            return retrySave(workoutID) == nil ? nil : .notSaved(SessionError.unfinished.message)
        }
    }

    // MARK: Helpers

    /// The save state the store holds, else one this process could not record.
    private func currentState(_ workoutID: UUID) -> HealthSaveState? {
        if let record = try? store.healthWorkout(workoutID: workoutID) {
            if record.saveState == .saved { return .saved }
            return unrecordedStates[workoutID] ?? record.saveState
        }
        return unrecordedStates[workoutID]
    }

    /// The save for a finished workout: from the store, else from memory.
    private func retrySave(_ workoutID: UUID) -> HealthSave? {
        if let record = try? store.healthWorkout(workoutID: workoutID), let save = Self.save(record) {
            return save
        }
        return knownSaves[workoutID]
    }

    /// The finished workout's save, from its Health record, else from the stored times read
    /// apart, else from memory and `nowMs` (the finish committed just before). The identity
    /// never changes (S3).
    private func saveFor(_ workoutID: UUID, nowMs: Int64) -> HealthSave {
        let save: HealthSave
        if let record = prepareRecord(workoutID, nowMs: nowMs), let stored = Self.save(record) {
            save = stored
        } else if let times = try? store.workoutTimes(workoutID: workoutID) {
            save = HealthSave(
                identity: .of(workoutID), startedAtMs: times.startedAtMs, finishedAtMs: times.finishedAtMs ?? nowMs)
        } else {
            save = HealthSave(identity: .of(workoutID), startedAtMs: startedAt[workoutID] ?? nowMs, finishedAtMs: nowMs)
        }
        knownSaves[workoutID] = save
        return save
    }

    private func notRunningError(_ workoutID: UUID) -> SessionError {
        if status.lastErrorWorkoutID == workoutID, let error = status.lastError {
            return SessionError(
                domain: error.domain, code: error.code, message: "The workout session had stopped: \(error.message)",
                isAnotherWorkout: error.isAnotherWorkout)
        }
        if status.access == .off { return .accessOff }
        return .noSession
    }

    /// Fix round 1, 11: only another workout session taking over blocks a new session for the
    /// workout in this process; any other failure lets a resume try again.
    private func noteError(_ error: SessionError, operation: String, workoutID: UUID, nowMs: Int64) {
        status.lastError = error
        status.lastErrorOperation = operation
        status.lastErrorWorkoutID = workoutID
        status.lastErrorAtMs = nowMs
        if error.isAnotherWorkout {
            takenOverWorkoutID = workoutID
        } else {
            failedWorkoutID = workoutID
        }
    }

    /// F3-07c fix round 1 (1): the session ended before it ran, with no error. Its builder holds
    /// nothing to keep. A finish that waited is settled; otherwise a resume tries again, or, if it
    /// was a restart after another workout session, only the button.
    private func startEnded(_ workoutID: UUID, _ handle: SessionHandle, nowMs: Int64) {
        status.phase = .idle
        endedWhileStarting.insert(handle)
        startingPaused.remove(handle)
        driver.releaseBuilder(handle)
        failedWorkoutID = workoutID
        note("session ended before it ran", nowMs: nowMs)
        if restart?.workoutID == workoutID {
            restart = nil
            takenOverWorkoutID = workoutID
        }
        startDidNotRun(workoutID, nowMs: nowMs)
    }

    /// The session's start or failure did not leave it running: a finish that waited for it is
    /// done without it, with a builder an earlier session left if there is one (partial 10).
    private func startDidNotRun(_ workoutID: UUID, nowMs: Int64) {
        guard finishWhenStarted == workoutID else { return }
        finishWhenStarted = nil
        savesInFlight.remove(workoutID)
        finishWithoutSession(workoutID, saveFor(workoutID, nowMs: nowMs), nowMs: nowMs)
        // F3-07b: a workout started meanwhile waited for this session. `workoutID` is finished, so the
        // open one is another. After `failed` the phase is still ending, and `ended` checks again.
        startOpenWorkout(nowMs: nowMs)
    }

    private struct ReadFailed: Error {}

    /// Fix round 5 (2): the session's number in this process, from 1.
    private var numbers: [SessionHandle: Int] = [:]

    private func log(_ event: String, _ handle: SessionHandle?, nowMs: Int64) {
        var number = 0
        if let handle {
            number = numbers[handle] ?? numbers.count + 1
            numbers[handle] = number
        }
        status.sessionLog.append(SessionLogEntry(number: number, event: event, atMs: nowMs))
        if status.sessionLog.count > WorkoutSessionStatus.logLimit {
            status.sessionLog.removeFirst(status.sessionLog.count - WorkoutSessionStatus.logLimit)
        }
    }

    /// The driver's reports that change a session: started, failed (with the code), ended,
    /// recovered, and recovery's answer.
    private func logReport(_ event: WorkoutSessionEvent, nowMs: Int64) {
        switch event {
        case .started(let handle): log("started", handle, nowMs: nowMs)
        case .startFailed(let handle, let error): log("start failed \(error.codeText)", handle, nowMs: nowMs)
        case .failed(let handle, let error): log("failed \(error.codeText)", handle, nowMs: nowMs)
        case .ended(let handle): log("ended", handle, nowMs: nowMs)
        case .recovered(let handle, _, let running): log(running ? "recovered" : "recovered, not running", handle, nowMs: nowMs)
        case .recoveredEnded(let handle, _): log("recovered, already ended", handle, nowMs: nowMs)
        case .nothingToRecover: log("recovery: none", nil, nowMs: nowMs)
        case .recoveryFailed(let error): log("recovery failed \(error.codeText)", nil, nowMs: nowMs)
        default: break
        }
    }

    /// A store read that decides recovery; it fails while `readsFail` says so (tests).
    private func read<T>(_ name: String, _ body: () throws -> T) throws -> T {
        if readsFail(name) { throw ReadFailed() }
        return try body()
    }

    /// Tells the rest buzz who owns it, on a change only (fix round 2, 6).
    private func setOwnsBuzz(_ owns: Bool, nowMs: Int64) {
        guard ownsBuzz != owns else { return }
        ownsBuzz = owns
        onRunningChanged?(owns, nowMs)
    }

    /// Fix round 2 (partial 7): records the saves the store could not hold, once it can; a save
    /// still not recorded stays in memory and in `unrecordedSaves`.
    private func recordUnrecordedSaves(nowMs: Int64) {
        let waiting = unrecordedSaves.load()
        guard !waiting.isEmpty else { return }
        var left: [UUID] = []
        for workoutID in waiting {
            do {
                _ = try store.prepareHealthWorkout(workoutID: workoutID, nowMs: nowMs)
                _ = try store.recordHealthSave(workoutID: workoutID, state: .saved, nowMs: nowMs)
                unrecordedStates[workoutID] = nil
            } catch {
                unrecordedStates[workoutID] = .saved
                left.append(workoutID)
            }
        }
        unrecordedSaves.save(left)
        status.recordProblem = !left.isEmpty
    }

    private func note(_ what: String, nowMs: Int64) {
        status.lastSystemEvent = what
        status.lastSystemEventAtMs = nowMs
    }

    /// Ends a session unsaved; it counts as existing until the driver reports it ended (S2).
    private func discard(_ handle: SessionHandle) {
        discarding.insert(handle)
        driver.endSession(handle, save: nil)
    }

    private func clearReadings() {
        status.heartRate = nil
        status.activeKilocalories = nil
    }

    /// The record of `workoutID`, created if needed. A store failure is shown in Diagnostics and
    /// never touches the workout.
    private func prepareRecord(_ workoutID: UUID, nowMs: Int64) -> HealthWorkoutRecord? {
        do {
            let record = try store.prepareHealthWorkout(workoutID: workoutID, nowMs: nowMs)
            status.recordProblem = false
            recordUnrecordedSaves(nowMs: nowMs)
            return record
        } catch {
            status.recordProblem = true
            return nil
        }
    }

    private func storeSaveState(_ workoutID: UUID, _ state: HealthSaveState, nowMs: Int64) {
        defer { endWaitingRecovered(workoutID, nowMs: nowMs) }
        status.lastSaveWorkoutID = workoutID
        do {
            let stored = try store.recordHealthSave(workoutID: workoutID, state: state, nowMs: nowMs)
            status.lastSaveState = stored.saveState
            status.recordProblem = false
            unrecordedStates[workoutID] = nil
            unrecordedSaves.save(unrecordedSaves.load().filter { $0 != workoutID })
            recordUnrecordedSaves(nowMs: nowMs)
        } catch {
            // Fix round 1, 7: held in memory, so the summary and "Try Health again" still work.
            status.lastSaveState = state
            status.recordProblem = true
            if unrecordedStates[workoutID] != .saved {
                unrecordedStates[workoutID] = state
            }
            // Fix round 2 (partial 7): a save Health made is recorded later, also after a relaunch.
            if state == .saved, !unrecordedSaves.load().contains(workoutID) {
                unrecordedSaves.save(unrecordedSaves.load() + [workoutID])
            }
        }
    }

    /// The save of a finished workout, from the stored start and finish (S1); nil while open.
    static func save(_ record: HealthWorkoutRecord) -> HealthSave? {
        guard let finishedAtMs = record.finishedAtMs else { return nil }
        return HealthSave(
            identity: HealthWorkoutIdentity(record), startedAtMs: record.startedAtMs, finishedAtMs: finishedAtMs)
    }
}

/// The summary's Health line (W9).
public enum HealthLineState: Equatable, Sendable {
    case saving
    case saved
    case notSaved(String)
}
