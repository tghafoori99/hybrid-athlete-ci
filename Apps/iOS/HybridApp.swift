import SwiftUI
import TrainingStore
import UIKit

/// This target is the phone.
let appRole = DeviceRole.phone

@main
struct HybridApp: App {
    @StateObject private var probe = ProbeModel.shared
    @StateObject private var phone = PhoneModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Create the shared models at process start. iOS can launch the app in the background to
        // hand over a queued transfer before any window exists, and the link must be live then.
        _ = ProbeModel.shared
        _ = PhoneModel.shared
        _ = BackupModel.shared
        // UI2-1: the tab bar's own dark fill (`docs/design/screens-v2.md` 3.1), on every tab.
        let tabBar = UITabBarAppearance()
        tabBar.configureWithOpaqueBackground()
        tabBar.backgroundColor = UIColor(Theme.tabBar)
        UITabBar.appearance().standardAppearance = tabBar
        UITabBar.appearance().scrollEdgeAppearance = tabBar
    }

    var body: some Scene {
        WindowGroup {
            PhoneRootView(model: phone, probe: probe)
                // F3-05: after a restore nothing but "open again".
                .modifier(RestoredCover(model: BackupModel.shared))
                // Decision D1: dark only, one palette with the watch.
                .preferredColorScheme(.dark)
                .tint(Theme.suggested)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            phone.scenePhaseChanged(isActive: phase == .active)
            probe.scenePhaseChanged(isActive: phase == .active)
            // F4-01: read new runs when the app opens; nothing until runs are connected.
            if phase == .active { RunsModel.shared.appBecameActive() }
            // F4-03: a BJJ read that failed is tried again.
            if phase == .active { BJJModel.shared.refresh() }
            // F4-04: the same for the effort of workouts and runs.
            if phase == .active { EffortModel.shared.refresh() }
            // F5-01: and for the training block.
            if phase == .active { BlockModel.shared.reload() }
            // F4-05: the block's runs on the watch; nothing until the switch was turned on.
            if phase == .active { BlockModel.shared.syncRuns() }
            // F5-04a: the phone is unlocked, or it is another month.
            if phase == .active { CoachModel.shared?.refresh() }
        }
    }
}

/// The tab bar of `docs/design/screens-v1.md` 5.2: Today, Plan, History, Progress (F4-04).
/// Coach (F5-04a) joins to the right once there is a provider, so no tab moves. Settings is the gear on Today.
struct PhoneRootView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        TabView {
            Tab("Today", systemImage: "sun.max") {
                NavigationStack { TodayView(model: model, probe: probe) }
            }
            Tab("Plan", systemImage: "list.bullet.rectangle") {
                NavigationStack { PlanView(model: model, probe: probe) }
            }
            Tab("History", systemImage: "clock.arrow.circlepath") {
                NavigationStack { HistoryView(model: model, probe: probe, runs: RunsModel.shared, bjj: BJJModel.shared) }
            }
            Tab("Progress", systemImage: "chart.bar.xaxis") {
                NavigationStack {
                    ProgressTabView(
                        model: model, probe: probe, runs: RunsModel.shared, bjj: BJJModel.shared,
                        efforts: EffortModel.shared)
                }
            }
            if let coach = CoachModel.shared {
                Tab("Coach", systemImage: "bubble.left.and.bubble.right") {
                    NavigationStack { CoachTabView(coach: coach) }
                }
            }
        }
        .modifier(BJJSheetHost(model: BJJModel.shared))
        .modifier(BlockSheetHost(blocks: BlockModel.shared))
        // A new day, or the clock or time zone changed.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            model.refreshTime()
            // F5-02: a suggestion is for one day.
            BlockModel.shared.reload()
            BlockModel.shared.syncRuns()
        }
    }
}
