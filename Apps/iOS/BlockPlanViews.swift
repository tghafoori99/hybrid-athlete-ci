import SwiftUI
import TrainingSession
import TrainingStore

// F5-01: planning a block and changing one. Everything here is a draft on screen until `Approve`; Cancel
// leaves the store as it was.

/// Shows the block sheet above the whole tab bar, as `BJJSheetHost` does.
struct BlockSheetHost: ViewModifier {
    @ObservedObject var blocks: BlockModel

    func body(content: Content) -> some View {
        content.sheet(item: $blocks.sheet) { sheet in
            Group {
                switch sheet {
                case .setup(let setup): BlockSetupView(blocks: blocks, form: setup)
                case .edit(let editor): BlockReviewView(blocks: blocks, editor: editor, back: nil)
                }
            }
            // A swipe does not throw a draft away; Cancel does.
            .interactiveDismissDisabled()
        }
    }
}

// MARK: Set-up

/// The few questions the rules need, then the draft. No day is chosen beforehand.
struct BlockSetupView: View {
    let blocks: BlockModel
    @State var form: PhoneBlockSetup
    @State private var review: BlockEditor? = nil
    @State private var problem: String? = nil
    @State private var asksToReplace = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let review {
            BlockReviewView(blocks: blocks, editor: review, back: { editor in
                form.keep(editor)
                self.review = nil
            })
        } else {
            questions
        }
    }

    private var questions: some View {
        NavigationStack {
            List {
                blockSection
                gymSection
                runSection
                bjjSection
            }
            .planList()
            .scrollDismissesKeyboard(.immediately)
            .safeAreaInset(edge: .bottom) {
                BlockBar(title: "Make a draft", color: Theme.suggested, isEnabled: true, problem: nil) { makeDraft() }
            }
            .navigationTitle(BlockText.noBlockButton)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .confirmationDialog(BlockText.replaceQuestion, isPresented: $asksToReplace, titleVisibility: .visible) {
                Button(BlockText.replaceButton, role: .destructive) { makeDraft(replacing: true) }
            } message: {
                Text(BlockText.replaceMeaning)
            }
            .refusal($problem)
        }
    }

    private var blockSection: some View {
        Section {
            TextField("Name", text: $form.setup.name)
            TextField("Goal", text: $form.setup.goal, axis: .vertical)
                .lineLimit(1...4)
            Picker("Starts", selection: $form.setup.startDay) {
                ForEach(form.startChoices, id: \.self) { day in
                    Text(BlockText.day(day)).tag(day)
                }
            }
            Picker("Weeks", selection: $form.setup.weekCount) {
                ForEach(Array(BlockPlan.weekRange), id: \.self) { count in
                    Text("\(count) weeks").tag(count)
                }
            }
            .pickerStyle(.segmented)
        }
        .listRowBackground(Theme.surface)
    }

    private var gymSection: some View {
        Section {
            WeekdayPicker(sport: .gym, days: $form.setup.gymDays)
            if !form.setup.gymDays.isEmpty {
                Stepper(value: $form.setup.coreGymSessions, in: 1...4) {
                    LabeledContent("Core sessions", value: "\(form.setup.coreGymSessions)")
                }
                ForEach(form.setup.gymDays.sorted(), id: \.self) { day in
                    Stepper(value: $form.setup.gymLimits[day], in: BlockPlan.gymLimitRange, step: 5) {
                        LabeledContent("\(BlockText.weekday(day)), at most", value: "\(form.setup.gymLimits[day]) min")
                    }
                }
                if hasOwnWorkouts {
                    Toggle("Use my workouts", isOn: $form.setup.usesOwnWorkouts)
                }
            }
        } header: {
            BlockSportHeader(sport: .gym)
        }
        .listRowBackground(Theme.surface)
    }

    private var hasOwnWorkouts: Bool {
        guard let library = PlanModel.shared.library else { return false }
        return !BlockRules.fullBodyWorkouts(library).isEmpty
    }

    private var runSection: some View {
        Section {
            WeekdayPicker(sport: .running, days: $form.setup.runDays)
            if !form.setup.runDays.isEmpty {
                Stepper {
                    VStack(alignment: .leading, spacing: 2) {
                        LabeledContent("Week 1", value: form.runMinutesText)
                        Text(form.runMinutesSource).font(Theme.footnote).foregroundStyle(Theme.quiet)
                    }
                } onIncrement: {
                    form.stepRunMinutes(1)
                } onDecrement: {
                    form.stepRunMinutes(-1)
                }
                if form.setup.runDays.count > 1 {
                    Picker("Long run", selection: longRunDay) {
                        ForEach(form.setup.runDays.sorted(), id: \.self) { day in
                            Text(BlockText.weekdayName(day)).tag(day)
                        }
                    }
                }
            }
        } header: {
            BlockSportHeader(sport: .running)
        }
        .listRowBackground(Theme.surface)
    }

    private var longRunDay: Binding<Int> {
        Binding(
            get: {
                let days = form.setup.runDays
                if let chosen = form.setup.longRunDay, days.contains(chosen) { return chosen }
                return days.max() ?? 0
            },
            set: { day in form.setup.longRunDay = day })
    }

    private var bjjSection: some View {
        Section {
            WeekdayPicker(sport: .bjj, days: $form.setup.bjjDays)
            if !form.setup.bjjDays.isEmpty {
                Stepper(value: $form.setup.classMinutes, in: 0...180, step: 5) {
                    LabeledContent("Class", value: "\(form.setup.classMinutes) min")
                }
                Stepper(value: $form.setup.sparringMinutes, in: 0...120, step: 5) {
                    LabeledContent("Sparring", value: "\(form.setup.sparringMinutes) min")
                }
            }
        } header: {
            BlockSportHeader(sport: .bjj)
        }
        .listRowBackground(Theme.surface)
    }

    private func makeDraft(replacing: Bool = false) {
        guard let library = PlanModel.shared.library else {
            problem = BlockText.couldNotRead
            return
        }
        switch form.makeDraft(library, replacing: replacing) {
        case .review(let editor): review = editor
        case .asks: asksToReplace = true
        case .refused(let reason): problem = reason
        }
    }
}

struct BlockSportHeader: View {
    let sport: Sport

    var body: some View {
        Label {
            PlanHeader(text: ProgressText.sport(sport))
        } icon: {
            Image(systemName: sport.symbol).foregroundStyle(sport.color)
        }
    }
}

/// Seven letters, Monday first. A chosen day is filled in the sport's colour.
struct WeekdayPicker: View {
    let sport: Sport
    @Binding var days: Set<Int>

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { day in
                let isOn = days.contains(day)
                Button {
                    if isOn { days.remove(day) } else { days.insert(day) }
                } label: {
                    Text(BlockText.weekday(day).prefix(1))
                        .font(Theme.button)
                        .foregroundStyle(isOn ? Theme.ground : Theme.yours)
                        .frame(width: 36, height: 36)
                        .background(isOn ? sport.color : Theme.raised, in: Circle())
                        .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(ProgressText.sport(sport)), \(BlockText.weekdayName(day))")
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}

/// The one button at the bottom, with what is in its way above it.
struct BlockBar: View {
    let title: String
    let color: Color
    let isEnabled: Bool
    let problem: String?
    let action: () -> Void

    var body: some View {
        VStack(spacing: Theme.space8) {
            if let problem {
                Text(problem)
                    .font(Theme.supporting)
                    .foregroundStyle(Theme.failed)
            }
            Button(action: action) {
                Text(title)
                    .font(Theme.button)
                    .foregroundStyle(isEnabled ? Theme.ground : Theme.offLabel)
                    .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                    .background(
                        isEnabled ? color : Theme.raised,
                        in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
        }
        .padding(.horizontal, Theme.sideMargin)
        .padding(.vertical, Theme.space8)
        .background(Theme.ground)
    }
}

// MARK: Review and edit

/// The draft by week, everything in it editable, and `Approve`.
struct BlockReviewView: View {
    let blocks: BlockModel
    @State var editor: BlockEditor
    /// To the questions again, with the draft as it is now. Nil for a change to an approved block.
    let back: ((BlockEditor) -> Void)?
    @State private var week: Int? = nil
    /// The first day the owner chose, while the question about the edits is open.
    @State private var laterDay: TrainingDay? = nil
    @State private var asksToCountLater = false
    @State private var refusal: String? = nil
    @State private var problem: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                SuggestionReviewSection(editor: editor)
                wordsSection
                weekSection
                newWorkoutsSection
                notesSection
            }
            .planList()
            .scrollDismissesKeyboard(.immediately)
            .safeAreaInset(edge: .bottom) {
                BlockBar(
                    title: "Approve", color: Theme.saved, isEnabled: editor.canApprove,
                    problem: refusal ?? editor.problem) { approve() }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if let back {
                    ToolbarItem(placement: .topBarTrailing) { Button("Set-up") { back(editor) } }
                }
                if let suggestion = editor.suggestion {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(SuggestionText.notNow) { decline(suggestion) }
                    }
                }
            }
            .onChange(of: editor) { refusal = nil }
            .confirmationDialog(
                laterQuestion, isPresented: $asksToCountLater, titleVisibility: .visible
            ) {
                Button("Count from then", role: .destructive) {
                    if let laterDay { problem = editor.setEffectiveDay(laterDay) }
                }
            } message: {
                Text(BlockText.laterMeaning)
            }
            .refusal($problem)
        }
    }

    private var title: String {
        if editor.suggestion != nil { return SuggestionText.title }
        return editor.isNew ? "Draft" : "Edit block"
    }

    private var wordsSection: some View {
        Section {
            TextField("Name", text: $editor.name)
            TextField("Goal", text: $editor.goal, axis: .vertical)
                .lineLimit(1...4)
            if !editor.isNew {
                Picker("Counts from", selection: effectiveDay) {
                    ForEach(editor.effectiveDayChoices, id: \.self) { day in
                        Text(BlockText.day(day)).tag(day)
                    }
                }
            }
        }
        .listRowBackground(Theme.surface)
    }

    private var laterQuestion: String {
        guard let laterDay else { return "" }
        return "Count from \(BlockText.day(laterDay))?"
    }

    private var effectiveDay: Binding<TrainingDay> {
        Binding(
            get: { editor.draft.effectiveDay },
            set: { day in
                if editor.losesEdits(countingFrom: day) {
                    laterDay = day
                    asksToCountLater = true
                } else {
                    problem = editor.setEffectiveDay(day)
                }
            })
    }

    private var shownWeek: Binding<Int> {
        Binding(get: { week ?? editor.firstWeek }, set: { number in week = number })
    }

    private var weekSection: some View {
        let weeks = editor.weeks
        let shown = weeks[min(max(shownWeek.wrappedValue, 1), weeks.count) - 1]
        return Section {
            BlockWeekHeader(week: shown, count: weeks.count, selection: shownWeek)
            Picker("Reps in reserve", selection: effort(shown.number)) {
                ForEach(BlockEditor.effortChoices, id: \.self) { effort in
                    Text(BlockText.range(effort)).tag(effort)
                }
            }
            .disabled(shown.number < editor.firstWeek)
            ForEach(shown.days) { day in
                if editor.canEdit(day.day) {
                    NavigationLink {
                        BlockDayEditor(editor: $editor, day: day.day)
                    } label: {
                        BlockDayRow(day: day)
                    }
                } else {
                    BlockDayRow(day: day).opacity(0.5)
                }
            }
        }
        .listRowBackground(Theme.surface)
    }

    private func effort(_ week: Int) -> Binding<BlockEffort> {
        Binding(
            get: { editor.plan.efforts[week - 1] },
            set: { effort in problem = editor.setEffort(effort, week: week) })
    }

    @ViewBuilder private var newWorkoutsSection: some View {
        let added = editor.newWorkouts
        if !added.isEmpty {
            Section {
                ForEach(editor.tooLong, id: \.self) { text in
                    Label(text, systemImage: "clock")
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.yours)
                }
                ForEach(added) { workout in
                    DisclosureGroup {
                        ForEach(Array(workout.exercises.enumerated()), id: \.offset) { _, line in
                            TwoLineRow(title: line.title, detail: line.detail)
                        }
                    } label: {
                        TwoLineRow(title: workout.name, detail: workout.detail)
                    }
                }
            } header: {
                PlanHeader(text: "New workouts")
            } footer: {
                Text("Added to your library when you approve.")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
        }
    }

    private var notesSection: some View {
        Section {
            Label(BlockText.caution, systemImage: "cross.case")
            Label(BlockText.runs, systemImage: Sport.running.symbol)
            NavigationLink { BlockRulesView() } label: {
                Label(BlockText.choices, systemImage: "info.circle")
            }
        }
        .font(Theme.supporting)
        .foregroundStyle(Theme.yours)
        .listRowBackground(Theme.surface)
    }

    private func approve() {
        switch blocks.approve(editor) {
        case .approved: dismiss()
        case .refused(let reason): refusal = reason
        }
    }

    /// F5-02.
    private func decline(_ suggestion: BlockSuggestion) {
        refusal = blocks.decline(suggestion)
        if refusal == nil { dismiss() }
    }
}

/// One day of the draft. A change that breaks a hard limit is refused with the reason, and nothing changes.
struct BlockDayEditor: View {
    @Binding var editor: BlockEditor
    let day: TrainingDay
    @State private var later = true
    @State private var problem: String? = nil

    var body: some View {
        let sessions = editor.sessions(on: day)
        List {
            Section {
                Toggle("Also in later weeks", isOn: $later)
            }
            .listRowBackground(Theme.surface)
            ForEach(Array(sessions.enumerated()), id: \.offset) { index, session in
                sessionSection(index, session)
            }
            Section {
                addMenu
                if sessions.count == 2 {
                    Button("Swap order", systemImage: "arrow.up.arrow.down") {
                        problem = editor.swapOrder(on: day, later: later)
                    }
                }
                Stepper(value: gymLimit, in: BlockPlan.gymLimitRange, step: 5) {
                    LabeledContent("Gym, at most", value: "\(gymLimit.wrappedValue) min")
                }
            } footer: {
                Text("The gym limit is for every \(BlockText.weekdayName(day.weekday)).")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle(BlockText.day(day))
        .navigationBarTitleDisplayMode(.inline)
        .refusal($problem)
    }

    private var gymLimit: Binding<Int64> {
        Binding(
            get: { editor.plan.gymLimits[day.weekday] },
            set: { minutes in problem = editor.setGymLimit(minutes, weekday: day.weekday) })
    }

    private func sessionSection(_ index: Int, _ session: BlockSession) -> some View {
        Section {
            content(index, session)
            Toggle("Optional", isOn: Binding(
                get: { !session.isCore },
                set: { isOptional in
                    var next = session
                    next.isCore = !isOptional
                    replace(index, next)
                }))
            Menu {
                ForEach(0..<7, id: \.self) { weekday in
                    if weekday != day.weekday {
                        Button(BlockText.weekdayName(weekday)) {
                            problem = editor.move(index, from: day, to: weekday, later: later)
                        }
                    }
                }
            } label: {
                Label("Move", systemImage: "arrow.right.circle").foregroundStyle(Theme.suggested)
            }
            Button("Remove", systemImage: "trash", role: .destructive) {
                problem = editor.remove(index, on: day, later: later)
            }
        } header: {
            BlockSportHeader(sport: session.activity.sport)
        }
        .listRowBackground(Theme.surface)
    }

    @ViewBuilder private func content(_ index: Int, _ session: BlockSession) -> some View {
        switch session.activity {
        case .gym(workoutID: let workoutID):
            Menu {
                ForEach(editor.workoutChoices) { choice in
                    Button("\(choice.name) · \(choice.detail)") {
                        replace(index, BlockSession(.gym(workoutID: choice.id), isCore: session.isCore))
                    }
                }
            } label: {
                TwoLineRow(title: title(index), detail: detail(index))
            }
            .id(workoutID)
        case .run(isLong: let isLong, minutes: let minutes):
            minutesRow(isLong ? "Long run" : "Easy run", minutes, in: 5...120, note: BlockText.thisWeekOnly) { next in
                replace(index, BlockSession(.run(isLong: isLong, minutes: next), isCore: session.isCore))
            }
            Toggle("Long run", isOn: Binding(
                get: { isLong },
                set: { next in
                    replace(index, BlockSession(.run(isLong: next, minutes: minutes), isCore: session.isCore))
                }))
        case .bjj(classMinutes: let inClass, sparringMinutes: let sparring):
            minutesRow("Class", inClass, in: 0...180) { next in
                replace(index, BlockSession(.bjj(classMinutes: next, sparringMinutes: sparring), isCore: session.isCore))
            }
            minutesRow("Sparring", sparring, in: 0...120) { next in
                replace(index, BlockSession(.bjj(classMinutes: inClass, sparringMinutes: next), isCore: session.isCore))
            }
        }
    }

    private func minutesRow(
        _ title: String, _ minutes: Int64, in range: ClosedRange<Int64>, note: String? = nil,
        set: @escaping @MainActor (Int64) -> Void
    ) -> some View {
        Stepper(value: Binding(get: { minutes }, set: { next in set(next) }), in: range, step: 5) {
            VStack(alignment: .leading, spacing: 2) {
                LabeledContent(title, value: "\(minutes) min")
                if let note { Text(note).font(Theme.footnote).foregroundStyle(Theme.quiet) }
            }
        }
    }

    private var rows: [PhoneBlockRow] {
        editor.weeks.flatMap { week in week.days }.first { item in item.day == day }?.sessions ?? []
    }

    private func title(_ index: Int) -> String {
        let rows = self.rows
        return rows.indices.contains(index) ? rows[index].title : ""
    }

    private func detail(_ index: Int) -> String {
        let rows = self.rows
        return rows.indices.contains(index) ? rows[index].detail : ""
    }

    private func replace(_ index: Int, _ session: BlockSession) {
        problem = editor.replace(index, on: day, with: session, later: later)
    }

    private var addMenu: some View {
        Menu {
            Menu("Gym") {
                ForEach(editor.workoutChoices) { choice in
                    Button("\(choice.name) · \(choice.detail)") { add(.gym(workoutID: choice.id)) }
                }
            }
            Button("Easy run") { add(.run(isLong: false, minutes: 10)) }
            Button("Long run") { add(.run(isLong: true, minutes: 10)) }
            Button(ProgressText.sport(.bjj)) { add(.bjj(classMinutes: 60, sparringMinutes: 0)) }
        } label: {
            Label("Add session", systemImage: "plus").foregroundStyle(Theme.suggested)
        }
    }

    private func add(_ activity: BlockActivity) {
        problem = editor.add(BlockSession(activity), on: day, later: later)
    }
}
