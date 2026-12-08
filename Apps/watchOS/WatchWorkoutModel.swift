import Foundation
import SwiftUI
import TrainingSession
import TrainingStore
import UserNotifications
import WatchKit

/// The three pages of a running workout (screens v1, 3.5): Actions, Now, Workout.
enum WorkoutPage: Hashable {
    case actions, now, workout
}

/// Connects the watch's workout screens to `WatchSession`, which holds every decision and is
/// tested on a host. This class runs commands off the main thread, plays haptics, ticks the rest
/// alarm while the app can play it and passes notification answers through. F3-07a: it tells
/// `WorkoutSessionController` (also host-tested) of each committed start and finish, and passes
/// the HealthKit adapter's reports to it.
@MainActor
final class WatchWorkoutModel: ObservableObject {
    static let shared = WatchWorkoutModel()

    @Published private(set) var screen = WatchScreen()
    /// The page of the workout pager in front. Opens on Now.
    @Published var page: WorkoutPage = .now
    /// The exercise pushed from the Workout page (W5), if any.
    @Published var listDetail: UUID?
    /// The watch's settings (W10), as stored, and a write that did not save.
    @Published private(set) var settings = WatchSettings.defaults
    @Published private(set) var settingsProblem: String?
    /// F3-07a: the workout session and Health, for W1, W3, W4, W9 and Diagnostics.
    @Published private(set) var sessionStatus = WorkoutSessionStatus()
    /// W9's figures and Health line for the finished workout on screen.
    @Published private(set) var summaryMetrics: [SummaryMetric] = []
    @Published private(set) var healthLine: HealthLine?
    /// `Try Health again` can run now (fix round 1, 2): disabled while recovery is unresolved or
    /// a save of that workout runs.
    @Published private(set) var healthRetryAllowed = false

    private var session: WatchSession?
    private let notifier: RestNotifier
    /// The durable skipped rest and claimed rests; read directly by the notification delegate
    /// when there is no session (fix round 5, b).
    private let skippedRest = RestKeyDefaults(key: "skippedRest")
    private let claimedRests = ClaimedRestDefaults()
    private var isActive = false
    private var scene: AppScene = .background
    private var workoutSession: WorkoutSessionController?
    /// F3-07b: sends a finished workout's figures to the phone.
    private var figures: SessionFiguresReporter?
    /// The notification question waits while Health's question is open, so the two never collide.
    private var notificationAskWaiting = false
    private var tickTask: Task<Void, Never>?
    /// Fix round 4 (c): the number of the current tick loop. Only that loop reports its end, so
    /// a cancelled loop finishing late never marks its replacement stopped.
    private var tickGeneration = 0

    private init() {
        notifier = RestNotifier(
            report: { request, failure in WatchWorkoutModel.shared.restAlertScheduleResult(request, failure: failure) },
            decide: { rest in WatchWorkoutModel.shared.systemAlertArrived(rest) })
        let probe = ProbeModel.shared
        // The delegate presents a notification that arrives while the app runs; it must be set
        // before launch finishes. The centre holds it weakly; this model keeps it.
        UNUserNotificationCenter.current().delegate = notifier
        guard let store = probe.store else {
            screen.problem = probe.snapshot.problem ?? "The store did not open."
            return
        }
        let alerts = RestAlerts(
            scheduler: notifier, permission: .notDetermined, skipped: skippedRest, buzzed: claimedRests,
            ownership: SessionOwnershipDefaults())
        // F3-01a: the three-exercise synthetic plan. Start seeds it beside the version 1 plan and
        // starts the newest plan; the workouts logged before stay as they are.
        let session = WatchSession(store: store, plan: .gymA, alerts: alerts, nowMs: WallClock.nowMs())
        session.onCommitted = { ProbeModel.shared.commandCommitted() }
        self.session = session
        // F3-07a: the workout session. The adapter reports on the main actor.
        let driver = HealthWorkoutDriver(report: { event in WatchWorkoutModel.shared.sessionEvent(event) })
        let workoutSession = WorkoutSessionController(
            store: store, driver: driver, unrecordedSaves: UnrecordedHealthSaveDefaults(), nowMs: WallClock.nowMs())
        workoutSession.onRunningChanged = { [weak self] running, nowMs in
            self?.sessionRunningChanged(running, nowMs: nowMs)
        }
        // Not in front until the scene says so: watchOS starts a session only from the foreground.
        workoutSession.isFrontmost = false
        self.workoutSession = workoutSession
        figures = SessionFiguresReporter(store: store)
        probe.onStartRequest = { [weak self] request in self?.startRequested(request) }
        probe.onSetsReturned = { [weak self] in self?.session?.setsReturned(nowMs: WallClock.nowMs()) }
        probe.addListener { [weak self] in self?.storeChanged() }
        settings = (try? store.watchSettings()) ?? .defaults
        // A session left by a process that was killed is recovered before any new one starts
        // (S2); the system's own recovery call (`handleActiveWorkoutRecovery`) does the same.
        // The controller also asks before its first session when one may survive.
        if workoutSession.status.recovery == .unknown {
            workoutSession.beginRecovery()
        }
        publish()
        // Reads the current setting only; the question itself is asked when a workout starts.
        refreshNotifications()
    }

    // MARK: Commands. Each button passes the key of what it showed when it was drawn.

    func start() { run(session?.beginStart()) }

    /// F3-02: a workout from Today's list.
    func pickWorkout(_ workoutID: UUID) {
        if session?.pickWorkout(workoutID, nowMs: WallClock.nowMs()) == true { click() }
        publish()
    }

    /// F3-07b: the phone's `Start on watch`. The session decides; a refused request changes nothing.
    private func startRequested(_ request: StartRequest) {
        run(session?.beginRequestedStart(request, nowMs: WallClock.nowMs()))
    }

    func log(_ shown: ShownKey?) { run(session?.beginLog(shown)) }
    func finish(_ shown: ShownKey?) { run(session?.beginFinish(shown)) }
    func saveCorrection(_ shown: ShownKey?) { run(session?.beginCorrect(shown)) }
    func removeSet(_ shown: ShownKey?) { run(session?.beginRemove(shown)) }

    // F3-03: changes to today's workout. The plan stays as it is.
    func openSwap(_ exerciseID: UUID) {
        session?.openSwap(exerciseID)
        publish()
    }

    func closeSwap(_ shown: ShownKey?) {
        session?.closeSwap(shown)
        publish()
    }

    func swap(_ optionID: String, _ shown: ShownKey?) { run(session?.beginSwap(optionID, shown)) }
    func skipExercise(_ shown: ShownKey?) { run(session?.beginSkip(shown)) }
    func doLater(_ shown: ShownKey?) { run(session?.beginLater(shown)) }
    func doNow(_ exerciseID: UUID, from shown: UUID?) { run(session?.beginDoNow(exerciseID, from: shown)) }
    func undoChange(_ shown: ShownKey?) { run(session?.beginUndoChange(shown)) }
    func leaveOut(_ plan: TimePlan) { run(session?.beginLeaveOut(plan)) }

    func setTimeLimit(_ minutes: Int64?) {
        if session?.setTimeLimit(minutes, nowMs: WallClock.nowMs()) == true { click() }
        publish()
    }

    /// "+30 s": the click on the tap, the write after.
    func extendRest(_ shown: ShownKey?) {
        guard let command = session?.beginExtendRest(shown) else { return publish() }
        click()
        run(command)
    }

    /// An effort chip (D4): the click on the tap; the answer is written as the set's RIR.
    func answerEffort(_ answer: Int64, _ shown: ShownKey?) {
        guard let command = session?.beginEffort(answer, shown) else { return publish() }
        click()
        run(command)
    }

    /// Undo's first tap: arms it. The second tap is `confirmUndo` with the "Undo set 2" key.
    func armUndo(_ shown: ShownKey?) {
        if session?.armUndo(shown, nowMs: WallClock.nowMs()) == true { click() }
        publish()
    }

    func confirmUndo(_ shown: ShownKey?) { run(session?.beginUndo(shown, nowMs: WallClock.nowMs())) }

    /// The Finish screen (W9) is presented while the session holds its key.
    var showingFinish: Bool { screen.finishConfirmKey != nil }

    /// Finish on Actions or on All planned sets logged: presents the Finish screen with a key of
    /// its own.
    func openFinish(_ shown: ShownKey?) {
        if session?.openFinish(shown) == true { click() }
        publish()
    }

    /// Keep going, or Back: the Finish screen's key retires.
    func closeFinish(_ shown: ShownKey?) {
        session?.closeFinish(shown)
        publish()
    }

    /// W1's "Last workout" row: that workout's summary.
    func openLastWorkout(_ shown: ShownKey?) {
        session?.openLastWorkout(shown)
        publish()
    }

    /// "Keep", or the four seconds after the first tap ran out.
    func keepSet(_ shown: ShownKey?) {
        session?.keepSet(shown)
        publish()
    }

    /// "Add set" or "Warm-up" (W4, W5): the Now page shows that entry; nothing is written until
    /// it is logged.
    /// True when the entry is now on the Now page; the caller then leaves the screen it was on.
    @discardableResult
    func addPending(_ shown: ShownKey?, kind: SlotKind) -> Bool {
        let added = session?.addPendingSet(shown, kind: kind, nowMs: WallClock.nowMs()) == true
        if added {
            listDetail = nil
            page = .now
        }
        publish()
        return added
    }

    /// Leaves an extra set or warm-up that was not logged.
    func cancelPending(_ shown: ShownKey?) {
        session?.cancelPendingSet(shown, nowMs: WallClock.nowMs())
        publish()
    }

    /// Runs the command off the main thread. The button stays disabled until it returns.
    private func run(_ command: WatchCommand?) {
        guard let command, let store = ProbeModel.shared.store else {
            publish()
            return
        }
        publish()
        Task.detached(priority: .userInitiated) {
            let outcome = command.run(on: store, nowMs: WallClock.nowMs())
            await WatchWorkoutModel.shared.completed(command, outcome)
        }
    }

    private func completed(_ command: WatchCommand, _ outcome: WatchOutcome) {
        guard let session else { return }
        let feedback = session.complete(command, outcome, nowMs: WallClock.nowMs())
        // One haptic per event, after the commit it reports (screens v1, 2.5).
        if let event = feedback.event(after: command) {
            WKInterfaceDevice.current().play(event.hapticType)
        }
        // F3-07a (S1): the workout session hears of a start or finish only once it committed.
        if case .started(let workoutID) = outcome {
            var fromPhone = false
            if case .startRequested = command.action { fromPhone = true }
            workoutSession?.workoutStarted(workoutID, fromPhone: fromPhone, nowMs: WallClock.nowMs())
        }
        if case .finished(let workoutID) = outcome {
            workoutSession?.workoutFinished(workoutID, nowMs: WallClock.nowMs())
            figures?.workoutFinished(workoutID)
            reportFigures()
        }
        if feedback.askForNotificationPermission {
            notificationAskWaiting = true
            askForNotificationsIfFree()
        }
        if case .finish = command.action, session.screen.phase == .summary {
            listDetail = nil
        }
        if case .change(_, _, let request, let shownExerciseID) = command.action, case .changed(let change) = outcome {
            listDetail = nil
            // To the entry when the exercise on screen is another one now.
            if request.action == .now || change.currentExerciseID != shownExerciseID { page = .now }
        }
        if case .start = command.action, session.screen.phase == .logging {
            page = .now
        }
        if case .startPlanned = command.action, session.screen.phase == .logging {
            page = .now
        }
        if case .startRequested = command.action, session.screen.phase == .logging {
            listDetail = nil
            page = .now
        }
        publish()
    }

    /// The notification question, once Health's question (asked at the same first Start) has
    /// been answered.
    private func askForNotificationsIfFree() {
        guard notificationAskWaiting else { return }
        if case .askingAccess = workoutSession?.status.phase { return }
        notificationAskWaiting = false
        let notifier = self.notifier
        Task {
            await notifier.requestPermission()
            // The answer is read back like any other change of the setting, in order.
            self.refreshNotifications()
        }
    }

    /// `.click` on a tap that acts (a field, +30 s, Skip, an effort chip).
    func click() {
        WKInterfaceDevice.current().play(.click)
    }

    // MARK: The entry, the editor and the rest screen

    func focus(_ field: EntryField) {
        session?.focus(field)
        click()
        publish()
    }

    /// VoiceOver's swipe up or down on a field: that field, one step.
    func adjust(_ field: EntryField, by steps: Int64) {
        session?.focus(field)
        session?.adjust(by: steps)
        publish()
    }

    /// A crown turn as the entry drew it. False when the session refused it (a field or entry no
    /// longer on screen, or a save running); the entry then puts the crown back.
    func crownChanged(_ turn: CrownTurn) -> Bool {
        let applied = session?.setCrownValue(turn) ?? false
        publish()
        return applied
    }

    func openEditor(_ attemptID: UUID) {
        session?.openEditor(attemptID: attemptID)
        publish()
    }

    /// The editor's close button.
    func closeEditor() {
        session?.closeEditor()
        publish()
    }

    /// The editor sheet was swiped away. The session keeps an editor that is saving or failed.
    func sheetDismissed() {
        session?.editorDismissedInteractively()
        publish()
    }

    /// `shown`: the exercise on screen when the button was drawn. A late tap does nothing.
    func nextExercise(from shown: UUID?) {
        session?.nextExercise(from: shown, nowMs: WallClock.nowMs())
        publish()
    }

    func previousExercise(from shown: UUID?) {
        session?.previousExercise(from: shown, nowMs: WallClock.nowMs())
        publish()
    }

    /// Also on the summary: shows that exercise so a forgotten set can be added and logged.
    /// True when that exercise is now on screen; the caller then leaves the screen it was on.
    @discardableResult
    func selectExercise(_ exerciseID: UUID, from shown: UUID?) -> Bool {
        let selected = session?.selectExercise(exerciseID, from: shown, nowMs: WallClock.nowMs()) == true
        publish()
        return selected
    }

    /// On the summary: back from an exercise to the finished workout's list. `shown`: the exercise
    /// on screen when the button was drawn. A late tap does nothing.
    func closeExercise(from shown: UUID?) {
        session?.closeExercise(from: shown, nowMs: WallClock.nowMs())
        publish()
    }

    func skipRest(_ shown: ShownKey?) {
        guard shown != nil, shown == session?.screen.skipKey else { return publish() }
        click()
        session?.skipRest(shown)
        publish()
    }

    // MARK: Settings (W10)

    /// Stores the settings in one write; the screen then reads them back.
    func updateSettings(_ next: WatchSettings) {
        guard let store = ProbeModel.shared.store else { return }
        do {
            try store.setWatchSettings(next, nowMs: WallClock.nowMs())
            settingsProblem = nil
        } catch {
            settingsProblem = "Not saved: \(error)"
        }
        settings = (try? store.watchSettings()) ?? settings
        session?.reload(nowMs: WallClock.nowMs())
        publish()
    }

    /// "Test the buzz": the rest-over haptic.
    func testBuzz() {
        WKInterfaceDevice.current().play(.notification)
    }

    func closeSummary() {
        session?.closeSummary(nowMs: WallClock.nowMs())
        publish()
    }

    // MARK: The workout session (F3-07a)

    /// W9's "Try Health again": only the Health save of the finished workout on screen.
    func retryHealthSave() {
        guard let workoutID = screen.workoutID, screen.phase == .summary else { return }
        if workoutSession?.retryHealthSave(workoutID, nowMs: WallClock.nowMs()) == true { click() }
        publish()
    }

    /// F3-07c (R2), W3's `Restart heart rate`. The controller ignores a second tap while it runs.
    func restartHeartRate() {
        guard let workoutID = screen.workoutID else { return }
        if workoutSession?.restartHeartRate(workoutID, nowMs: WallClock.nowMs()) == true { click() }
        publish()
    }

    /// The system relaunched the app for a workout session that was running
    /// (`handleActiveWorkoutRecovery`).
    func recoverWorkoutSession() {
        workoutSession?.systemAskedToRecover(nowMs: WallClock.nowMs())
        publish()
    }

    /// The HealthKit adapter's report.
    func sessionEvent(_ event: WorkoutSessionEvent) {
        guard let workoutSession else { return }
        workoutSession.handle(event, nowMs: WallClock.nowMs())
        if case .accessAnswered = event {
            askForNotificationsIfFree()
        }
        // F3-07b: a save that ended makes its workout's figures final.
        if figures?.sessionEvent(event, workoutSession, nowMs: WallClock.nowMs()) == true {
            ProbeModel.shared.commandCommitted()
        }
        publish()
    }

    /// F3-07b: figures that are final now are stored and offered to the phone.
    private func reportFigures() {
        guard let workoutSession, let figures else { return }
        if figures.report(workoutSession, nowMs: WallClock.nowMs()) { ProbeModel.shared.commandCommitted() }
    }

    /// The session started or stopped running: the rest buzz follows at once (S4), and the tick
    /// loop runs while the app can play the buzz.
    private func sessionRunningChanged(_ running: Bool, nowMs: Int64) {
        guard let session else { return }
        session.noteWorkoutSession(running: running, nowMs: nowMs)
        updateTicking()
        publish()
    }

    /// An open workout with no session gets a new one when the app is in front (a relaunch, or a
    /// session that ended or failed). The controller refuses while one is asked for, starting,
    /// running, ending or being recovered, before recovery has settled, and after another workout
    /// session took over this one, except for the one automatic restart that waited for the front
    /// (F3-07c, R1). A recovery that ended unresolved is asked again.
    private func resumeWorkoutSession() {
        guard isActive, let workoutSession, let session else { return }
        workoutSession.reconcile(nowMs: WallClock.nowMs())
        if session.screen.phase == .logging, let workoutID = session.screen.workoutID {
            workoutSession.resume(workoutID, nowMs: WallClock.nowMs())
        } else if case .indeterminate = workoutSession.status.recovery {
            workoutSession.beginRecovery()
        }
    }

    /// Diagnostics (W10): the session's lines. No heart-rate or energy value (S5).
    func sessionDiagnostics() -> [String] {
        workoutSession?.status.diagnosticsLines(nowMs: WallClock.nowMs()) ?? ["Session: not set up"]
    }

    // MARK: Lifecycle, rest alarm and notifications

    func scenePhaseChanged(_ phase: ScenePhase) {
        let isActive = phase == .active
        self.isActive = isActive
        workoutSession?.isFrontmost = isActive
        guard let session else { return }
        switch phase {
        case .active:
            session.noteScene("active")
            scene = .active
        case .inactive:
            session.noteScene("inactive")
            scene = .inactive
        case .background:
            session.noteScene("background")
            scene = .background
        @unknown default:
            session.noteScene("unknown")
            scene = .background
        }
        // Records when the app came to the front, or forgets it when it leaves, so a rest that
        // ended while away switches without an in-app buzz (fix round 4, a). F3-07a: with a
        // session running, the app plays the buzz in every scene, and it is the only buzz.
        session.tickRest(nowMs: WallClock.nowMs(), scene: scene, loop: false)
        if isActive {
            session.reload(nowMs: WallClock.nowMs())
            refreshNotifications()
            resumeWorkoutSession()
        }
        restartTicking()
        publish()
    }

    /// Stops the tick loop, and starts a new one while the app can play the buzz: in front, or
    /// in any scene while a session runs.
    private func restartTicking() {
        tickTask?.cancel()
        tickTask = nil
        if session?.canPlayBuzzNow == true {
            startTicking()
        }
    }

    /// After the session started or stopped: a loop only when there should be one.
    private func updateTicking() {
        let wanted = session?.canPlayBuzzNow == true
        if wanted, tickTask == nil {
            startTicking()
        } else if !wanted, tickTask != nil {
            tickTask?.cancel()
            tickTask = nil
        }
    }

    /// The notification adapter's report on a hand-over.
    func restAlertScheduleResult(_ request: RestAlertRequest, failure: String?) {
        session?.restAlertScheduleResult(request, failure: failure)
        publish()
    }

    /// On launch, on every return to the foreground and after the permission question: re-reads
    /// the setting (it may have changed in Settings) and what the system holds, then reconciles.
    /// Each read is numbered, so a slow older read cannot overwrite a newer one.
    private func refreshNotifications() {
        guard let read = session?.beginNotificationRead() else { return }
        let notifier = self.notifier
        Task {
            let permission = await notifier.currentPermission()
            let pending = await notifier.pendingRestAlerts()
            self.session?.notificationsRead(read, permission: permission, pending: pending, nowMs: WallClock.nowMs())
            self.publish()
        }
    }

    private func startTicking() {
        tickGeneration += 1
        let generation = tickGeneration
        session?.noteTickLoop(running: true)
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                let waitMs = self?.nextTickDelayMs() ?? 1_000
                try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                guard !Task.isCancelled else { break }
                self?.tick()
            }
            // Only the current loop reports that it stopped (fix round 4, c).
            if let self, self.tickGeneration == generation {
                self.session?.noteTickLoop(running: false)
            }
        }
    }

    /// Fix round 3 (b), round 4 (b): the rest view shows 0:00 while W3 is up; called on every
    /// timeline update then. The same end-of-rest path as the tick; the session acts once per rest.
    func restReachedZero() {
        session?.restReachedZero(nowMs: WallClock.nowMs())
        publish()
    }

    /// Fix round 4 (a), round 5 (b): a rest notification handed to the app while it is frontmost
    /// (wrist up, or wrist down and inactive). Presented with sound only for the live rest that
    /// nothing has buzzed for; without a session, by the durable skipped and claimed rests.
    func systemAlertArrived(_ rest: RestKey?) -> Set<ForegroundPresentation> {
        guard let session else {
            return RestAlerts.presentationWithoutSession(rest, skipped: skippedRest, buzzed: claimedRests)
        }
        let presentation = session.presentation(forSystemAlert: rest, nowMs: WallClock.nowMs())
        publish()
        return presentation
    }

    /// Fix round 3 (b), round 4 (c): the Diagnostics lines for the end of a rest.
    func restTickLine() -> String {
        guard let session else { return "No session" }
        return RestTickReport(now: session.tickState, lastSwitch: screen.restSwitch, lastBuzz: screen.restBuzz)
            .line(nowMs: WallClock.nowMs())
    }

    /// About a second, but never past the rest deadline, so the buzz is on time.
    private func nextTickDelayMs() -> Int64 {
        let now = WallClock.nowMs()
        if let deadline = screen.rest?.deadlineMs, deadline > now {
            return max(10, min(1_000, deadline - now))
        }
        return 1_000
    }

    /// The session decides the switch and the buzz; `publish` plays a buzz it decided.
    private func tick() {
        session?.tickRest(nowMs: WallClock.nowMs(), scene: scene)
        publish()
    }

    private func storeChanged() {
        session?.reload(nowMs: WallClock.nowMs())
        // Fix round 2 (N3, partial 7): a read or record that failed before is tried again.
        workoutSession?.reconcile(nowMs: WallClock.nowMs())
        reportFigures()
        publish()
    }

    /// The session's status, and W9's figures and Health line for the finished workout on screen.
    private func publishWorkoutSession() {
        guard let workoutSession, let session else { return }
        if sessionStatus != workoutSession.status {
            sessionStatus = workoutSession.status
        }
        // F3-07b: P6's Health row on the phone.
        if let access = ReportedHealthAccess(sessionStatus.access) { ProbeModel.shared.reportHealthAccess(access) }
        let screen = session.screen
        guard screen.phase == .summary, let workoutID = screen.workoutID else {
            if !summaryMetrics.isEmpty { summaryMetrics = [] }
            if healthLine != nil { healthLine = nil }
            if healthRetryAllowed { healthRetryAllowed = false }
            return
        }
        let metrics = WorkoutSessionStatus.summaryMetrics(
            workoutSession.metrics(for: workoutID), storedDuration: screen.durationText, sets: screen.workingSetCount)
        if summaryMetrics != metrics { summaryMetrics = metrics }
        // Fix round 6 (3): access off now: `Health off` and `How to allow`, not `Try again`.
        let line = HealthLine(workoutSession.healthState(for: workoutID), accessOff: sessionStatus.access == .off)
        if healthLine != line { healthLine = line }
        let retry = workoutSession.canRetryHealthSave(workoutID)
        if healthRetryAllowed != retry { healthRetryAllowed = retry }
    }

    /// Plays the in-app buzz the session decided, whichever route decided it (fix round 4, a),
    /// then shows the session's screen.
    private func publish() {
        guard let session else { return }
        if session.takeAppBuzz() {
            WKInterfaceDevice.current().play(.notification)
        }
        if screen != session.screen {
            screen = session.screen
        }
        publishWorkoutSession()
    }
}
