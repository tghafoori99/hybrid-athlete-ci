import SwiftUI
import TrainingSession
import TrainingStore

/// UI2-5, decision D-V2-01: the typical efforts the plan's load is worked out with. One read of the phone's own store,
/// taken again after every write. A write is one transaction in the store; the block's read carries the efforts, so
/// Today, Plan and Progress take a change when the block is read again, which every write asks for.
@MainActor
final class TypicalEffortModel: ObservableObject {
    static let shared = TypicalEffortModel()

    /// Nil when the store could not be read: the screen then says so.
    @Published private(set) var efforts: TypicalEffort?
    /// The last tap stored nothing.
    @Published private(set) var failure: String?

    private init() { refresh() }

    func refresh() {
        let next = try? ProbeModel.shared.store?.typicalEffort()
        if next != efforts { efforts = next }
    }

    /// One kind's effort, merged with the stored ones in the store's transaction: a tap made from an older screen
    /// does not take back another change.
    func set(_ kind: PlannedPart.Kind, _ value: Int64) { write { store in try store.setTypicalEffort(kind, value) } }

    /// `Reset to defaults`.
    func reset() { write { store in try store.resetTypicalEffort() } }

    private func write(_ body: (AppDatabase) throws -> Void) {
        do {
            guard let store = ProbeModel.shared.store else { throw StoreError.storage("no store") }
            try body(store)
            failure = nil
        } catch {
            // Never the error's own text.
            failure = TypicalEffortText.notSaved
        }
        refresh()
        BlockModel.shared.reload()
    }
}

/// Settings, under `YOUR DATA`: five efforts on the effort picker, and `Reset to defaults`. A tap stores at once.
struct TypicalEffortView: View {
    @ObservedObject var model: TypicalEffortModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space16) {
                if let efforts = model.efforts {
                    content(PhoneTypicalEffort.make(efforts))
                } else {
                    Card {
                        Text(TypicalEffortText.couldNotRead)
                            .font(Theme.row)
                            .foregroundStyle(Theme.failed)
                        Button { model.refresh() } label: { SecondaryButtonLabel(title: "Try again") }
                            .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, Theme.sideMargin)
            .padding(.bottom, Theme.space24)
        }
        .background(Theme.ground)
        .navigationTitle(TypicalEffortText.title)
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: model.efforts)
        .onAppear { model.refresh() }
    }

    @ViewBuilder private func content(_ screen: PhoneTypicalEffort) -> some View {
        ForEach(screen.rows) { row in
            Card {
                HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                    Text(row.name)
                        .font(Theme.button)
                        .foregroundStyle(Theme.yours)
                    Spacer(minLength: Theme.space8)
                    if let standard = row.defaultValue {
                        Text(standard)
                            .font(Theme.footnote)
                            .foregroundStyle(Theme.quiet)
                    }
                }
                EffortTargets(effort: row.effort) { value in
                    // Every tap goes to the store, which decides against the stored row (UI2-5 fix round 2).
                    model.set(row.kind, value)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(row.name)
        }
        if let failure = model.failure {
            Text(failure)
                .font(Theme.supporting)
                .foregroundStyle(Theme.failed)
        }
        Button { model.reset() } label: { SecondaryButtonLabel(title: TypicalEffortText.reset) }
            .buttonStyle(.plain)
            .disabled(!screen.canReset)
            .opacity(screen.canReset ? 1 : 0.5)
        Text(TypicalEffortText.footer)
            .font(Theme.footnote)
            .foregroundStyle(Theme.quiet)
    }
}
