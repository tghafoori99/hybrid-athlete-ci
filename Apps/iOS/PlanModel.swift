import SwiftUI
import TrainingSession
import TrainingStore

/// F3-02: the Plan tab's state: one read of the library, reloaded whenever the store or the link may
/// have changed, and one way to run an edit. Every rule and every refusal is the store's.
@MainActor
final class PlanModel: ObservableObject {
    static let shared = PlanModel()

    /// Nil when the store could not be read.
    @Published private(set) var library: PlanLibrary?
    /// UI2-2: per library workout, when it was last trained, for its tile. Nil until read, when the read failed and
    /// while the training read fails: the tiles then say the day is not known, never "not trained yet" or an old day.
    @Published private(set) var lastTrained: [UUID: Int64]?
    /// Read again only when the workouts that count changed (`LastTrainedKey`), not on every refresh.
    private var lastTrainedCache = LastTrainedCache()

    private init() {
        ProbeModel.shared.addListener { [weak self] in self?.reload() }
        reload()
    }

    func reload() {
        let next = try? ProbeModel.shared.store?.planLibrary()
        if next != library { library = next }
    }

    /// Reads the last days again when `key` changed: it changes exactly when a workout that counts finishes, or loses
    /// its last set, whatever the clocks did. Nil key, because the training read failed: nothing is known and no day
    /// is kept. A failed read leaves nil and is tried again when the screen next asks.
    func readLastTrained(for key: LastTrainedKey?) {
        let store = ProbeModel.shared.store
        lastTrainedCache.update(for: key) {
            guard let store else { throw StoreError.storage("The store did not open.") }
            return try store.lastTrainedWorkouts()
        }
        let trained = lastTrainedCache.days
        if trained != lastTrained { lastTrained = trained }
    }

    /// Runs one edit. Nil once it committed, and the plan is then offered to the watch; otherwise
    /// the short reason, with nothing stored.
    func edit(_ change: (AppDatabase) throws -> Void) -> String? {
        guard let store = ProbeModel.shared.store else { return "The store did not open." }
        do {
            try change(store)
        } catch {
            return PlanWords.reason(error)
        }
        ProbeModel.shared.commandCommitted()
        reload()
        return nil
    }
}

extension View {
    /// Shows why an edit was refused.
    func refusal(_ reason: Binding<String?>) -> some View {
        alert(
            reason.wrappedValue ?? "",
            isPresented: Binding(get: { reason.wrappedValue != nil }, set: { shown in if !shown { reason.wrappedValue = nil } })
        ) {
            Button("OK", role: .cancel) {}
        }
    }

    /// Asks for one name.
    func nameQuestion(_ title: String, isPresented: Binding<Bool>, name: Binding<String>, save: @escaping () -> Void) -> some View {
        alert(title, isPresented: isPresented) {
            TextField("Name", text: name)
            Button("Save", action: save)
            Button("Cancel", role: .cancel) {}
        }
    }

    func planList() -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
    }
}
