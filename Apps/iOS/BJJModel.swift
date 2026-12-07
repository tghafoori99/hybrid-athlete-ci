import SwiftUI
import TrainingSession
import TrainingStore

/// F4-03: the BJJ screens' state. One read of the phone's own store (`bjjSessions`), taken again after
/// every save and delete, when History appears and when the app comes to the front. What may be saved
/// or deleted is decided by the package.
@MainActor
final class BJJModel: ObservableObject {
    static let shared = BJJModel()

    /// Nil when the store could not be read: the screens then say so, never stale numbers.
    @Published private(set) var sessions: [BJJSession]?
    /// The sheet on screen, for a new session or an edit. `BJJSheetHost` shows it above the tabs, so no
    /// screen that a failed read takes away can take it along.
    @Published var draft: BJJDraft?

    private let store: AppDatabase?

    private init() {
        store = ProbeModel.shared.store
        refresh()
    }

    func save(_ draft: BJJDraft) -> BJJSaveOutcome {
        let outcome = draft.save(to: store)
        refresh()
        // History puts the session in its week as of now.
        PhoneModel.shared.refreshTime()
        return outcome
    }

    func delete(_ deletion: BJJDeletion) -> BJJDeleteOutcome {
        let outcome = deletion.confirm(on: store)
        refresh()
        return outcome
    }

    /// Reads the sessions again: the way back from a read that failed.
    func refresh() {
        let next = try? store?.bjjSessions()
        if next != sessions { sessions = next }
        // F5-01: a session can fulfil a planned one.
        BlockModel.shared.reload()
    }
}
