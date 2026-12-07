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

/// `Log BJJ` on Today, under the main card. Opens the sheet; stores nothing itself.
struct LogBJJButton: View {
    static let symbol = "figure.martial.arts"

    let model: BJJModel

    var body: some View {
        Button {
            model.draft = BJJDraft(nowMs: WallClock.nowMs())
        } label: {
            Label("Log BJJ", systemImage: Self.symbol)
                .font(Theme.button)
                .foregroundStyle(Theme.suggested)
                .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// A BJJ session, new or edited. Nothing is stored until Save; Cancel leaves everything as it was.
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
        .sensoryFeedback(.error, trigger: refusals)
    }

    private var whenSection: some View {
        Section {
            DatePicker("Started", selection: $draft.startDate)
            Picker("Style", selection: $draft.style) {
                ForEach(BJJStyle.allCases, id: \.self) { style in
                    Text(BJJText.style(style)).tag(style)
                }
            }
            .pickerStyle(.segmented)
        }
        .listRowBackground(Theme.surface)
    }

    private var minutesSection: some View {
        Section {
            minutesRow("Class", BJJText.classMeaning, text: $draft.classText, focus: .classMinutes)
            minutesRow("Sparring", BJJText.sparringMeaning, text: $draft.sparringText, focus: .sparringMinutes)
            LabeledContent("Total", value: draft.totalText)
        } header: {
            PlanHeader(text: "Minutes")
        }
        .listRowBackground(Theme.surface)
    }

    /// Beside each other; below each other at the accessibility text sizes.
    private func minutesRow(_ title: String, _ meaning: String, text: Binding<String>, focus: Field) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space8))
            : AnyLayout(HStackLayout(spacing: Theme.space12))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                Text(meaning)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
            TextField("0", text: text)
                .keyboardType(.numberPad)
                .font(Theme.metric)
                .multilineTextAlignment(textSize.isAccessibilitySize ? .leading : .trailing)
                .frame(maxWidth: textSize.isAccessibilitySize ? .infinity : 88, minHeight: Theme.minimumTarget)
                .focused($field, equals: focus)
                .accessibilityLabel("\(title) minutes, \(meaning)")
        }
        .contentShape(Rectangle())
        .onTapGesture { field = focus }
    }

    private var effortSection: some View {
        Section {
            VStack(spacing: Theme.space8) {
                effortRow([1, 2, 3, 4, 5])
                effortRow([6, 7, 8, 9, 10])
            }
            .padding(.vertical, Theme.space4)
        } header: {
            PlanHeader(text: "Effort")
        } footer: {
            Text(BJJText.effortMeaning)
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
        .listRowBackground(Theme.surface)
    }

    private func effortRow(_ values: [Int64]) -> some View {
        HStack(spacing: Theme.space8) {
            ForEach(values, id: \.self) { value in
                effortTarget(value)
            }
        }
    }

    private func effortTarget(_ value: Int64) -> some View {
        let chosen = draft.effort == value
        return Button {
            field = nil
            draft.tapEffort(value)
        } label: {
            Text("\(value)")
                .font(Theme.metric)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .foregroundStyle(chosen ? Theme.ground : Theme.yours)
                .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                .background(
                    chosen ? Theme.yours : Theme.raised,
                    in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Effort \(value)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var optionalSection: some View {
        Section {
            Picker("Soreness", selection: $draft.soreness) {
                Text(PhoneText.dash).tag(Optional<BJJSoreness>.none)
                ForEach(BJJSoreness.allCases, id: \.self) { soreness in
                    Text(BJJText.soreness(soreness)).tag(Optional(soreness))
                }
            }
            TextField("Notes", text: $draft.notes, axis: .vertical)
                .lineLimit(2...6)
                .focused($field, equals: .notes)
        } header: {
            PlanHeader(text: "Optional")
        }
        .listRowBackground(Theme.surface)
    }

    /// Always in reach: why the last Save was refused, and Save in green, the colour of a write.
    private var saveBar: some View {
        VStack(spacing: Theme.space8) {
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

/// A BJJ session in History. 60 pt high.
struct BJJRowLabel: View {
    let row: PhoneBJJRow

    var body: some View {
        TwoLineRow(title: row.title, detail: row.subtitle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.accessibilityText)
    }
}

/// One BJJ session: its minutes, effort and load, what was noted, earlier versions, Edit and Delete.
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
                Chip(text: detail.chip, systemImage: LogBJJButton.symbol, tint: Theme.quiet)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                metrics(detail.main)
                metrics(detail.parts)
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

    private func metrics(_ metrics: [PhoneMetric]) -> some View {
        HStack(alignment: .top, spacing: Theme.space8) {
            ForEach(Array(metrics.enumerated()), id: \.offset) { _, metric in
                MetricView(label: metric.label, value: metric.value, received: metric.isReceived, missing: "not given")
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
