import SwiftUI
import TrainingSession
import TrainingStore

/// F4-01: the run screens' state. One read of the phone's own store (`healthRunsRead`), taken again
/// after every import and every answer; what to import is decided by the package's `RunImporter`.
@MainActor
final class RunsModel: ObservableObject {
    static let shared = RunsModel()

    /// Nil when the store could not be read: the screens then say so, never stale numbers.
    @Published private(set) var runs: PhoneRuns?
    @Published private(set) var isWorking = false
    /// Why the last import stopped, without health values. Nil after one that reached its end.
    @Published private(set) var failure: String?
    /// The owner's last answer about a duplicate was not saved.
    @Published private(set) var choiceFailed = false

    private let store: AppDatabase?
    private let importer: RunImporter?

    private init() {
        let store = ProbeModel.shared.store
        self.store = store
        importer = store.map { store in RunImporter(store: store, source: HealthRunReader()) }
        reload()
    }

    /// The app came to the front: read what changed in Health. Does nothing until runs are connected.
    func appBecameActive() {
        run { importer in await importer.importRuns() }
    }

    /// The only call that can show Health's question.
    func connect() {
        run { importer in await importer.connect() }
    }

    func readEverythingAgain() {
        run { importer in await importer.importRuns(everything: true) }
    }

    func settle(_ pair: RunPair, as decision: RunPairDecision) {
        do {
            try store?.settleRunPair(pair, as: decision)
            choiceFailed = false
        } catch {
            choiceFailed = true
        }
        reload()
    }

    private func run(_ work: @escaping @Sendable (RunImporter) async -> RunImportOutcome) {
        guard let importer, !isWorking else { return }
        isWorking = true
        Task { @MainActor in
            let outcome = await work(importer)
            isWorking = false
            switch outcome {
            case .done: failure = nil
            case .failed(let reason): failure = reason
            case .notConnected, .busy: break
            }
            reload()
        }
    }

    /// Reads the store again; imports nothing. F4-04: also the way back from a read that failed.
    func reload() {
        let next = (try? store?.healthRunsRead()).map { read in PhoneRuns(read) }
        if next != runs { runs = next }
        // F5-01: a run can fulfil a planned one.
        BlockModel.shared.reload()
    }
}
