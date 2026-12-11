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

/// One run, design v2 S06 (`docs/design/screens-v2.md` section 6): the banner as built, the hero in the running colour
/// (distance, kind, date and times), Time, Avg pace, Avg heart rate and Energy as tiles, the effort, Recorded by and In
/// totals, and the Later tile for splits and zones. For a possible duplicate, the other recording with `Same run` and
/// `Two runs`, as built.
struct RunDetailView: View {
    @ObservedObject var model: RunsModel
    let runID: UUID
    let clock: PhoneClock
    /// The hero's figure: 64 pt at the default text size.
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize: CGFloat = 64

    var body: some View {
        Group {
            if let runs = model.runs, let screen = PhoneRunScreen.make(runID, runs: runs, clock: clock) {
                list(screen, runs)
            } else {
                ContentUnavailableView(
                    "Not on this phone", systemImage: "questionmark.circle",
                    description: Text("This run is not in the phone's store."))
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func list(_ screen: PhoneRunScreen, _ runs: PhoneRuns) -> some View {
        let detail = screen.detail
        return List {
            Section {
                if let banner = detail.banner {
                    BannerView(
                        title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                        accessibilityText: banner.accessibilityText)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                hero(screen)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                tiles(screen.tiles)
            }
            .listRowSeparator(.hidden)
            EffortSection(
                model: EffortModel.shared, subject: .run(runID, runs),
                minutes: EffortText.minutes(.run(runID, runs), workouts: []))
            Section {
                LabeledContent(PhoneRunScreen.recordedBy, value: detail.source)
                LabeledContent(PhoneRunScreen.inTotals, value: screen.totals)
            }
            .listRowBackground(Theme.surface)
            Section {
                LaterTile(title: screen.later.title, item: screen.later.item)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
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

    /// The run's kind in the running colour, its distance as the screen's figure, and its date and times.
    private func hero(_ screen: PhoneRunScreen) -> some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Label {
                Text(screen.kind).textCase(.uppercase)
            } icon: {
                Image(systemName: Sport.running.symbol)
            }
            .font(Theme.footnote.weight(.bold))
            .foregroundStyle(Theme.running)
            HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                Text(screen.distance)
                    .font(.system(size: heroSize, weight: .black, design: .rounded).monospacedDigit())
                    .foregroundStyle(screen.unit == nil ? Theme.quiet : Theme.yours)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if let unit = screen.unit {
                    Text(unit)
                        .font(.system(.title2, design: .rounded).bold())
                        .foregroundStyle(Theme.running)
                }
            }
            Text(screen.times)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
        }
        .padding(Theme.space16 + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.runHero, in: RoundedRectangle(cornerRadius: Theme.cardRadius + 2, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(screen.heroAccessibilityText)
    }

    /// Two by two.
    private func tiles(_ metrics: [PhoneMetric]) -> some View {
        let rows = stride(from: 0, to: metrics.count, by: 2).map { start -> [PhoneMetric] in
            Array(metrics[start..<min(start + 2, metrics.count)])
        }
        return VStack(spacing: Theme.space8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: Theme.space8) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, metric in
                        MetricTile(
                            label: metric.label, value: metric.value, received: metric.isReceived,
                            isHeartRate: metric.label.localizedCaseInsensitiveContains("heart"))
                    }
                }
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
