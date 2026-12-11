import SwiftUI
import TrainingSession
import TrainingStore

/// P2 Workout, live or finished. Read-only. One group per exercise with its own totals; there is no
/// total across equipment. Banners first, then the chip, the metrics and each group.
struct WorkoutDetailView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    let workoutID: UUID

    var body: some View {
        Group {
            if model.problem != nil || model.read == nil {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            } else if let workout = model.read?.workouts.first(where: { $0.workoutID == workoutID }) {
                detail(PhoneWorkoutDetail.make(workout, clock: model.clock))
            } else {
                ContentUnavailableView(
                    "Not on this phone", systemImage: "questionmark.circle",
                    description: Text("This workout is not in the phone's store."))
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detail(_ detail: PhoneWorkoutDetail) -> some View {
        List {
            Section {
                ForEach(Array(detail.banners.enumerated()), id: \.offset) { _, banner in
                    BannerView(
                        title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                        accessibilityText: banner.accessibilityText)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Chip(
                    text: detail.chip, systemImage: detail.isFinished ? "checkmark.circle.fill" : "hourglass",
                    tint: detail.isFinished ? Theme.quiet : Theme.caution)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                HStack(alignment: .top, spacing: Theme.space8) {
                    ForEach(Array(detail.metrics.enumerated()), id: \.offset) { _, metric in
                        MetricView(label: metric.label, value: metric.value, received: metric.isReceived)
                    }
                }
                .listRowInsets(EdgeInsets(top: Theme.space8, leading: 0, bottom: Theme.space8, trailing: 0))
                .listRowBackground(Color.clear)
            }
            .listRowSeparator(.hidden)
            if detail.isFinished {
                EffortSection(
                    model: EffortModel.shared, subject: .workout(workoutID),
                    minutes: EffortText.minutes(.workout(workoutID), workouts: model.read?.workouts ?? []))
            }
            ForEach(detail.exercises, id: \.performedExerciseID) { block in
                Section {
                    ForEach(Array(block.rows.enumerated()), id: \.offset) { _, row in
                        setRow(row)
                    }
                    // F3-03: swapped out, skipped or left out for time.
                    ForEach(Array(block.facts.enumerated()), id: \.offset) { _, fact in
                        Label(fact.text, systemImage: fact.glyph)
                            .font(Theme.row)
                            .foregroundStyle(Theme.quiet)
                            .listRowBackground(Theme.surface)
                    }
                } header: {
                    Text(block.header)
                        .font(Theme.sectionHeader)
                        .textCase(.uppercase)
                        .foregroundStyle(Theme.quiet)
                        .accessibilityAddTraits(.isHeader)
                } footer: {
                    Text(block.footer)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .listSectionSpacing(14)
        .navigationTitle(detail.title)
    }

    private func setRow(_ row: PhoneSetLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
            Text(row.label)
                .font(Theme.row)
                .foregroundStyle(row.isWarmup ? Theme.quiet : Theme.yours)
            Spacer(minLength: Theme.space8)
            if let note = row.note {
                Text(note)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            Text(row.value)
                .font(Theme.setValue)
                .foregroundStyle(row.isReceived ? Theme.yours : Theme.quiet)
        }
        .frame(minHeight: Theme.rowHeight - 16)
        .listRowBackground(Theme.surface)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityText)
    }
}
