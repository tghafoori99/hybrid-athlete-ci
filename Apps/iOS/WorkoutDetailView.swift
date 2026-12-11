import SwiftUI
import TrainingSession
import TrainingStore

/// P2 Workout, live or finished, design v2 S05 (`docs/design/screens-v2.md` section 6). Read-only. Banners first, as
/// built; then the sport label, the name and the chip; three metric tiles; the effort with its load; the best-ever
/// banner (`NewBest`); one card per exercise with its own totals. There is no total across equipment.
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
            } else if let read = model.read, let workout = read.workouts.first(where: { $0.workoutID == workoutID }) {
                detail(PhoneGymWorkout.make(workout, among: read.workouts, clock: model.clock))
            } else {
                ContentUnavailableView(
                    "Not on this phone", systemImage: "questionmark.circle",
                    description: Text("This workout is not in the phone's store."))
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detail(_ screen: PhoneGymWorkout) -> some View {
        let detail = screen.detail
        return List {
            Section {
                ForEach(Array(detail.banners.enumerated()), id: \.offset) { _, banner in
                    BannerView(
                        title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                        accessibilityText: banner.accessibilityText)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                header(screen)
                    .listRowInsets(EdgeInsets(top: Theme.space4, leading: 0, bottom: Theme.space4, trailing: 0))
                    .listRowBackground(Color.clear)
                HStack(alignment: .top, spacing: Theme.space8) {
                    ForEach(Array(detail.metrics.enumerated()), id: \.offset) { _, metric in
                        MetricTile(
                            label: metric.label, value: metric.value, received: metric.isReceived,
                            isHeartRate: metric.label.localizedCaseInsensitiveContains("heart"))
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
            if !screen.bests.isEmpty {
                Section {
                    ForEach(Array(screen.bests.enumerated()), id: \.offset) { _, best in
                        BestBanner(best: best)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                .listRowSeparator(.hidden)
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

    /// The sport in its colour with its glyph, the name as the screen's figure, and the chip as built.
    private func header(_ screen: PhoneGymWorkout) -> some View {
        let detail = screen.detail
        return VStack(alignment: .leading, spacing: Theme.space8) {
            VStack(alignment: .leading, spacing: Theme.space4) {
                Label {
                    Text(screen.sport).textCase(.uppercase)
                } icon: {
                    Image(systemName: Sport.gym.symbol)
                }
                .font(Theme.footnote.weight(.bold))
                .foregroundStyle(Theme.gym)
                .accessibilityHidden(true)
                Text(detail.title)
                    .font(Theme.figureSized(.largeTitle))
                    .foregroundStyle(Theme.yours)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("\(screen.sport), \(detail.title)")
                    .accessibilityAddTraits(.isHeader)
            }
            Chip(
                text: detail.chip, systemImage: detail.isFinished ? "checkmark.circle.fill" : "hourglass",
                tint: detail.isFinished ? Theme.quiet : Theme.caution)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Label, value, then the note: "best" in the best colour, the rest in Quiet.
    private func setRow(_ row: PhoneSetLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space12) {
            Text(row.label)
                .font(Theme.supporting.weight(.semibold))
                .foregroundStyle(row.isWarmup ? Theme.quiet : Theme.yours)
                .frame(minWidth: 64, alignment: .leading)
            Text(row.value)
                .font(Theme.setValue)
                .foregroundStyle(row.isReceived ? Theme.yours : Theme.quiet)
            Spacer(minLength: Theme.space8)
            if let note = row.note {
                Text(note)
                    .font(Theme.footnote.weight(.semibold))
                    .foregroundStyle(note.hasPrefix(GymWorkoutText.best) ? Theme.bestStar : Theme.quiet)
                    .multilineTextAlignment(.trailing)
            }
        }
        .frame(minHeight: Theme.rowHeight - 16)
        .listRowBackground(Theme.surface)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityText)
    }
}

/// A new best-ever set: the star and one line, on the best fill. Read as one.
private struct BestBanner: View {
    let best: PhoneBestBanner

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space12) {
            Image(systemName: "star.fill")
                .foregroundStyle(Theme.bestStar)
            Text(best.text)
                .font(Theme.supporting.weight(.semibold))
                .foregroundStyle(Theme.yours)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.space12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bestFill, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(best.accessibilityText)
    }
}
