import SwiftUI
import TrainingSession
import TrainingStore

/// Ten targets, 1 to 10: on the Log BJJ sheet, a finished workout and a run. UI2-1 restyle (design v2 section 4):
/// two rows of five 44 pt targets, or one row of ten 36 pt targets on a detail screen; the selection is white with black
/// text, or a sport's fill with its ink. Beside it, when the minutes are known, the load as a sum
/// (`EffortText.loadLine`). A tap does what it did: the caller decides, and a tap on the chosen one clears it.
struct EffortTargets: View {
    enum Layout {
        case twoRows, oneRow
    }

    let effort: Int64?
    var layout = Layout.twoRows
    var selection: Color = Theme.yours
    var selectionInk: Color = Theme.ground
    /// "Load 260 = 5 × 52 min" or "Load: rate effort". Nil shows none.
    var loadLine: String? = nil
    let tap: (Int64) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            switch layout {
            case .twoRows:
                row([1, 2, 3, 4, 5])
                row([6, 7, 8, 9, 10])
            case .oneRow:
                HStack(spacing: Theme.space4) {
                    ForEach(Array(Int64(1)...Int64(10)), id: \.self) { value in
                        target(value)
                    }
                }
            }
            if let loadLine {
                Text(loadLine)
                    .font(Theme.setValue)
                    .foregroundStyle(effort == nil ? Theme.quiet : Theme.yours)
            }
        }
        .padding(.vertical, Theme.space4)
    }

    private var height: CGFloat { layout == .twoRows ? Theme.minimumTarget : 36 }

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
                .font(layout == .twoRows ? Theme.metric : Theme.setValue)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .foregroundStyle(chosen ? selectionInk : Theme.yours)
                .frame(maxWidth: .infinity, minHeight: height)
                .background(
                    chosen ? selection : Theme.raised,
                    in: RoundedRectangle(cornerRadius: layout == .twoRows ? 12 : 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Effort \(value)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// `Effort` on a finished workout and on a run: optional, stored at the tap, on this phone only. One row of ten, and the
/// load as a sum when the minutes are known (`EffortText.minutes`).
struct EffortSection: View {
    @ObservedObject var model: EffortModel
    let subject: EffortSubject
    /// The minutes the load is worked out with. Nil shows no load.
    let minutes: Int64?
    @State private var refusal: String? = nil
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
                EffortTargets(
                    effort: chosen, layout: .oneRow, loadLine: EffortText.loadLine(effort: chosen, minutes: minutes)
                ) { value in
                    refusal = model.tap(value, subject).refusal
                    if refusal != nil { refusals += 1 }
                }
                Text(refusal ?? EffortText.meaning)
                    .font(Theme.footnote)
                    .foregroundStyle(refusal == nil ? Theme.quiet : Theme.failed)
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
