import Charts
import SwiftUI
import TrainingSession
import TrainingStore

// F4-04, the Progress tab: Week, Lifts and Running. UI2-4, design v2 (`docs/design/screens-v2.md` section 6, S08): load
// by week as stacked bars with the block's plan, the sport tiles, the lift's estimate as a figure, the running bars,
// and two Later tiles. Every figure, text and VoiceOver label comes from the package's `PhoneProgress` and
// `PhoneLoadChart`, worked out again from the stored sessions; the views lay them out.

struct ProgressTabView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject var runs: RunsModel
    @ObservedObject var bjj: BJJModel
    @ObservedObject var efforts: EffortModel
    // UI2-4: the block's planned load, from the same reads as Today's ring.
    @ObservedObject private var blocks = BlockModel.shared
    @ObservedObject private var plan = PlanModel.shared

    var body: some View {
        Group {
            if model.problem != nil || model.read == nil {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            } else if let progress = PhoneProgress.make(
                model.read, runs: runs.runs, bjj: bjj.sessions, efforts: efforts.efforts, nowMs: model.nowMs,
                clock: model.clock)
            {
                parts(progress)
            } else {
                ContentUnavailableView {
                    Label(ProgressText.couldNotRead, systemImage: "exclamationmark.triangle.fill")
                } actions: {
                    Button("Try again") { readAgain() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.ground)
        .navigationTitle("Progress")
        .onAppear {
            model.refreshTime()
            bjj.refresh()
            efforts.refresh()
        }
    }

    private func readAgain() {
        runs.reload()
        bjj.refresh()
        efforts.refresh()
    }

    private func parts(_ progress: PhoneProgress) -> some View {
        let planned = PhoneProgressPlan.make(blocks.read, library: plan.library, nowMs: model.nowMs, clock: model.clock)
        let chart = PhoneLoadChart.make(progress.week, planned: planned.weeks, note: planned.note)
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.space16) {
                Card {
                    CardHeader(title: ProgressChartText.loadByWeek, aside: ProgressChartText.loadSum)
                    WeekPartView(part: progress.week, chart: chart)
                }
                Card {
                    LiftsPartView(progress: progress, histories: PhoneLiftFigure.histories(model.read))
                }
                Card {
                    CardHeader(title: ProgressChartText.running, aside: ProgressChartText.kmPerWeek)
                    RunningPartView(part: progress.running, runs: runs, clock: model.clock)
                }
                HStack(alignment: .top, spacing: Theme.space8) {
                    LaterTile(title: ProgressChartText.hrZones)
                    LaterTile(title: ProgressChartText.hrvAndSleep)
                }
            }
            .padding(Theme.sideMargin)
        }
    }
}

extension Sport {
    /// The sport's one colour, on every chart.
    var color: Color {
        switch self {
        case .gym: return Theme.gym
        case .running: return Theme.running
        case .bjj: return Theme.bjj
        }
    }

    var symbol: String {
        switch self {
        case .gym: return "dumbbell.fill"
        case .running: return "figure.run"
        case .bjj: return LogBJJButton.symbol
        }
    }
}

// MARK: Shared

/// A card's title, and on the right a quiet word on what it shows, or a control.
private struct CardHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
            Text(title)
                .font(Theme.button)
                .foregroundStyle(Theme.yours)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Theme.space8)
            trailing
        }
    }
}

extension CardHeader where Trailing == QuietText {
    init(title: String, aside: String) {
        self.init(title: title) { QuietText(text: aside) }
    }
}

private struct EmptyPartView: View {
    let part: PhoneEmptyPart
    let symbol: String

    var body: some View {
        HStack(spacing: Theme.space12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(Theme.quiet)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(part.title).font(Theme.button).foregroundStyle(Theme.yours)
                Text(part.detail).font(Theme.supporting).foregroundStyle(Theme.quiet)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// What a chart is about: a quiet line, a large figure and what it covers.
private struct FigureView: View {
    let title: String
    let value: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Theme.supporting).foregroundStyle(Theme.quiet)
            Text(value)
                .font(Theme.figure)
                .foregroundStyle(value == PhoneText.dash ? Theme.quiet : Theme.yours)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let detail {
                Text(detail).font(Theme.supporting).foregroundStyle(Theme.quiet)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The week's figures with two arrows to the week before and after, so every week can be chosen, also one
/// without a bar. VoiceOver reads the figures as one element; a swipe up or down on it does the same.
private struct WeekStepper: ViewModifier {
    let name: String
    let spoken: String
    let isFirst: Bool
    let isLast: Bool
    let step: (_ forward: Bool) -> Void

    func body(content: Content) -> some View {
        HStack(alignment: .top, spacing: 0) {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(name)
                .accessibilityValue(spoken)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: step(true)
                    case .decrement: step(false)
                    @unknown default: break
                    }
                }
            arrow("chevron.left", "Week before", isOff: isFirst) { step(false) }
            arrow("chevron.right", "Week after", isOff: isLast) { step(true) }
        }
    }

    private func arrow(
        _ symbol: String, _ label: String, isOff: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(isOff ? Theme.separator : Theme.suggested)
                .frame(minWidth: Theme.minimumTarget, minHeight: Theme.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOff)
        .accessibilityLabel(label)
    }
}

private struct QuietText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.footnote)
            .foregroundStyle(Theme.quiet)
    }
}

/// The size and the text of the lift's line chart. Its axis text stops growing at the largest ordinary size; the
/// figures above the chart say the same at every size.
private struct ChartFrame: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(height: 150)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// A tap on a chart gives the place on its horizontal axis. Not for VoiceOver, which reads the marks.
private struct ChartTapLayer: View {
    let proxy: ChartProxy
    let tap: (CGFloat) -> Void

    var body: some View {
        GeometryReader { geometry in
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard let plot = proxy.plotFrame else { return }
                    tap(location.x - geometry[plot].origin.x)
                }
        }
        .accessibilityHidden(true)
    }
}

/// Every second week has its date, counted from this week back.
private func shownLabels(_ labels: [String]) -> [String] {
    labels.enumerated().filter { item in (labels.count - 1 - item.offset) % 2 == 0 }.map { item in item.element }
}

/// The bars' sizes: thin marks, a 4 pt rounded end at the top and square at the baseline, a 2 pt gap between parts.
private enum BarMetrics {
    static let loadHeight: CGFloat = 130
    static let distanceHeight: CGFloat = 70
    static let maximumWidth: CGFloat = 24
    static let gap: CGFloat = 2
    static let corner: CGFloat = 4
    /// The least height of a part that has room for its sport's letter.
    static let letterHeight: CGFloat = 13
    /// Above the load bars: room for the letter of a short top part, 2 pt over the bar.
    static let letterRoom: CGFloat = 14
    /// The running scale's numbers, beside the bars.
    static let scaleWidth: CGFloat = 26
    /// The weeks not chosen, while one is.
    static let dimmed = 0.4
    /// The weeks before this one in the running bars: the running colour, darker on the black card.
    static let earlier = 0.48
}

/// A bar's top part: its data end rounded, square at the baseline.
private struct BarTop: Shape {
    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(
            topLeadingRadius: BarMetrics.corner, topTrailingRadius: BarMetrics.corner, style: .continuous
        ).path(in: rect)
    }
}

/// A horizontal line across its frame, to be stroked dashed.
private struct DashLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// The week labels under the bars: every second one, as the charts' axes had them, this week's in white. Their text
/// stops growing at the largest ordinary size; the figures above say the same at every size.
private struct WeekLabels: View {
    let labels: [String]
    let current: String?

    var body: some View {
        let shown = Set(shownLabels(labels))
        HStack(spacing: 0) {
            ForEach(labels, id: \.self) { label in
                Text(shown.contains(label) ? label : " ")
                    .font(.caption2.weight(label == current ? .bold : .regular))
                    .foregroundStyle(label == current ? Theme.yours : Theme.quiet)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityHidden(true)
    }
}

// MARK: Week

/// The load by week. Also the block review's Effort part, with bars whose last week is not this week.
struct WeekPartView: View {
    let part: PhoneWeekPart
    /// The bars; nil makes them from `part`, this week last and without a plan.
    var chart: PhoneLoadChart? = nil
    /// The week tapped; nil is this week.
    @State private var tapped: String? = nil
    @Environment(\.dynamicTypeSize) private var textSize

    /// What the figures and the bars both show.
    private var selected: String? { part.chosen(tapped) }

    private var loadChart: PhoneLoadChart { chart ?? PhoneLoadChart.make(part) }

    var body: some View {
        if let empty = part.empty {
            EmptyPartView(part: empty, symbol: "calendar")
            // A block's plan shows before the first session, with no week to choose yet.
            plan(loadChart, canChoose: false)
        } else if let week = part.week(selected) {
            FigureView(title: "\(week.title) · load", value: week.load, detail: nil)
                .modifier(WeekStepper(
                    name: "Load per week", spoken: week.accessibilityText,
                    isFirst: week == part.weeks.first, isLast: week == part.weeks.last
                ) { forward in
                    tapped = part.label(after: selected, forward: forward)
                })
            if part.bars.isEmpty {
                QuietText(text: ProgressText.rateFirst)
                plan(loadChart, canChoose: true)
            } else {
                bars(loadChart, canChoose: true)
                legend(loadChart)
                note(loadChart)
            }
            Rectangle()
                .fill(Theme.raised)
                .frame(height: 1)
                .accessibilityHidden(true)
            sports(week)
            QuietText(text: week.coverage)
            QuietText(text: ProgressText.loadMeaning)
        }
    }

    /// The plan's line and its legend while no bar is drawn yet, whenever there is a plan; and why there is none when
    /// a read failed.
    @ViewBuilder private func plan(_ chart: PhoneLoadChart, canChoose: Bool) -> some View {
        if chart.hasPlan {
            bars(chart, canChoose: canChoose)
            legend(chart)
        }
        note(chart)
    }

    @ViewBuilder private func note(_ chart: PhoneLoadChart) -> some View {
        if let note = chart.note {
            Label(note, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
    }

    /// Eight stacked bars on one scale: gym, running, then BJJ on top, 2 pt apart within the bar's height; the block's
    /// plan as a dashed white line over its weeks. A tap chooses a week, a tap on it again goes back to this week; the
    /// tiles below then name each sport of it. VoiceOver reads each bar: its week, each sport's load and coverage, and
    /// the total. Without a week to choose (`canChoose` false), a tap does nothing.
    private func bars(_ chart: PhoneLoadChart, canChoose: Bool) -> some View {
        let current = chart.columns.first { column in column.isCurrent }?.label
        let shown = canChoose ? selected : nil
        return VStack(spacing: Theme.space4) {
            // The scale, recessive: what a bar of full height is. On its own line, above the room kept for the
            // letters over short bars, so the two never meet.
            Text(RingText.number(chart.top))
                .font(.caption2)
                .foregroundStyle(Theme.quiet)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHidden(true)
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(chart.columns) { column in
                    LoadColumnView(
                        column: column, chart: chart,
                        isDimmed: shown != nil && shown != column.label, isSelected: shown == column.label
                    ) {
                        guard canChoose else { return }
                        tapped = selected == column.label ? nil : column.label
                    }
                }
            }
            .frame(height: BarMetrics.loadHeight)
            .background(alignment: .bottom) {
                // The baseline, behind the bars so it never covers a short part.
                Rectangle().fill(Theme.separator).frame(height: 1).accessibilityHidden(true)
            }
            .padding(.top, BarMetrics.letterRoom)
            WeekLabels(labels: chart.columns.map { column in column.label }, current: current)
        }
    }

    /// Gym, running, BJJ, and the plan when a line is drawn: identity by name and letter, never by colour alone. In a
    /// row while they fit, one per line when they do not. VoiceOver hears the sports in each bar's words.
    private func legend(_ chart: PhoneLoadChart) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.space12) { legendEntries(chart) }
            VStack(alignment: .leading, spacing: Theme.space4) { legendEntries(chart) }
        }
        .font(Theme.footnote)
        .foregroundStyle(Theme.quiet)
        .accessibilityHidden(true)
    }

    /// Each entry is its own view, so that the stack around them lays them out one by one.
    @ViewBuilder private func legendEntries(_ chart: PhoneLoadChart) -> some View {
        ForEach(Sport.allCases, id: \.self) { sport in
            HStack(spacing: Theme.space4) {
                SportLetter(sport: sport)
                Text(ProgressText.sport(sport))
            }
        }
        if chart.hasPlan {
            HStack(spacing: Theme.space4) {
                DashLine()
                    .stroke(Theme.yours, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    .frame(width: 14, height: 2)
                Text(ProgressChartText.blockPlan)
            }
        }
    }

    /// Beside each other; below each other at the accessibility text sizes.
    private func sports(_ week: PhoneWeekFigures) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.space8))
        return layout {
            ForEach(week.sports, id: \.sport) { figures in
                tile(PhoneSportTile.make(figures))
            }
        }
    }

    /// The sport's glyph in its colour and its name; the load; sessions and minutes.
    private func tile(_ tile: PhoneSportTile) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Theme.space4) {
                Image(systemName: tile.sport.symbol)
                    .foregroundStyle(tile.sport.color)
                Text(tile.name)
                    .foregroundStyle(Theme.quiet)
            }
            .font(.caption.weight(.semibold))
            Text(tile.load)
                .font(Theme.figureSized(.title3))
                .foregroundStyle(tile.load == PhoneText.dash ? Theme.quiet : Theme.yours)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(tile.line)
                .font(Theme.footnote.monospacedDigit())
                .foregroundStyle(Theme.quiet)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.accessibilityText)
    }
}

/// A sport's letter on its colour: the legend's key, as on the bars' parts.
private struct SportLetter: View {
    let sport: Sport

    var body: some View {
        Text(ProgressChartText.letter(sport))
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Theme.ground)
            .frame(width: 13, height: 13)
            .background(sport.color, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
    }
}

/// One week's stacked bar, and the plan's dash over it. Each part is where the package puts it
/// (`PhoneLoadChart.spans`): the gaps are inside the bar, so its top is its total and meets a plan of the same load.
private struct LoadColumnView: View {
    let column: PhoneLoadColumn
    let chart: PhoneLoadChart
    let isDimmed: Bool
    let isSelected: Bool
    let tap: () -> Void

    private var height: Double { Double(BarMetrics.loadHeight) }
    private var gap: Double { Double(BarMetrics.gap) }
    private var spans: [PhoneBarSpan] { chart.spans(column.segments, height: height, gap: gap) }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                // Gym at the baseline, then running, then BJJ. Only the top part has the rounded end.
                ForEach(Array(column.segments.indices), id: \.self) { index in
                    part(column.segments[index], span: spans[index], isTop: index == column.segments.count - 1)
                }
            }
            .frame(maxWidth: BarMetrics.maximumWidth, maxHeight: .infinity, alignment: .bottom)
            .padding(.horizontal, 3)
            .opacity(isDimmed ? BarMetrics.dimmed : 1)
            if let planned = column.planned {
                DashLine()
                    .stroke(Theme.yours, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    .frame(height: 2)
                    .offset(y: 1 - CGFloat(chart.points(planned, height: height)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { tap() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(column.accessibilityLabel)
        .accessibilityValue(column.accessibilityValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The part from its bottom to its top on the scale, with its sport's letter where it fits. The top part too
    /// short for it has its letter just above the bar, in its colour. A short part lower in the bar is named by
    /// VoiceOver and by the tiles of the chosen week.
    private func part(_ segment: PhoneLoadSegment, span: PhoneBarSpan, isTop: Bool) -> some View {
        let fits = CGFloat(span.height) >= BarMetrics.letterHeight
        let shape = isTop ? AnyShape(BarTop()) : AnyShape(Rectangle())
        return shape
            .fill(segment.sport.color)
            .frame(height: CGFloat(span.height))
            .overlay {
                if fits { letter(segment.sport, color: Theme.ground) }
            }
            .overlay(alignment: .top) {
                if isTop && !fits {
                    letter(segment.sport, color: segment.sport.color)
                        .fixedSize()
                        .alignmentGuide(.top) { dimensions in dimensions[.bottom] + 2 }
                }
            }
            .offset(y: -CGFloat(span.bottom))
    }

    private func letter(_ sport: Sport, color: Color) -> some View {
        Text(ProgressChartText.letter(sport))
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
    }
}

/// One week's distance bar: this week in the running colour, the weeks before darker.
private struct DistanceColumnView: View {
    let week: PhoneDistanceWeek
    let bar: PhoneDistanceBar?
    let scale: PhoneDistanceScale
    let isCurrent: Bool
    let isDimmed: Bool
    let isSelected: Bool
    let tap: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            if let bar {
                BarTop()
                    .fill(isCurrent ? Theme.running : Theme.running.opacity(BarMetrics.earlier))
                    .frame(height: max(1, BarMetrics.distanceHeight * CGFloat(scale.fraction(bar.kilometres))))
                    .frame(maxWidth: BarMetrics.maximumWidth)
                    .padding(.horizontal, 3)
                    .opacity(isDimmed ? BarMetrics.dimmed : 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { tap() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(bar?.accessibilityLabel ?? week.title)
        .accessibilityValue(bar?.accessibilityValue ?? week.detail)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The running scale's lines at its top and its middle, recessive.
private struct ScaleLines: View {
    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.raised).frame(height: 1)
            Spacer(minLength: 0)
            Rectangle().fill(Theme.raised).frame(height: 1)
            Spacer(minLength: 0)
        }
        .accessibilityHidden(true)
    }
}

/// The running scale's numbers, beside its lines. Their text stops growing at the largest ordinary size; each bar
/// says its distance to VoiceOver and when chosen.
private struct ScaleNumbers: View {
    let top: String
    let middle: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            number(top).offset(y: -7)
            number(middle).offset(y: BarMetrics.distanceHeight / 2 - 7)
        }
        .frame(width: BarMetrics.scaleWidth, height: BarMetrics.distanceHeight, alignment: .topLeading)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityHidden(true)
    }

    private func number(_ text: String) -> some View {
        Text(text)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Theme.quiet)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
    }
}

// MARK: Lifts

private struct LiftsPartView: View {
    let progress: PhoneProgress
    let histories: [LiftID: LiftHistory]
    /// Nil is the last exercise trained.
    @State private var liftID: LiftID? = nil
    /// The workout tapped; nil is the newest.
    @State private var workoutID: UUID? = nil

    var body: some View {
        if let lift = progress.lift(liftID), let point = lift.point(workoutID) {
            CardHeader(title: ProgressChartText.lifts) {
                Picker("Exercise", selection: chosen(lift)) {
                    ForEach(progress.lifts, id: \.id) { item in
                        Text(item.title).tag(item.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(Theme.yours)
            }
            if let figure = PhoneLiftFigure.make(lift, shown: workoutID, history: histories[lift.id]) {
                estimate(figure)
                bestSet(point)
            } else {
                // No estimate for this workout (P5): the best set is the figure, as before.
                FigureView(title: "\(point.day) · best set", value: point.best, detail: nil)
                    .accessibilityElement(children: .combine)
                if let estimate = point.estimate {
                    Text(estimate).font(Theme.supporting).foregroundStyle(Theme.yours)
                }
            }
            if let source = point.estimateSource { QuietText(text: source) }
            if lift.showsChart {
                QuietText(text: lift.scale)
                    .padding(.top, Theme.space4)
                chart(lift, shown: point)
            } else {
                QuietText(text: ProgressText.oneWorkout)
            }
        } else {
            CardHeader(title: ProgressChartText.lifts) { EmptyView() }
            EmptyPartView(part: PhoneProgress.noLifts, symbol: Sport.gym.symbol)
        }
    }

    /// "40 kg each, est. 1RM" with the Figure, and its change since the first estimate, in white (rule V3).
    private func estimate(_ figure: PhoneLiftFigure) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
            Text(figure.value)
                .font(Theme.figure)
                .foregroundStyle(Theme.yours)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(figure.unit)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            Spacer(minLength: Theme.space8)
            if let change = figure.change {
                Text(change)
                    .font(Theme.footnote.weight(.bold).monospacedDigit())
                    .foregroundStyle(Theme.yours)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(figure.accessibilityText)
    }

    private func bestSet(_ point: PhoneLiftPoint) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space4) {
            Text("\(point.day) · best set")
                .foregroundStyle(Theme.quiet)
            Text(point.best)
                .foregroundStyle(Theme.yours)
        }
        .font(Theme.footnote)
        .accessibilityElement(children: .combine)
    }

    private func chosen(_ lift: PhoneLift) -> Binding<LiftID> {
        Binding(
            get: { lift.id },
            set: { id in
                liftID = id
                workoutID = nil
            })
    }

    private func date(_ point: PhoneLiftPoint) -> Date {
        Date(timeIntervalSince1970: Double(point.startedAtMs) / 1000)
    }

    /// One scale: the best set, as before. The shown workout's point is larger, the newest until one is tapped.
    private func chart(_ lift: PhoneLift, shown: PhoneLiftPoint) -> some View {
        Chart(lift.points, id: \.workoutID) { point in
            LineMark(x: .value("Day", date(point)), y: .value("Best set", point.value))
                .foregroundStyle(Sport.gym.color)
                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                .accessibilityHidden(true)
            PointMark(x: .value("Day", date(point)), y: .value("Best set", point.value))
                .foregroundStyle(Sport.gym.color)
                .symbolSize(point.workoutID == shown.workoutID ? 160 : 50)
                .accessibilityLabel(point.day)
                .accessibilityValue(point.accessibilityValue)
        }
        .chartYScale(domain: lift.valueRange)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(Theme.raised)
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                    .foregroundStyle(Theme.quiet)
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(Theme.raised)
                AxisValueLabel().foregroundStyle(Theme.quiet)
            }
        }
        .chartOverlay { proxy in
            ChartTapLayer(proxy: proxy) { x in
                guard let day = proxy.value(atX: x, as: Date.self) else { return }
                workoutID = lift.nearest(day)?.workoutID
            }
        }
        .modifier(ChartFrame())
    }
}

// MARK: Running

private struct RunningPartView: View {
    let part: PhoneRunningPart
    let runs: RunsModel
    let clock: PhoneClock
    /// The week tapped; nil is this week.
    @State private var tapped: String? = nil
    @Environment(\.dynamicTypeSize) private var textSize

    /// What the figures and the bars both show.
    private var selected: String? { part.chosen(tapped) }

    var body: some View {
        if let empty = part.empty {
            EmptyPartView(part: empty, symbol: Sport.running.symbol)
            if part.offersConnect {
                NavigationLink {
                    RunsSettingsView(model: runs, clock: clock)
                } label: {
                    SecondaryButtonLabel(title: "Connect runs")
                }
            }
        } else {
            if let week = part.week(selected) {
                FigureView(title: "\(week.title) · distance", value: week.distance, detail: week.detail)
                    .modifier(WeekStepper(
                        name: "Distance per week", spoken: week.accessibilityText,
                        isFirst: week == part.weeks.first, isLast: week == part.weeks.last
                    ) { forward in
                        tapped = part.label(after: selected, forward: forward)
                    })
            }
            if part.bars.isEmpty {
                QuietText(text: ProgressText.noDistance)
            } else {
                distanceBars
            }
            latest
        }
    }

    /// Eight bars on one scale: this week in the running colour, the weeks before darker. A quiet scale beside them,
    /// its top and its middle in whole kilometres. A tap chooses a week, as on the load bars. VoiceOver reads each
    /// week.
    private var distanceBars: some View {
        let scale = PhoneDistanceScale.make(part.bars)
        let current = part.weeks.last?.label
        return HStack(alignment: .top, spacing: Theme.space4) {
            VStack(spacing: Theme.space4) {
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(part.weeks, id: \.label) { week in
                        DistanceColumnView(
                            week: week, bar: part.bars.first(where: { item in item.label == week.label }),
                            scale: scale, isCurrent: week.label == current,
                            isDimmed: selected != nil && selected != week.label, isSelected: selected == week.label
                        ) {
                            tapped = selected == week.label ? nil : week.label
                        }
                    }
                }
                .frame(height: BarMetrics.distanceHeight)
                .background { ScaleLines() }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Theme.separator).frame(height: 1).accessibilityHidden(true)
                }
                WeekLabels(labels: part.weeks.map { week in week.label }, current: current)
            }
            ScaleNumbers(top: scale.topText, middle: scale.middleText)
        }
        .padding(.top, Theme.space8)
    }

    private var latest: some View {
        VStack(alignment: .leading, spacing: 0) {
            QuietText(text: ProgressChartText.latestRuns)
                .padding(.top, Theme.space8)
                .accessibilityAddTraits(.isHeader)
            ForEach(part.latest, id: \.runID) { row in
                Rectangle()
                    .fill(Theme.raised)
                    .frame(height: 1)
                    .accessibilityHidden(true)
                NavigationLink {
                    RunDetailView(model: runs, runID: row.runID, clock: clock)
                } label: {
                    paceRow(row)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Beside each other; below each other at the accessibility text sizes.
    private func paceRow(_ row: PhonePaceRow) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.space8))
        return HStack(spacing: Theme.space8) {
            layout {
                Text(row.day)
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(row.distance)
                    .font(Theme.supporting.monospacedDigit())
                    .foregroundStyle(Theme.quiet)
                Text(row.pace)
                    .font(Theme.setValue)
                    .foregroundStyle(row.pace == PhoneText.dash ? Theme.quiet : Theme.yours)
            }
            Image(systemName: "chevron.right")
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(Theme.quiet)
                .accessibilityHidden(true)
        }
        .frame(minHeight: Theme.minimumTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityText)
    }
}
