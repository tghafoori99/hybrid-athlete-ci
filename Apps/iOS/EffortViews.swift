import SwiftUI
import TrainingSession
import TrainingStore

/// Ten targets, 1 to 10, in two rows: on the Log BJJ sheet, a finished workout and a run.
struct EffortTargets: View {
    let effort: Int64?
    let tap: (Int64) -> Void

    var body: some View {
        VStack(spacing: Theme.space8) {
            row([1, 2, 3, 4, 5])
            row([6, 7, 8, 9, 10])
        }
        .padding(.vertical, Theme.space4)
    }

    private func row(_ values: [Int64]) -> some View {
        HStack(spacing: Theme.space8) {
            ForEach(values, id: \.self) { value in
                target(value)
            }
        }
    }

    private func target(_ value: Int64) -> some View {
        let chosen = effort == value
        return Button {
            tap(value)
        } label: {
            Text("\(value)")
                .font(Theme.metric)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .foregroundStyle(chosen ? Theme.ground : Theme.yours)
                .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                .background(
                    chosen ? Theme.yours : Theme.raised,
                    in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Effort \(value)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// `Effort` on a finished workout and on a run: optional, stored at the tap, on this phone only.
struct EffortSection: View {
    @ObservedObject var model: EffortModel
    let subject: EffortSubject
    @State private var notSaved = false
    @State private var refusals = 0

    var body: some View {
        Section {
            content(PhoneEffort.make(subject, efforts: model.efforts))
        } header: {
            PlanHeader(text: "Effort")
        }
        .listRowBackground(Theme.surface)
    }

    @ViewBuilder private func content(_ effort: PhoneEffort) -> some View {
        switch effort {
        case .targets(let chosen, _):
            VStack(alignment: .leading, spacing: Theme.space4) {
                EffortTargets(effort: chosen) { value in
                    let stored = model.tap(value, subject)
                    notSaved = !stored
                    if !stored { refusals += 1 }
                }
                Text(notSaved ? EffortText.notSaved : EffortText.meaning)
                    .font(Theme.footnote)
                    .foregroundStyle(notSaved ? Theme.failed : Theme.quiet)
            }
            .sensoryFeedback(.selection, trigger: chosen)
            .sensoryFeedback(.error, trigger: refusals)
        case .settleFirst:
            Text(EffortText.settleFirst)
                .foregroundStyle(Theme.quiet)
        case .couldNotRead:
            Text(EffortText.couldNotRead)
                .foregroundStyle(Theme.failed)
            Button("Try again") { model.refresh() }
        }
    }
}
