import Foundation
import HealthKit
import TrainingSession

/// F3-07a: HealthKit as a `WorkoutSessionDriver`. Every decision (when to ask, start, end, save,
/// retry or recover, and what a report means) is in `WorkoutSessionController`, tested on a host
/// with a fake driver; this adapter only talks to HealthKit and can be checked only on a watch.
///
/// Threads: the controller calls the driver on the main thread, and the driver's state is read
/// and written there only. HealthKit calls the delegates and completion handlers on its own
/// queues; they carry only plain values (an object's identity, numbers, error codes) back to the
/// main thread, where the session's handle is looked up. HealthKit objects that must cross a
/// queue are wrapped in `Carried`. Every outcome is reported as a `WorkoutSessionEvent` on the
/// main actor.
final class HealthWorkoutDriver: NSObject, WorkoutSessionDriver, @unchecked Sendable {
    private let healthStore = HKHealthStore()
    private let report: @MainActor @Sendable (WorkoutSessionEvent) -> Void

    /// How a session the controller asked to end ends.
    private enum EndPlan {
        case save(HealthSave)
        case discard
    }

    // Main thread only.
    private var sessions: [SessionHandle: HKWorkoutSession] = [:]
    private var builders: [SessionHandle: HKLiveWorkoutBuilder] = [:]
    private var handleOfSession: [ObjectIdentifier: SessionHandle] = [:]
    private var handleOfBuilder: [ObjectIdentifier: SessionHandle] = [:]
    /// Sessions whose `running` state was reported (a later failure is `failed`, not `startFailed`).
    private var reportedRunning = Set<SessionHandle>()
    /// Sessions the controller asked to end, and how.
    private var plans: [SessionHandle: EndPlan] = [:]
    /// Sessions whose save (end collection, finish the workout) has begun.
    private var savesBegun = Set<SessionHandle>()
    /// Sessions that failed.
    private var failed = Set<SessionHandle>()
    /// Builders whose collection has ended, so a retry only finishes the workout.
    private var collectionEnded = Set<SessionHandle>()
    /// Fix round 3 (partial 10): sessions whose collection began, and that reached `running`.
    /// `started` is reported only once both are true.
    private var collectionBegan = Set<SessionHandle>()
    private var reachedRunning = Set<SessionHandle>()
    /// Fix round 5 (1): one session at a time, whatever the controller asks.
    private var rule = OneSessionRule()
    /// F3-07c: the workout of each session started here, and the workouts whose session failed.
    private var workoutOf: [SessionHandle: UUID] = [:]
    private var failedWorkouts = Set<UUID>()

    init(report: @escaping @MainActor @Sendable (WorkoutSessionEvent) -> Void) {
        self.report = report
        super.init()
    }

    // MARK: Permission

    private static var workoutType: HKWorkoutType { HKObjectType.workoutType() }
    private static var heartRateType: HKQuantityType { HKQuantityType(.heartRate) }
    private static var energyType: HKQuantityType { HKQuantityType(.activeEnergyBurned) }
    private static var beatsPerMinute: HKUnit { HKUnit.count().unitDivided(by: .minute()) }

    func currentAccess() -> HealthAccess {
        guard HKHealthStore.isHealthDataAvailable() else { return .off }
        switch healthStore.authorizationStatus(for: Self.workoutType) {
        case .notDetermined: return .notDetermined
        case .sharingAuthorized: return .allowed
        case .sharingDenied: return .off
        @unknown default: return .off
        }
    }

    /// Share: workouts. Read: heart rate and active energy.
    func requestAccess() {
        let share: Set<HKSampleType> = [Self.workoutType]
        let read: Set<HKObjectType> = [Self.heartRateType, Self.energyType]
        let report = self.report
        healthStore.requestAuthorization(toShare: share, read: read) { _, _ in
            // Whatever the answer, the controller reads the share permission again.
            Task { @MainActor in report(.accessAnswered) }
        }
    }

    // MARK: The session

    func startSession(_ request: SessionStart) {
        let handle = request.handle
        // Fix round 5 (1): never a second session while one is held and not ended.
        guard rule.admit(handle) else {
            send(.startFailed(handle, .sessionHeld))
            return
        }
        let configuration = Self.configuration()
        let session: HKWorkoutSession
        do {
            session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
        } catch {
            rule.release(handle)
            send(.startFailed(handle, Self.sessionError(error)))
            return
        }
        let builder = session.associatedWorkoutBuilder()
        builder.dataSource = HKLiveWorkoutDataSource(healthStore: healthStore, workoutConfiguration: configuration)
        attach(session, builder, handle)
        workoutOf[handle] = request.identity.workoutID
        // The stored start (S1): the Health workout and the elapsed time on screen begin together.
        let start = Self.date(request.startedAtMs)
        session.startActivity(with: start)
        let carried = Carried(builder)
        let metadata = Carried(Self.metadata(request.identity))
        builder.beginCollection(withStart: start) { [self] success, error in
            guard success else {
                let failure = Self.sessionError(error)
                Task { @MainActor in self.collectionDidFail(handle, failure) }
                return
            }
            Task { @MainActor in self.collectionDidBegin(handle) }
            // Fix round 1 (1): the identity goes on the builder only once collection began, as
            // the SDK requires, so a recovered session names its workout. A failure is recorded.
            carried.value.addMetadata(metadata.value) { [self] added, error in
                guard !added else { return }
                let failure = Self.sessionError(error)
                Task { @MainActor in self.send(.operationFailed(handle, operation: "metadata", failure)) }
            }
        }
    }

    /// Fix round 1 (8), Apple's order: with a save, stop the activity at the stored finish, wait
    /// for `stopped`, end the collection, finish the workout, then end the session. Without,
    /// end the session and discard its builder.
    func endSession(_ handle: SessionHandle, save: HealthSave?) {
        guard let session = sessions[handle] else {
            // The session is gone already: its builder still saves if it exists.
            if let save {
                if let builder = builders[handle] {
                    finish(builder, handle, save, then: nil)
                } else {
                    send(.saveFinished(
                        workoutID: save.identity.workoutID, handle: handle,
                        result: .notSaved(.sessionGone, builderKept: false, metrics: nil)))
                }
            } else {
                release(handle)
            }
            send(.ended(handle))
            return
        }
        guard let save else {
            plans[handle] = .discard
            session.end()
            return
        }
        plans[handle] = .save(save)
        switch session.state {
        case .running, .paused:
            session.stopActivity(with: Self.date(save.finishedAtMs))
        case .stopped:
            beginSave(handle)
        default:
            // Not started, or failed: nothing to stop; the builder saves what it holds.
            beginSave(handle)
        }
    }

    func saveWithBuilder(_ handle: SessionHandle, _ save: HealthSave) {
        guard let builder = builders[handle] else {
            send(.saveFinished(
                workoutID: save.identity.workoutID, handle: handle,
                result: .notSaved(.builderGone, builderKept: false, metrics: nil)))
            return
        }
        finish(builder, handle, save, then: nil)
    }

    func savePlainWorkout(_ save: HealthSave) {
        let builder = Carried(HKWorkoutBuilder(healthStore: healthStore, configuration: Self.configuration(), device: .local()))
        let workoutID = save.identity.workoutID
        let metadata = Carried(Self.metadata(save.identity))
        let report = self.report
        let fail: @Sendable (Error?) -> Void = { error in
            let failure = Self.sessionError(error)
            Task { @MainActor in
                report(.saveFinished(
                    workoutID: workoutID, handle: nil, result: .notSaved(failure, builderKept: false, metrics: nil)))
            }
        }
        builder.value.beginCollection(withStart: Self.date(save.startedAtMs)) { success, error in
            guard success else { return fail(error) }
            builder.value.addMetadata(metadata.value) { success, error in
                guard success else { return fail(error) }
                builder.value.endCollection(withEnd: Self.date(save.finishedAtMs)) { success, error in
                    guard success else { return fail(error) }
                    builder.value.finishWorkout { workout, error in
                        // Fix round 1 (3): no error means saved, also with no workout object
                        // (a save while the watch is locked). A plain workout has no samples.
                        if let error { return fail(error) }
                        let metrics = HealthWorkoutMetrics(
                            durationSeconds: workout.map { Int64($0.duration.rounded()) }, averageHeartRate: nil,
                            activeKilocalories: nil)
                        Task { @MainActor in
                            report(.saveFinished(workoutID: workoutID, handle: nil, result: .saved(metrics)))
                        }
                    }
                }
            }
        }
    }

    func releaseBuilder(_ handle: SessionHandle) {
        builders[handle]?.discardWorkout()
        release(handle)
    }

    // MARK: Recovery

    /// Fix round 1 (6): a session, an error (not known whether one survives) and neither
    /// (confirmed none) are three different reports.
    func recoverSession() {
        // Fix round 5 (1): a recovery can bring another session back: only while none is held.
        guard rule.mayRecover else {
            send(.recoveryFailed(.sessionHeld))
            return
        }
        recoverNow()
    }

    /// Fix round 5 (coordinator's ruling): the system's recovery call is followed also while a
    /// session of ours is held; the controller decides which session stays.
    func recoverSystemSession() {
        recoverNow()
    }

    private func recoverNow() {
        healthStore.recoverActiveWorkoutSession { [self] session, error in
            let carried = session.map(Carried.init)
            let failure = error.map { Self.sessionError($0) }
            Task { @MainActor in self.recovered(carried?.value, failure: failure) }
        }
    }

    private func recovered(_ session: HKWorkoutSession?, failure: SessionError?) {
        guard let session else {
            send(failure.map { WorkoutSessionEvent.recoveryFailed($0) } ?? .nothingToRecover)
            return
        }
        // Fix round 5 (ruling): the session already held is not a second one.
        guard handleOfSession[ObjectIdentifier(session)] == nil else {
            send(.nothingToRecover)
            return
        }
        let builder = session.associatedWorkoutBuilder()
        let named = (builder.metadata[HKMetadataKeySyncIdentifier] as? String).flatMap(UUID.init(uuidString:))
        // F3-07c: asked after a failure, an ended session of that same workout would bring no heart
        // rate back; attached, it would also hide the restart button.
        if session.state == .ended, let named, failedWorkouts.contains(named) {
            send(.nothingToRecover)
            return
        }
        let handle = SessionHandle()
        rule.hold(handle)
        builder.dataSource = HKLiveWorkoutDataSource(
            healthStore: healthStore, workoutConfiguration: session.workoutConfiguration)
        attach(session, builder, handle)
        // The controller takes a recovered session as running; a later `running` state is an event.
        reportedRunning.insert(handle)
        // Fix round 2 (5): a builder whose collection ended before the kill has an end date; its
        // save only finishes the workout.
        if builder.endDate != nil {
            collectionEnded.insert(handle)
        }
        // Fix round 3 (N3): the native state goes with it; only a running session owns the buzz.
        send(.recovered(handle, workoutID: named, running: session.state == .running))
    }

    /// Fix round 3 (partial 10): `started` once collection began and the session runs, so a
    /// collection that fails never follows a `started`.
    private func collectionDidBegin(_ handle: SessionHandle) {
        collectionBegan.insert(handle)
        reportStartedIfReady(handle)
    }

    private func reportStartedIfReady(_ handle: SessionHandle) {
        guard collectionBegan.contains(handle), reachedRunning.contains(handle), !failed.contains(handle),
              plans[handle] == nil, let session = sessions[handle], reportedRunning.insert(handle).inserted
        else { return }
        // Fix round 4 (4): the state now, which may have paused or stopped since it reached
        // running; the controller gives the buzz only to a session whose state is running.
        send(.activity(handle, running: session.state == .running))
        send(.started(handle))
    }

    // MARK: Main-thread steps

    private func attach(_ session: HKWorkoutSession, _ builder: HKLiveWorkoutBuilder, _ handle: SessionHandle) {
        sessions[handle] = session
        builders[handle] = builder
        handleOfSession[ObjectIdentifier(session)] = handle
        handleOfBuilder[ObjectIdentifier(builder)] = handle
        session.delegate = self
        builder.delegate = self
    }

    /// Forgets the builder (the session is forgotten when it ends).
    private func release(_ handle: SessionHandle) {
        if let builder = builders.removeValue(forKey: handle) {
            handleOfBuilder[ObjectIdentifier(builder)] = nil
        }
        collectionEnded.remove(handle)
    }

    private func stateChanged(_ id: ObjectIdentifier, to rawState: Int) {
        guard let handle = handleOfSession[id], let state = HKWorkoutSessionState(rawValue: rawState) else { return }
        switch state {
        case .running:
            if reportedRunning.contains(handle) {
                send(.systemEvent(handle, "running"))
                if plans[handle] == nil { send(.activity(handle, running: true)) }
            } else {
                reachedRunning.insert(handle)
                reportStartedIfReady(handle)
            }
        case .paused:
            // Not designed (brief, 8): logged; the session is not resumed by the app. Fix round 2
            // (6): while paused it does not own the rest buzz.
            send(.systemEvent(handle, "paused"))
            if plans[handle] == nil { send(.activity(handle, running: false)) }
        case .stopped:
            if case .save = plans[handle] {
                beginSave(handle)
            } else {
                // Fix round 2 (6): stopped unasked: the rest buzz is handed back at once.
                send(.systemEvent(handle, "stopped"))
                if plans[handle] == nil { send(.activity(handle, running: false)) }
            }
        case .ended:
            sessionEnded(handle)
        default:
            break
        }
    }

    /// The session stopped for a save: end the collection and finish the workout, then end the
    /// session.
    private func beginSave(_ handle: SessionHandle) {
        guard case .save(let save) = plans[handle], savesBegun.insert(handle).inserted else { return }
        guard let builder = builders[handle] else {
            send(.saveFinished(
                workoutID: save.identity.workoutID, handle: handle,
                result: .notSaved(.builderGone, builderKept: false, metrics: nil)))
            endNow(handle)
            return
        }
        finish(builder, handle, save) { [self] in self.endNow(handle) }
    }

    /// Ends the session after its save; `ended` follows from the delegate.
    private func endNow(_ handle: SessionHandle) {
        if let session = sessions[handle], session.state != .ended {
            session.end()
        } else {
            forgetSession(handle)
            send(.ended(handle))
        }
    }

    /// The session ended: asked (discard, or after its save) or not. Its builder stays for a
    /// later save unless it was discarded.
    private func sessionEnded(_ handle: SessionHandle) {
        forgetSession(handle)
        switch plans[handle] {
        case .discard?:
            builders[handle]?.discardWorkout()
            release(handle)
            plans[handle] = nil
        case .save?:
            // Ended before it stopped (the system ended it): the builder still saves.
            beginSave(handle)
        case nil:
            break
        }
        failed.remove(handle)
        send(.ended(handle))
    }

    private func forgetSession(_ handle: SessionHandle) {
        if let session = sessions.removeValue(forKey: handle) {
            handleOfSession[ObjectIdentifier(session)] = nil
        }
        reportedRunning.remove(handle)
        collectionBegan.remove(handle)
        reachedRunning.remove(handle)
        rule.release(handle)
    }

    /// Fix round 2 (N4): the session exists, so a failure is `failed` whether it was starting or
    /// running; `ended` follows when it has ended. `startFailed` is only for a session that could
    /// not be created.
    private func failedWith(_ id: ObjectIdentifier, _ error: SessionError) {
        guard let handle = handleOfSession[id], failed.insert(handle).inserted else { return }
        if let workoutID = workoutOf[handle] { failedWorkouts.insert(workoutID) }
        // Fix round 5 (1): taken over by a newer session of this app is not "another workout".
        send(.failed(handle, rule.reported(error, on: handle)))
        // The session stops; its builder is kept, so "Try Health again" can save what it holds.
        if let session = sessions[handle], session.state != .ended, plans[handle] == nil { session.end() }
    }

    private func collectionDidFail(_ handle: SessionHandle, _ error: SessionError) {
        guard let session = sessions[handle], failed.insert(handle).inserted else { return }
        send(.failed(handle, error))
        if session.state != .ended, plans[handle] == nil { session.end() }
    }

    private func collected(_ id: ObjectIdentifier, heartRate: Double?, energy: Double?) {
        guard let handle = handleOfBuilder[id], sessions[handle] != nil else { return }
        send(.metrics(handle, heartRate: heartRate, activeKilocalories: energy))
    }

    private func systemEvent(_ id: ObjectIdentifier, _ what: String) {
        guard let handle = handleOfSession[id] else { return }
        send(.systemEvent(handle, what))
    }

    /// Adds the identity's metadata, ends the collection at the stored finish (once), then
    /// finishes the workout in Health. Fix round 1 (3): no error means saved, also when Health
    /// returns no workout object (the watch is locked); a figure it cannot give stays missing.
    /// The builder is kept when the save did not complete. `then` runs on the main thread after
    /// the report.
    private func finish(
        _ builder: HKLiveWorkoutBuilder, _ handle: SessionHandle, _ save: HealthSave, then: (@MainActor @Sendable () -> Void)?
    ) {
        let carried = Carried(builder)
        let metadata = Carried(Self.metadata(save.identity))
        let workoutID = save.identity.workoutID
        let collectionDone = collectionEnded.contains(handle)
        let fail: @Sendable (Error?) -> Void = { [self] error in
            let failure = Self.sessionError(error)
            let metrics = Self.metrics(carried.value, workout: nil)
            Task { @MainActor in
                self.send(.saveFinished(
                    workoutID: workoutID, handle: handle, result: .notSaved(failure, builderKept: true, metrics: metrics)))
                self.plans[handle] = nil
                then?()
            }
        }
        let finishWorkout: @Sendable () -> Void = { [self] in
            carried.value.finishWorkout { workout, error in
                if let error { return fail(error) }
                let metrics = Self.metrics(carried.value, workout: workout)
                Task { @MainActor in
                    self.release(handle)
                    self.plans[handle] = nil
                    self.send(.saveFinished(workoutID: workoutID, handle: handle, result: .saved(metrics)))
                    then?()
                }
            }
        }
        carried.value.addMetadata(metadata.value) { success, error in
            guard success else { return fail(error) }
            guard !collectionDone else { return finishWorkout() }
            carried.value.endCollection(withEnd: Self.date(save.finishedAtMs)) { success, error in
                guard success else { return fail(error) }
                Task { @MainActor in _ = self.collectionEnded.insert(handle) }
                finishWorkout()
            }
        }
    }

    private func send(_ event: WorkoutSessionEvent) {
        let report = self.report
        Task { @MainActor in report(event) }
    }

    // MARK: Values

    private static func configuration() -> HKWorkoutConfiguration {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        return configuration
    }

    /// The sync identifier and version make Health keep one workout per app workout (S3).
    private static func metadata(_ identity: HealthWorkoutIdentity) -> [String: Any] {
        [
            HKMetadataKeySyncIdentifier: identity.syncIdentifier,
            HKMetadataKeySyncVersion: NSNumber(value: identity.syncVersion),
            HKMetadataKeyExternalUUID: identity.externalID,
        ]
    }

    private static func metrics(_ builder: HKWorkoutBuilder, workout: HKWorkout?) -> HealthWorkoutMetrics {
        let heartRate = builder.statistics(for: heartRateType)?.averageQuantity()?.doubleValue(for: beatsPerMinute)
        let energy = builder.statistics(for: energyType)?.sumQuantity()?.doubleValue(for: .kilocalorie())
        let duration = workout.map { Int64($0.duration.rounded()) }
        return HealthWorkoutMetrics(durationSeconds: duration, averageHeartRate: heartRate, activeKilocalories: energy)
    }

    private static func date(_ ms: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// The platform's error as a domain, a code and its text. The text is shown on the watch's
    /// screens only; Diagnostics show the domain and code (S5).
    static func sessionError(_ error: Error?) -> SessionError {
        guard let error else { return .failedWithoutError }
        let ns = error as NSError
        let another = ns.domain == HKErrorDomain && ns.code == HKError.Code.errorAnotherWorkoutSessionStarted.rawValue
        return SessionError(domain: ns.domain, code: ns.code, message: ns.localizedDescription, isAnotherWorkout: another)
    }
}

// MARK: HealthKit's delegates, on HealthKit's queues

extension HealthWorkoutDriver: HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    func workoutSession(
        _ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState, date: Date
    ) {
        let id = ObjectIdentifier(workoutSession)
        let state = toState.rawValue
        Task { @MainActor in self.stateChanged(id, to: state) }
    }

    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let id = ObjectIdentifier(workoutSession)
        let failure = Self.sessionError(error)
        Task { @MainActor in self.failedWith(id, failure) }
    }

    func workoutSession(_ workoutSession: HKWorkoutSession, didGenerate event: HKWorkoutEvent) {
        let id = ObjectIdentifier(workoutSession)
        let what: String
        switch event.type {
        case .pause: what = "pause event"
        case .resume: what = "resume event"
        case .motionPaused: what = "motion paused"
        case .motionResumed: what = "motion resumed"
        default: return
        }
        Task { @MainActor in self.systemEvent(id, what) }
    }

    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        guard collectedTypes.contains(Self.heartRateType) || collectedTypes.contains(Self.energyType) else { return }
        let id = ObjectIdentifier(workoutBuilder)
        let heartRate = workoutBuilder.statistics(for: Self.heartRateType)?.mostRecentQuantity()?
            .doubleValue(for: Self.beatsPerMinute)
        let energy = workoutBuilder.statistics(for: Self.energyType)?.sumQuantity()?.doubleValue(for: .kilocalorie())
        Task { @MainActor in self.collected(id, heartRate: heartRate, energy: energy) }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}

/// A HealthKit object carried across HealthKit's completion queues. It is used on one queue at
/// a time: HealthKit calls each completion handler after the step before it finished.
struct Carried<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// Fix round 2 (partial 7): Health saves the store could not record, kept in `UserDefaults`
/// until the store records them. Used on the main actor only.
final class UnrecordedHealthSaveDefaults: UnrecordedHealthSaveStore {
    private static let key = "unrecordedHealthSaves"
    private let defaults = UserDefaults.standard

    func load() -> [UUID] {
        (defaults.stringArray(forKey: Self.key) ?? []).compactMap(UUID.init(uuidString:))
    }

    func save(_ workoutIDs: [UUID]) {
        defaults.set(workoutIDs.map(\.uuidString), forKey: Self.key)
    }
}
