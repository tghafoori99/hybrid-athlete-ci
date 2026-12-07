import SwiftUI
import TrainingSession
import TrainingStore

/// F4-03: the BJJ screens' state. One read of the phone's own store (`bjjSessions`), taken again after
/// every save and delete. What may be saved is decided by the package's `BJJDraft`.
@MainActor
final class BJJModel: ObservableObject {
    static let shared = BJJModel()

    /// Nil when the store could not be read: the screens then say so, never stale numbers.
    @Published private(set) var sessions: [BJJSession]?

    private let store: AppDatabase?

    private init() {
        store = ProbeModel.shared.store
        reload()
    }

    func save(_ draft: BJJDraft) -> BJJSaveOutcome {
        let outcome = draft.save(to: store)
        reload()
        return outcome
    }

    /// Whether the session is deleted now.
    func delete(_ sessionID: UUID) -> Bool {
        guard let store else { return false }
        do {
            try store.deleteBJJSession(sessionID)
        } catch {
            return false
        }
        reload()
        return true
    }

    private func reload() {
        let next = try? store?.bjjSessions()
        if next != sessions { sessions = next }
    }
}
