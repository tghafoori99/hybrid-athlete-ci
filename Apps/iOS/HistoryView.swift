import SwiftUI
import TrainingSession
import TrainingStore

/// P3 History. Every workout the phone has received, newest first, by week and then by month.
/// A row opens the workout (P2).
struct HistoryView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        Group {
            if model.problem != nil || model.read == nil {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            } else if let read = model.read {
                list(PhoneHistory.make(read, nowMs: model.nowMs, clock: model.clock))
            }
        }
        .background(Theme.ground)
        .navigationTitle("History")
    }

    @ViewBuilder private func list(_ history: PhoneHistory) -> some View {
        if history.isEmpty {
            ContentUnavailableView(
                PhoneHistory.emptyTitle, systemImage: "clock.arrow.circlepath",
                description: Text(PhoneHistory.emptyDetail))
        } else {
            List {
                ForEach(Array(history.sections.enumerated()), id: \.offset) { _, section in
                    Section {
                        ForEach(section.rows, id: \.workoutID) { row in
                            NavigationLink {
                                WorkoutDetailView(model: model, probe: probe, workoutID: row.workoutID)
                            } label: {
                                HistoryRowLabel(row: row)
                            }
                            .listRowBackground(Theme.surface)
                        }
                    } header: {
                        Text(section.title)
                            .font(Theme.sectionHeader)
                            .textCase(.uppercase)
                            .foregroundStyle(Theme.quiet)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
    }
}

/// One workout in a list: its name and a second line, with the state on the right when it is
/// not finished and complete. 60 pt high.
struct HistoryRowLabel: View {
    let row: PhoneHistoryRow

    var body: some View {
        HStack(spacing: Theme.space12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                Text(row.subtitle)
                    .font(Theme.supporting)
                    .foregroundStyle(Theme.quiet)
            }
            Spacer(minLength: Theme.space8)
            switch row.trailing {
            case .chevron:
                EmptyView()
            case .inProgress, .notCompleteYet:
                Image(systemName: "hourglass")
                    .foregroundStyle(Theme.caution)
            case .incomplete:
                Text("Incomplete")
                    .font(Theme.footnote.weight(.semibold))
                    .foregroundStyle(Theme.caution)
            case .refused:
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(Theme.failed)
            }
        }
        .frame(minHeight: Theme.rowHeightWithSecondLine - 16, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityText)
    }
}
