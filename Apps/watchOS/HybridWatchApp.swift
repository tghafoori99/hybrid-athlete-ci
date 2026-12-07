import HealthKit
import SwiftUI
import TrainingStore
import WatchKit

/// This target is the watch.
let appRole = DeviceRole.watch

@main
struct HybridWatchApp: App {
    /// F3-07a: the system's active-workout recovery after a relaunch.
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    @StateObject private var probe = ProbeModel.shared
    @StateObject private var workout = WatchWorkoutModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Create the shared models at process start, so the link is live on a background launch
        // and the notification delegate is set before any notification is handed over.
        _ = ProbeModel.shared
        _ = WatchWorkoutModel.shared
    }

    var body: some Scene {
        WindowGroup {
            WatchWorkoutView(model: workout, probe: probe)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // F3-01b fix round 5b (2): the workout model hears the phase first. The probe's
            // refresh reloads the workout, and that read may decide a buzz; with the wrist just
            // lowered it must already know the app is not active, or it claims the rest and plays
            // a haptic watchOS ignores.
            workout.scenePhaseChanged(phase)
            probe.scenePhaseChanged(isActive: phase == .active)
        }
        // watchOS wakes the app in the background to hand over queued transfers. The task must
        // finish, or the app uses up its background budget; it ends when this closure returns.
        .backgroundTask(.watchConnectivity) {
            await ProbeModel.shared.backgroundWake()
        }
    }
}

/// F3-07a: watchOS relaunches the app during a workout session it ended (a crash or a force
/// quit) and calls `handleActiveWorkoutRecovery`; the controller recovers the session.
@MainActor
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func handleActiveWorkoutRecovery() {
        WatchWorkoutModel.shared.recoverWorkoutSession()
    }

    /// F3-07b: the phone had the system open this app (`startWatchApp`). This only opens it: a
    /// workout starts only from a fresh request over the link.
    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        ProbeModel.shared.offerPending()
    }
}
