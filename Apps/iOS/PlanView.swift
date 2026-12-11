import SwiftUI
import TrainingSession
import TrainingStore

/// P4 Plan: the training block (F5-01), the workouts and the library. UI2-2, design v2 S01: the block card, then So
/// far and Past blocks, then WORKOUTS as lettered tiles with their last day, LIBRARY and the watch footer. Without a
/// block, `Plan a block` stands in the card's place. Only a failed read of the block takes the whole screen; a failed
/// read of the library or of the store leaves the block card and says so in its own row.
struct PlanView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @StateObject private var plan = PlanModel.shared
    @ObservedObject private var blocks = BlockModel.shared
    @State private var asksName = false
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        Group {
            if blocks.read != nil {
                content(plan.library)
            } else {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            }
        }
        .background(Theme.ground)
        .navigationTitle("Plan")
        .nameQuestion("New workout", isPresented: $asksName, name: $name) {
            problem = plan.edit { store in try store.saveWorkout(WorkoutDetails(name: name)) }
        }
        .refusal($problem)
    }

    private func content(_ library: PlanLibrary?) -> some View {
        List {
            if model.problem != nil {
                Section {
                    NavigationLink { DiagnosticsView(model: model, probe: probe) } label: {
                        Label("Could not read the store", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.failed)
                    }
                }
                .listRowBackground(Theme.surface)
            }
            BlockSection(blocks: blocks, model: model)
            PlanReviewSection(model: model)
            if let library {
                librarySections(library)
            } else {
                Section {
                    Button { plan.reload() } label: {
                        Label(RingText.planNotRead, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.failed)
                    }
                } header: {
                    PlanHeader(text: "Workouts")
                }
                .listRowBackground(Theme.surface)
            }
        }
        .planList()
        .task(id: model.read.map { read in LastTrainedKey(read) }) {
            plan.readLastTrained(for: model.read.map { read in LastTrainedKey(read) })
        }
    }

    @ViewBuilder private func librarySections(_ library: PlanLibrary) -> some View {
        Section {
            ForEach(library.workouts.filter { !$0.isArchived }) { workout in
                NavigationLink {
                    WorkoutEditorView(plan: plan, workoutID: workout.id)
                } label: {
                    WorkoutTileRow(
                        tile: PhoneWorkoutTile.make(
                            workout, lastTrained: plan.lastTrained, clock: model.clock))
                }
            }
            Menu {
                Button("Empty workout") {
                    name = ""
                    asksName = true
                }
                ForEach(PlanWords.startingWorkouts(library)) { starter in
                    Button("Start from \(starter.name)") {
                        problem = plan.edit { store in try store.addStarterWorkout(starter.id) }
                    }
                }
            } label: {
                Label("New workout", systemImage: "plus")
                    .foregroundStyle(Theme.suggested)
                    .frame(minHeight: Theme.rowHeight)
            }
        } header: {
            PlanHeader(text: "Workouts")
        }
        .listRowBackground(Theme.surface)
        Section {
            NavigationLink {
                ExerciseListView(plan: plan, model: model)
            } label: {
                LabeledContent("Exercises", value: "\(library.exercises.filter { !$0.isArchived }.count)")
            }
            NavigationLink {
                GymListView(plan: plan, model: model)
            } label: {
                LabeledContent("Gyms and equipment", value: "\(library.gyms.count)")
            }
            if library.workouts.contains(where: \.isArchived) || library.exercises.contains(where: \.isArchived) {
                NavigationLink("Archived") { ArchivedView(plan: plan) }
            }
        } header: {
            PlanHeader(text: "Library")
        } footer: {
            PlanWatchFooter(library: library)
        }
        .listRowBackground(Theme.surface)
    }
}

/// A library workout as a lettered tile: the letter on a gym-tinted square, the name and its size, and the day it was
/// last trained on the right. Read as one sentence.
struct WorkoutTileRow: View {
    let tile: PhoneWorkoutTile

    var body: some View {
        HStack(spacing: Theme.space12) {
            Text(tile.letter)
                .font(Theme.figureSized(.subheadline))
                .foregroundStyle(Theme.gym)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: 32, height: 32)
                .background(Theme.gym.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            TwoLineRow(title: tile.name, detail: tile.detail)
            Spacer(minLength: Theme.space8)
            if let last = tile.last {
                Text(last)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.accessibilityText)
    }
}

/// So far, then the review rows as built (Review, Past blocks), as one group under the block card.
struct PlanReviewSection: View {
    @ObservedObject var model: PhoneModel

    var body: some View {
        Section {
            SoFarRow(model: model)
            ReviewRows(model: model)
        }
        .listRowBackground(Theme.surface)
    }
}

/// "The watch has all changes.", or how many wait.
struct PlanWatchFooter: View {
    let library: PlanLibrary

    var body: some View {
        if let line = PlanWatchLine.make(library) {
            Label(line.text, systemImage: line.isUpToDate ? "checkmark" : "hourglass")
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
    }
}

/// One workout: its exercises in order. Every change is saved at once and applies from the next
/// workout.
struct WorkoutEditorView: View {
    @ObservedObject var plan: PlanModel
    let workoutID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var picks = false
    @State private var asksName = false
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        Group {
            if let library = plan.library, let workout = library.workouts.first(where: { $0.id == workoutID }) {
                content(library, workout.details)
            }
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
        .refusal($problem)
    }

    private func content(_ library: PlanLibrary, _ workout: WorkoutDetails) -> some View {
        List {
            Section {
                ForEach(workout.lines) { line in
                    NavigationLink {
                        WorkoutLineView(plan: plan, workout: workout, line: line, title: title(line, library))
                    } label: {
                        TwoLineRow(title: title(line, library), detail: PlanWords.line(line))
                    }
                }
                .onMove { source, target in
                    var next = workout
                    next.lines.move(fromOffsets: source, toOffset: target)
                    save(next)
                }
                .onDelete { offsets in
                    var next = workout
                    next.lines.remove(atOffsets: offsets)
                    save(next)
                }
                Button { picks = true } label: {
                    Label("Add exercise", systemImage: "plus")
                        .foregroundStyle(Theme.suggested)
                }
            } footer: {
                VStack(alignment: .leading, spacing: Theme.space4) {
                    Text("Changes apply from the next workout.")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                    PlanWatchFooter(library: library)
                }
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle(workout.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Rename", systemImage: "pencil") {
                        name = workout.name
                        asksName = true
                    }
                    Button("Archive", systemImage: "archivebox") {
                        problem = plan.edit { store in try store.setWorkoutArchived(workoutID, true) }
                        if problem == nil { dismiss() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel("More")
                }
            }
        }
        .sheet(isPresented: $picks) {
            ExercisePickerView(plan: plan, taken: Set(workout.lines.map(\.exerciseID))) { exercise in
                var next = workout
                next.lines.append(WorkoutLine(exercise.details))
                save(next)
            }
        }
        .nameQuestion("Rename workout", isPresented: $asksName, name: $name) {
            var next = workout
            next.name = name
            save(next)
        }
    }

    private func title(_ line: WorkoutLine, _ library: PlanLibrary) -> String {
        library.exercise(line.exerciseID)?.details.name ?? line.exerciseID
    }

    private func save(_ next: WorkoutDetails) {
        problem = plan.edit { store in try store.saveWorkout(next) }
    }
}

/// Sets, rep range and rest of one exercise in one workout.
struct WorkoutLineView: View {
    @ObservedObject var plan: PlanModel
    let workout: WorkoutDetails
    @State var line: WorkoutLine
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    var body: some View {
        List {
            Section {
                Stepper(value: $line.warmupSets, in: WorkoutLine.warmupRange) {
                    LabeledContent("Warm-ups", value: "\(line.warmupSets)")
                }
                Stepper(value: $line.workingSets, in: WorkoutLine.setsRange) {
                    LabeledContent("Sets", value: "\(line.workingSets)")
                }
                RepsAndRestRows(low: $line.repTargetLow, high: $line.repTargetHigh, rest: $line.restSeconds)
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
        }
        .refusal($problem)
    }

    private func save() {
        var next = workout
        guard let index = next.lines.firstIndex(where: { $0.exerciseID == line.exerciseID }) else { return dismiss() }
        next.lines[index] = line
        problem = plan.edit { store in try store.saveWorkout(next) }
        if problem == nil { dismiss() }
    }
}

/// The rep range and the rest, for an exercise's defaults and for its place in a workout.
struct RepsAndRestRows: View {
    @Binding var low: Int64
    @Binding var high: Int64
    @Binding var rest: Int64

    var body: some View {
        Stepper(value: $low, in: SetValues.repsRange) {
            LabeledContent("Reps from", value: "\(low)")
        }
        Stepper(value: $high, in: SetValues.repsRange) {
            LabeledContent("Reps to", value: "\(high)")
        }
        Stepper(value: $rest, in: ExerciseDetails.restRange, step: 15) {
            LabeledContent("Rest", value: DisplayText.clock(rest))
        }
    }
}

/// What was archived, to bring back.
struct ArchivedView: View {
    @ObservedObject var plan: PlanModel
    @State private var problem: String?

    var body: some View {
        List {
            Section {
                ForEach((plan.library?.workouts ?? []).filter(\.isArchived)) { workout in
                    row(workout.details.name) { store in try store.setWorkoutArchived(workout.id, false) }
                }
            } header: {
                PlanHeader(text: "Workouts")
            }
            .listRowBackground(Theme.surface)
            Section {
                ForEach((plan.library?.exercises ?? []).filter(\.isArchived)) { exercise in
                    row(exercise.details.name) { store in try store.setExerciseArchived(exercise.id, false) }
                }
            } header: {
                PlanHeader(text: "Exercises")
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle("Archived")
        .navigationBarTitleDisplayMode(.inline)
        .refusal($problem)
    }

    private func row(_ title: String, restore: @escaping (AppDatabase) throws -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button("Restore") { problem = plan.edit(restore) }
                .accessibilityLabel("Restore \(title)")
        }
    }
}

/// A list row with a title and a second line, 60 pt.
struct TwoLineRow: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Theme.row).foregroundStyle(Theme.yours)
            Text(detail).font(Theme.supporting).foregroundStyle(Theme.quiet)
        }
        .frame(minHeight: Theme.rowHeightWithSecondLine - 16, alignment: .leading)
    }
}

/// A group header in capitals.
struct PlanHeader: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.sectionHeader)
            .textCase(.uppercase)
            .foregroundStyle(Theme.quiet)
    }
}
