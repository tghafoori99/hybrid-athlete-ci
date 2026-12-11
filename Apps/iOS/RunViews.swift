import SwiftUI
import TrainingSession
import TrainingStore

/// A run in History: its name with who recorded it, and a second line. 60 pt high.
struct RunRowLabel: View {
    let row: PhoneRunRow

    var body: some View {
        HStack(spacing: Theme.space12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                    Text(row.title)
                        .font(Theme.row)
                        .foregroundStyle(Theme.yours)
                        .layoutPriority(1)
                    Text(row.source)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                        .lineLimit(1)
                }
                Text(row.subtitle)
                    .font(Theme.supporting)
                    .foregroundStyle(Theme.quiet)
            }
            Spacer(minLength: Theme.space8)
            switch row.trailing {
            case .chevron:
                EmptyView()
            case .possibleDuplicate, .answersDisagree:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.caution)
            case .notCounted:
                Text(PhoneRunDetail.notCounted)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
        }
        .frame(minHeight: Theme.rowHeightWithSecondLine - 16, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityText)
    }
}

/// One run: distance, time, pace, heart rate and energy; and, for a possible duplicate, the other
/// recording with `Same run` and `Two runs`.
struct RunDetailView: View {
    @ObservedObject var model: RunsModel
    let runID: UUID
    let clock: PhoneClock

    var body: some View {
        Group {
            if let runs = model.runs, let detail = PhoneRunDetail.make(runID, runs: runs, clock: clock) {
                list(detail, runs)
            } else {
                ContentUnavailableView(
                    "Not on this phone", systemImage: "questionmark.circle",
                    description: Text("This run is not in the phone's store."))
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func list(_ detail: PhoneRunDetail, _ runs: PhoneRuns) -> some View {
        List {
            Section {
                if let banner = detail.banner {
                    BannerView(
                        title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                        accessibilityText: banner.accessibilityText)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Chip(text: detail.chip, systemImage: "figure.run", tint: Theme.quiet)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                metrics(detail.main)
                metrics(detail.more)
            }
            .listRowSeparator(.hidden)
            EffortSection(
                model: EffortModel.shared, subject: .run(runID, runs),
                minutes: EffortText.minutes(.run(runID, runs), workouts: []))
            Section {
                LabeledContent("Source", value: detail.source)
                if !detail.isCounted {
                    LabeledContent("Totals", value: PhoneRunDetail.notCounted)
                }
            }
            .listRowBackground(Theme.surface)
            ForEach(detail.matches, id: \.pair) { match in
                matchSection(match)
            }
            if model.choiceFailed {
                Text("Your choice was not saved")
                    .foregroundStyle(Theme.failed)
                    .listRowBackground(Theme.surface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .listSectionSpacing(14)
        .navigationTitle(detail.title)
    }

    private func metrics(_ metrics: [PhoneMetric]) -> some View {
        HStack(alignment: .top, spacing: Theme.space8) {
            ForEach(Array(metrics.enumerated()), id: \.offset) { _, metric in
                MetricView(label: metric.label, value: metric.value, received: metric.isReceived)
            }
        }
        .listRowInsets(EdgeInsets(top: Theme.space8, leading: 0, bottom: Theme.space8, trailing: 0))
        .listRowBackground(Color.clear)
    }

    private func matchSection(_ match: PhoneRunMatchLine) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text(match.source)
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                Text(match.detail)
                    .font(Theme.supporting)
                    .foregroundStyle(Theme.quiet)
            }
            .accessibilityElement(children: .combine)
            answer(PhoneRunDetail.sameRun, chosen: match.saysSame) { model.settle(match.pair, as: .same) }
            answer(PhoneRunDetail.twoRuns, chosen: match.saysSeparate) { model.settle(match.pair, as: .separate) }
        } header: {
            PlanHeader(text: "Overlaps")
        }
        .listRowBackground(Theme.surface)
    }

    private func answer(_ title: String, chosen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if chosen { Image(systemName: "checkmark") }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// The `Runs` row in Settings: connection, last import and count.
struct RunsSettingsRow: View {
    @ObservedObject var model: RunsModel
    let clock: PhoneClock

    var body: some View {
        NavigationLink { RunsSettingsView(model: model, clock: clock) } label: {
            if let runs = model.runs {
                let facts = PhoneRunFacts.make(runs, clock: clock)
                LabeledContent {
                    Text(facts.count)
                } label: {
                    Text("Runs")
                    Text(facts.rowDetail)
                }
            } else {
                LabeledContent("Runs", value: "Could not read")
            }
        }
    }
}

/// Runs from Health: `Connect runs`, and what has been read.
struct RunsSettingsView: View {
    @ObservedObject var model: RunsModel
    let clock: PhoneClock
    /// What `To check` opened. Kept here, so the screen stays when the answer removes the row.
    @State private var checking: PhoneRunsToCheck? = nil

    var body: some View {
        List {
            if let runs = model.runs {
                facts(PhoneRunFacts.make(runs, clock: clock), toCheck: PhoneRunsToCheck.make(runs))
                Section {
                    if runs.isConnected {
                        Button("Read all again") { model.readEverythingAgain() }
                            .disabled(model.isWorking)
                    } else {
                        Button("Connect runs") { model.connect() }
                            .disabled(model.isWorking)
                    }
                    if model.isWorking { ProgressView() }
                    if let failure = model.failure {
                        Text(failure).foregroundStyle(Theme.failed)
                    }
                } footer: {
                    Text(runs.isConnected ? "Runs missing? " + PhoneRuns.checkAccess + " Then read all again." : "Read only. Stays on this iPhone.")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                }
                .listRowBackground(Theme.surface)
            } else {
                Text("Could not read the store")
                    .foregroundStyle(Theme.failed)
                    .listRowBackground(Theme.surface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("Runs")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $checking) { target in
            switch target {
            case .run(let runID): RunDetailView(model: model, runID: runID, clock: clock)
            case .list: RunsToCheckView(model: model, clock: clock)
            }
        }
    }

    private func facts(_ facts: PhoneRunFacts, toCheck target: PhoneRunsToCheck?) -> some View {
        Section {
            LabeledContent("Health", value: facts.connection)
            LabeledContent("Last import", value: facts.lastImport)
            LabeledContent("Runs", value: facts.count)
            if let notCounted = facts.notCounted {
                LabeledContent("Duplicates, not counted", value: notCounted)
            }
            if let toCheck = facts.toCheck {
                Button { checking = target } label: {
                    OpensRow { LabeledContent("To check", value: toCheck) }
                }
                .buttonStyle(.plain)
            }
        }
        .listRowBackground(Theme.surface)
    }
}

/// A row that opens a screen from a button, with the chevron of a link.
private struct OpensRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: Theme.space8) {
            content
            Image(systemName: "chevron.right")
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

/// Only the runs that need an answer. A row goes once its run is answered.
struct RunsToCheckView: View {
    @ObservedObject var model: RunsModel
    let clock: PhoneClock
    @State private var openRunID: UUID? = nil

    var body: some View {
        let rows = model.runs.map { runs -> [PhoneRunRow] in PhoneRunsToCheck.rows(runs, clock: clock) }
        List {
            if let rows {
                if rows.isEmpty {
                    Label("All checked", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Theme.saved)
                        .listRowBackground(Theme.surface)
                }
                ForEach(rows, id: \.runID) { row in
                    Button { openRunID = row.runID } label: {
                        OpensRow { RunRowLabel(row: row) }
                    }
                    .buttonStyle(.plain)
                }
                .listRowBackground(Theme.surface)
            } else {
                Text("Could not read the store")
                    .foregroundStyle(Theme.failed)
                    .listRowBackground(Theme.surface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("To check")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $openRunID) { runID in
            RunDetailView(model: model, runID: runID, clock: clock)
        }
    }
}
