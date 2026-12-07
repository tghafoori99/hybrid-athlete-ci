import SwiftUI
import TrainingSession
import TrainingStore

/// P4 Plan, read-only in F3-01b: the plans the phone received with workouts started on the watch.
/// Editing, the full exercise list and gyms arrive with F3-02. The slot above Workouts is kept
/// free for the F5 training block; nothing is drawn there.
struct PlanView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        Group {
            if model.problem != nil || model.read == nil {
                ScrollView {
                    StoreProblemView { DiagnosticsView(model: model, probe: probe) }
                        .padding(Theme.sideMargin)
                }
            } else if let read = model.read {
                content(PhonePlan.make(read, clock: model.clock))
            }
        }
        .background(Theme.ground)
        .navigationTitle("Plan")
    }

    @ViewBuilder private func content(_ plan: PhonePlan) -> some View {
        if plan.isEmpty {
            ContentUnavailableView(
                PhonePlan.emptyTitle, systemImage: "list.bullet.rectangle",
                description: Text(PhonePlan.emptyDetail))
        } else {
            List {
                Section {
                    ForEach(plan.workouts, id: \.plannedSessionID) { workout in
                        NavigationLink {
                            PlanWorkoutView(workout: workout)
                        } label: {
                            TwoLineRow(title: workout.title, detail: workout.subtitle)
                        }
                        .listRowBackground(Theme.surface)
                    }
                } header: {
                    PlanHeader(text: "Workouts")
                }
                Section {
                    NavigationLink {
                        ExerciseListView(exercises: plan.library)
                    } label: {
                        LabeledContent("Exercises", value: "\(plan.library.count)")
                    }
                    .listRowBackground(Theme.surface)
                } header: {
                    PlanHeader(text: "Library")
                } footer: {
                    Text(PhonePlan.readOnlyFooter)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
    }
}

/// One plan: its exercises in order.
struct PlanWorkoutView: View {
    let workout: PhonePlanWorkout

    var body: some View {
        List {
            Section {
                ForEach(workout.exercises, id: \.plannedExerciseID) { exercise in
                    NavigationLink {
                        ExerciseView(exercise: exercise)
                    } label: {
                        TwoLineRow(title: exercise.title, detail: exercise.planLine)
                    }
                    .listRowBackground(Theme.surface)
                }
            } footer: {
                Text(PhonePlan.readOnlyFooter)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle(workout.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Every exercise the phone knows of, one per equipment and load convention.
struct ExerciseListView: View {
    let exercises: [PhonePlanExercise]

    var body: some View {
        List {
            Section {
                ForEach(exercises, id: \.plannedExerciseID) { exercise in
                    NavigationLink {
                        ExerciseView(exercise: exercise)
                    } label: {
                        TwoLineRow(title: exercise.title, detail: exercise.libraryLine)
                    }
                    .listRowBackground(Theme.surface)
                    .accessibilityLabel("\(exercise.title), \(exercise.libraryLine)")
                }
            } footer: {
                Text(PhonePlan.readOnlyFooter)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("Exercises")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// P5 Exercise: how its load is counted, its defaults in the plan, and the last times on this
/// equipment. Read-only.
struct ExerciseView: View {
    let exercise: PhonePlanExercise

    var body: some View {
        List {
            Section {
                LabeledContent("Counted as", value: exercise.countedAs)
                LabeledContent("Step", value: exercise.step)
            } header: {
                PlanHeader(text: "Load")
            } footer: {
                Text(exercise.loadFooter).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
            Section {
                LabeledContent("Reps", value: exercise.reps)
                LabeledContent("Rest", value: exercise.rest)
                LabeledContent("Warm-up sets", value: exercise.warmups)
            } header: {
                PlanHeader(text: "Defaults")
            }
            .listRowBackground(Theme.surface)
            Section {
                Text(exercise.whereText).foregroundStyle(Theme.quiet)
            } header: {
                PlanHeader(text: "Where")
            }
            .listRowBackground(Theme.surface)
            Section {
                if exercise.lastTimes.isEmpty {
                    Text(PhonePlanExercise.noHistory).foregroundStyle(Theme.quiet)
                } else {
                    ForEach(Array(exercise.lastTimes.enumerated()), id: \.offset) { _, line in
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
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle(exercise.title)
        .navigationBarTitleDisplayMode(.inline)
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
