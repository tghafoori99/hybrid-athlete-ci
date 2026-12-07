import SwiftUI
import TrainingSession
import TrainingStore

/// F4-04: the effort of finished workouts and runs. One read of the phone's own store (`sessionEfforts`),
/// taken again after every tap, when Progress appears and when the app comes to the front. What a tap
/// stores is decided by the package.
@MainActor
final class EffortModel: ObservableObject {
    static let shared = EffortModel()

    /// Nil when the store could not be read: the screens then say so.
    @Published private(set) var efforts: SessionEfforts?

    private let store: AppDatabase?

    private init() {
        store = ProbeModel.shared.store
        refresh()
    }

    /// A tap on one of the ten targets.
    func tap(_ value: Int64, _ subject: EffortSubject) -> EffortOutcome {
        let outcome = PhoneEffort.make(subject, efforts: efforts).tap(value, subject, on: store)
        refresh()
        // An import stored recordings that the screen does not show yet.
        if outcome == .runChanged { RunsModel.shared.reload() }
        return outcome
    }

    func refresh() {
        let next = try? store?.sessionEfforts()
        if next != efforts { efforts = next }
    }
}
