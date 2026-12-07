import SwiftUI
import TrainingSession
import TrainingStore
import TrainingSync
import UIKit

/// The phone's screens' state: one read of the phone's own store (`phoneStoreRead`), reloaded
/// whenever the store or the link may have changed. The screens build what they show from this
/// read with the package's `PhoneToday`, `PhoneWorkoutDetail`, `PhoneHistory` and `PhonePlan`; the
/// phone writes no workout data.
@MainActor
final class PhoneModel: ObservableObject {
    static let shared = PhoneModel()

    /// Nil when the store could not be read: the screens then show the problem, never stale numbers.
    @Published private(set) var read: PhoneStoreRead?
    @Published private(set) var problem: String?
    @Published private(set) var link: PhoneLinkState = .notInReach
    /// The time of the last reload, for "today" and the history's weeks.
    @Published private(set) var nowMs: Int64 = WallClock.nowMs()

    /// The haptic decisions (package, host-tested): new events only, each once, only in front,
    /// and a silent baseline at launch and on every return to the front.
    private var haptics = PhoneHaptics()
    /// The one playback queue (package, host-tested): in order, spaced, dropped out of front.
    /// Its spacing runs on the monotonic clock (fix round 3, phone a).
    private var feedback = PhoneFeedbackQueue(clocks: PhoneFeedbackClocks(
        wallMs: { WallClock.nowMs() }, monotonicMs: { MonotonicClock.nowMs() }))
    private var pumping = false
    /// The scene is in front, as the app last said.
    private var isActive = false

    var clock: PhoneClock { PhoneClock(timeZone: .current) }

    private init() {
        ProbeModel.shared.addListener { [weak self] in self?.reload() }
        reload()
    }

    /// The scene came to the front or left it. Records it and reads nothing: the app then tells
    /// the probe model, whose refresh calls `reload` once through its listener.
    func scenePhaseChanged(isActive active: Bool) {
        isActive = active
        haptics.sceneChanged(isActive: active)
        if active { PhoneStartModel.shared.cameToFront() }
        // Leaving the front drops what is queued.
        if !active { _ = feedback.next(isActive: false) }
    }

    /// The day may have changed since the last reload: "today" and the history's weeks follow. Reads
    /// nothing.
    func refreshTime() {
        nowMs = WallClock.nowMs()
    }

    func reload() {
        let now = WallClock.nowMs()
        if now != nowMs { nowMs = now }
        let nextLink = Self.linkState(ProbeModel.shared.snapshot.link)
        if nextLink != link { link = nextLink }
        guard let store = ProbeModel.shared.store else {
            read = nil
            problem = ProbeModel.shared.snapshot.problem ?? "The store did not open."
            _ = haptics.reloaded(nil)
            return
        }
        do {
            let next = try store.phoneStoreRead()
            if next != read { read = next }
            if problem != nil { problem = nil }
            play(haptics.reloaded(next))
        } catch {
            read = nil
            problem = "Could not read the store: \(error)"
            _ = haptics.reloaded(nil)
        }
    }

    /// Queues a reload's feedback behind what is queued and starts the one player if it is idle.
    func play(_ items: [PhoneHaptic]) {
        guard !items.isEmpty else { return }
        feedback.enqueue(items)
        guard !pumping else { return }
        pumping = true
        Task { @MainActor in await self.pump() }
    }

    /// Plays the queue in order, spaced, checking that the app is in front before each buzz.
    private func pump() async {
        let generator = UINotificationFeedbackGenerator()
        while true {
            let active = isActive && UIApplication.shared.applicationState == .active
            switch feedback.next(isActive: active) {
            case .play(let item):
                generator.notificationOccurred(item.isWarning ? .warning : .success)
            case .wait(let untilMs):
                try? await Task.sleep(for: .milliseconds(feedback.sleepMs(until: untilMs)))
            case .idle:
                pumping = false
                return
            }
        }
    }

    private static func linkState(_ status: WatchLink.Status) -> PhoneLinkState {
        if status.reachable { return .connected }
        switch status.counterpart {
        case "no watch paired", "watch app not installed": return .noWatchApp
        default: return .notInReach
        }
    }
}
