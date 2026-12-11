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

/// The slot above Workouts: `Plan a block`, or the active block's card (UI2-2, design v2 S01) with the suggestion strip
/// under it. The card opens the block week.
struct BlockSection: View {
    @ObservedObject var blocks: BlockModel
    @ObservedObject var model: PhoneModel
    // The card's done load is Progress's, from the same reads as Today's ring.
    @ObservedObject private var plan = PlanModel.shared
    @ObservedObject private var runs = RunsModel.shared
    @ObservedObject private var bjj = BJJModel.shared
    @ObservedObject private var efforts = EffortModel.shared

    var body: some View {
        Section {
            if blocks.read == nil {
                Button(BlockText.couldNotRead) { blocks.reload() }
                    .foregroundStyle(Theme.failed)
            } else if let block = blocks.block(model) {
                NavigationLink {
                    BlockWeekView(blocks: blocks, model: model, week: block.currentWeek)
                } label: {
                    BlockCardLabel(block: block, card: card(block))
                }
                if let next = blocks.suggestions(model)?.next {
                    SuggestionStrip(question: next.question) { blocks.open(next) }
                        .listRowInsets(EdgeInsets(
                            top: Theme.space4, leading: Theme.space12, bottom: Theme.space12, trailing: Theme.space12))
                }
            } else {
                Button { blocks.openSetup() } label: {
                    Label(BlockText.noBlockButton, systemImage: "calendar.badge.plus")
                        .font(Theme.button)
                        .foregroundStyle(Theme.suggested)
                        .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight, alignment: .leading)
                }
            }
        }
        .listRowBackground(Theme.surface)
    }

    /// The sessions are grouped into weeks once for the whole card.
    private func card(_ block: PhoneBlock) -> PhoneBlockCard? {
        let sessions = PhoneProgress.sessions(model.read, runs: runs.runs, bjj: bjj.sessions, efforts: efforts.efforts)
        return PhoneBlockCard.make(
            blocks.read, block: block, library: plan.library,
            weeks: sessions.map { list -> SessionWeeks in SessionWeeks(list, calendar: model.clock.calendar) },
            nowMs: model.nowMs, clock: model.clock)
    }
}

/// The block card: name and dates, the 72 pt ring with the share of the block's planned load done so far, one bar per
/// week (done Quiet, this week white, later weeks dashed at their planned height), and this week's day nodes, one per
/// session. Read as one element, every day with its date, sports and states.
struct BlockCardLabel: View {
    let block: PhoneBlock
    /// Nil only in the moment the block ends.
    let card: PhoneBlockCard?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space12) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                Text(block.name)
                    .font(Theme.cardTitle)
                    .foregroundStyle(Theme.yours)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.space8)
                if let card {
                    Text(card.dates)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                        .fixedSize()
                }
            }
            HStack(alignment: .center, spacing: Theme.space12) {
                if let load = card?.load {
                    WeekRingView(ring: load.ring, diameter: 72, track: Theme.raised)
                }
                VStack(alignment: .leading, spacing: Theme.space8) {
                    Text(block.line)
                        .font(Theme.footnote.weight(.semibold))
                        .foregroundStyle(Theme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                    // Without the plan or the training there are no bars, a part would look complete: the note says
                    // which read failed.
                    if let load = card?.load {
                        BlockBarsView(bars: load.bars)
                    } else if let note = card?.note {
                        Text(note).font(Theme.footnote).foregroundStyle(Theme.quiet)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DayDotsView(days: card?.days ?? block.cardWeek.days)
        }
        .padding(.vertical, Theme.space4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card?.accessibilityText ?? block.cardAccessibilityText)
    }
}

/// One bar per week of the block, from week 1 to the last: done load in Quiet, this week in white, a later week dashed
/// at its planned height. A week under way or over whose load is not known is a dotted outline at its plan, never a
/// filled bar; a real 0 has no height. The card reads them in words.
struct BlockBarsView: View {
    let bars: [PhoneBlockBar]
    var height: CGFloat = 44

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(bars) { bar in
                let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
                Group {
                    if bar.showsMissingMark {
                        // Not known and nothing planned: a small dotted mark, so that the week never disappears.
                        shape.strokeBorder(Theme.quiet, style: StrokeStyle(lineWidth: 1.5, dash: [1, 3]))
                    } else if bar.isUnknown {
                        shape.strokeBorder(Theme.quiet, style: StrokeStyle(lineWidth: 1.5, dash: [1, 3]))
                    } else {
                        switch bar.kind {
                        case .done: shape.fill(Theme.quiet)
                        case .current: shape.fill(Theme.yours)
                        case .later: shape.strokeBorder(Theme.offLabel, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: bar.showsMissingMark ? 6 : height * CGFloat(bar.height))
            }
        }
        .frame(height: height, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

/// This week's days with their weekday's letter: one small node per session, so a day with two shows both states
/// (done filled, to do outlined, missed dashed in Caution), a free day a dash, today white. The card says each day in
/// words.
struct DayDotsView: View {
    let days: [PhoneBlockDay]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(days) { day in
                VStack(spacing: 3) {
                    ForEach(Array(day.nodes.enumerated()), id: \.offset) { _, node in
                        if node.isLeftOut, let sport = node.sport {
                            LeftOutNode(sport: sport)
                        } else {
                            DayNodeView(sport: node.sport, state: node.state, isToday: false, width: 26, height: 18)
                        }
                    }
                    Text(day.weekday.prefix(1))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(day.isToday ? Theme.yours : Theme.quiet)
                        .padding(.horizontal, 6)
                        .background {
                            if day.isToday { Capsule().strokeBorder(Theme.yours, lineWidth: 1.5) }
                        }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityHidden(true)
    }
}

/// An optional session whose day is over and that was not done: its sport's glyph in a dashed outline of its colour,
/// on Ground. Neither a free day (a dash) nor a missed one (Caution).
struct LeftOutNode: View {
    let sport: Sport

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        ZStack {
            shape.fill(Theme.ground)
            shape.strokeBorder(sport.color.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
            Image(systemName: sport.symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(sport.color.opacity(0.7))
        }
        .frame(width: 26, height: 18)
        .accessibilityHidden(true)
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

/// "Week 2 of 6" and its dates between two round arrows.
struct BlockWeekHeader: View {
    let week: PhoneBlockWeek
    let count: Int
    @Binding var selection: Int

    var body: some View {
        HStack {
            arrow("chevron.left", "Previous week", to: selection - 1)
            VStack(spacing: 2) {
                Text(week.title)
                    .font(.title2.bold())
                    .foregroundStyle(Theme.yours)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(week.dates).font(Theme.supporting).foregroundStyle(Theme.quiet)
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
                .font(Theme.button)
                .foregroundStyle(isThere ? Theme.yours : Theme.offLabel)
                .frame(width: Theme.minimumTarget, height: Theme.minimumTarget)
                .background(Theme.raised, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isThere)
        .accessibilityLabel(name)
    }
}

/// The block by week (UI2-2, design v2 S02): the week header, then per week its ring card with the sport counts, the
/// suggestion strip, the week line with dates and states, a group with Runs on the watch, Take it easier and So far,
/// and the reps-in-reserve footer. Other weeks by swipe or with the arrows.
struct BlockWeekView: View {
    @ObservedObject var blocks: BlockModel
    @ObservedObject var model: PhoneModel
    @ObservedObject private var plan = PlanModel.shared
    @ObservedObject private var runs = RunsModel.shared
    @ObservedObject private var bjj = BJJModel.shared
    @ObservedObject private var efforts = EffortModel.shared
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
        // Grouped into weeks once for every page.
        let weeks = sessions.map { list -> SessionWeeks in SessionWeeks(list, calendar: model.clock.calendar) }
        return VStack(spacing: Theme.space8) {
            BlockWeekHeader(week: block.weeks[shown(block) - 1], count: block.weeks.count, selection: $week)
                .padding(.horizontal, Theme.sideMargin)
            TabView(selection: $week) {
                ForEach(block.weeks) { item in
                    page(
                        item, hasRuns: block.hasRuns, suggestions: suggestions, weeks: weeks,
                        isCurrent: item.number == block.currentWeek
                    )
                    .tag(item.number)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .navigationTitle(block.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // The editor needs the library: without it Edit is off, and Plan has the row that reads it again.
                Button("Edit") { blocks.openEditor() }
                    .disabled(plan.library == nil)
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

    private var sessions: [SportSession]? {
        PhoneProgress.sessions(model.read, runs: runs.runs, bjj: bjj.sessions, efforts: efforts.efforts)
    }

    private func page(
        _ week: PhoneBlockWeek, hasRuns: Bool, suggestions: PhoneSuggestions?, weeks: SessionWeeks?, isCurrent: Bool
    ) -> some View {
        // Running is a known figure only after a read of Health that reached its end, as in the Runs settings.
        let load = PhoneBlockWeekLoad.make(
            week.number, blocks: blocks.read, library: plan.library, weeks: weeks,
            runs: RunReadState.make(runs.runs, failure: runs.failure), nowMs: model.nowMs, clock: model.clock)
        let lines = week.lineDays(nowMs: model.nowMs, clock: model.clock)
        return List {
            if let load {
                Section {
                    BlockWeekRingCard(load: load)
                }
                .listRowBackground(Theme.surface)
            }
            if let next = suggestions?.next {
                Section {
                    SuggestionStrip(question: next.question) { blocks.open(next) }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            Section {
                ForEach(Array(week.days.enumerated()), id: \.element.id) { index, day in
                    let isLater = lines.indices.contains(index) && lines[index].isLater
                    let spine = WeekSpine.Part.at(index, of: week.days.count)
                    Group {
                        if let suggestions, suggestions.canMark(day.day) {
                            MarkableDayRow(
                                day: day, mark: suggestions.mark(on: day.day), isLater: isLater, spine: spine
                            ) { mark in
                                problem = blocks.mark(day.day, as: mark)
                            }
                        } else {
                            BlockDayRow(day: day, isLater: isLater, spine: spine)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: Theme.space8))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Theme.ground)
                }
            }
            Section {
                if hasRuns { PlannedRunsRow(blocks: blocks) }
                if isCurrent, let easier = suggestions?.easier {
                    Button { blocks.open(easier) } label: {
                        Label(SuggestionText.easier, systemImage: "leaf").foregroundStyle(Theme.suggested)
                    }
                }
                SoFarRow(model: model)
            } footer: {
                Label("Gym: \(week.effort)", systemImage: Sport.gym.symbol)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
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

/// The week's ring at 96 pt, with behind or ahead of plan by today, the sport counts and how many are rated. The ring
/// keeps its size; at the largest text sizes the words go under it. When the training could not be read the card stays,
/// without a ring, and says so.
struct BlockWeekRingCard: View {
    let load: PhoneBlockWeekLoad
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Theme.space16))
        layout {
            if let ring = load.ring {
                WeekRingView(ring: ring, diameter: 96, track: Theme.raised)
            }
            VStack(alignment: .leading, spacing: Theme.space4) {
                if let pace = load.ring?.pace {
                    Text(pace.text)
                        .font(Theme.supporting.weight(.semibold))
                        .foregroundStyle(pace.isCaution ? Theme.caution : Theme.quiet)
                }
                if !load.countsText.isEmpty {
                    Text(load.countsText)
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.yours)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(load.countsAccessibilityText)
                }
                if let rated = load.ring?.rated {
                    Text(rated).font(Theme.footnote).foregroundStyle(Theme.quiet)
                }
                if let note = load.note {
                    Text(note).font(Theme.footnote).foregroundStyle(Theme.quiet)
                } else if let footer = load.ring?.footer {
                    Text(footer).font(Theme.footnote).foregroundStyle(Theme.quiet)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Theme.space4)
    }
}

/// F4-05: the switch for the block's runs in Apple's Workout app, with its state under it.
struct PlannedRunsRow: View {
    @ObservedObject var blocks: BlockModel

    var body: some View {
        let state = blocks.plannedRuns
        Toggle(isOn: Binding(
            get: { state.isOn || state.isAsking },
            set: { isOn in blocks.turnRuns(on: isOn) })
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Label(PlannedRunsSwitch.title, systemImage: "applewatch")
                if let line = state.line {
                    Text(line).font(Theme.footnote).foregroundStyle(Theme.quiet)
                }
            }
        }
        .disabled(state.isAsking)
    }
}

/// So far: the review of the running block once a week of it is over.
struct SoFarRow: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject private var reviews = ReviewModel.shared

    var body: some View {
        if let blockID = reviews.reviews(model)?.soFar {
            NavigationLink {
                ReviewScreen(model: model, blockID: blockID)
            } label: {
                Label(ReviewText.soFar, systemImage: "checklist")
            }
        }
    }
}

/// The 2 pt Raised spine of the week line behind a row's node: from the first node to the last.
struct WeekSpine: View {
    enum Part {
        case first, middle, last, only

        static func at(_ index: Int, of count: Int) -> Part {
            if count <= 1 { return .only }
            if index == 0 { return .first }
            return index == count - 1 ? .last : .middle
        }
    }

    let part: Part
    /// Where the node's middle is, from the top of the row.
    let middle: CGFloat

    var body: some View {
        GeometryReader { space in
            let top: CGFloat = part == .first || part == .only ? middle : 0
            let bottom: CGFloat = part == .last || part == .only ? min(middle, space.size.height) : space.size.height
            Rectangle()
                .fill(Theme.raised)
                .frame(width: 2, height: max(0, bottom - top))
                .offset(x: space.size.width / 2 - 1, y: top)
        }
        .accessibilityHidden(true)
    }
}

/// One day: its node, weekday and date, then its sessions and any extra work, each with its sport, time and state. On
/// the week line with its spine, and today edged in its sport's colour as on Today's week line; in a draft without.
/// Rows after today have Quiet titles. At the largest text sizes the date goes above the sessions, and a state that
/// does not fit beside its title goes under it.
struct BlockDayRow: View {
    let day: PhoneBlockDay
    var isLater = false
    var spine: WeekSpine.Part? = nil
    /// F5-02: the owner's mark of the day, under its sessions.
    var mark: BlockDayMark? = nil
    /// The row opens the day's menu.
    var showsMenu = false
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let node = day.node
        let isCard = spine != nil && day.isToday
        HStack(alignment: .top, spacing: Theme.space8) {
            DayNodeView(sport: node.sport, state: node.state, isToday: node.isToday)
                .frame(width: WeekLineMetrics.nodeColumn, height: WeekLineMetrics.todayNode)
            content
                .padding(isCard ? Theme.space12 : 0)
                .background {
                    if isCard {
                        RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous).fill(Theme.surface)
                    }
                }
                .overlay {
                    if isCard {
                        RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous)
                            .strokeBorder(node.sport?.color ?? Theme.raised, lineWidth: 1.5)
                    }
                }
            if showsMenu {
                Image(systemName: "ellipsis")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .padding(.top, Theme.space12)
            }
        }
        .padding(.vertical, Theme.space8)
        .frame(minHeight: 52, alignment: .top)
        .background(alignment: .topLeading) {
            if let spine {
                WeekSpine(part: spine, middle: Theme.space8 + WeekLineMetrics.todayNode / 2)
                    .frame(width: WeekLineMetrics.nodeColumn)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.lineAccessibilityText)
    }

    private var content: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space4))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.space8))
        return layout {
            VStack(alignment: .leading, spacing: 0) {
                Text(day.weekday)
                    .font(Theme.supporting.weight(.bold))
                    .foregroundStyle(day.isToday ? Theme.yours : Theme.quiet)
                Text(day.date).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .frame(minWidth: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: Theme.space8) {
                if day.isFree {
                    Text(RingText.free).font(Theme.row).foregroundStyle(Theme.quiet)
                }
                ForEach(Array((day.sessions + day.extras).enumerated()), id: \.offset) { _, row in
                    BlockSessionLine(row: row, isLater: isLater)
                }
                if let mark {
                    Label(SuggestionText.mark(mark), systemImage: mark == .cannotTrain ? "nosign" : "clock")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.caution)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, Theme.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A session of the day: its sport's glyph, title and time, the watch when the run is in the Workout app, and its
/// state: Done, Done Tue, To do, Missed (Caution), Optional or Extra. The state goes under the title when both do not
/// fit on the line.
struct BlockSessionLine: View {
    let row: PhoneBlockRow
    var isLater = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
            Image(systemName: row.sport.symbol)
                .font(Theme.footnote)
                .foregroundStyle(row.sport.color)
                .frame(width: 18)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                    words
                    Spacer(minLength: Theme.space8)
                    status
                }
                VStack(alignment: .leading, spacing: Theme.space4) {
                    words
                    status
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.title)
                .font(Theme.row)
                .foregroundStyle(isLater ? Theme.quiet : Theme.yours)
                .fixedSize(horizontal: false, vertical: true)
            Text(row.detail).font(Theme.footnote).foregroundStyle(Theme.quiet)
        }
    }

    private var status: some View {
        HStack(spacing: Theme.space8) {
            if row.isOnWatch {
                Image(systemName: "applewatch").font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            Text(row.stateText)
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(row.state == .missed ? Theme.caution : Theme.quiet)
                .fixedSize()
        }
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
