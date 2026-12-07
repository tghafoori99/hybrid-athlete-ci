import SwiftUI
import TrainingSession
import TrainingStore

/// The watch's screens (screens v1, W1 to W10). They render `WatchWorkoutModel.screen` and forward
/// taps and crown turns; every wording and every state they show is computed in the package
/// (`WatchScreens.swift`) and checked on a host. Nothing here decides what is saved, counted or
/// shown as logged.
struct WatchWorkoutView: View {
    @ObservedObject var model: WatchWorkoutModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        NavigationStack {
            content
        }
        .sheet(isPresented: editorShown) {
            EditorSheet(model: model)
                // An editor that is saving, or whose save failed, stays until retried or closed.
                .interactiveDismissDisabled(!model.screen.editorCanBeDismissed)
        }
    }

    /// The correction editor (W6) is a sheet over whatever is in front.
    private var editorShown: Binding<Bool> {
        Binding(
            get: { model.screen.editor != nil },
            set: { shown in if !shown { model.sheetDismissed() } })
    }

    @ViewBuilder private var content: some View {
        switch model.screen.phase {
        case .start:
            TodayScreen(model: model, probe: probe)
        case .logging:
            WorkoutPager(model: model, probe: probe)
        case .summary:
            // An exercise picked on the summary shows its sets and an entry for a forgotten set.
            if model.screen.exerciseID != nil {
                SummaryExercisePager(model: model)
            } else {
                SummaryScreen(model: model, probe: probe)
            }
        }
    }
}

// MARK: W1. Today and start

private struct TodayScreen: View {
    @ObservedObject var model: WatchWorkoutModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        let screen = model.screen
        List {
            if let problem = screen.problem {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Store did not open")
                        .font(Theme.row)
                        .foregroundStyle(Theme.failed)
                    Text("Nothing can be logged. Close and reopen the app. If it stays, open Diagnostics.")
                        .font(Theme.label)
                    Text(problem)
                        .font(Theme.caption)
                        .foregroundStyle(Theme.quiet)
                        .lineLimit(3)
                }
                .listRowBackground(Color.clear)
            } else if screen.hasNoWorkouts {
                // F3-02: the received plan has no workout.
                VStack(alignment: .leading, spacing: 4) {
                    Text(WatchScreen.noWorkoutsTitle)
                        .font(Theme.row)
                    Text(WatchScreen.noWorkoutsDetail)
                        .font(Theme.label)
                        .foregroundStyle(Theme.quiet)
                }
                .listRowBackground(Color.clear)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("NEXT UP")
                        .font(Theme.caption)
                        .foregroundStyle(Theme.quiet)
                    Text(screen.planName)
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                    Text(screen.todaySupportingLine)
                        .font(Theme.label)
                        .foregroundStyle(Theme.quiet)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Next up, \(screen.planName), \(screen.todaySupportingLine)")
                .listRowBackground(Color.clear)
                PrimaryButtonView(button: screen.startButton, glyph: "play.fill", spokenLabel: "Start workout") {
                    model.start()
                }
                .listRowBackground(Color.clear)
                // F3-07a: without Health access the workout logs as before, with no heart rate and
                // a buzz that can be late.
                if let notice = model.sessionStatus.todayNotice {
                    // Fix round 5 (5): a few words and an icon; the sentence is spoken.
                    Label(notice.text, systemImage: notice.icon)
                        .font(Theme.label)
                        .foregroundStyle(Theme.caution)
                        .lineLimit(1)
                        .accessibilityLabel(notice.spoken)
                    if notice.showsHowToAllow {
                        NavigationLink("How to allow") { HealthAccessHelpScreen() }
                            .font(Theme.row)
                    }
                }
            }
            if !screen.otherWorkouts.isEmpty, screen.problem == nil {
                NavigationLink {
                    OtherWorkoutsScreen(model: model)
                } label: {
                    Label("Other workouts", systemImage: "list.bullet")
                        .font(Theme.row)
                }
                .disabled(screen.isBusy)
            }
            if let line = screen.lastWorkoutLine, let last = screen.lastWorkout {
                let shown = screen.lastWorkoutKey
                Button { model.openLastWorkout(shown) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(line)
                            .font(Theme.row)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text(Date(timeIntervalSince1970: Double(last.finishedAtMs) / 1000), format: .dateTime.day().month().hour().minute())
                            .font(Theme.label)
                            .foregroundStyle(Theme.quiet)
                    }
                }
                .disabled(screen.isBusy)
            }
            NavigationLink {
                SettingsScreen(model: model, probe: probe)
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(Theme.row)
            }
            .disabled(screen.isBusy)
        }
        .navigationTitle("Today")
    }
}

/// F3-02, W1's `Other workouts`: a tap puts that workout on Today, where Start begins it.
private struct OtherWorkoutsScreen: View {
    @ObservedObject var model: WatchWorkoutModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(model.screen.otherWorkouts) { choice in
            Button {
                model.pickWorkout(choice.workoutID)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.name)
                        .font(Theme.row)
                        .lineLimit(2)
                    Text(choice.exerciseCount == 1 ? "1 exercise" : "\(choice.exerciseCount) exercises")
                        .font(Theme.label)
                        .foregroundStyle(Theme.quiet)
                }
            }
        }
        .navigationTitle("Workouts")
    }
}

/// W1's `How to allow`: where Health access is changed. The system asks only once, so the
/// steps are the way back.
private struct HealthAccessHelpScreen: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("On iPhone: Settings › Health › Data Access & Devices › Hybrid")
                    .font(Theme.label)
                Text("Turn all on")
                    .font(Theme.label)
                Text("Next workout: heart rate, buzz on time")
                    .font(Theme.label)
                    .foregroundStyle(Theme.quiet)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Health access")
    }
}

// MARK: W10. Settings and diagnostics

private struct SettingsScreen: View {
    @ObservedObject var model: WatchWorkoutModel
    @ObservedObject var probe: ProbeModel

    /// The pickers' values: every 15 s within the stored range.
    private static let restChoices = Array(stride(
        from: WatchSettings.restRange.lowerBound, through: WatchSettings.restRange.upperBound, by: 15))

    var body: some View {
        let settings = model.settings
        List {
            Section {
                Picker("Rest if plan sets none", selection: binding(\.defaultRestSeconds)) {
                    ForEach(Self.restChoices, id: \.self) { seconds in
                        Text(DisplayText.clock(seconds)).tag(seconds)
                    }
                }
                .accessibilityLabel("Rest when the plan sets none, \(Self.spoken(settings.defaultRestSeconds))")
                Picker("Warm-up rest", selection: binding(\.warmupRestSeconds)) {
                    ForEach(Self.restChoices, id: \.self) { seconds in
                        Text(DisplayText.clock(seconds)).tag(seconds)
                    }
                }
                .accessibilityLabel("Warm-up rest, \(Self.spoken(settings.warmupRestSeconds))")
                Toggle("Ask effort", isOn: binding(\.askEffort))
            } footer: {
                Text("Used only when an exercise sets no rest.")
            }
            if let problem = model.settingsProblem {
                Text(problem)
                    .font(Theme.label)
                    .foregroundStyle(Theme.failed)
            }
            if let hint = model.screen.restAlertHint {
                Text(hint)
                    .font(Theme.label)
                    .foregroundStyle(Theme.caution)
            }
            Button("Test the buzz") { model.testBuzz() }
            NavigationLink("Diagnostics") { ProbeView(model: probe, restTick: { model.restTickLine() }, sessionLines: { model.sessionDiagnostics() }) }
        }
        .navigationTitle("Settings")
    }

    private func binding<Value>(_ path: WritableKeyPath<WatchSettings, Value>) -> Binding<Value> {
        Binding(
            get: { model.settings[keyPath: path] },
            set: { value in
                var next = model.settings
                next[keyPath: path] = value
                model.updateSettings(next)
            })
    }

    static func spoken(_ seconds: Int64) -> String {
        let minutes = seconds / 60
        let rest = seconds % 60
        var parts: [String] = []
        if minutes > 0 { parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")") }
        if rest > 0 || minutes == 0 { parts.append("\(rest) second\(rest == 1 ? "" : "s")") }
        return parts.joined(separator: " ")
    }
}

// MARK: 3.5. The workout pager

private struct WorkoutPager: View {
    @ObservedObject var model: WatchWorkoutModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        TabView(selection: $model.page) {
            ActionsPage(model: model)
                .tag(WorkoutPage.actions)
            NowPage(model: model)
                .tag(WorkoutPage.now)
            WorkoutListPage(model: model, probe: probe)
                .tag(WorkoutPage.workout)
        }
        .tabViewStyle(.page)
        .navigationDestination(isPresented: finishShown) {
            FinishScreen(model: model)
        }
        // From Actions. From an exercise in the list, that screen pushes it (`ExerciseScreen`).
        .navigationDestination(isPresented: swapShown) {
            SwapScreen(model: model)
        }
    }

    private var swapShown: Binding<Bool> {
        Binding(
            get: { model.screen.swapMenu != nil && model.listDetail == nil },
            set: { shown in if !shown { model.closeSwap(model.screen.swapMenu?.key) } })
    }

    /// Back retires the Finish screen's key, as Keep going does.
    private var finishShown: Binding<Bool> {
        Binding(
            get: { model.screen.finishConfirmKey != nil },
            set: { shown in if !shown { model.closeFinish(model.screen.finishConfirmKey) } })
    }
}

/// The top-left of a workout page (3.4): REST OVER, the rest left, or the elapsed time.
private struct TopClockView: View {
    @ObservedObject var model: WatchWorkoutModel
    let onRestScreen: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let clock = model.screen.topClock(nowMs: milliseconds(context.date), onRestScreen: onRestScreen)
            switch clock {
            case .restOver:
                Text(clock.text ?? "")
                    .font(Theme.restOverMark)
                    // F3-07c (R6): one line, never down over the exercise name below.
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Theme.onFill)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.yours))
                    .accessibilityLabel("Rest over")
            case .rest:
                Label(clock.text ?? "", systemImage: "timer")
                    .font(Theme.clock)
                    .foregroundStyle(Theme.yours)
                    .labelStyle(.titleAndIcon)
            case .elapsed:
                Text(clock.text ?? "")
                    .font(Theme.clock)
                    .foregroundStyle(Theme.yours)
            case .hidden:
                EmptyView()
            }
        }
    }
}

// MARK: Now (W2, W3, W8)

private struct NowPage: View {
    @ObservedObject var model: WatchWorkoutModel

    var body: some View {
        let screen = model.screen
        Group {
            if screen.showsRest, let rest = screen.rest {
                RestView(model: model, rest: rest)
            } else if let current = screen.current {
                EntryView(model: model, current: current, ownsCrown: ownsCrown)
            } else {
                AllLoggedView(model: model)
            }
        }
        // Fix round 4 (b): a new identity when W3 opens or closes, so a missed redraw cannot keep
        // the rest screen up.
        .id(screen.showsRest)
        .padding(.horizontal, Theme.sideMargin)
        .padding(.bottom, Theme.pageDotsBand)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                TopClockView(model: model, onRestScreen: screen.showsRest && screen.rest != nil)
            }
        }
    }

    /// The crown is the entry's while the Now page is in front and nothing is over it (section 4).
    private var ownsCrown: Bool {
        model.page == .now && model.screen.editor == nil && !model.showingFinish
    }
}

/// W2 and W8: one exercise name, one set line, two fields, one state line, one button. Never
/// scrolls.
private struct EntryView: View {
    @ObservedObject var model: WatchWorkoutModel
    let current: CurrentSet
    let ownsCrown: Bool

    var body: some View {
        let screen = model.screen
        VStack(alignment: .leading, spacing: Theme.zoneGap) {
            Text(current.exerciseName)
                .font(Theme.title)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 4) {
                    if current.kind == .warmup {
                        Text("W")
                            .font(Theme.caption)
                            .foregroundStyle(Theme.onFill)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Theme.quiet))
                            .accessibilityHidden(true)
                    }
                    Text(current.setLine)
                        .font(Theme.label)
                        .foregroundStyle(Theme.quiet)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                    if let over = screen.timeOverText(nowMs: milliseconds(context.date)) {
                        Text(over)
                            .font(Theme.clock)
                            .foregroundStyle(Theme.yours)
                            .accessibilityLabel("Rest over by \(over.dropFirst())")
                    }
                }
            }
            CrownEntry(
                entry: current.entry, entryKey: current.key, convention: current.loadConvention,
                isBusy: screen.isBusy, ownsCrown: ownsCrown, inEditor: false, defaultFocus: nil,
                warmup: current.kind == .warmup,
                onFocus: { model.focus($0) }, onCrown: { model.crownChanged($0) },
                onAdjust: { model.adjust($0, by: $1) })
            if let line = screen.entryStateLine {
                StateLineView(line: line)
            }
            if let button = screen.logButton {
                let shown = current.key
                PrimaryButtonView(
                    button: button, glyph: "checkmark", spokenLabel: current.logAccessibilityLabel
                ) {
                    model.log(shown)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// W2 with no open set on the exercise on screen.
private struct AllLoggedView: View {
    @ObservedObject var model: WatchWorkoutModel

    var body: some View {
        let screen = model.screen
        VStack(spacing: Theme.gap) {
            let nothingOpen = screen.nothingOpen
            Image(systemName: nothingOpen.isAllLogged ? "checkmark.circle.fill" : "circle.dashed")
                .font(.title2)
                .foregroundStyle(nothingOpen.isAllLogged ? Theme.saved : Theme.quiet)
                .accessibilityHidden(true)
            Text(nothingOpen.text)
                .font(Theme.row)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(screen.finishCheck.headline)
                .font(Theme.label)
                .foregroundStyle(Theme.quiet)
            HStack(spacing: Theme.gap) {
                let addKey = screen.addSetKey
                Button {
                    model.addPending(addKey, kind: .working)
                } label: {
                    Text("Add set")
                        .font(Theme.row)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(!screen.canAddToExercise)
                if screen.phase == .logging {
                    let finishKey = screen.finishKey
                    Button {
                        model.openFinish(finishKey)
                    } label: {
                        Text("Finish")
                            .font(Theme.row)
                            .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                    }
                    .buttonStyle(FillButtonStyle(fill: Theme.yours, label: Theme.onFill))
                    .disabled(screen.isBusy)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// W3: the countdown is the screen. Nothing on it takes the crown.
private struct RestView: View {
    @ObservedObject var model: WatchWorkoutModel
    let rest: RestState

    var body: some View {
        let screen = model.screen
        VStack(spacing: 4) {
            statusRow
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let now = milliseconds(context.date)
                let left = RestClock.remainingSeconds(deadlineMs: rest.deadlineMs, nowMs: now)
                VStack(spacing: 4) {
                    HStack(alignment: .center, spacing: 4) {
                        Text(DisplayText.clock(left))
                            .font(Theme.countdown)
                            .foregroundStyle(Theme.yours)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .accessibilityLabel(
                                "Rest, \(SettingsScreen.spoken(left)) left of \(SettingsScreen.spoken(rest.restSeconds))")
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 2) {
                            // F3-07a: the heart rate while a session runs. Without one, the
                            // scheduled notification is the wrist-down buzz and it can be late;
                            // a specific hint when there is one.
                            switch model.sessionStatus.restCorner(restNote: screen.restNote) {
                            case .heartRate(let text):
                                HeartFigure(text: text)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                    .accessibilityLabel(model.sessionStatus.heartRateAccessibilityLabel)
                            case .note(let note):
                                // Fix round 5 (5): a few words and an icon; the sentence is spoken.
                                let short = SessionNotice.rest(note)
                                Label(short.text, systemImage: short.icon)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.caution)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .accessibilityLabel(short.spoken)
                            }
                            Text("of \(DisplayText.clock(rest.restSeconds))")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.quiet)
                                .accessibilityHidden(true)
                        }
                    }
                    GeometryReader { proxy in
                        let fraction = RestClock.remainingFraction(
                            deadlineMs: rest.deadlineMs, nowMs: now, restSeconds: rest.restSeconds)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.raised)
                            Capsule().fill(Theme.yours).frame(width: proxy.size.width * CGFloat(fraction))
                        }
                    }
                    .frame(height: 6)
                    .accessibilityHidden(true)
                }
                // Fix round 3 (b), round 4 (b): the switch at zero does not hang on the model's tick
                // alone. On every timeline update that shows 0:00 while W3 is up; the session acts
                // once per rest and decides the buzz.
                .onChange(of: now, initial: true) { _, _ in
                    if left == 0 { model.restReachedZero() }
                }
            }
            if let question = screen.effortQuestion {
                EffortChips(model: model, question: question)
            } else if let notice = model.sessionStatus.workoutNotice(for: screen.workoutID) {
                // F3-07a: the session did not start or stopped; the platform's reason. Logging goes on.
                if notice.restartsHeartRate {
                    // F3-07c (R2): in the Next card's place, which is as tall.
                    Button { model.restartHeartRate() } label: {
                        Label(notice.text, systemImage: notice.icon)
                            .font(Theme.row)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                    }
                    .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.caution))
                    .accessibilityLabel(notice.spoken)
                } else {
                    Label(notice.text, systemImage: notice.icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.caution)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel(notice.spoken)
                }
            } else if let next = screen.nextCard {
                NextCardView(model: model, card: next)
            }
            buttonRow
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Leaving the rest screen disarms Undo; the session also refuses a late second tap.
        .onDisappear { model.keepSet(model.screen.undoConfirmKey) }
        // Undo's second tap waits four seconds, then Undo goes back to normal.
        .task(id: screen.undoConfirmKey) {
            guard let armed = screen.undoConfirmKey else { return }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { model.keepSet(armed) }
        }
    }

    @ViewBuilder private var statusRow: some View {
        let screen = model.screen
        HStack(spacing: 4) {
            if case .notSaved = screen.sideStatus {
                StateLineView(line: StateLine(icon: .warning, text: "Not saved · try again", tone: .failed))
            } else {
                StateLineView(line: screen.restStatus)
            }
            Spacer(minLength: 0)
            if screen.effortQuestion != nil {
                Text("Reps left?")
                    .font(Theme.label)
                    .foregroundStyle(Theme.yours)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder private var buttonRow: some View {
        let screen = model.screen
        HStack(spacing: Theme.gap) {
            if let confirm = screen.undoConfirmKey {
                // Keep sits where Undo was, so a double tap lands on Keep (R8).
                Button { model.keepSet(confirm) } label: {
                    Text("Keep").font(Theme.row).frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
                Button { model.confirmUndo(confirm) } label: {
                    Text(screen.undoConfirmLabel)
                        .font(Theme.row)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.failed, label: Theme.onFill))
                .disabled(screen.isBusy)
            } else {
                let undoKey = screen.undoKey
                Button { model.armUndo(undoKey) } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: Theme.minTarget, height: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(undoKey == nil || screen.isBusy)
                .accessibilityLabel("Undo last set")
                let extendKey = screen.extendRestKey
                Button { model.extendRest(extendKey) } label: {
                    Text("+30 s").font(Theme.row).frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(extendKey == nil || screen.isBusy)
                .accessibilityLabel("Add 30 seconds")
                let skipKey = screen.skipKey
                Button { model.skipRest(skipKey) } label: {
                    Text("Skip").font(Theme.row).frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(skipKey == nil)
                .accessibilityLabel("Skip rest")
            }
        }
    }
}

/// The Next card: a preview of the next set, its values blue while they are a suggestion
/// (fix round 3, c). Not a button: Skip shows the entry at once; Finish is on the all-logged
/// entry and on Actions.
private struct NextCardView: View {
    @ObservedObject var model: WatchWorkoutModel
    let card: NextCard

    var body: some View {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(card.caption)
                        .font(Theme.caption)
                        .foregroundStyle(Theme.quiet)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if let weight = card.weight, let reps = card.reps {
                        HStack(spacing: 4) {
                            HStack(spacing: 0) {
                                Text(weight.text).foregroundStyle(Theme.color(weight.tone))
                                Text(" × ").foregroundStyle(Theme.quiet)
                                Text(reps.text).foregroundStyle(Theme.color(reps.tone))
                            }
                            .font(Theme.setValue)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            if let note = card.note {
                                Text(note)
                                    .font(Theme.caption)
                                    .foregroundStyle(note == "suggested" ? Theme.suggested : Theme.quiet)
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.rowRadius).fill(Theme.surface))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(card.accessibilityLabel)
    }
}

/// D4: "0", "1", "2", "3+" in the place of the Next card until one is tapped. Never in the way of
/// the next set: the Now page and Log work as ever.
private struct EffortChips: View {
    @ObservedObject var model: WatchWorkoutModel
    let question: ShownKey

    var body: some View {
        HStack(spacing: 4) {
            ForEach(WatchScreen.effortChoices, id: \.value) { choice in
                Button { model.answerEffort(choice.value, question) } label: {
                    Text(choice.label)
                        .font(Theme.row)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(model.screen.isBusy)
                .accessibilityLabel("\(choice.label) reps left")
            }
        }
    }
}

// MARK: The value fields (3.1)

/// Weight and reps. Tapping one highlights it and gives it the crown; the Digital Crown changes the
/// highlighted one. Exactly one field is highlighted: Raised fill, a white ring and a crown glyph.
///
/// The crown belongs to the entry while it is in front (`ownsCrown`). The fields are plain tap
/// targets, not buttons, so nothing inside the entry can take the crown's focus. The entry asks for
/// the crown on appear, on a tap, on a change of field, when a save ends, on a return to the app
/// and when it becomes the owner again, and once more a moment later; if anything else takes the
/// crown's focus while it owns it, it asks again at once. In the editor sheet it is also the
/// sheet's default focus (`defaultFocus`), so it has the crown from the first frame.
///
/// Every turn goes to the session with the field the crown was set up for, the key of the entry it
/// was drawn on and whether the screen was dimmed. The session refuses a turn for another field or
/// entry, while a save runs, or while dimmed, and the crown is put back to what the entry shows.
/// The entry is not disabled while a command saves, because a disabled view loses the crown's
/// focus; a tap does nothing until the save ends.
private struct CrownEntry: View {
    let entry: SetEntry
    /// `CurrentSet.key` or `SetEditor.key`: names the entry a turn was drawn on.
    let entryKey: ShownKey
    let convention: LoadConvention
    let isBusy: Bool
    /// False while anything is presented over this entry or its page is not in front.
    let ownsCrown: Bool
    let inEditor: Bool
    let defaultFocus: Namespace.ID?
    let warmup: Bool
    let onFocus: (EntryField) -> Void
    /// True when the session applied the turn.
    let onCrown: (CrownTurn) -> Bool
    let onAdjust: (EntryField, Int64) -> Void

    @State private var crown: Double = 0
    /// What the crown was set to by `setUpCrown`; a "turn" to it is the setup, not input.
    @State private var crownBase: Double = 0
    @State private var crownField: EntryField = .reps
    @State private var crownKey: ShownKey?
    @FocusState private var crownFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private struct CrownClaim: Hashable {
        let owns: Bool
        let busy: Bool
        let field: EntryField
        let appActive: Bool
        let dimmed: Bool
    }

    private struct CrownSource: Equatable {
        let key: ShownKey
        let field: EntryField
        let value: Double
        let weightMissing: Bool
    }

    /// A turn while the wrist is down, or with the scene not active, is ignored.
    private var dimmed: Bool {
        isLuminanceReduced || scenePhase != .active
    }

    var body: some View {
        HStack(spacing: Theme.gap) {
            field(.weight)
                .frame(width: Theme.weightFieldWidth)
            field(.reps)
                .frame(maxWidth: .infinity)
        }
        .frame(height: inEditor ? 78 : Theme.fieldHeight)
        .opacity(isBusy ? 0.6 : 1)
        .focusable(true)
        .focusEffectDisabled()
        .focused($crownFocused)
        .modifier(DefaultFocus(scope: defaultFocus))
        .digitalCrownRotation(
            $crown, from: entry.crownRange.lowerBound, through: entry.crownRange.upperBound,
            by: entry.crownStep, sensitivity: .low, isContinuous: false, isHapticFeedbackEnabled: true)
        .onChange(of: crown) { _, value in
            guard let key = crownKey, value != crownBase else { return }
            let turn = CrownTurn(
                value: value, field: crownField, entry: key, setUpValue: crownBase, ownsCrown: ownsCrown,
                whileDimmed: dimmed)
            let applied = !isBusy && onCrown(turn)
            // Refused: the crown goes back to what the entry shows.
            if !applied { setUpCrown() }
        }
        .onChange(of: CrownSource(
            key: entryKey, field: entry.focus, value: entry.focusedCrownValue, weightMissing: entry.weightMissing
        )) { _, _ in
            setUpCrown()
        }
        .onChange(of: ownsCrown) { _, owns in
            if !owns { crownFocused = false }
        }
        .onChange(of: crownFocused) { _, focused in
            if !focused { claimCrown() }
        }
        .onAppear {
            setUpCrown()
        }
        .task(id: CrownClaim(
            owns: ownsCrown, busy: isBusy, field: entry.focus, appActive: scenePhase == .active, dimmed: isLuminanceReduced
        )) {
            guard ownsCrown else {
                crownFocused = false
                return
            }
            claimCrown()
            // A pragmatic retry, to be confirmed on the device: a request made while a sheet or a
            // page is still moving may be refused. The 400 ms has no documented basis.
            try? await Task.sleep(nanoseconds: 400_000_000)
            if !Task.isCancelled { claimCrown() }
        }
    }

    /// Points the crown at the highlighted field's value, inside the crown's range. The value it
    /// is set to is the base: the session never takes it as input.
    private func setUpCrown() {
        crownField = entry.focus
        crownKey = entryKey
        let range = entry.crownRange
        let base = min(max(entry.focusedCrownValue, range.lowerBound), range.upperBound)
        crownBase = base
        if crown != base { crown = base }
    }

    private func claimCrown() {
        if ownsCrown && !crownFocused { crownFocused = true }
    }

    private func select(_ which: EntryField) {
        guard !isBusy else { return }
        if entry.focus != which { onFocus(which) }
        claimCrown()
    }

    /// One field: the number in its tone, the unit line, the was mark when changed, and the ring
    /// and crown glyph when highlighted. Dimmed: outlines instead of fills.
    @ViewBuilder
    private func field(_ which: EntryField) -> some View {
        let selected = entry.focus == which
        let shape = RoundedRectangle(cornerRadius: Theme.fieldRadius)
        let unit = which == .weight ? DisplayText.unitLine(convention) : "REPS"
        let drawn = ZStack {
            if isLuminanceReduced {
                shape.strokeBorder(Theme.separator, lineWidth: 1)
            } else {
                shape.fill(selected ? Theme.raised : Theme.surface)
            }
            if selected {
                shape.strokeBorder(Theme.yours, lineWidth: Theme.focusRing)
            }
            VStack(spacing: 0) {
                Text(entry.valueText(which))
                    .font(Theme.entryNumber)
                    .foregroundStyle(Theme.color(entry.tone(which)))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(unit)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.quiet)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 4)
            VStack {
                HStack(alignment: .top) {
                    if let was = entry.wasText(which) {
                        Text(was)
                            .font(Theme.caption)
                            .foregroundStyle(Theme.quiet)
                    }
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "digitalcrown.horizontal.arrow.clockwise")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.quiet)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(6)
        }
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(which == .weight ? "Weight" : "Reps")
        .accessibilityAddTraits(selected ? .isSelected : [])
        if isBusy {
            drawn
                .accessibilityValue("unavailable while saving")
        } else {
            drawn
                .onTapGesture { select(which) }
                .accessibilityValue(entry.accessibilityValue(which, convention: convention, inEditor: inEditor))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: onAdjust(which, 1)
                    case .decrement: onAdjust(which, -1)
                    @unknown default: break
                    }
                }
        }
    }
}

/// The editor sheet's default focus: the entry, from the first frame (section 4, W6).
private struct DefaultFocus: ViewModifier {
    let scope: Namespace.ID?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let scope {
            content.prefersDefaultFocus(true, in: scope)
        } else {
            content
        }
    }
}

// MARK: Shared parts

/// The state line (3.2): an icon and a short text in its colour.
private struct StateLineView: View {
    let line: StateLine

    var body: some View {
        HStack(spacing: 4) {
            switch line.icon {
            case .progress:
                ProgressView()
                    .frame(width: 14, height: 14)
                    .scaleEffect(0.6)
            case .notLogged:
                Image(systemName: "circle.dashed")
            case .warning:
                Image(systemName: "exclamationmark.triangle")
            case .logged:
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(Theme.saved)
            }
            Text(line.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .font(Theme.label)
        .foregroundStyle(line.icon == .logged && line.tone == .saved && line.text == "Logged values" ? Theme.yours : Theme.color(line.tone))
        .accessibilityElement(children: .combine)
    }
}

/// The one primary button of a screen (3.3): green when it writes, Raised with a spinner while its
/// save runs, Raised with the Off label when it cannot act. Only a button that writes acts.
private struct PrimaryButtonView: View {
    let button: PrimaryButton
    let glyph: String
    /// What VoiceOver reads while the button writes, when it says more than its label.
    var spokenLabel: String?
    let action: () -> Void

    var body: some View {
        Button {
            if button.isEnabled { action() }
        } label: {
            HStack(spacing: 6) {
                switch button.role {
                case .busy:
                    ProgressView()
                        .frame(width: 18, height: 18)
                case .write:
                    Image(systemName: glyph)
                case .off:
                    EmptyView()
                }
                Text(button.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .font(Theme.primaryLabel)
            .frame(maxWidth: .infinity, minHeight: Theme.primaryHeight)
        }
        .buttonStyle(FillButtonStyle(
            fill: button.role == .write ? Theme.saved : Theme.raised,
            label: button.role == .write ? Theme.onFill : (button.role == .off ? Theme.offLabel : Theme.yours)))
        .accessibilityLabel(button.role == .write ? (spokenLabel ?? button.label) : button.label)
    }
}

/// A capsule with a fill; pressed, it dims.
private struct FillButtonStyle: ButtonStyle {
    let fill: Color
    let label: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(label)
            .background(Capsule().fill(fill))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: W4. Actions

private struct ActionsPage: View {
    @ObservedObject var model: WatchWorkoutModel

    var body: some View {
        let screen = model.screen
        ScrollView {
        VStack(spacing: Theme.gap) {
            // Heart rate and energy from the running workout session (F3-07a): no reading, no number.
            let status = model.sessionStatus
            HStack {
                HeartFigure(text: status.heartRateText)
                    .accessibilityLabel(status.heartRateAccessibilityLabel)
                Spacer()
                Text("\(status.energyText) kcal")
                    .foregroundStyle(status.energyText == DisplayText.dash ? Theme.quiet : Theme.yours)
                    .accessibilityLabel(status.energyAccessibilityLabel)
            }
            .font(Theme.metric)
            .frame(height: 34)
            // Fix round 6 (3): what the two cells add to, once, Quiet; the cells speak it too.
            Text(screen.exerciseOnScreenName ?? " ")
                .font(Theme.label)
                .foregroundStyle(Theme.quiet)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            HStack(spacing: Theme.gap) {
                cell(kind: .working, title: "+ Set", spoken: screen.addSetAccessibilityLabel,
                     glyph: "plus", key: screen.addSetKey)
                cell(kind: .warmup, title: "+ Warm-up", spoken: screen.addWarmupAccessibilityLabel,
                     glyph: "dumbbell", key: screen.addWarmupKey)
            }
            HStack(spacing: Theme.gap) {
                // F3-03: for the exercise on screen.
                let current = screen.exerciseID
                Button {
                    if let current { model.openSwap(current) }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("Swap or skip")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    .frame(maxWidth: .infinity, minHeight: Theme.cellHeight)
                }
                .buttonStyle(CellButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(!screen.canSwapOrSkip(current))
                .accessibilityLabel("Swap or skip \(screen.exerciseOnScreenName ?? "")")
                let finishKey = screen.finishKey
                Button {
                    model.openFinish(finishKey)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "flag.checkered")
                        Text("Finish").font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity, minHeight: Theme.cellHeight)
                }
                .buttonStyle(CellButtonStyle(fill: Theme.yours, label: Theme.onFill))
                .disabled(screen.isBusy || screen.finishKey == nil)
            }
            if screen.changeFailed {
                ChangeFailedLine()
            }
            if let undo = screen.changeUndo {
                Button { model.undoChange(undo.key) } label: {
                    Label(undo.label, systemImage: "arrow.uturn.backward")
                        .font(Theme.row)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(CellButtonStyle(fill: Theme.raised, label: Theme.yours))
                .disabled(screen.isBusy)
            }
            NavigationLink {
                TimeLimitScreen(model: model)
            } label: {
                Label(screen.timeLimitMinutes.map { "\($0) min" } ?? "Time limit", systemImage: "timer")
                    .font(Theme.row)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
            }
            .buttonStyle(CellButtonStyle(fill: Theme.raised, label: Theme.yours))
            .accessibilityLabel(screen.timeLimitMinutes.map { "Time limit, \($0) minutes" } ?? "Time limit, none")
        }
        .padding(.horizontal, Theme.sideMargin)
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                TopClockView(model: model, onRestScreen: false)
            }
        }
    }

    /// "Add set" or "Warm-up". While its unlogged entry is on the Now page it reads "Cancel" and
    /// leaves that entry; nothing was written.
    @ViewBuilder
    private func cell(kind: SlotKind, title: String, spoken: String, glyph: String, key: ShownKey?) -> some View {
        let screen = model.screen
        let pending = screen.pendingAdd?.kind == kind ? screen.pendingAdd : nil
        Button {
            if let pending {
                model.cancelPending(pending.cancelKey)
            } else {
                model.addPending(key, kind: kind)
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: pending == nil ? glyph : "xmark")
                Text(pending == nil ? title : "Cancel")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, minHeight: Theme.cellHeight)
        }
        .accessibilityLabel(pending == nil ? spoken : "Cancel \(kind == .warmup ? "warm-up" : "extra")")
        .buttonStyle(CellButtonStyle(fill: Theme.raised, label: Theme.yours))
        .disabled(pending == nil && !screen.canAddToExercise)
    }
}

private struct CellButtonStyle: ButtonStyle {
    let fill: Color
    let label: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? label : Theme.offLabel)
            .background(RoundedRectangle(cornerRadius: Theme.cellRadius).fill(isEnabled ? fill : Theme.raised))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: W5. Workout list and exercise

private struct WorkoutListPage: View {
    @ObservedObject var model: WatchWorkoutModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        let screen = model.screen
        List {
            Section {
                ForEach(screen.exerciseRows, id: \.performedExerciseID) { row in
                    Button {
                        model.listDetail = row.performedExerciseID
                    } label: {
                        ExerciseRowView(row: row)
                    }
                    .accessibilityLabel(row.accessibilityLabel)
                }
            } header: {
                Text(screen.workoutCaption)
            }
            Section {
                Text(screen.soFarLine)
                    .font(Theme.label)
                if let phone = screen.phoneLine {
                    Label(phone.text, systemImage: "iphone")
                        .font(Theme.label)
                        .foregroundStyle(phone.isBlocked ? Theme.failed : Theme.quiet)
                }
                if let hint = screen.restAlertHint {
                    let short = SessionNotice.rest(hint)
                    Label(short.text, systemImage: short.icon)
                        .font(Theme.label)
                        .foregroundStyle(Theme.caution)
                        .accessibilityLabel(short.spoken)
                }
                NavigationLink("Diagnostics") { ProbeView(model: probe, restTick: { model.restTickLine() }, sessionLines: { model.sessionDiagnostics() }) }
            } header: {
                Text("SO FAR")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                TopClockView(model: model, onRestScreen: false)
            }
        }
        .navigationDestination(item: $model.listDetail) { exerciseID in
            // Add set and Do now leave this screen only once their keyed action succeeded.
            ExerciseScreen(model: model, exerciseID: exerciseID) { model.listDetail = nil }
        }
    }
}

private struct ExerciseRowView: View {
    let row: ExerciseRow

    var body: some View {
        HStack(spacing: 6) {
            switch row.mark {
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.saved)
            case .current:
                Text("NOW")
                    .font(Theme.caption)
                    .foregroundStyle(Theme.onFill)
                    .padding(.horizontal, 4)
                    .background(Capsule().fill(Theme.yours))
            case .open:
                Image(systemName: "circle")
                    .foregroundStyle(Theme.quiet)
            case .swapped:
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(Theme.quiet)
            case .skipped:
                Image(systemName: "nosign")
                    .foregroundStyle(Theme.quiet)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name)
                    .font(Theme.row)
                    .lineLimit(2)
                Text(row.detail)
                    .font(Theme.label)
                    .foregroundStyle(Theme.quiet)
            }
        }
    }
}

/// One exercise: every logged set (opens the editor) and every slot with no set yet.
private struct ExerciseScreen: View {
    @ObservedObject var model: WatchWorkoutModel
    let exerciseID: UUID
    /// Called after Add set or Do now succeeded: the screen that pushed this one shows the entry.
    let landed: () -> Void

    var body: some View {
        let screen = model.screen
        let name = screen.exercises.first { $0.performedExerciseID == exerciseID }?.name ?? ""
        List {
            ForEach(screen.setRows(for: exerciseID), id: \.occurrenceID) { row in
                if let attemptID = row.attemptID {
                    Button { model.openEditor(attemptID) } label: { SetRowView(row: row) }
                        .disabled(screen.isBusy)
                        .accessibilityLabel(row.accessibilityLabel)
                } else {
                    SetRowView(row: row)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.accessibilityLabel)
                }
            }
            if screen.exerciseID == exerciseID {
                let addKey = screen.addSetKey
                Button {
                    if model.addPending(addKey, kind: .working) { landed() }
                } label: {
                    Label("Add set", systemImage: "plus")
                }
                .disabled(!screen.canAddToExercise)
            } else if screen.phase != .logging {
                // On the summary: shows this exercise to add or log a forgotten set. Nothing is written.
                let shown = screen.exerciseID
                Button {
                    if model.selectExercise(exerciseID, from: shown) {
                        landed()
                        model.page = .now
                    }
                } label: {
                    Text("Do now")
                        .font(Theme.row)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.yours, label: Theme.onFill))
                .disabled(screen.isBusy)
                .listRowBackground(Color.clear)
            } else if screen.canDoNow(exerciseID) || screen.isBusy {
                // F3-03: saved, so that a restart comes back to it. The model leaves this screen
                // once it is.
                let shown = screen.exerciseID
                Button {
                    model.doNow(exerciseID, from: shown)
                } label: {
                    Text("Do now")
                        .font(Theme.row)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.yours, label: Theme.onFill))
                .disabled(screen.isBusy)
                .listRowBackground(Color.clear)
            }
            if screen.changeFailed, screen.swapMenu == nil {
                ChangeFailedLine()
                    .listRowBackground(Color.clear)
            }
            if screen.canSwapOrSkip(exerciseID) {
                Button {
                    model.openSwap(exerciseID)
                } label: {
                    Label("Swap or skip", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        }
        .navigationTitle(name)
        .navigationDestination(isPresented: swapShown) {
            SwapScreen(model: model)
        }
    }

    private var swapShown: Binding<Bool> {
        Binding(
            get: { model.screen.swapMenu?.exerciseID == exerciseID && model.listDetail == exerciseID },
            set: { shown in if !shown { model.closeSwap(model.screen.swapMenu?.key) } })
    }
}

// MARK: W7. Swap or skip

private struct ChangeFailedLine: View {
    var body: some View {
        Label(WatchScreen.changeNotSaved, systemImage: "exclamationmark.triangle")
            .font(Theme.label)
            .foregroundStyle(Theme.failed)
    }
}

/// Another exercise for the sets that are left, later, or not today. A row acts at once.
private struct SwapScreen: View {
    @ObservedObject var model: WatchWorkoutModel
    /// The menu as it was opened, for the moment in which this screen goes away.
    @State private var opened: SwapMenu?

    var body: some View {
        let screen = model.screen
        List {
            if screen.changeFailed {
                ChangeFailedLine()
                    .listRowBackground(Color.clear)
            }
            if let menu = screen.swapMenu ?? opened {
                Section {
                    if menu.rows.isEmpty {
                        Text(menu.emptyText)
                            .font(Theme.label)
                            .foregroundStyle(Theme.quiet)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(menu.rows) { row in
                        ChoiceRow(
                            title: row.name, detail: row.detail, spoken: row.spoken, isSaving: screen.savingSwapID == row.id
                        ) { model.swap(row.id, menu.key) }
                    }
                } header: {
                    Text(menu.caption)
                }
                Section {
                    ChoiceRow(
                        title: "Do later", detail: "Moves it to the end of today",
                        spoken: "Do later, moves it to the end of today", isSaving: screen.changeInFlight?.action == .later
                    ) { model.doLater(menu.key) }
                    ChoiceRow(
                        title: "Skip today", detail: "Recorded as not done", spoken: "Skip today, recorded as not done",
                        isSaving: screen.changeInFlight?.action == .skip
                    ) { model.skipExercise(menu.key) }
                } header: {
                    Text("OR")
                }
            }
        }
        .disabled(screen.isBusy)
        .navigationTitle("Swap or skip")
        .navigationBarBackButtonHidden(screen.isBusy)
        .onAppear { if opened == nil { opened = screen.swapMenu } }
    }
}

private struct ChoiceRow: View {
    let title: String
    let detail: String
    let spoken: String
    let isSaving: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Theme.row)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if isSaving {
                        ProgressView()
                            .frame(width: 14, height: 14)
                            .scaleEffect(0.6)
                    }
                    Text(isSaving ? "Saving…" : detail)
                        .font(Theme.label)
                        .foregroundStyle(Theme.quiet)
                }
            }
            .frame(minHeight: Theme.minTarget)
        }
        .accessibilityLabel(isSaving ? "\(title), saving" : spoken)
    }
}

/// F3-03: how long today may take, an estimate of what is left, and what to leave out to fit.
private struct TimeLimitScreen: View {
    @ObservedObject var model: WatchWorkoutModel

    var body: some View {
        let screen = model.screen
        List {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let plan = screen.timePlan(nowMs: milliseconds(context.date)) {
                    VStack(alignment: .leading, spacing: Theme.gap) {
                        Label(plan.neededText, systemImage: "hourglass")
                            .font(Theme.row)
                        if plan.fits == true {
                            Label("Fits", systemImage: "checkmark.circle")
                                .font(Theme.label)
                                .foregroundStyle(Theme.saved)
                        } else if plan.fits == false {
                            Label("Too long", systemImage: "exclamationmark.triangle")
                                .font(Theme.label)
                                .foregroundStyle(Theme.caution)
                        }
                        if !plan.leaveOut.isEmpty {
                            Text(plan.leaveOutNames.joined(separator: " · "))
                                .font(Theme.label)
                                .foregroundStyle(Theme.quiet)
                            Button { model.leaveOut(plan) } label: {
                                Text(plan.acceptLabel)
                                    .font(Theme.row)
                                    .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
                            }
                            .buttonStyle(FillButtonStyle(fill: Theme.yours, label: Theme.onFill))
                            .disabled(screen.isBusy)
                        }
                    }
                }
            }
            .listRowBackground(Color.clear)
            if screen.changeFailed {
                ChangeFailedLine()
                    .listRowBackground(Color.clear)
            }
            ForEach(TimePlan.choices, id: \.self) { minutes in
                choice("\(minutes) min", minutes: minutes)
            }
            choice("None", minutes: nil)
        }
        .navigationTitle("Time limit")
    }

    private func choice(_ title: String, minutes: Int64?) -> some View {
        let isChosen = model.screen.timeLimitMinutes == minutes
        return Button { model.setTimeLimit(minutes) } label: {
            HStack {
                Text(title).font(Theme.row)
                Spacer(minLength: 0)
                if isChosen { Image(systemName: "checkmark").foregroundStyle(Theme.saved) }
            }
        }
        .disabled(model.screen.isBusy)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

private struct SetRowView: View {
    let row: SetRow

    var body: some View {
        HStack(spacing: 6) {
            Text(row.badge)
                .font(Theme.caption)
                .foregroundStyle(Theme.yours)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.raised))
            VStack(alignment: .leading, spacing: 1) {
                Text(row.label)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.quiet)
                Text(row.text)
                    .font(row.isLogged ? Theme.setValue : Theme.label)
                    .foregroundStyle(row.isLogged ? Theme.yours : Theme.quiet)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let detail = row.detail {
                    Text(detail)
                        .font(Theme.caption)
                        .foregroundStyle(Theme.quiet)
                }
            }
            Spacer(minLength: 0)
            if row.isLogged {
                Image(systemName: "checkmark")
                    .foregroundStyle(Theme.saved)
            }
        }
        .frame(minHeight: Theme.minTarget)
    }
}

// MARK: W6. Correction editor

private struct EditorSheet: View {
    @ObservedObject var model: WatchWorkoutModel
    @Namespace private var scope
    @State private var askingRemove = false

    var body: some View {
        NavigationStack {
            Group {
                if let editor = model.screen.editor {
                    if askingRemove {
                        removeQuestion(editor)
                    } else {
                        form(editor)
                    }
                }
            }
            .toolbar {
                // The cross: cancels, also after a failed save; not while a save runs.
                ToolbarItem(placement: .cancellationAction) {
                    Button { model.closeEditor() } label: { Image(systemName: "xmark") }
                        .disabled(model.screen.isBusy)
                        .accessibilityLabel("Close")
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private func form(_ editor: SetEditor) -> some View {
        let busy = model.screen.isBusy
        let shown = editor.key
        return VStack(alignment: .leading, spacing: Theme.zoneGap) {
            Text(editor.line)
                .font(Theme.label)
                .foregroundStyle(Theme.quiet)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityLabel("Edit \(editor.line)")
            CrownEntry(
                entry: editor.entry, entryKey: editor.key, convention: editor.loadConvention, isBusy: busy,
                ownsCrown: !askingRemove, inEditor: true, defaultFocus: scope, warmup: false,
                onFocus: { model.focus($0) }, onCrown: { model.crownChanged($0) },
                onAdjust: { model.adjust($0, by: $1) })
            StateLineView(line: editor.stateLine)
            HStack(spacing: Theme.gap) {
                Button { askingRemove = true } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(Theme.failed)
                        .frame(width: Theme.primaryHeight, height: Theme.primaryHeight)
                        .background(Circle().fill(Theme.raised))
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Remove set")
                PrimaryButtonView(button: editor.saveButton, glyph: "checkmark") {
                    model.saveCorrection(shown)
                }
            }
        }
        .focusScope(scope)
        .padding(.horizontal, Theme.sideMargin)
    }

    /// "Remove set 2?" asks first (R8).
    private func removeQuestion(_ editor: SetEditor) -> some View {
        let busy = model.screen.isBusy
        let shown = editor.key
        return VStack(spacing: Theme.gap) {
            Text(editor.removeQuestion)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(editor.removeExplanation)
                .font(Theme.label)
                .foregroundStyle(Theme.quiet)
                .multilineTextAlignment(.center)
            if case .notSaved = editor.status {
                StateLineView(line: StateLine(icon: .warning, text: "Not saved · try again", tone: .failed))
            }
            Button { model.removeSet(shown) } label: {
                Text(editor.status == .saving ? "Removing…" : "Remove set")
                    .font(Theme.primaryLabel)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.failed, label: Theme.onFill))
            .disabled(busy)
            Button { askingRemove = false } label: {
                Text("Keep set")
                    .font(Theme.row)
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
            .disabled(busy)
        }
        .padding(.horizontal, Theme.sideMargin)
    }
}

// MARK: W9. Finish and summary

private struct FinishScreen: View {
    @ObservedObject var model: WatchWorkoutModel

    var body: some View {
        let screen = model.screen
        let check = screen.finishCheck
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text("Finish workout?")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if screen.finishFailed {
                Text("Not saved · still running")
                    .font(Theme.label)
                    .foregroundStyle(Theme.failed)
                Text("Nothing was lost. Try again.")
                    .font(Theme.label)
            } else if let list = check.notDoneList {
                Text(check.headline)
                    .font(Theme.label)
                    .foregroundStyle(Theme.caution)
                Text(list)
                    .font(Theme.label)
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                Text("They are recorded as not done.")
                    .font(Theme.caption)
                    .foregroundStyle(Theme.quiet)
            } else {
                Label(check.headline, systemImage: "checkmark.circle.fill")
                    .font(Theme.label)
                    .foregroundStyle(Theme.saved)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("\(DisplayText.elapsed(screen.elapsedSeconds(nowMs: milliseconds(context.date)) ?? 0)) so far")
                        .font(Theme.label)
                        .foregroundStyle(Theme.quiet)
                }
            }
            Spacer(minLength: 0)
            let shown = screen.finishConfirmKey
            PrimaryButtonView(button: screen.finishButton, glyph: "flag.checkered") {
                model.finish(shown)
            }
            let presented = screen.finishConfirmKey
            Button {
                model.closeFinish(presented)
                model.page = .now
            } label: {
                Text("Keep going")
                    .font(Theme.row)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.yours))
            .disabled(screen.isBusy)
        }
        .padding(.horizontal, Theme.sideMargin)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .navigationBarBackButtonHidden(screen.isBusy)
    }
}

private struct SummaryScreen: View {
    @ObservedObject var model: WatchWorkoutModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        let screen = model.screen
        List {
            Label("Finished", systemImage: "checkmark.circle.fill")
                .font(Theme.row)
                .foregroundStyle(Theme.saved)
                .accessibilityLabel("Workout finished, \(screen.durationText), \(screen.workingSetCount) sets")
            // F3-07a: duration, average heart rate and energy from the session at its end; `– –`
            // where a value does not exist.
            let metrics = model.summaryMetrics.count == 4
                ? model.summaryMetrics
                : WorkoutSessionStatus.summaryMetrics(nil, storedDuration: screen.durationText, sets: screen.workingSetCount)
            Grid(horizontalSpacing: Theme.gap, verticalSpacing: Theme.gap) {
                GridRow {
                    metric(metrics[0])
                    metric(metrics[1])
                }
                GridRow {
                    metric(metrics[2])
                    metric(metrics[3])
                }
            }
            .listRowBackground(Color.clear)
            if let health = model.healthLine {
                // Fix round 5 (5): a few words; the reason is spoken.
                Label(health.text, systemImage: health.isSaved ? "checkmark" : health.showsHowToAllow ? "heart.slash" : "heart")
                    .font(Theme.label)
                    .foregroundStyle(health.isSaved ? Theme.saved : health.isCaution ? Theme.caution : Theme.quiet)
                    .lineLimit(1)
                    .accessibilityLabel(health.spoken)
                if health.showsHowToAllow {
                    NavigationLink("How to allow") { HealthAccessHelpScreen() }
                        .font(Theme.row)
                }
                if health.offersRetry {
                    // Repeats only the Health save; the workout is not changed.
                    Button("Try again") { model.retryHealthSave() }
                        .accessibilityLabel("Try saving to Health again")
                        .font(Theme.row)
                        // Fix round 1 (2): not while recovery is unresolved or a save runs.
                        .disabled(!model.healthRetryAllowed)
                }
            }
            ForEach(screen.summaryRows, id: \.exerciseID) { row in
                // The exercise's sets, to correct one or log a forgotten set; the workout stays
                // finished and no rest starts.
                Button {
                    model.selectExercise(row.exerciseID, from: nil)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.name).font(Theme.row)
                        Text(row.sets).font(Theme.label).foregroundStyle(Theme.quiet)
                        Text(row.facts).font(Theme.label).foregroundStyle(Theme.quiet)
                        if let progression = row.progression {
                            Text(progression).font(Theme.caption).foregroundStyle(Theme.quiet)
                        }
                    }
                }
                .disabled(screen.isBusy)
            }
            if let phone = screen.phoneLine {
                Label(phone.text, systemImage: "iphone")
                    .font(Theme.label)
                    .foregroundStyle(phone.isBlocked ? Theme.failed : Theme.quiet)
            }
            if let notice = screen.incompleteNotice {
                Text(notice)
                    .font(Theme.label)
                    .foregroundStyle(Theme.caution)
            }
            Button { model.closeSummary() } label: {
                Text("Done")
                    .font(Theme.row)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.yours, label: Theme.onFill))
            .listRowBackground(Color.clear)
            NavigationLink("Diagnostics") { ProbeView(model: probe, restTick: { model.restTickLine() }, sessionLines: { model.sessionDiagnostics() }) }
        }
    }

    private func metric(_ metric: SummaryMetric) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) {
                // Fix round 5 (5): the heart in the pulse colour, the number in white.
                if let glyph = metric.glyph {
                    Image(systemName: glyph)
                        .foregroundStyle(Theme.pulse)
                }
                Text(metric.value)
                    .foregroundStyle(metric.value == DisplayText.dash ? Theme.quiet : Theme.yours)
            }
            .font(Theme.metric)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            Text(metric.label)
                .font(Theme.caption)
                .foregroundStyle(Theme.quiet)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.accessibilityLabel)
    }
}

/// On the summary, one exercise: its sets (to correct) and the entry for a forgotten set, as two
/// pages. "Summary" goes back to the finished workout.
private struct SummaryExercisePager: View {
    @ObservedObject var model: WatchWorkoutModel
    @State private var page = 0

    var body: some View {
        let screen = model.screen
        TabView(selection: $page) {
            Group {
                if let current = screen.current {
                    EntryView(model: model, current: current, ownsCrown: page == 0 && screen.editor == nil)
                } else {
                    VStack(spacing: Theme.gap) {
                        let nothingOpen = screen.nothingOpen
                        Image(systemName: nothingOpen.isAllLogged ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(nothingOpen.isAllLogged ? Theme.saved : Theme.quiet)
                        Text(nothingOpen.text).font(Theme.row)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, Theme.sideMargin)
            .padding(.bottom, Theme.pageDotsBand)
            .tag(0)
            if let exerciseID = screen.exerciseID {
                ExerciseScreen(model: model, exerciseID: exerciseID) { page = 0 }
                    .tag(1)
            }
        }
        .tabViewStyle(.page)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                let shown = screen.exerciseID
                Button("Summary") { model.closeExercise(from: shown) }
                    .disabled(screen.isBusy)
            }
        }
    }
}

private func milliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded())
}

/// Fix round 5 (5), screens spec: the heart glyph in the pulse colour and the number in white
/// (quiet while there is no reading). W3 and W4.
private struct HeartFigure: View {
    let text: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "heart.fill")
                .foregroundStyle(Theme.pulse)
            Text(text)
                .foregroundStyle(text == DisplayText.dash ? Theme.quiet : Theme.yours)
        }
        .accessibilityElement(children: .combine)
    }
}
