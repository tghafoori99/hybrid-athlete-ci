import Charts
import SwiftUI
import TrainingSession
import TrainingStore

// F4-04, the Progress tab: Week, Lifts and Running. Every figure, text and VoiceOver label comes from the
// package's `PhoneProgress`, worked out again from the stored sessions; the views lay them out.

struct ProgressTabView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject var runs: RunsModel
    @ObservedObject var bjj: BJJModel
    @ObservedObject var efforts: EffortModel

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
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space12) {
                Caption(text: "Week")
                Card { WeekPartView(part: progress.week) }
                    .padding(.bottom, Theme.space12)
                Caption(text: "Lifts")
                Card { LiftsPartView(progress: progress) }
                    .padding(.bottom, Theme.space12)
                Caption(text: "Running")
                Card { RunningPartView(part: progress.running, runs: runs, clock: model.clock) }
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
                .font(Theme.metric)
                .foregroundStyle(value == PhoneText.dash ? Theme.quiet : Theme.yours)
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

/// The size and the text of every chart. Its axis text stops growing at the largest ordinary size; the
/// figures above the chart say the same at every size.
private struct ChartFrame: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(height: 180)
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

// MARK: Week

private struct WeekPartView: View {
    let part: PhoneWeekPart
    /// The week tapped; nil is this week.
    @State private var tapped: String? = nil
    @Environment(\.dynamicTypeSize) private var textSize

    /// What the figures and the bars both show.
    private var selected: String? { part.chosen(tapped) }

    var body: some View {
        if let empty = part.empty {
            EmptyPartView(part: empty, symbol: "calendar")
        } else if let week = part.week(selected) {
            FigureView(title: "\(week.title) · load", value: week.load, detail: week.coverage)
                .modifier(WeekStepper(
                    name: "Load per week", spoken: week.accessibilityText,
                    isFirst: week == part.weeks.first, isLast: week == part.weeks.last
                ) { forward in
                    tapped = part.label(after: selected, forward: forward)
                })
            sports(week)
            if part.bars.isEmpty {
                QuietText(text: ProgressText.rateFirst)
            } else {
                chart
            }
            QuietText(text: ProgressText.loadMeaning)
        }
    }

    /// Beside each other; below each other at the accessibility text sizes.
    private func sports(_ week: PhoneWeekFigures) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.space8))
        return layout {
            ForEach(week.sports, id: \.sport) { figures in
                tile(figures)
            }
        }
        .padding(.vertical, Theme.space4)
    }

    private func tile(_ figures: PhoneSportFigures) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Theme.space8) {
                Image(systemName: figures.sport.symbol)
                    .foregroundStyle(figures.sport.color)
                Text(figures.sessions)
                    .font(Theme.metric)
                    .foregroundStyle(figures.sessions == PhoneText.dash ? Theme.quiet : Theme.yours)
            }
            Text(figures.minutes)
                .font(Theme.supporting.monospacedDigit())
                .foregroundStyle(Theme.yours)
            Text(figures.load)
                .font(Theme.supporting.monospacedDigit())
                .foregroundStyle(Theme.quiet)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(figures.accessibilityText)
    }

    private var chart: some View {
        let labels = part.weeks.map { week in week.label }
        return Chart(part.bars, id: \.accessibilityLabel) { bar in
            BarMark(
                x: .value("Week", bar.weekLabel), y: .value("Load", Int(bar.load)), width: .ratio(0.6))
                .foregroundStyle(by: .value("Sport", ProgressText.sport(bar.sport)))
                .opacity(selected == nil || selected == bar.weekLabel ? 1 : 0.4)
                .accessibilityLabel(bar.accessibilityLabel)
                .accessibilityValue(bar.accessibilityValue)
        }
        .chartXScale(domain: labels)
        .chartForegroundStyleScale(
            domain: Sport.allCases.map { sport in ProgressText.sport(sport) },
            range: Sport.allCases.map { sport in sport.color })
        .chartLegend(position: .top, alignment: .leading)
        .chartXAxis {
            AxisMarks(values: shownLabels(labels)) { _ in
                AxisValueLabel()
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3))
        }
        .chartOverlay { proxy in
            ChartTapLayer(proxy: proxy) { x in
                guard let label = proxy.value(atX: x, as: String.self) else { return }
                tapped = selected == label ? nil : label
            }
        }
        .modifier(ChartFrame())
    }
}

// MARK: Lifts

private struct LiftsPartView: View {
    let progress: PhoneProgress
    /// Nil is the last exercise trained.
    @State private var liftID: LiftID? = nil
    /// The workout tapped; nil is the newest.
    @State private var workoutID: UUID? = nil

    var body: some View {
        if let lift = progress.lift(liftID), let point = lift.point(workoutID) {
            Picker("Exercise", selection: chosen(lift)) {
                ForEach(progress.lifts, id: \.id) { item in
                    Text(item.title).tag(item.id)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            // The menu's own inset, so its text lines up with the card.
            .padding(.leading, -Theme.space12)
            FigureView(title: "\(point.day) · best set", value: point.best, detail: nil)
                .accessibilityElement(children: .combine)
            if let estimate = point.estimate {
                VStack(alignment: .leading, spacing: 2) {
                    Text(estimate).font(Theme.supporting).foregroundStyle(Theme.yours)
                    if let source = point.estimateSource { QuietText(text: source) }
                }
                .accessibilityElement(children: .combine)
            }
            if lift.showsChart {
                QuietText(text: lift.scale)
                    .padding(.top, Theme.space4)
                chart(lift, shown: point)
            } else {
                QuietText(text: ProgressText.oneWorkout)
            }
        } else {
            EmptyPartView(part: PhoneProgress.noLifts, symbol: Sport.gym.symbol)
        }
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

    /// One scale: the best set. The estimate stays in words.
    private func chart(_ lift: PhoneLift, shown: PhoneLiftPoint) -> some View {
        Chart(lift.points, id: \.workoutID) { point in
            LineMark(x: .value("Day", date(point)), y: .value("Best set", point.value))
                .foregroundStyle(Sport.gym.color)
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
                AxisGridLine()
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3))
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
                QuietText(text: "km per week")
                    .padding(.top, Theme.space4)
                chart
            }
            latest
        }
    }

    private var chart: some View {
        let labels = part.weeks.map { week in week.label }
        return Chart(part.bars, id: \.label) { bar in
            BarMark(
                x: .value("Week", bar.label), y: .value("Distance", bar.kilometres), width: .ratio(0.6))
                .foregroundStyle(Sport.running.color)
                .opacity(selected == nil || selected == bar.label ? 1 : 0.4)
                .accessibilityLabel(bar.accessibilityLabel)
                .accessibilityValue(bar.accessibilityValue)
        }
        .chartXScale(domain: labels)
        .chartXAxis {
            AxisMarks(values: shownLabels(labels)) { _ in
                AxisValueLabel()
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3))
        }
        .chartOverlay { proxy in
            ChartTapLayer(proxy: proxy) { x in
                guard let label = proxy.value(atX: x, as: String.self) else { return }
                tapped = selected == label ? nil : label
            }
        }
        .modifier(ChartFrame())
    }

    private var latest: some View {
        VStack(alignment: .leading, spacing: 0) {
            QuietText(text: "Latest runs")
                .padding(.top, Theme.space8)
                .accessibilityAddTraits(.isHeader)
            ForEach(part.latest, id: \.runID) { row in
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
