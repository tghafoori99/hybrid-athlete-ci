import Foundation
import TrainingStore

// F4-05: keeps the Workout app in step with the block. When to ask, what to add and remove and what a refusal
// means are decided here and host-tested with a fake; the iPhone's adapter only talks to WorkoutKit.

public enum PlannedRunAccess: Equatable, Sendable {
    case allowed
    case refused
    /// Apple's question was not answered on this phone yet.
    case notAsked
    /// This device cannot schedule workouts.
    case unavailable
}

/// The Workout app, as the syncer needs it. It sees and touches only the entries of this app. Apple reports no
/// error for an entry that was not added or removed: only what it holds afterwards shows it.
public protocol PlannedRunScheduler: Sendable {
    /// The most entries Apple takes from one app.
    var limit: Int { get }
    /// Asks the owner nothing.
    func access() async -> PlannedRunAccess
    /// Shows Apple's question if it was not answered yet.
    func requestAccess() async -> PlannedRunAccess
    func held() async -> [HeldRun]
    func schedule(_ run: PlannedRun) async
    func remove(_ entry: HeldRun) async
    /// Per Health UUID of a run, the plan it was started from. Runs without one are left out.
    func plans(of runIDs: [UUID]) async throws -> [UUID: UUID]
}

public enum PlannedRunOutcome: Equatable, Sendable {
    /// The switch was never turned on: Apple was asked nothing.
    case neverOn
    /// Another sync is under way; it starts over for this one.
    case busy
    /// The wanted runs that the Workout app holds. Empty when the switch is off.
    case done(Set<UUID>)
    /// The switch is on, but Apple does not allow it. Nothing was changed.
    case notAllowed(PlannedRunAccess)
    /// The store could not be read or written.
    case failed
}

/// Makes what Apple holds exactly what the block asks for, one sync at a time.
public actor PlannedRunSyncer {
    private let store: AppDatabase
    private let scheduler: any PlannedRunScheduler
    private let timeZone: @Sendable () -> TimeZone
    private let nowMs: @Sendable () -> Int64
    private var isSyncing = false
    private var isStale = false

    public init(
        store: AppDatabase, scheduler: any PlannedRunScheduler,
        timeZone: @escaping @Sendable () -> TimeZone = { .current },
        nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() }
    ) {
        self.store = store
        self.scheduler = scheduler
        self.timeZone = timeZone
        self.nowMs = nowMs
    }

    /// The only call that can show Apple's question. Stores the switch only when it was allowed, and schedules
    /// nothing: `sync` comes after it.
    public func turnOn() async throws -> PlannedRunAccess {
        let access = await scheduler.requestAccess()
        if access == .allowed { try store.turnPlannedRuns(on: true, nowMs: nowMs()) }
        return access
    }

    /// Stores it at once, without waiting for Apple. The next `sync` takes every entry out.
    public nonisolated func turnOff() throws {
        try store.turnPlannedRuns(on: false)
    }

    /// Safe to call at any time and any number of times.
    public func sync() async -> PlannedRunOutcome {
        guard !isSyncing else {
            isStale = true
            return .busy
        }
        isSyncing = true
        defer { isSyncing = false }
        var outcome = PlannedRunOutcome.failed
        repeat {
            isStale = false
            outcome = await syncOnce()
        } while isStale
        return outcome
    }

    private func syncOnce() async -> PlannedRunOutcome {
        do {
            guard let setting = try store.plannedRunSetting() else { return .neverOn }
            var wanted: [PlannedRun] = []
            if setting.isOn {
                let access = await scheduler.access()
                guard access == .allowed else { return .notAllowed(access) }
                // First: a run that is linked to its plan decides what is still to do.
                try await readPlans(since: setting.firstOnAtMs)
                let now = nowMs()
                let zone = timeZone()
                wanted = try store.trainingBlocks(timeZone: zone, nowMs: now)
                    .plannedRuns(today: TrainingDay(now, timeZone: zone), timeZone: zone, limit: scheduler.limit)
            }
            let changes = PlannedRunChanges(held: await scheduler.held(), wanted: wanted)
            for entry in changes.remove { await scheduler.remove(entry) }
            for run in changes.add { await scheduler.schedule(run) }
            guard !wanted.isEmpty else { return .done([]) }
            let held = Set(await scheduler.held().map { entry -> UUID in entry.planID })
            return .done(held.intersection(wanted.map { run -> UUID in run.id }))
        } catch {
            return .failed
        }
    }

    /// Asks again for recent runs without a known plan: Apple may have it later than the run. Without an answer
    /// the rules of the block go on as they are.
    private func readPlans(since firstOnAtMs: Int64) async throws {
        let recentMs = nowMs() - Int64(BlockStoreRead.plannedRunDays) * 86_400_000
        let runs = try store.runsWithoutPlan(sinceMs: max(firstOnAtMs, recentMs))
        guard !runs.isEmpty, let plans = try? await scheduler.plans(of: runs), !plans.isEmpty else { return }
        try store.recordRunPlans(plans, nowMs: nowMs())
    }
}

/// `Runs on the watch` and the marks on the rows, as values.
public struct PlannedRunsSwitch: Equatable, Sendable {
    public static let title = "Runs on the watch"
    public static let refused = "Not allowed. Allow it for Hybrid in Settings."
    public static let notAsked = "Not allowed yet. Turn it off and on again."
    public static let unavailable = "Not available on this iPhone."

    public private(set) var isOn: Bool
    /// Apple's question is on screen.
    public private(set) var isAsking = false
    /// The plans the Workout app held after the last sync.
    public private(set) var onWatch: Set<UUID> = []
    /// One short line under the switch, if there is something to say.
    public private(set) var line: String?

    public init(isOn: Bool) {
        self.isOn = isOn
    }

    public mutating func ask() {
        isAsking = true
        line = nil
    }

    /// Nil: the switch could not be stored.
    public mutating func answered(_ access: PlannedRunAccess?) {
        isAsking = false
        isOn = access == .allowed
        if let access {
            line = Self.line(access)
        } else {
            line = BlockText.notSaved
        }
    }

    public mutating func turnedOff(isSaved: Bool) {
        guard isSaved else {
            line = BlockText.notSaved
            return
        }
        isOn = false
        onWatch = []
        line = nil
    }

    public mutating func synced(_ outcome: PlannedRunOutcome) {
        guard isOn else { return }
        switch outcome {
        case .done(let plans):
            onWatch = plans
            line = nil
        case .notAllowed(let access):
            onWatch = []
            line = Self.line(access)
        case .neverOn, .busy, .failed:
            break
        }
    }

    private static func line(_ access: PlannedRunAccess) -> String? {
        switch access {
        case .allowed: return nil
        case .refused: return refused
        case .notAsked: return notAsked
        case .unavailable: return unavailable
        }
    }
}
