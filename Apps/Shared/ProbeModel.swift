import Foundation
import SwiftUI
import TrainingStore
import TrainingSync
#if os(watchOS)
import WatchKit
#endif

/// Owns the store, the link and the retry timer for the whole app, and the F1 diagnostic screen's
/// state. One instance per process, created at launch so the link is live even when the system
/// starts the app in the background. The workout screens use its store and are told of changes.
@MainActor
final class ProbeModel: ObservableObject {
    struct Snapshot: Equatable {
        var build = ""
        var identity: InstallationIdentity?
        var launches: LaunchSummary?
        var durability: DurabilitySettings?
        var probe: ProbeSnapshot?
        var pendingOperations: Int?
        var blockedOperations: Int?
        /// F3-07c (R5): the last five, newest first: on the phone refused, on the watch blocked.
        var lastRefused: [RefusedUpdate] = []
        var lastBlocked: [BlockedOperation] = []
        var link = WatchLink.Status()
        /// F3-08, the watch: how many operations came back from the phone last, and when. Since the launch.
        var setsReturned: Int?
        var setsReturnedAtMs: Int64?
        var lastCommitMs: Double?
        var problem: String?
    }

    static let shared = ProbeModel(role: appRole)

    @Published private(set) var snapshot = Snapshot()
    private(set) var store: AppDatabase?
    private var link: WatchLink?
    private var engine: LinkEngine?
    private var retry: RetryLoop?
    private var listeners: [@MainActor () -> Void] = []
    /// F3-07b, the watch: the phone asks to start a workout. Set before the first event arrives.
    var onStartRequest: (@MainActor (StartRequest) -> Void)?
    /// F3-08, the watch: sets it had lost came back from the phone and are stored.
    var onSetsReturned: (@MainActor () -> Void)?

    private init(role: DeviceRole) {
        snapshot.build = Self.buildLabel()
        do {
            let store = try AppDatabase(path: StoreLocation.databasePath(), role: role)
            self.store = store
            try store.recordLaunch(build: snapshot.build)
            let link = WatchLink { [weak self] in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            let engine = LinkEngine(store: store, transport: link, onEvent: { [weak self, weak link] event in
                link?.record(event)
                Task { @MainActor [weak self] in self?.handle(event) }
            })
            self.link = link
            self.engine = engine
            retry = RetryLoop(
                flush: { [weak engine] in engine?.flush() },
                hasPending: { [weak engine] in engine?.hasPendingWork() ?? false },
                msUntilIntroduction: { [weak engine] in engine?.msUntilIntroduction() })
            link.start(engine: engine)
        } catch {
            snapshot.problem = "Store did not open: \(error)"
        }
        refresh()
    }

    /// F3-07c fix round 1 (9): read when shown, not kept in `snapshot`: a write that does not
    /// refresh this model flushes too.
    var flushStatus: StoreFlushStatus? { store?.flushStatus }

    /// `listener` runs on the main actor whenever the store or the link may have changed.
    func addListener(_ listener: @escaping @MainActor () -> Void) {
        listeners.append(listener)
    }

    /// The app came to the front or left it. The retry timer runs only while it is in front.
    func scenePhaseChanged(isActive: Bool) {
        if isActive { engine?.flush() }
        retry?.setActive(isActive)
        refresh()
    }

    /// A workout command committed: offer its operation to the phone now.
    func commandCommitted() {
        engine?.flush()
        retry?.pendingMayHaveChanged()
        refresh()
    }

    /// Called when the system wakes the watch app in the background for the link.
    func backgroundWake() async {
        engine?.flush()
        await link?.waitForPendingContent()
        refresh()
    }

    /// Writes one synthetic ping, then offers it to the peer. The success haptic plays only after
    /// the write has committed.
    func sendPing() {
        guard let store else { return }
        do {
            let started = DispatchTime.now().uptimeNanoseconds
            _ = try store.createPing(nowMs: WallClock.nowMs())
            let finished = DispatchTime.now().uptimeNanoseconds
            snapshot.lastCommitMs = Double(finished - started) / 1_000_000
            snapshot.problem = nil
            #if os(watchOS)
            WKInterfaceDevice.current().play(.success)
            #endif
            engine?.flush()
            retry?.pendingMayHaveChanged()
        } catch {
            snapshot.problem = "Ping was not saved: \(error)"
            #if os(watchOS)
            WKInterfaceDevice.current().play(.failure)
            #endif
        }
        refresh()
    }

    private func handle(_ event: LinkEvent) {
        retry?.note(event)
        if case .startRequested(let request) = event { onStartRequest?(request) }
        if case .setsReturned(let count) = event {
            snapshot.setsReturned = count
            snapshot.setsReturnedAtMs = WallClock.nowMs()
            onSetsReturned?()
        }
        refresh()
    }

    // MARK: F3-07b

    /// The phone: sends the request to the watch, now or when it comes in reach within 60 s.
    func askToStart(_ request: StartRequest) { engine?.ask(request) }

    /// The phone: the start arrived; the request is not sent again.
    func withdrawStartRequest() { engine?.withdrawStartRequest() }

    /// The watch: its Health access, for the phone's Settings. The engine sends a change once.
    func reportHealthAccess(_ access: ReportedHealthAccess) { engine?.reportHealthAccess(access) }

    /// Offers what is pending again. The watch calls it when the system opened the app for the
    /// phone (it starts nothing); the phone while it waits for the watch to start.
    func offerPending() { engine?.flush() }

    private func refresh() {
        var next = snapshot
        if let store {
            next.identity = store.identity
            next.launches = try? store.launchSummary()
            next.durability = try? store.durabilitySettings()
            next.probe = try? store.probeSnapshot()
            next.pendingOperations = try? store.pendingOperationCount()
            next.blockedOperations = (try? store.blockedOperations())?.count
            next.lastRefused = (try? store.lastRefusedUpdates()) ?? []
            next.lastBlocked = (try? store.lastBlockedOperations()) ?? []
        }
        if let link {
            next.link = link.status
        }
        if next != snapshot {
            snapshot = next
        }
        for listener in listeners {
            listener()
        }
    }

    /// The date too: a refused update may be days old.
    nonisolated static func dayAndTime(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000)
            .formatted(.dateTime.day().month(.abbreviated).hour().minute().second())
    }

    private static func buildLabel() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
