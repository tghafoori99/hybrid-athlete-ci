import Foundation

// F3-02: the exercises and workouts the phone offers to start from. Written for this app. The steps,
// reps and rests are defaults to edit; none of them says what any gym has.

public enum StarterLibrary {
    /// The IDs of the built-in plans' exercises (`db-bench-press`, `db-row`, `db-shoulder-press`)
    /// are the same here, so their history goes on.
    public static let exercises: [ExerciseDetails] = [
        ExerciseDetails(
            id: "db-bench-press", name: "Dumbbell bench press", bodyArea: .chest, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 2_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 120, alternatives: ["machine-chest-press", "barbell-bench-press"]),
        ExerciseDetails(
            id: "barbell-bench-press", name: "Barbell bench press", bodyArea: .chest, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 2_500, repTargetLow: 5, repTargetHigh: 8, restSeconds: 180, alternatives: ["db-bench-press", "machine-chest-press"]),
        ExerciseDetails(
            id: "db-incline-press", name: "Incline dumbbell press", bodyArea: .chest, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 2_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 120, alternatives: ["machine-chest-press", "db-bench-press"]),
        ExerciseDetails(
            id: "machine-chest-press", name: "Machine chest press", bodyArea: .chest, equipment: .stackMachine, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["db-bench-press"]),
        ExerciseDetails(
            id: "cable-fly", name: "Cable fly", bodyArea: .chest, equipment: .cable, loadConvention: .machineStack,
            loadStepGrams: 2_500, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60, alternatives: ["machine-chest-press"]),
        ExerciseDetails(
            id: "dip", name: "Dip", bodyArea: .chest, equipment: .bodyweight, loadConvention: .bodyweightPlus,
            loadStepGrams: 2_500, repTargetLow: 6, repTargetHigh: 10, restSeconds: 120, alternatives: ["machine-chest-press"]),
        ExerciseDetails(
            id: "db-row", name: "Dumbbell row", bodyArea: .back, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 2_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["cable-row"]),
        ExerciseDetails(
            id: "barbell-row", name: "Barbell row", bodyArea: .back, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 2_500, repTargetLow: 6, repTargetHigh: 10, restSeconds: 120, alternatives: ["db-row", "cable-row"]),
        ExerciseDetails(
            id: "cable-row", name: "Seated cable row", bodyArea: .back, equipment: .cable, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["db-row"]),
        ExerciseDetails(
            id: "lat-pulldown", name: "Lat pulldown", bodyArea: .back, equipment: .cable, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["pull-up"]),
        ExerciseDetails(
            id: "pull-up", name: "Pull-up", bodyArea: .back, equipment: .bodyweight, loadConvention: .bodyweightPlus,
            loadStepGrams: 2_500, repTargetLow: 5, repTargetHigh: 8, restSeconds: 150, alternatives: ["lat-pulldown"]),
        ExerciseDetails(
            id: "deadlift", name: "Deadlift", bodyArea: .back, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 5_000, repTargetLow: 3, repTargetHigh: 6, restSeconds: 180, alternatives: ["romanian-deadlift"]),
        ExerciseDetails(
            id: "db-shoulder-press", name: "Dumbbell shoulder press", bodyArea: .shoulders, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 2_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["machine-shoulder-press"]),
        ExerciseDetails(
            id: "overhead-press", name: "Overhead press", bodyArea: .shoulders, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 2_500, repTargetLow: 5, repTargetHigh: 8, restSeconds: 150, alternatives: ["db-shoulder-press"]),
        ExerciseDetails(
            id: "machine-shoulder-press", name: "Machine shoulder press", bodyArea: .shoulders, equipment: .stackMachine, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["db-shoulder-press"]),
        ExerciseDetails(
            id: "db-lateral-raise", name: "Dumbbell lateral raise", bodyArea: .shoulders, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 1_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60),
        ExerciseDetails(
            id: "face-pull", name: "Face pull", bodyArea: .shoulders, equipment: .cable, loadConvention: .machineStack,
            loadStepGrams: 2_500, repTargetLow: 12, repTargetHigh: 15, restSeconds: 60),
        ExerciseDetails(
            id: "db-curl", name: "Dumbbell curl", bodyArea: .arms, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 1_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 60, alternatives: ["bar-curl"]),
        ExerciseDetails(
            id: "bar-curl", name: "Curl bar curl", bodyArea: .arms, equipment: .curlBar, loadConvention: .barTotal,
            loadStepGrams: 2_500, repTargetLow: 8, repTargetHigh: 12, restSeconds: 60, alternatives: ["db-curl"]),
        ExerciseDetails(
            id: "triceps-pushdown", name: "Triceps pushdown", bodyArea: .arms, equipment: .cable, loadConvention: .machineStack,
            loadStepGrams: 2_500, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60),
        ExerciseDetails(
            id: "back-squat", name: "Back squat", bodyArea: .legs, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 2_500, repTargetLow: 5, repTargetHigh: 8, restSeconds: 180, alternatives: ["leg-press"]),
        ExerciseDetails(
            id: "romanian-deadlift", name: "Romanian deadlift", bodyArea: .legs, equipment: .barbell, loadConvention: .barTotal,
            loadStepGrams: 2_500, repTargetLow: 6, repTargetHigh: 10, restSeconds: 150, alternatives: ["leg-curl"]),
        ExerciseDetails(
            id: "leg-press", name: "Leg press", bodyArea: .legs, equipment: .plateMachine, loadConvention: .machinePlates,
            loadStepGrams: 5_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 120, alternatives: ["back-squat"]),
        ExerciseDetails(
            id: "hack-squat", name: "Hack squat", bodyArea: .legs, equipment: .plateMachine, loadConvention: .machinePlates,
            loadStepGrams: 5_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 150, alternatives: ["leg-press"]),
        ExerciseDetails(
            id: "db-split-squat", name: "Dumbbell split squat", bodyArea: .legs, equipment: .dumbbells, loadConvention: .perDumbbell,
            loadStepGrams: 2_000, repTargetLow: 8, repTargetHigh: 12, restSeconds: 90, alternatives: ["leg-press"]),
        ExerciseDetails(
            id: "leg-curl", name: "Leg curl", bodyArea: .legs, equipment: .stackMachine, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60, alternatives: ["romanian-deadlift"]),
        ExerciseDetails(
            id: "leg-extension", name: "Leg extension", bodyArea: .legs, equipment: .stackMachine, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60),
        ExerciseDetails(
            id: "calf-raise", name: "Machine calf raise", bodyArea: .legs, equipment: .stackMachine, loadConvention: .machineStack,
            loadStepGrams: 5_000, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60),
        ExerciseDetails(
            id: "cable-crunch", name: "Cable crunch", bodyArea: .core, equipment: .cable, loadConvention: .machineStack,
            loadStepGrams: 2_500, repTargetLow: 10, repTargetHigh: 15, restSeconds: 60),
    ]

    /// The watch's built-in workouts, as workouts to edit. Their weights were samples and are left out.
    public static let workouts: [WorkoutDetails] = [
        workout("5EED1000-0000-4000-8000-000000000002", "Gym A", .gymA),
        workout("5EED1000-0000-4000-8000-000000000001", "Upper A", .benchPress),
    ]

    /// The exercises of the workouts the watch can start before it ever met this phone.
    static let builtInExerciseIDs: Set<String> = Set(
        (SyntheticPlan.gymA.exercises + SyntheticPlan.benchPress.exercises).map { item -> String in item.exerciseKey })

    private static func workout(_ id: String, _ name: String, _ plan: SyntheticPlan) -> WorkoutDetails {
        WorkoutDetails(
            id: UUID(uuidString: id)!, name: name,
            lines: plan.exercises.map { exercise -> WorkoutLine in
                WorkoutLine(
                    exerciseID: exercise.exerciseKey, warmupSets: exercise.warmupSets, workingSets: exercise.workingSets,
                    repTargetLow: exercise.repTargetLow, repTargetHigh: exercise.repTargetHigh,
                    restSeconds: exercise.restSeconds)
            })
    }
}
