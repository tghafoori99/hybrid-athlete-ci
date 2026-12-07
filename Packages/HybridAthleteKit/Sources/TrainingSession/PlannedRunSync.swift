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
    /// Per Health UUID of a run, the plan it was started from. Runs without one are left out.
    func plans(of runIDs: [UUID]) async throws -> [UUID: UUID]
}

public enum PlannedRunOutcome: Equatable, Sendable {
    /// The switch was never turned on: Apple was asked nothing.
    case neverOn
    /// Another sync is under way; it does one more pass.
    case busy
    /// A read showed exactly these runs in the Workout app. Empty when the switch is off or there is no block.
    case done(Set<UUID>)
    /// Apple did not add or remove everything. These runs are there as wanted.
    case partly(Set<UUID>)
    /// The switch is on, but Apple does not allow it. Nothing was changed.
    case notAllowed(PlannedRunAccess)
    /// The store could not be read or written. The wanted runs that the last read in this sync showed; nil when Apple
    /// was not read, and so nothing was changed.
    case failed(Set<UUID>?)
}

/// Makes what Apple holds exactly what the block asks for, one sync at a time.
public actor PlannedRunSyncer {
    private let store: AppDatabase
    private let scheduler: any PlannedRunScheduler
    private let timeZone: @Sendable () -> TimeZone
    private let nowMs: @Sendable () -> Int64
    private var isSyncing = false
    private var isRequested = false
    /// The wanted runs that the last read in this sync showed.
    private var confirmed: Set<UUID>?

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
        if access == .allowed { try store.turnPlannedRuns(on: true) }
        return access
    }

    /// Stores it at once, without waiting for Apple. The next `sync` takes every entry out.
    public nonisolated func turnOff() throws {
        try store.turnPlannedRuns(on: false)
    }

    /// What a pass works from. If any of it changed, the pass was overtaken.
    private struct Target: Equatable {
        let isOn: Bool
        let read: BlockStoreRead
        let today: TrainingDay
        let timeZone: TimeZone
    }

    /// Nil when the switch was never turned on.
    private func load() throws -> Target? {
        guard let isOn = try store.plannedRunsAreOn() else { return nil }
        let now = nowMs()
        let zone = timeZone()
        return Target(
            isOn: isOn, read: try store.trainingBlocks(timeZone: zone, nowMs: now),
            today: TrainingDay(now, timeZone: zone), timeZone: zone)
    }

    /// Safe to call at any time and any number of times. Calls during a sync make it do one more pass together:
    /// Apple may have something new for them.
    public func sync() async -> PlannedRunOutcome {
        guard !isSyncing else {
            isRequested = true
            return .busy
        }
        isSyncing = true
        defer { isSyncing = false }
        confirmed = nil
        var outcome = await run()
        while isRequested { outcome = await run() }
        return outcome
    }

    /// One pass, and another one each time it was overtaken.
    private func run() async -> PlannedRunOutcome {
        do {
            var target: Target?
            var outcome: PlannedRunOutcome?
            repeat {
                isRequested = false
                target = try load()
                guard let target else { return .neverOn }
                outcome = try await pass(target)
            } while try outcome == nil || load() != target
            return outcome ?? .failed(confirmed)
        } catch {
            return .failed(confirmed)
        }
    }

    /// Nil when it has to start over: it was overtaken, or it stored links. After each wait for Apple it looks
    /// again before it writes anything.
    private func pass(_ target: Target) async throws -> PlannedRunOutcome? {
        var wanted: [PlannedRun] = []
        // Without a running block there is only something to take out.
        if target.isOn, let block = target.read.active(on: target.today) {
            let access = await scheduler.access()
            guard try load() == target else { return nil }
            guard access == .allowed else { return .notAllowed(access) }
            // First: a run that is linked to its plan decides what is still to do. Apple may have the link later
            // than the run, so it is asked again each time; without an answer the block's rules go on as they are.
            let runs = target.read.runsWithoutPlan(today: target.today, timeZone: target.timeZone)
            if !runs.isEmpty, let plans = try? await scheduler.plans(of: runs), !plans.isEmpty {
                guard try load() == target else { return nil }
                // Otherwise none is of use, and the pass goes on.
                if try store.recordRunPlans(plans, while: block) { return nil }
            }
            wanted = target.read.plannedRuns(today: target.today, timeZone: target.timeZone, limit: scheduler.limit)
        }
        var changes = await compare(wanted, target)
        if !changes.remove.isEmpty {
            for entry in changes.remove {
                guard try load() == target else { return nil }
                await entry.remove()
            }
            changes = await compare(wanted, target)
        }
        if !changes.add.isEmpty {
            for run in changes.add {
                guard try load() == target else { return nil }
                await scheduler.schedule(run)
            }
            changes = await compare(wanted, target)
        }
        return changes.remove.isEmpty && changes.add.isEmpty ? .done(changes.kept) : .partly(changes.kept)
    }

    private func compare(_ wanted: [PlannedRun], _ target: Target) async -> PlannedRunChanges {
        let changes = PlannedRunChanges(held: await scheduler.held(), wanted: wanted, timeZone: target.timeZone)
        confirmed = changes.kept
        return changes
    }
}

/// `Runs on the watch` and the marks on the rows, as values.
public struct PlannedRunsSwitch: Equatable, Sendable {
    public static let title = "Runs on the watch"
    public static let refused = "Not allowed. Allow it for Hybrid in Settings."
    public static let notAsked = "Not allowed yet. Turn it off and on again."
    public static let stillThere = "Some runs are still on the watch."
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
        guard isOn else {
            if case .partly = outcome { line = Self.stillThere }
            if case .done = outcome, line == Self.stillThere { line = nil }
            return
        }
        switch outcome {
        case .done(let plans), .partly(let plans):
            onWatch = plans
            line = nil
        case .notAllowed(let access):
            onWatch = []
            line = Self.line(access)
        case .failed(let confirmed):
            if let confirmed { onWatch.formIntersection(confirmed) }
        case .neverOn, .busy:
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
