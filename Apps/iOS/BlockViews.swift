import SwiftUI
import TrainingSession
import TrainingStore

// F5-01: the block on Plan and Today, and its week view. Colour is the sport, the glyph is the state, and
// VoiceOver reads both in words. What is done or missed comes from the package.

extension PhoneBlockState {
    var symbol: String {
        switch self {
        case .done: return "checkmark.circle.fill"
        case .toDo: return "circle"
        case .missed: return "xmark.circle"
        case .leftOut: return "minus.circle"
        case .extra: return "plus.circle.fill"
        }
    }
}

/// The slot above Workouts: `Plan a block`, or the active block with this week's days.
struct BlockSection: View {
    @ObservedObject var blocks: BlockModel
    @ObservedObject var model: PhoneModel

    var body: some View {
        Section {
            if blocks.read == nil {
                Button(BlockText.couldNotRead) { blocks.reload() }
                    .foregroundStyle(Theme.failed)
            } else if let block = blocks.block(model) {
                NavigationLink {
                    BlockWeekView(blocks: blocks, model: model, week: block.currentWeek)
                } label: {
                    BlockCardLabel(block: block, question: blocks.suggestions(model)?.next?.question)
                }
            } else {
                Button { blocks.openSetup() } label: {
                    Label(BlockText.noBlockButton, systemImage: "calendar.badge.plus")
                        .foregroundStyle(Theme.suggested)
                }
            }
            ReviewRows(model: model)
        }
        .listRowBackground(Theme.surface)
    }
}

/// Name, week, and one column of marks per day.
struct BlockCardLabel: View {
    let block: PhoneBlock
    /// F5-02: only a small mark here; VoiceOver reads it.
    let question: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(block.name).font(Theme.button).foregroundStyle(Theme.yours)
                    Text(block.line).font(Theme.supporting).foregroundStyle(Theme.quiet)
                }
                if question != nil {
                    Spacer(minLength: Theme.space8)
                    Image(systemName: SuggestionCard.symbol).foregroundStyle(Theme.suggested)
                }
            }
            HStack(alignment: .top, spacing: 0) {
                ForEach(block.cardWeek.days) { day in
                    VStack(spacing: Theme.space4) {
                        Text(day.weekday.prefix(1))
                            .font(Theme.footnote.weight(day.isToday ? .bold : .regular))
                            .foregroundStyle(day.isToday ? Theme.yours : Theme.quiet)
                        ForEach(Array(day.sessions.enumerated()), id: \.offset) { _, row in
                            Image(systemName: row.state.symbol)
                                .font(Theme.footnote)
                                .foregroundStyle(row.sport.color)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.vertical, Theme.space4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var spoken: String {
        guard let question else { return block.cardAccessibilityText }
        return "\(block.cardAccessibilityText), \(SuggestionText.title): \(question)"
    }
}

/// Sport, name and state of one session.
struct BlockRowLabel: View {
    let row: PhoneBlockRow

    var body: some View {
        HStack(spacing: Theme.space12) {
            Image(systemName: row.sport.symbol)
                .foregroundStyle(row.sport.color)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(Theme.row).foregroundStyle(Theme.yours)
                Text(row.detail).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            Spacer(minLength: Theme.space8)
            if row.isOnWatch {
                Image(systemName: "applewatch").font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            Text(row.stateText).font(Theme.footnote).foregroundStyle(Theme.quiet)
            Image(systemName: row.state.symbol)
                .foregroundStyle(row.state == .done ? Theme.saved : Theme.quiet)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityText)
    }
}

/// "Week 2 of 6" between two arrows.
struct BlockWeekHeader: View {
    let week: PhoneBlockWeek
    let count: Int
    @Binding var selection: Int

    var body: some View {
        HStack {
            arrow("chevron.left", "Previous week", to: selection - 1)
            VStack(spacing: 2) {
                Text(week.title).font(Theme.button).foregroundStyle(Theme.yours)
                Text(week.dates).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            arrow("chevron.right", "Next week", to: selection + 1)
        }
    }

    private func arrow(_ symbol: String, _ name: String, to target: Int) -> some View {
        let isThere = (1...count).contains(target)
        return Button { withAnimation { selection = target } } label: {
            Image(systemName: symbol)
                .foregroundStyle(isThere ? Theme.suggested : Theme.offLabel)
                .frame(minWidth: Theme.minimumTarget, minHeight: Theme.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isThere)
        .accessibilityLabel(name)
    }
}

/// The block by week: a day per row. Other weeks by swipe or with the arrows.
struct BlockWeekView: View {
    @ObservedObject var blocks: BlockModel
    @ObservedObject var model: PhoneModel
    @State var week: Int
    @State private var asksToEnd = false
    @State private var showsInfo = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let block = blocks.block(model) {
                content(block)
            } else {
                ContentUnavailableView(
                    blocks.read == nil ? BlockText.couldNotRead : "No block", systemImage: "calendar")
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
        .refusal($problem)
    }

    private func content(_ block: PhoneBlock) -> some View {
        let suggestions = blocks.suggestions(model)
        return VStack(spacing: 0) {
            BlockWeekHeader(week: block.weeks[shown(block) - 1], count: block.weeks.count, selection: $week)
                .padding(.horizontal, Theme.sideMargin)
            if let next = suggestions?.next {
                SuggestionCard(question: next.question) { blocks.open(next) }
            }
            TabView(selection: $week) {
                ForEach(block.weeks) { item in
                    page(item, hasRuns: block.hasRuns, suggestions: suggestions, isCurrent: item.number == block.currentWeek)
                        .tag(item.number)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .navigationTitle(block.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { blocks.openEditor() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("About", systemImage: "info.circle") { showsInfo = true }
                    Button("End block", systemImage: "stop.circle", role: .destructive) { asksToEnd = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel("More")
                }
            }
        }
        .confirmationDialog(BlockText.endQuestion, isPresented: $asksToEnd, titleVisibility: .visible) {
            Button("End block", role: .destructive) { end(block.blockID) }
        } message: {
            Text(BlockText.endMeaning)
        }
        .sheet(isPresented: $showsInfo) { BlockInfoView(goal: block.goal) }
    }

    /// A new block can have fewer weeks than the one this view opened with.
    private func shown(_ block: PhoneBlock) -> Int { min(max(week, 1), block.weeks.count) }

    private func page(
        _ week: PhoneBlockWeek, hasRuns: Bool, suggestions: PhoneSuggestions?, isCurrent: Bool
    ) -> some View {
        List {
            Section {
                ForEach(week.days) { day in
                    if let suggestions, suggestions.canMark(day.day) {
                        MarkableDayRow(day: day, mark: suggestions.mark(on: day.day)) { mark in
                            problem = blocks.mark(day.day, as: mark)
                        }
                    } else {
                        BlockDayRow(day: day)
                    }
                }
            } footer: {
                Label("Gym: \(week.effort)", systemImage: Sport.gym.symbol)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
            if isCurrent, let easier = suggestions?.easier {
                Section {
                    Button { blocks.open(easier) } label: {
                        Label(SuggestionText.easier, systemImage: "leaf").foregroundStyle(Theme.suggested)
                    }
                }
                .listRowBackground(Theme.surface)
            }
            if hasRuns { PlannedRunsSection(blocks: blocks) }
            SoFarSection(model: model)
        }
        .planList()
    }

    private func end(_ blockID: UUID) {
        switch blocks.end(blockID) {
        case .ended: dismiss()
        case .refused(let reason): problem = reason
        }
    }
}

/// F4-05: the switch for the block's runs in Apple's Workout app.
struct PlannedRunsSection: View {
    @ObservedObject var blocks: BlockModel

    var body: some View {
        let state = blocks.plannedRuns
        Section {
            Toggle(isOn: Binding(
                get: { state.isOn || state.isAsking },
                set: { isOn in blocks.turnRuns(on: isOn) })
            ) {
                Label(PlannedRunsSwitch.title, systemImage: "applewatch")
            }
            .disabled(state.isAsking)
        } footer: {
            if let line = state.line {
                Text(line).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
        }
        .listRowBackground(Theme.surface)
    }
}

/// One day: its name, then its sessions and any extra work.
struct BlockDayRow: View {
    let day: PhoneBlockDay

    var body: some View {
        HStack(alignment: .top, spacing: Theme.space12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(day.weekday)
                    .font(Theme.row.weight(day.isToday ? .bold : .regular))
                    .foregroundStyle(day.isToday ? Theme.suggested : Theme.yours)
                Text(day.date).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .frame(minWidth: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: Theme.space12) {
                if day.isFree {
                    Text("Free").font(Theme.row).foregroundStyle(Theme.quiet)
                }
                ForEach(Array((day.sessions + day.extras).enumerated()), id: \.offset) { _, row in
                    BlockRowLabel(row: row)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Theme.space4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.accessibilityText)
    }
}

/// The goal, the health caution and why the draft is as it is.
struct BlockInfoView: View {
    let goal: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let goal {
                    Section {
                        Text(goal).font(Theme.row).foregroundStyle(Theme.yours)
                    } header: {
                        PlanHeader(text: "Goal")
                    }
                    .listRowBackground(Theme.surface)
                }
                Section {
                    Label(BlockText.caution, systemImage: "cross.case")
                        .font(Theme.row)
                        .foregroundStyle(Theme.yours)
                    NavigationLink("Why these choices") { BlockRulesView() }
                }
                .listRowBackground(Theme.surface)
            }
            .planList()
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// Every rule with its reason.
struct BlockRulesView: View {
    var body: some View {
        List {
            section("Choices", BlockRule.allCases.filter { rule in !rule.isHardLimit })
            section("Limits", BlockRule.allCases.filter { rule in rule.isHardLimit })
        }
        .planList()
        .navigationTitle("Why these choices")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section(_ title: String, _ rules: [BlockRule]) -> some View {
        Section {
            ForEach(rules, id: \.self) { rule in
                Text(rule.reason).font(Theme.supporting).foregroundStyle(Theme.yours)
            }
        } header: {
            PlanHeader(text: title)
        }
        .listRowBackground(Theme.surface)
    }
}

/// Today's sessions. A gym row starts its workout on the watch, by the same path as the next-up card.
struct BlockTodayView: View {
    let rows: [PhoneBlockRow]
    /// False while a workout runs or a start is being asked.
    let canStart: Bool
    let start: @MainActor (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Caption(text: "In your block")
            VStack(spacing: Theme.space12) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: Theme.space8) {
                        BlockRowLabel(row: row)
                        if let planned = row.plannedSessionID { startButton(row, planned) }
                    }
                    .frame(minHeight: Theme.minimumTarget)
                }
            }
            .padding(.horizontal, Theme.cardPadding)
            .padding(.vertical, Theme.space12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        }
    }

    private func startButton(_ row: PhoneBlockRow, _ planned: UUID) -> some View {
        Button { start(planned) } label: {
            Image(systemName: "applewatch")
                .foregroundStyle(canStart ? Theme.ground : Theme.offLabel)
                .frame(width: Theme.minimumTarget, height: Theme.minimumTarget)
                .background(canStart ? Theme.saved : Theme.raised, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        .accessibilityLabel("\(PhoneNextUpCard.startTitle), \(row.title)")
    }
}
