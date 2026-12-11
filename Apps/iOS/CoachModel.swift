import Foundation
import SwiftUI
import TrainingCoach
import TrainingSession
import TrainingStore

/// F5-04a: the Coach tab's state. What can be asked, sent and shown is decided in the package: this forwards taps and
/// runs one question at a time, off the main actor.
@MainActor
final class CoachModel: ObservableObject {
    /// Nil without a provider: then there is no tab, and nothing of the coach is read or stored.
    static let shared: CoachModel? = make()

    @Published var screen: CoachScreen
    /// Why the last tap changed nothing.
    @Published var problem: String?
    /// UI2-5 fix round 1: the summaries screen is on top and shows `problem` itself, so the tab under it does not.
    @Published var showsSummaries = false
    private let desk: CoachDesk
    private var asking: Task<Void, Never>?

    private static func make() -> CoachModel? {
        guard let provider = CoachSource.provider(),
              let support = try? FileManager.default.url(
                  for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return nil }
        // F5-04c: the second consent only in a build that offers it.
        let access = CoachAccess(
            support: support, vault: KeychainCoachVault(), offersSummaries: CoachSummaries.isOffered)
        return CoachModel(CoachDesk(provider: provider, access: access))
    }

    private init(_ desk: CoachDesk) {
        self.desk = desk
        screen = CoachScreen(provider: desk.info, access: desk.state)
    }

    /// Another month, or the phone was unlocked.
    /// UI2-5 fix round 2: when the summaries' end takes away a question still being answered, its call ends as with
    /// `Stop`, so Ask does not come back while it still runs.
    func refresh() {
        if screen.update(desk.state) { asking?.cancel() }
    }

    private func change(_ failure: String = CoachText.notKept, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            // Never the error's own text.
            problem = failure
        }
        refresh()
    }

    // MARK: Set-up

    func allow() { change { try desk.access.allow(desk.info) } }

    func setLimit(_ limit: CoachMoney) { change { try desk.access.setLimit(limit) } }

    /// F5-04c: the switch of the summaries of runs and workouts.
    func setSummaries(_ isOn: Bool) {
        change {
            if isOn {
                try desk.access.allowSummaries(desk.info)
            } else {
                try desk.access.stopSummaries()
            }
        }
    }

    /// Returns whether it was saved.
    func saveKey(_ typed: String) -> Bool {
        guard let key = CoachKey(typed) else {
            problem = CoachText.noKey
            return false
        }
        var isSaved = false
        change {
            try desk.access.save(key, for: desk.info)
            isSaved = true
        }
        return isSaved
    }

    func turnOff() {
        change(CoachText.notTurnedOff) { try desk.access.turnOff() }
        asking?.cancel()
        screen.turnOff()
    }

    // MARK: Asking

    func ask() {
        guard let asked = screen.ask() else { return }
        let conversation = desk.open(asked.question, on: ProbeModel.shared.store)
        screen.opened(conversation, for: asked.id)
        asking = Task { @MainActor in
            let outcome = await conversation.run()
            screen.arrived(outcome, for: asked.id)
            refresh()
        }
    }

    func stop() {
        asking?.cancel()
        screen.stop()
    }

    // MARK: A proposed change

    /// `id`: of the change that the review shows.
    func approve(_ id: UUID) -> BlockApproveOutcome {
        BlockModel.shared.committed(screen.approve(id, on: ProbeModel.shared.store))
    }

    func decline() { screen.decline() }
}
