import SwiftUI
import TrainingSession
import TrainingStore

/// What the block sheet opens with: the set-up of a new block, a change to the current one, or a suggestion.
enum BlockSheet: Identifiable {
    case setup(PhoneBlockSetup)
    case edit(BlockEditor)
    case suggestion(PhoneSuggestion)

    var id: UUID {
        switch self {
        case .setup(let setup): return setup.id
        case .edit(let editor): return editor.id
        case .suggestion(let shown): return shown.id
        }
    }
}

/// F5-01: the training block's state: one read of the phone's own store (`trainingBlocks`), taken again
/// whenever the store, the runs or the BJJ sessions may have changed. Done and missed are worked out from it
/// by the package. Only `approve` and `end` store anything.
@MainActor
final class BlockModel: ObservableObject {
    static let shared = BlockModel()

    /// Nil when the store could not be read: the screens then say so.
    @Published private(set) var read: BlockStoreRead?
    /// `BlockSheetHost` shows it above the tabs, so no screen that goes away takes a draft along.
    @Published var sheet: BlockSheet?
    /// F4-05: `Runs on the watch`, and which runs the Workout app holds.
    @Published private(set) var plannedRuns: PlannedRunsSwitch
    /// F5-02: the suggestion and the marks. Nil without an active block.
    @Published private(set) var latestSuggestions: PhoneSuggestions?
    private let syncer: PlannedRunSyncer?

    private init() {
        let store = ProbeModel.shared.store
        let isOn = try? store?.plannedRunsAreOn()
        plannedRuns = PlannedRunsSwitch(isOn: isOn ?? false)
        syncer = store.map { store in PlannedRunSyncer(store: store, scheduler: WorkoutAppScheduler()) }
        ProbeModel.shared.addListener { [weak self] in self?.reload() }
        reload()
    }

    func reload() {
        let next = try? ProbeModel.shared.store?.trainingBlocks()
        if next != read {
            read = next
            // F4-05: approved, changed or ended, or something was trained.
            syncRuns()
        }
        // F5-02: made again each time, because the time is one of the facts.
        let facts = try? ProbeModel.shared.store?.blockFacts()
        latestSuggestions = facts.map { facts in PhoneSuggestions(facts) }
        ReviewModel.shared.reload()
    }

    /// The active block as of `model`'s time.
    func block(_ model: PhoneModel) -> PhoneBlock? {
        guard let read else { return nil }
        return PhoneBlock.make(
            read, library: PlanModel.shared.library, onWatch: plannedRuns.onWatch, nowMs: model.nowMs,
            clock: model.clock)
    }

    func openSetup() {
        guard let read else { return }
        let nowMs = WallClock.nowMs()
        ReviewModel.shared.readReminder(nowMs: nowMs)
        sheet = .setup(PhoneBlockSetup(read, runs: RunsModel.shared.runs, nowMs: nowMs))
    }

    func openEditor() {
        let nowMs = WallClock.nowMs()
        guard let library = PlanModel.shared.library,
              let block = read?.active(on: TrainingDay(nowMs, timeZone: .current)),
              let editor = BlockEditor(editing: block, library: library, nowMs: nowMs)
        else { return }
        sheet = .edit(editor)
    }

    func approve(_ editor: BlockEditor) -> BlockApproveOutcome {
        committed(editor.approve(to: ProbeModel.shared.store))
    }

    /// Also after a change that the coach proposed (F5-04a).
    func committed(_ outcome: BlockApproveOutcome) -> BlockApproveOutcome {
        // New workouts reach the watch as after any other edit of the library.
        if outcome == .approved { ProbeModel.shared.commandCommitted() }
        reload()
        return outcome
    }

    func end(_ blockID: UUID) -> BlockEndOutcome {
        let outcome = BlockEndOutcome.end(blockID, on: ProbeModel.shared.store)
        reload()
        return outcome
    }

    // MARK: F5-02

    /// As of `model`'s time: nothing is shown that was made for another day.
    func suggestions(_ model: PhoneModel) -> PhoneSuggestions? {
        guard let latest = latestSuggestions,
              latest.isCurrent(nowMs: model.nowMs, timeZone: model.clock.calendar.timeZone)
        else { return nil }
        return latest
    }

    /// Nothing is stored before `Approve` or `Not now`.
    func open(_ shown: PhoneSuggestion) { sheet = .suggestion(shown) }

    func approve(_ shown: PhoneSuggestion) -> BlockApproveOutcome {
        committed(shown.approve(to: ProbeModel.shared.store))
    }

    func decline(_ shown: PhoneSuggestion) -> String? {
        let problem = shown.decline(on: ProbeModel.shared.store)
        reload()
        return problem
    }

    func mark(_ day: TrainingDay, as mark: BlockDayMark?) -> String? {
        let problem = PhoneSuggestions.mark(day, as: mark, on: ProbeModel.shared.store)
        reload()
        return problem
    }

    // MARK: F4-05

    /// Brings the Workout app in step with the block. No screen waits for it. Does nothing until the switch was
    /// turned on once.
    func syncRuns() {
        guard let syncer else { return }
        Task { @MainActor in
            let outcome = await syncer.sync()
            var next = plannedRuns
            next.synced(outcome)
            if next != plannedRuns { plannedRuns = next }
            // A run may be linked to its plan now. `reload` syncs again only if that changed something.
            if outcome != .neverOn, outcome != .busy { reload() }
        }
    }

    /// The only call that can show Apple's question.
    func turnRuns(on isOn: Bool) {
        guard let syncer, !plannedRuns.isAsking else { return }
        guard isOn else {
            plannedRuns.turnedOff(isSaved: (try? syncer.turnOff()) != nil)
            syncRuns()
            return
        }
        plannedRuns.ask()
        Task { @MainActor in
            let access = try? await syncer.turnOn()
            plannedRuns.answered(access)
            syncRuns()
        }
    }
}
