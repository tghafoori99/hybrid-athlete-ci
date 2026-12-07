import SwiftUI
import TrainingSession
import TrainingStore

/// What the block sheet opens with: the set-up of a new block, or a change to the current one.
enum BlockSheet: Identifiable {
    case setup(PhoneBlockSetup)
    case edit(BlockEditor)

    var id: UUID {
        switch self {
        case .setup(let setup): return setup.id
        case .edit(let editor): return editor.id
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

    private init() {
        ProbeModel.shared.addListener { [weak self] in self?.reload() }
        reload()
    }

    func reload() {
        let next = try? ProbeModel.shared.store?.trainingBlocks()
        if next != read { read = next }
    }

    /// The active block as of `model`'s time.
    func block(_ model: PhoneModel) -> PhoneBlock? {
        guard let read else { return nil }
        return PhoneBlock.make(read, library: PlanModel.shared.library, nowMs: model.nowMs, clock: model.clock)
    }

    func openSetup() {
        guard let read else { return }
        sheet = .setup(PhoneBlockSetup(read, runs: RunsModel.shared.runs, nowMs: WallClock.nowMs()))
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
        let outcome = editor.approve(to: ProbeModel.shared.store)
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
}
