import SwiftUI
import TrainingSession
import TrainingStore

/// P3 History. Every workout the phone has received, every run from Health (F4-01) and every BJJ
/// session logged (F4-03), newest first, by week and then by month, with the filters All, Strength,
/// Runs and BJJ. A row opens the workout (P2), the run or the session.
struct HistoryView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject var runs: RunsModel
    @ObservedObject var bjj: BJJModel
    @State private var filter = PhoneHistoryFilter.all

    var body: some View {
        Group {
            if model.problem != nil || model.read == nil {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            } else if let read = model.read {
                list(PhoneHistoryItems.make(
                    read, runs: runs.runs, bjj: bjj.sessions, filter: filter, nowMs: model.nowMs, clock: model.clock))
            }
        }
        .background(Theme.ground)
        .navigationTitle("History")
        .onAppear {
            model.refreshTime()
            bjj.refresh()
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

    private func list(_ history: PhoneHistoryItems) -> some View {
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
            if history.isEmpty && !runsFailed && !bjjFailed {
                empty(history)
            }
            ForEach(Array(history.sections.enumerated()), id: \.offset) { _, section in
                Section {
                    ForEach(section.items, id: \.id) { item in
                        row(item)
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

    @ViewBuilder private func row(_ item: PhoneHistoryItem) -> some View {
        switch item {
        case .workout(let row):
            NavigationLink {
                WorkoutDetailView(model: model, probe: probe, workoutID: row.workoutID)
            } label: {
                HistoryRowLabel(row: row)
            }
        case .run(let row):
            NavigationLink {
                RunDetailView(model: runs, runID: row.runID, clock: model.clock)
            } label: {
                RunRowLabel(row: row)
            }
        case .bjj(let row):
            NavigationLink {
                BJJDetailView(model: bjj, sessionID: row.sessionID, clock: model.clock)
            } label: {
                BJJRowLabel(row: row)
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
