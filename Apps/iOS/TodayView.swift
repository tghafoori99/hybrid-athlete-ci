import SwiftUI
import TrainingSession
import TrainingStore

/// P1 Today. What is happening now, from the phone's own store only. The link status and any
/// banner come before the card, so VoiceOver reads them first.
struct TodayView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject private var start = PhoneStartModel.shared
    @ObservedObject private var plan = PlanModel.shared
    @ObservedObject private var blocks = BlockModel.shared
    /// F5-01: what the last start asked for, so `Try again` asks for the same workout.
    @State private var asked: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space16) {
                Text(dateLine)
                    .font(Theme.supporting)
                    .foregroundStyle(Theme.quiet)
                if model.problem != nil || model.read == nil {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                } else if let read = model.read {
                    content(PhoneToday.make(read, link: model.link, nowMs: model.nowMs, clock: model.clock), read.plans)
                }
            }
            .padding(.horizontal, Theme.sideMargin)
            .padding(.bottom, Theme.space24)
        }
        .background(Theme.ground)
        .navigationTitle("Today")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { SettingsView(model: model, probe: probe) } label: {
                    Image(systemName: "gearshape")
                        .frame(minWidth: Theme.minimumTarget, minHeight: Theme.minimumTarget)
                }
                .accessibilityLabel("Settings")
            }
        }
    }

    private var dateLine: String {
        Date(timeIntervalSince1970: Double(model.nowMs) / 1000)
            .formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    @ViewBuilder private func content(_ today: PhoneToday, _ plans: [PhonePlannedSession]) -> some View {
        let sessions = blocks.block(model)?.today ?? []
        let isOpen = start.ask.phase != .ready
        if let line = today.linkLine {
            Label(line, systemImage: "applewatch")
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
        }
        if let banner = today.banner {
            BannerView(
                title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                accessibilityText: banner.accessibilityText)
        }
        switch today.main {
        case .waitingForWatch(let waiting, let missing):
            self.waiting(PhoneWaiting.make(waiting: waiting, missing: missing))
        case .inProgress(let card):
            live(card)
        case .finishedToday(let card):
            finished(card)
        case .idle:
            EmptyView()
        }
        if !sessions.isEmpty {
            BlockTodayView(
                rows: sessions, canStart: today.nextUp != nil && !startButton.isAsking && model.link != .noWatchApp,
                start: { planned in ask(planned) })
        }
        if let next = today.nextUpCard(plans, block: sessions, asked: isOpen ? asked : nil) {
            if let banner = startButton.banner {
                BannerView(
                    title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                    accessibilityText: banner.accessibilityText)
            }
            nextUp(next)
        }
        LogBJJButton(model: BJJModel.shared)
        if let last = today.lastWorkout {
            VStack(alignment: .leading, spacing: Theme.space8) {
                Caption(text: "Last workout")
                NavigationLink {
                    WorkoutDetailView(model: model, probe: probe, workoutID: last.workoutID)
                } label: {
                    HStack(spacing: Theme.space8) {
                        HistoryRowLabel(row: last)
                        Image(systemName: "chevron.right")
                            .font(Theme.footnote.weight(.semibold))
                            .foregroundStyle(Theme.quiet)
                            .accessibilityHidden(true)
                    }
                        .padding(.horizontal, Theme.cardPadding)
                        .padding(.vertical, Theme.space12)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func waiting(_ words: PhoneWaiting) -> some View {
        VStack(alignment: .leading, spacing: Theme.space12) {
            Image(systemName: "hourglass")
                .font(.largeTitle)
                .foregroundStyle(words.isCaution ? Theme.caution : Theme.quiet)
            Text(words.title)
                .font(Theme.cardTitle)
                .foregroundStyle(Theme.yours)
            Text(words.detail)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
        }
        .padding(.top, Theme.space24)
        .accessibilityElement(children: .combine)
    }

    private func live(_ card: PhoneLiveCard) -> some View {
        Card {
            Chip(text: PhoneLiveCard.chip, systemImage: "hourglass", tint: Theme.caution)
            Text(card.title)
                .font(Theme.cardTitle)
                .foregroundStyle(Theme.yours)
            Text(card.timesLine)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            Caption(text: card.receivedHeader)
                .padding(.top, Theme.space8)
            ForEach(Array(card.exercises.enumerated()), id: \.offset) { _, line in
                exerciseLine(line)
            }
            NavigationLink {
                WorkoutDetailView(model: model, probe: probe, workoutID: card.workoutID)
            } label: {
                SecondaryButtonLabel(title: "View workout")
            }
            .buttonStyle(.plain)
            .padding(.top, Theme.space8)
        }
    }

    private func finished(_ card: PhoneFinishedCard) -> some View {
        Card {
            Chip(text: card.chip, systemImage: "checkmark.circle.fill", tint: Theme.quiet)
            Text(card.title)
                .font(Theme.cardTitle)
                .foregroundStyle(Theme.yours)
            Text(card.timesLine)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            HStack(alignment: .top, spacing: Theme.space8) {
                ForEach(Array(card.metrics.enumerated()), id: \.offset) { _, metric in
                    MetricView(label: metric.label, value: metric.value, received: metric.isReceived)
                }
            }
            .padding(.vertical, Theme.space4)
            Text(card.totalsLine)
                .font(Theme.setValue)
                .foregroundStyle(Theme.yours)
            NavigationLink {
                WorkoutDetailView(model: model, probe: probe, workoutID: card.workoutID)
            } label: {
                SecondaryButtonLabel(title: "View workout")
            }
            .buttonStyle(.plain)
            .padding(.top, Theme.space8)
        }
    }

    private var startButton: PhoneStartButton {
        PhoneStartButton.make(start.ask, link: model.link, planWaiting: (plan.library?.waitingChanges ?? 0) > 0)
    }

    private func nextUp(_ card: PhoneNextUpCard) -> some View {
        Card {
            Caption(text: PhoneNextUpCard.caption)
            Text(card.title)
                .font(Theme.cardTitle)
                .foregroundStyle(Theme.yours)
            Text(card.summary)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            ForEach(Array(card.exercises.enumerated()), id: \.offset) { _, line in
                exerciseLine(line)
            }
            StartOnWatchView(button: startButton) {
                ask(card.plannedSessionID)
            }
            .padding(.top, Theme.space8)
        }
    }

    private func ask(_ plannedSessionID: UUID) {
        asked = plannedSessionID
        start.start(plannedSessionID)
    }

    private func exerciseLine(_ line: PhoneLine) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(line.title)
                .font(Theme.row)
                .foregroundStyle(Theme.yours)
            Spacer(minLength: Theme.space8)
            Text(line.detail)
                .font(Theme.setValue)
                .foregroundStyle(Theme.quiet)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
