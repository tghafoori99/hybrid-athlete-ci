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
    /// UI2-2: per library workout, when it was last trained, for its tile. Nil until read and when the read failed:
    /// the tiles then say the day is not known, never "not trained yet".
    @Published private(set) var lastTrained: [UUID: Int64]?
    /// What `lastTrained` was read for: it is read again only when the training changed, not on every refresh.
    private var lastTrainedKey: LastTrainedKey?

    private init() {
        ProbeModel.shared.addListener { [weak self] in self?.reload() }
        reload()
    }

    func reload() {
        let next = try? ProbeModel.shared.store?.planLibrary()
        if next != library { library = next }
    }

    /// Reads the last days again when `key` changed: it changes exactly when a workout starts, finishes or gets or loses
    /// its logged sets, whatever the clocks did. A failed read leaves nil and is tried again at the next change.
    func readLastTrained(for key: LastTrainedKey?) {
        if lastTrained != nil, lastTrainedKey == key { return }
        let trained = try? ProbeModel.shared.store?.lastTrainedWorkouts()
        lastTrainedKey = key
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
