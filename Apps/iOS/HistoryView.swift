import SwiftUI
import TrainingSession
import TrainingStore

/// P3 History, design v2 S04 (`docs/design/screens-v2.md` section 6). Every workout the phone has received, every run
/// from Health (F4-01) and every BJJ session logged (F4-03), newest first, with the filters All, Strength, Runs and BJJ.
/// UI2-3: grouped by week, each week's header with its load, which is Progress's (`PhoneHistoryWeeks`). Each row has
/// its sport's node, its key figure and its load, or a Caution note. A row opens the workout (P2), the run or the
/// session.
struct HistoryView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject var runs: RunsModel
    @ObservedObject var bjj: BJJModel
    // UI2-3: a week's load is Progress's, from the same reads.
    @ObservedObject private var efforts = EffortModel.shared
    @State private var filter = PhoneHistoryFilter.all

    var body: some View {
        Group {
            if model.problem != nil || model.read == nil {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            } else if let read = model.read {
                list(PhoneHistoryWeeks.make(
                    read, runs: runs.runs, bjj: bjj.sessions, efforts: efforts.efforts, filter: filter,
                    nowMs: model.nowMs, clock: model.clock))
            }
        }
        .background(Theme.ground)
        .navigationTitle("History")
        .onAppear {
            model.refreshTime()
            bjj.refresh()
            efforts.refresh()
        }
    }

    private var runsFailed: Bool { runs.runs == nil && (filter == .all || filter == .runs) }
    private var bjjFailed: Bool { bjj.sessions == nil && (filter == .all || filter == .bjj) }

    private var emptyImage: String {
        switch filter {
        case .runs: return "figure.run"
        case .bjj: return LogBJJButton.symbol
        case .all, .strength: return "clock.arrow.circlepath"
        }
    }

    private func list(_ history: PhoneHistoryWeeks) -> some View {
        List {
            Section {
                Picker("Show", selection: $filter) {
                    ForEach(PhoneHistoryFilter.allCases, id: \.self) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            if runsFailed {
                Text("Could not read the runs")
                    .foregroundStyle(Theme.failed)
                    .listRowBackground(Theme.surface)
            }
            if bjjFailed {
                Text(BJJText.couldNotRead)
                    .foregroundStyle(Theme.failed)
                    .listRowBackground(Theme.surface)
            }
            if history.couldNotReadEfforts {
                // Without the efforts the week totals are left out: say so, and offer the read again.
                Section {
                    Text(EffortText.couldNotRead)
                        .foregroundStyle(Theme.failed)
                    Button("Try again") { efforts.refresh() }
                }
                .listRowBackground(Theme.surface)
            }
            if history.isEmpty && !runsFailed && !bjjFailed {
                empty(history.items)
            }
            ForEach(history.weeks, id: \.weekStartMs) { week in
                Section {
                    ForEach(week.entries) { entry in
                        row(entry)
                            .listRowBackground(Theme.surface)
                    }
                } header: {
                    WeekHeader(week: week)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private func empty(_ history: PhoneHistoryItems) -> some View {
        Section {
            ContentUnavailableView(
                history.emptyTitle, systemImage: emptyImage,
                description: Text(history.emptyDetail))
                .listRowBackground(Color.clear)
            if history.offersConnect {
                NavigationLink("Connect runs") { RunsSettingsView(model: runs, clock: model.clock) }
                    .listRowBackground(Theme.surface)
            }
        }
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private func row(_ entry: PhoneHistoryEntry) -> some View {
        switch entry.item {
        case .workout(let row):
            NavigationLink {
                WorkoutDetailView(model: model, probe: probe, workoutID: row.workoutID)
            } label: {
                HistoryEntryRow(entry: entry)
            }
        case .run(let row):
            NavigationLink {
                RunDetailView(model: runs, runID: row.runID, clock: model.clock)
            } label: {
                HistoryEntryRow(entry: entry)
            }
        case .bjj(let row):
            NavigationLink {
                BJJDetailView(model: bjj, sessionID: row.sessionID, clock: model.clock)
            } label: {
                HistoryEntryRow(entry: entry)
            }
        }
    }
}

/// A week's header: its title in capitals and its load, read as one.
private struct WeekHeader: View {
    let week: PhoneHistoryWeek

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
            Text(week.title)
                .textCase(.uppercase)
            Spacer(minLength: Theme.space8)
            if let load = week.load {
                Text(load)
                    .monospacedDigit()
                    .textCase(nil)
            }
        }
        .font(Theme.sectionHeader)
        .foregroundStyle(Theme.quiet)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(week.accessibilityText)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One row of History: the sport's 36 pt node, the title and its second line, and on the right the key figure with
/// its load (a BJJ session's effort beside it), or its note. VoiceOver reads what the row shows, from the kit. A workout's state keeps its built glyph: the hourglass while it runs or while updates are
/// missing, the octagon when the phone refused some. The title wraps at large text sizes, never the figure.
struct HistoryEntryRow: View {
    let entry: PhoneHistoryEntry

    var body: some View {
        HStack(spacing: Theme.space12) {
            DayNodeView(sport: entry.sport, state: entry.node, isToday: false, width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                    Text(entry.title)
                        .font(Theme.row.weight(.semibold))
                        .foregroundStyle(Theme.yours)
                        .layoutPriority(1)
                    if let source = entry.source {
                        Text(source)
                            .font(Theme.footnote)
                            .foregroundStyle(Theme.quiet)
                            .lineLimit(1)
                    }
                }
                Text(entry.line)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            Spacer(minLength: Theme.space8)
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: Theme.space4) {
                    mark
                    if let figure = entry.figure {
                        Text(figure)
                            .font(Theme.figureSized(.callout))
                            .foregroundStyle(figure == PhoneText.dash ? Theme.quiet : Theme.yours)
                    }
                }
                if let caution = entry.caution {
                    Text(caution)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.caution)
                }
                if let note = entry.quietNote {
                    Text(note)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.quiet)
                }
                // A BJJ session's effort beside its load, as F4-03's row said it.
                if let effortAndLoad = entry.effortAndLoad {
                    Text(effortAndLoad)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.quiet)
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
        .frame(minHeight: Theme.rowHeightWithSecondLine - 16, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.accessibilityText)
    }

    /// The built glyph of a workout that is not final, or refused.
    @ViewBuilder private var mark: some View {
        if case .workout(let row) = entry.item {
            switch row.trailing {
            case .chevron, .incomplete:
                EmptyView()
            case .inProgress, .notCompleteYet:
                Image(systemName: "hourglass")
                    .foregroundStyle(Theme.caution)
            case .refused:
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(Theme.failed)
            }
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
