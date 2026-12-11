import SwiftUI
import TrainingSession
import TrainingStore

/// P1 Today, design v2 direction E (`docs/design/screens-v2.md` section 6): the week ring and its legend, the week line
/// with today's card, the suggestion strip and Log BJJ. From the phone's own store only. The link status and any
/// banner come before the ring, so VoiceOver reads them first. Every text, state, rule and action of v1 stays: the live,
/// finished and start states fill today's card in place, and waiting for the watch takes the week line's place, with
/// today's block sessions after it as before.
struct TodayView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject private var start = PhoneStartModel.shared
    @ObservedObject private var plan = PlanModel.shared
    @ObservedObject private var blocks = BlockModel.shared
    // UI2-1: the ring's done load is Progress's, from the same reads.
    @ObservedObject private var runs = RunsModel.shared
    @ObservedObject private var bjj = BJJModel.shared
    @ObservedObject private var efforts = EffortModel.shared
    @Environment(\.dynamicTypeSize) private var textSize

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

    /// "Friday 11 December · Week 2 of 6".
    private var dateLine: String {
        let date = Date(timeIntervalSince1970: Double(model.nowMs) / 1000)
            .formatted(.dateTime.weekday(.wide).day().month(.wide))
        guard let line = blocks.block(model)?.line else { return date }
        return "\(date) · \(line)"
    }

    @ViewBuilder private func content(_ today: PhoneToday, _ plans: [PhonePlannedSession]) -> some View {
        let block = blocks.block(model)
        let sessions = block?.today ?? []
        let week = PhoneTodayWeek.make(
            blocks.read, block: block, library: plan.library,
            sessions: PhoneProgress.sessions(model.read, runs: runs.runs, bjj: bjj.sessions, efforts: efforts.efforts),
            // UI2-5: the owner's typical efforts, read with the block. Without a read there is no block, and no plan.
            efforts: blocks.read?.efforts ?? .defaults,
            live:model.read.flatMap { read in PhoneLiveWorkout.make(today, read: read) }, nowMs: model.nowMs,
            clock: model.clock)
        let next = today.nextUpCard(plans, block: sessions, asked: start.ask.openWorkoutID)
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
        ring(week.ring)
        if let note = week.note {
            Label(note, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
        }
        switch today.main {
        case .waitingForWatch(let waiting, let missing):
            self.waiting(PhoneWaiting.make(waiting: waiting, missing: missing))
            if !sessions.isEmpty {
                // As before the redesign: the block's sessions of today follow the hourglass.
                Card { blockSessions(today, sessions: sessions, loads: week.todayLoads) }
            }
        case .inProgress, .finishedToday, .idle:
            if week.days.isEmpty {
                // Neither the block nor the last days could be read: today's card stands alone.
                Card { todayCard(today, sessions: sessions, loads: week.todayLoads, next: next) }
            } else {
                WeekLineView(days: week.days, opensToday: hasCard(today, sessions: sessions, next: next)) {
                    todayCard(today, sessions: sessions, loads: week.todayLoads, next: next)
                }
            }
        }
        if let suggestion = blocks.suggestions(model)?.next {
            SuggestionStrip(question: suggestion.question) { blocks.open(suggestion) }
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

    // MARK: The ring

    /// The ring with its legend beside it, or under it at the largest text sizes; the ring keeps its size.
    @ViewBuilder private func ring(_ ring: PhoneWeekRing?) -> some View {
        if let ring {
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space16))
                : AnyLayout(HStackLayout(alignment: .center, spacing: Theme.space20))
            VStack(alignment: .leading, spacing: Theme.space8) {
                layout {
                    WeekRingView(ring: ring)
                    RingLegendView(ring: ring)
                }
                if let footer = ring.footer {
                    Text(footer)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                }
            }
        } else {
            // A ring without one of the sports would look complete.
            Label(RingText.couldNotRead, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
        }
    }

    // MARK: Today's card

    /// Whether today's row opens into a card: something runs or finished today, or there is a session or a workout
    /// to start.
    private func hasCard(_ today: PhoneToday, sessions: [PhoneBlockRow], next: PhoneNextUpCard?) -> Bool {
        if case .idle = today.main { return !sessions.isEmpty || next != nil }
        return true
    }

    /// Live or finished in place, then today's sessions with what each adds, then the next workout with Start on watch
    /// and the start states.
    @ViewBuilder private func todayCard(
        _ today: PhoneToday, sessions: [PhoneBlockRow], loads: [PhoneSessionLoad], next: PhoneNextUpCard?
    ) -> some View {
        switch today.main {
        case .inProgress(let card):
            live(card)
        case .finishedToday(let card):
            finished(card)
        case .waitingForWatch, .idle:
            EmptyView()
        }
        if !sessions.isEmpty {
            blockSessions(today, sessions: sessions, loads: loads)
        }
        if let next {
            if let banner = startButton(next.title).banner {
                BannerView(
                    title: banner.title, detail: banner.detail, failed: banner.tone == .failed,
                    accessibilityText: banner.accessibilityText)
            }
            nextUp(next)
        }
    }

    /// "In your block": today's block sessions, each with what it adds.
    private func blockSessions(_ today: PhoneToday, sessions: [PhoneBlockRow], loads: [PhoneSessionLoad]) -> some View {
        let canStart = today.nextUp != nil && !startButton("").isAsking && model.link != .noWatchApp
        return VStack(alignment: .leading, spacing: Theme.space8) {
            Caption(text: "In your block")
            ForEach(Array(sessions.enumerated()), id: \.offset) { index, row in
                sessionRow(row, load: loads.indices.contains(index) ? loads[index] : nil, canStart: canStart)
            }
        }
    }

    /// One of today's block sessions: its sport, name, time and what it adds, its state, and for a gym session to do
    /// its own Start on watch, by the same path as the next-up card, as before the redesign. The sport and state glyphs
    /// tell the sessions of a day apart, which the day's one node cannot.
    private func sessionRow(_ row: PhoneBlockRow, load: PhoneSessionLoad?, canStart: Bool) -> some View {
        HStack(spacing: Theme.space8) {
            Image(systemName: row.sport.symbol)
                .foregroundStyle(row.sport.color)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(Theme.button)
                    .foregroundStyle(Theme.yours)
                Text([row.detail, load?.text].compactMap { part -> String? in part }.joined(separator: " · "))
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                ([row.accessibilityText] + [load?.accessibilityText].compactMap { part -> String? in part })
                    .joined(separator: ", "))
            Spacer(minLength: Theme.space8)
            if row.isOnWatch {
                Image(systemName: "applewatch")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .accessibilityHidden(true)
            }
            Text(row.stateText)
                .font(Theme.footnote)
                .foregroundStyle(row.state == .missed ? Theme.caution : Theme.quiet)
                .accessibilityHidden(true)
            Image(systemName: row.state.symbol)
                .foregroundStyle(row.state == .done ? Theme.saved : (row.state == .missed ? Theme.caution : Theme.quiet))
                .accessibilityHidden(true)
            if let planned = row.plannedSessionID {
                Button { start.start(planned) } label: {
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
        .frame(minHeight: Theme.minimumTarget)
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
        .padding(.top, Theme.space8)
        .accessibilityElement(children: .combine)
    }

    private func live(_ card: PhoneLiveCard) -> some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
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
        VStack(alignment: .leading, spacing: Theme.space8) {
            Chip(text: card.chip, systemImage: "checkmark.circle.fill", tint: Theme.quiet)
            Text(card.title)
                .font(Theme.cardTitle)
                .foregroundStyle(Theme.yours)
            Text(card.timesLine)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            HStack(alignment: .top, spacing: Theme.space8) {
                ForEach(Array(card.metrics.enumerated()), id: \.offset) { _, metric in
                    MetricTile(
                        label: metric.label, value: metric.value, received: metric.isReceived,
                        isHeartRate: metric.label.localizedCaseInsensitiveContains("heart"), fill: Theme.raised)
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

    private func startButton(_ workoutName: String) -> PhoneStartButton {
        PhoneStartButton.make(
            start.ask, link: model.link, planWaiting: (plan.library?.waitingChanges ?? 0) > 0, workoutName: workoutName)
    }

    private func nextUp(_ card: PhoneNextUpCard) -> some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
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
            StartOnWatchView(button: startButton(card.title)) {
                start.start(card.plannedSessionID)
            }
            .padding(.top, Theme.space8)
        }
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
