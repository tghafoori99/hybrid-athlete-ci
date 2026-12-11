import SwiftUI
import TrainingSession
import TrainingStore

/// P4 Exercise list: by body area, with a search field.
struct ExerciseListView: View {
    @ObservedObject var plan: PlanModel
    @ObservedObject var model: PhoneModel
    @State private var search = ""
    @State private var addsExercise = false
    @State private var problem: String?

    var body: some View {
        Group {
            if let library = plan.library, library.exercises.contains(where: { !$0.isArchived }) {
                ExerciseGroupList(groups: PlanExerciseGroup.make(library, search: search)) { exercise in
                    NavigationLink {
                        ExerciseEditorView(plan: plan, model: model, draft: exercise.details, isNew: false)
                    } label: {
                        TwoLineRow(title: exercise.details.name, detail: PlanWords.libraryLine(exercise.details))
                    }
                    .accessibilityLabel(PlanWords.spoken(exercise.details))
                }
                .searchable(text: $search)
            } else {
                ContentUnavailableView {
                    Label("No exercises yet", systemImage: "dumbbell")
                } description: {
                    Text("Add the exercises you actually do, with the equipment you use for each.")
                } actions: {
                    Button("Add exercise") { addsExercise = true }
                    Button("Add the starter list", action: addStarters)
                }
            }
        }
        .background(Theme.ground)
        .navigationTitle("Exercises")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New exercise") { addsExercise = true }
                    Button("Add the starter list", action: addStarters)
                } label: {
                    Image(systemName: "plus")
                        .accessibilityLabel("Add exercise")
                }
            }
        }
        .sheet(isPresented: $addsExercise) {
            NavigationStack {
                ExerciseEditorView(plan: plan, model: model, draft: ExerciseDetails(), isNew: true)
            }
        }
        .refusal($problem)
    }

    private func addStarters() {
        problem = plan.edit { store in try store.addStarterExercises() }
    }
}

/// Exercises under their body areas.
struct ExerciseGroupList<Row: View>: View {
    let groups: [PlanExerciseGroup]
    @ViewBuilder let row: (LibraryExercise) -> Row

    var body: some View {
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.exercises) { exercise in row(exercise) }
                } header: {
                    PlanHeader(text: PlanWords.bodyArea(group.area))
                }
                .listRowBackground(Theme.surface)
            }
        }
        .planList()
    }
}

/// Picks one exercise from the list, for a workout or as an alternative.
struct ExercisePickerView: View {
    @ObservedObject var plan: PlanModel
    let taken: Set<String>
    let pick: (LibraryExercise) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Group {
                if let library = plan.library, library.exercises.contains(where: { !$0.isArchived }) {
                    ExerciseGroupList(groups: PlanExerciseGroup.make(library, search: search)) { exercise in
                        Button {
                            pick(exercise)
                            dismiss()
                        } label: {
                            TwoLineRow(title: exercise.details.name, detail: PlanWords.libraryLine(exercise.details))
                        }
                        .disabled(taken.contains(exercise.id))
                        .opacity(taken.contains(exercise.id) ? 0.4 : 1)
                    }
                    .searchable(text: $search)
                } else {
                    ContentUnavailableView {
                        Label("No exercises yet", systemImage: "dumbbell")
                    } actions: {
                        Button("Add the starter list") {
                            problem = plan.edit { store in try store.addStarterExercises() }
                        }
                    }
                }
            }
            .background(Theme.ground)
            .navigationTitle("Add exercise")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .refusal($problem)
        }
    }
}

/// P5 Exercise: how its load is counted, its defaults, where it was confirmed, what to offer when it
/// is taken, and the last times on this equipment. Save stores the fields and the alternatives;
/// a gym's row is stored at once.
struct ExerciseEditorView: View {
    @ObservedObject var plan: PlanModel
    @ObservedObject var model: PhoneModel
    @State private var draft: ExerciseDetails
    @State private var step: String
    @State private var picksAlternative = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool

    init(plan: PlanModel, model: PhoneModel, draft: ExerciseDetails, isNew: Bool) {
        self.plan = plan
        self.model = model
        self.isNew = isNew
        _draft = State(initialValue: draft)
        _step = State(initialValue: PlanWords.stepText(draft.loadStepGrams))
    }

    private var stored: LibraryExercise? { plan.library?.exercise(draft.id) }

    var body: some View {
        List {
            identity
            load
            Section {
                RepsAndRestRows(low: $draft.repTargetLow, high: $draft.repTargetHigh, rest: $draft.restSeconds)
            } header: {
                PlanHeader(text: "Defaults")
            }
            .listRowBackground(Theme.surface)
            if let stored { places(stored) }
            alternatives
            if let stored {
                history
                removal(stored)
            }
        }
        .planList()
        .navigationTitle(isNew ? "New exercise" : draft.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            if isNew {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .sheet(isPresented: $picksAlternative) {
            ExercisePickerView(plan: plan, taken: Set(draft.alternatives + [draft.id])) { exercise in
                draft.alternatives.append(exercise.id)
            }
        }
        .refusal($problem)
    }

    private var identity: some View {
        Section {
            TextField("Name", text: $draft.name)
            Picker("Body area", selection: $draft.bodyArea) {
                ForEach(BodyArea.allCases, id: \.self) { area in Text(PlanWords.bodyArea(area)).tag(area) }
            }
            Picker("Equipment", selection: $draft.equipment) {
                ForEach(EquipmentKind.allCases, id: \.self) { kind in Text(PlanWords.equipment(kind)).tag(kind) }
            }
            .disabled(stored?.hasHistory == true)
        }
        .listRowBackground(Theme.surface)
    }

    private var load: some View {
        Section {
            NavigationLink {
                ConventionPickerView(selection: $draft.loadConvention)
            } label: {
                LabeledContent("Counted as", value: PhoneWords.countedAs(draft.loadConvention))
            }
            .disabled(stored?.hasHistory == true)
            LabeledContent("Step, kg") {
                TextField("2", text: $step)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            PlanHeader(text: "Load")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.space4) {
                Text(PlanWords.loadFooter(draft.loadConvention))
                if stored?.hasHistory == true { Text(PlanWords.lockedFooter) }
            }
            .font(Theme.footnote)
            .foregroundStyle(Theme.quiet)
        }
        .listRowBackground(Theme.surface)
    }

    private func places(_ exercise: LibraryExercise) -> some View {
        Section {
            if let gyms = plan.library?.gyms, !gyms.isEmpty {
                ForEach(gyms) { gym in
                    ConfirmationRow(plan: plan, exercise: exercise, gym: gym, title: gym.name, clock: model.clock, problem: $problem)
                }
            } else {
                Text("No gyms yet").foregroundStyle(Theme.quiet)
            }
        } header: {
            PlanHeader(text: "Where")
        }
        .listRowBackground(Theme.surface)
    }

    private var alternatives: some View {
        Section {
            ForEach(draft.alternatives, id: \.self) { id in
                Text(plan.library?.exercise(id)?.details.name ?? id)
            }
            .onMove { source, target in draft.alternatives.move(fromOffsets: source, toOffset: target) }
            .onDelete { offsets in draft.alternatives.remove(atOffsets: offsets) }
            Button { picksAlternative = true } label: {
                Label("Add alternative", systemImage: "plus")
                    .foregroundStyle(Theme.suggested)
            }
        } header: {
            HStack {
                PlanHeader(text: "If taken, offer in this order")
                Spacer()
                if !draft.alternatives.isEmpty { EditButton().font(Theme.footnote) }
            }
        }
        .listRowBackground(Theme.surface)
    }

    private var history: some View {
        Section {
            let times = model.read.map { read in PlanWords.lastTimes(draft, read, clock: model.clock) } ?? []
            if times.isEmpty {
                Text(PlanWords.noHistory).foregroundStyle(Theme.quiet)
            } else {
                ForEach(Array(times.enumerated()), id: \.offset) { _, line in
                    LabeledContent {
                        Text(line.detail).font(Theme.setValue).foregroundStyle(Theme.yours)
                    } label: {
                        Text(line.title)
                    }
                }
            }
        } header: {
            PlanHeader(text: "Last times on this equipment")
        }
        .listRowBackground(Theme.surface)
    }

    private func removal(_ exercise: LibraryExercise) -> some View {
        Section {
            if exercise.isUsed {
                Button("Archive") { remove { store in try store.setExerciseArchived(exercise.id, true) } }
            } else {
                Button("Delete", role: .destructive) { remove { store in try store.deleteExercise(exercise.id) } }
            }
        }
        .listRowBackground(Theme.surface)
    }

    private func remove(_ change: (AppDatabase) throws -> Void) {
        problem = plan.edit(change)
        if problem == nil { dismiss() }
    }

    private func save() {
        guard let grams = PlanWords.grams(step) else {
            problem = PlanWords.stepNotANumber
            return
        }
        draft.loadStepGrams = grams
        let next = draft
        problem = plan.edit { store in try store.saveExercise(next) }
        if problem == nil { dismiss() }
    }
}

/// The picker behind "Counted as".
struct ConventionPickerView: View {
    @Binding var selection: LoadConvention
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(LoadConvention.libraryChoices, id: \.self) { convention in
                    Button {
                        selection = convention
                        dismiss()
                    } label: {
                        HStack {
                            TwoLineRow(title: PhoneWords.countedAs(convention), detail: PlanWords.entered(convention))
                            Spacer()
                            if convention == selection {
                                Image(systemName: "checkmark").foregroundStyle(Theme.suggested)
                            }
                        }
                    }
                    .accessibilityAddTraits(convention == selection ? .isSelected : [])
                }
            } footer: {
                Text(PlanWords.conventionFooter)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle("Counted as")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One exercise at one gym: a tap confirms it today, another takes that back.
struct ConfirmationRow: View {
    @ObservedObject var plan: PlanModel
    let exercise: LibraryExercise
    let gym: Gym
    let title: String
    let clock: PhoneClock
    @Binding var problem: String?

    private var isConfirmed: Bool { exercise.confirmations.contains { $0.gymID == gym.id } }

    var body: some View {
        Button {
            let at: Int64? = isConfirmed ? nil : WallClock.nowMs()
            problem = plan.edit { store in try store.setConfirmed(gymID: gym.id, exerciseID: exercise.id, atMs: at) }
        } label: {
            HStack {
                TwoLineRow(title: title, detail: PlanWords.confirmed(exercise, at: gym, clock: clock))
                Spacer()
                Image(systemName: isConfirmed ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isConfirmed ? Theme.suggested : Theme.quiet)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(isConfirmed ? .isSelected : [])
    }
}

/// Gyms: a name, and what the owner confirmed there.
struct GymListView: View {
    @ObservedObject var plan: PlanModel
    @ObservedObject var model: PhoneModel
    @State private var asksName = false
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        List {
            Section {
                ForEach(plan.library?.gyms ?? []) { gym in
                    NavigationLink(gym.name) { GymView(plan: plan, model: model, gymID: gym.id) }
                }
                Button {
                    name = ""
                    asksName = true
                } label: {
                    Label("New gym", systemImage: "plus")
                        .foregroundStyle(Theme.suggested)
                }
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle("Gyms and equipment")
        .navigationBarTitleDisplayMode(.inline)
        .nameQuestion("New gym", isPresented: $asksName, name: $name) {
            problem = plan.edit { store in try store.saveGym(id: UUID(), name: name) }
        }
        .refusal($problem)
    }
}

struct GymView: View {
    @ObservedObject var plan: PlanModel
    @ObservedObject var model: PhoneModel
    let gymID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var asksName = false
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        Group {
            if let library = plan.library, let gym = library.gyms.first(where: { $0.id == gymID }) {
                ExerciseGroupList(groups: PlanExerciseGroup.make(library, search: search)) { exercise in
                    ConfirmationRow(
                        plan: plan, exercise: exercise, gym: gym, title: exercise.details.name, clock: model.clock,
                        problem: $problem)
                }
                .searchable(text: $search)
                .navigationTitle(gym.name)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Rename", systemImage: "pencil") {
                                name = gym.name
                                asksName = true
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                problem = plan.edit { store in try store.deleteGym(id: gymID) }
                                if problem == nil { dismiss() }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .accessibilityLabel("More")
                        }
                    }
                }
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
        .nameQuestion("Rename gym", isPresented: $asksName, name: $name) {
            problem = plan.edit { store in try store.saveGym(id: gymID, name: name) }
        }
        .refusal($problem)
    }
}
