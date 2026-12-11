import SwiftUI
import TrainingSession
import TrainingStore

/// Shows the Log BJJ sheet, for a new session or an edit, above the whole tab bar. The sheet and what is
/// typed in it stay until Save succeeds or Cancel, whatever happens to the screen that opened it.
struct BJJSheetHost: ViewModifier {
    @ObservedObject var model: BJJModel

    func body(content: Content) -> some View {
        content.sheet(item: $model.draft) { opened in
            BJJSheet(model: model, opened: opened)
        }
    }
}

/// `Log BJJ` on Today, under the week. Opens the sheet; stores nothing itself. UI2-1: a secondary button with a BJJ
/// outline.
struct LogBJJButton: View {
    static let symbol = "figure.martial.arts"

    let model: BJJModel

    var body: some View {
        Button {
            model.draft = BJJDraft(nowMs: WallClock.nowMs())
        } label: {
            Label {
                Text("Log BJJ").foregroundStyle(Theme.yours)
            } icon: {
                Image(systemName: Self.symbol).foregroundStyle(Theme.bjj)
            }
            .font(Theme.button)
            .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
            .overlay {
                RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous)
                    .strokeBorder(Theme.bjj, lineWidth: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A BJJ session, new or edited, design v2 S07 (`docs/design/screens-v2.md` section 6). Nothing is stored until Save;
/// Cancel leaves everything as it was. Started and the style on one line; class and sparring as two cards with − and +;
/// effort as two rows of five; soreness as four toggles; notes; and the minutes, effort and load above Save.
struct BJJSheet: View {
    private enum Field: Hashable {
        case classMinutes, sparringMinutes, notes
    }

    let model: BJJModel
    let opened: BJJDraft
    @State private var draft: BJJDraft
    @State private var refusal: String?
    @State private var refusals = 0
    @FocusState private var field: Field?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize

    init(model: BJJModel, opened: BJJDraft) {
        self.model = model
        self.opened = opened
        _draft = State(initialValue: opened)
    }

    var body: some View {
        NavigationStack {
            List {
                whenSection
                minutesSection
                effortSection
                optionalSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .background(Theme.ground)
            .safeAreaInset(edge: .bottom) { saveBar }
            .navigationTitle(draft.isEdit ? "Edit BJJ" : "Log BJJ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        // A swipe does not throw away what was entered; Cancel does.
        .interactiveDismissDisabled(draft != opened)
        .onChange(of: draft) { refusal = nil }
        .sensoryFeedback(.selection, trigger: draft.effort)
        .sensoryFeedback(.selection, trigger: draft.soreness)
        .sensoryFeedback(.error, trigger: refusals)
    }

    /// Started and the style on one line when both fit; one under the other when not.
    private var whenSection: some View {
        Section {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.space12) {
                    startedPicker
                    stylePicker
                        .frame(width: 140)
                }
                VStack(alignment: .leading, spacing: Theme.space8) {
                    startedPicker
                    stylePicker
                }
            }
        }
        .listRowBackground(Theme.surface)
    }

    private var startedPicker: some View {
        DatePicker("Started", selection: $draft.startDate)
            .fixedSize()
    }

    private var stylePicker: some View {
        Picker("Style", selection: $draft.style) {
            ForEach(BJJStyle.allCases, id: \.self) { style in
                Text(BJJText.style(style)).tag(style)
            }
        }
        .pickerStyle(.segmented)
    }

    private var minutesSection: some View {
        Section {
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: Theme.space8))
                : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.space8))
            layout {
                minutesCard(.lesson, "Class", BJJText.classMeaning, text: $draft.classText, focus: .classMinutes)
                minutesCard(.sparring, "Sparring", BJJText.sparringMeaning, text: $draft.sparringText, focus: .sparringMinutes)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            LabeledContent("Total", value: draft.totalText)
                .listRowBackground(Theme.surface)
        } header: {
            PlanHeader(text: "Minutes")
        }
    }

    /// A part's minutes: its name, − the minutes as typed +, and what it means. The minutes can still be typed; a tap
    /// anywhere on the card but − and + puts the cursor in them.
    private func minutesCard(
        _ part: BJJPart, _ title: String, _ meaning: String, text: Binding<String>, focus: Field
    ) -> some View {
        VStack(spacing: Theme.space8) {
            Text(title)
                .font(Theme.sectionHeader)
                .textCase(.uppercase)
                .foregroundStyle(Theme.quiet)
                .accessibilityHidden(true)
            HStack(spacing: Theme.space4) {
                stepButton("minus", "Fewer \(title.lowercased()) minutes") {
                    field = nil
                    draft.step(part, up: false)
                }
                TextField("0", text: text)
                    .keyboardType(.numberPad)
                    .font(Theme.figureSized(.title))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget)
                    .focused($field, equals: focus)
                    .accessibilityLabel("\(title) minutes, \(meaning)")
                stepButton("plus", "More \(title.lowercased()) minutes") {
                    field = nil
                    draft.step(part, up: true)
                }
            }
            Text(meaning)
                .font(.caption)
                .foregroundStyle(Theme.quiet)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
        .padding(Theme.space12)
        .frame(maxWidth: .infinity)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius - 4, style: .continuous))
        // The whole card, padding included; − and + and the field keep their own taps.
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius - 4, style: .continuous))
        .onTapGesture { field = focus }
    }

    /// − or +: a 44 pt round target.
    private func stepButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.yours)
                .frame(width: Theme.minimumTarget, height: Theme.minimumTarget)
                .background(Theme.raised, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var effortSection: some View {
        Section {
            // The sum beside the picker (spec section 4): "Load 180 = 3 × 60 min".
            EffortTargets(
                effort: draft.effort, selection: Theme.bjj, selectionInk: Theme.bjjInk,
                loadLine: EffortText.loadLine(effort: draft.effort, minutes: draft.totalMinutes)
            ) { value in
                field = nil
                draft.tapEffort(value)
            }
        } header: {
            PlanHeader(text: "Effort")
        } footer: {
            Text(BJJText.effortMeaning)
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
        .listRowBackground(Theme.surface)
    }

    private var optionalSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Theme.space8) {
                Text("Soreness")
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                    .accessibilityHidden(true)
                let layout = textSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: Theme.space8))
                    : AnyLayout(HStackLayout(spacing: Theme.space8))
                layout {
                    ForEach(BJJSoreness.allCases, id: \.self) { soreness in
                        sorenessToggle(soreness)
                    }
                }
            }
            .padding(.vertical, Theme.space4)
            TextField("Notes", text: $draft.notes, axis: .vertical)
                .lineLimit(2...6)
                .focused($field, equals: .notes)
        } header: {
            PlanHeader(text: "Optional")
        }
        .listRowBackground(Theme.surface)
    }

    /// One of four: white with black text and a checkmark when chosen; a tap on the chosen one clears it.
    private func sorenessToggle(_ soreness: BJJSoreness) -> some View {
        let chosen = draft.soreness == soreness
        let hint: String = chosen ? "Tap again to clear" : ""
        return Button {
            field = nil
            draft.tapSoreness(soreness)
        } label: {
            HStack(spacing: 4) {
                if chosen {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .accessibilityHidden(true)
                }
                Text(BJJText.soreness(soreness))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .font(Theme.supporting.weight(.semibold))
            .foregroundStyle(chosen ? Theme.ground : Theme.yours)
            .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget)
            .background(chosen ? Theme.yours : Theme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Soreness, \(BJJText.soreness(soreness))")
        .accessibilityHint(hint)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// Always in reach: the minutes, effort and load on one line, said once; why the last Save was refused; and Save
    /// in green, the colour of a write.
    private var saveBar: some View {
        let line = PhoneBJJSaveLine.make(draft)
        return VStack(spacing: Theme.space8) {
            Text(line.text)
                .font(Theme.supporting.monospacedDigit())
                .foregroundStyle(Theme.quiet)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(line.accessibilityText)
            if let refusal {
                Text(refusal)
                    .font(Theme.supporting)
                    .foregroundStyle(Theme.failed)
            }
            Button(action: save) {
                Text("Save")
                    .font(Theme.button)
                    .foregroundStyle(Theme.ground)
                    .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                    .background(Theme.saved, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Theme.sideMargin)
        .padding(.vertical, Theme.space8)
        .background(Theme.ground)
    }

    private func save() {
        switch model.save(draft) {
        case .saved:
            dismiss()
        case .refused(let reason):
            refusal = reason
            refusals += 1
        }
    }
}

/// One BJJ session, design v2 from the shared parts: the sport label, the name, the chip; total, effort and load, then
/// class and sparring as tiles; what was noted; earlier versions; Edit and Delete, as built.
struct BJJDetailView: View {
    @ObservedObject var model: BJJModel
    let sessionID: UUID
    let clock: PhoneClock
    /// What the open question is about: the version on screen when it was asked.
    @State private var deletion: BJJDeletion? = nil
    @State private var asksToDelete = false
    @State private var deleteRefusal: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch PhoneBJJScreen.make(sessionID, sessions: model.sessions) {
            case .session(let session):
                list(PhoneBJJDetail.make(session, clock: clock), session)
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Edit") { model.draft = BJJDraft(editing: session) }
                        }
                    }
            case .couldNotRead:
                ContentUnavailableView {
                    Label(BJJText.couldNotRead, systemImage: "exclamationmark.triangle.fill")
                } actions: {
                    Button("Try again") { model.refresh() }
                }
            case .notOnThisPhone:
                ContentUnavailableView(
                    "Not on this phone", systemImage: "questionmark.circle",
                    description: Text("This session is not in the phone's store."))
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func list(_ detail: PhoneBJJDetail, _ session: BJJSession) -> some View {
        List {
            Section {
                header(detail)
                    .listRowInsets(EdgeInsets(top: Theme.space4, leading: 0, bottom: Theme.space4, trailing: 0))
                    .listRowBackground(Color.clear)
                tiles(detail.main)
                tiles(detail.parts)
            } footer: {
                Text(PhoneBJJDetail.loadMeaning)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowSeparator(.hidden)
            Section {
                LabeledContent("Soreness", value: detail.soreness)
                if let notes = detail.notes {
                    Text(notes)
                        .font(Theme.row)
                        .foregroundStyle(Theme.yours)
                }
            }
            .listRowBackground(Theme.surface)
            if !detail.earlier.isEmpty {
                Section {
                    ForEach(Array(detail.earlier.enumerated()), id: \.offset) { _, line in
                        TwoLineRow(title: line.title, detail: line.detail)
                    }
                } header: {
                    PlanHeader(text: "Before editing")
                }
                .listRowBackground(Theme.surface)
            }
            Section {
                Button("Delete", role: .destructive) { ask(about: session) }
                    .confirmationDialog("Delete this session?", isPresented: $asksToDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { delete() }
                    }
                if let deleteRefusal {
                    Text(deleteRefusal)
                        .foregroundStyle(Theme.failed)
                }
            }
            .listRowBackground(Theme.surface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .listSectionSpacing(14)
        .navigationTitle(detail.title)
    }

    /// The sport in its colour with its glyph, the name as the screen's figure, and the chip as built.
    private func header(_ detail: PhoneBJJDetail) -> some View {
        let sport = ProgressText.sport(.bjj)
        return VStack(alignment: .leading, spacing: Theme.space8) {
            VStack(alignment: .leading, spacing: Theme.space4) {
                Label {
                    Text(sport).textCase(.uppercase)
                } icon: {
                    Image(systemName: Sport.bjj.symbol)
                }
                .font(Theme.footnote.weight(.bold))
                .foregroundStyle(Theme.bjj)
                .accessibilityHidden(true)
                Text(detail.title)
                    .font(Theme.figureSized(.largeTitle))
                    .foregroundStyle(Theme.yours)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            Chip(text: detail.chip, systemImage: LogBJJButton.symbol, tint: Theme.quiet)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tiles(_ metrics: [PhoneMetric]) -> some View {
        HStack(alignment: .top, spacing: Theme.space8) {
            ForEach(Array(metrics.enumerated()), id: \.offset) { _, metric in
                MetricTile(label: metric.label, value: metric.value, received: metric.isReceived, missing: "not given")
            }
        }
        .listRowInsets(EdgeInsets(top: Theme.space8, leading: 0, bottom: Theme.space8, trailing: 0))
        .listRowBackground(Color.clear)
    }

    private func ask(about session: BJJSession) {
        deletion = BJJDeletion(session)
        deleteRefusal = nil
        asksToDelete = true
    }

    private func delete() {
        guard let deletion else { return }
        switch model.delete(deletion) {
        case .deleted: dismiss()
        case .refused(let reason): deleteRefusal = reason
        }
    }
}
