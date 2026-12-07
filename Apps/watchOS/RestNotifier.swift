import Foundation
import TrainingSession
import TrainingStore
import UserNotifications

/// `UNUserNotificationCenter` as a `RestAlertScheduler`, and the foreground delegate. Which alert
/// should be pending, and which mechanism buzzes, are decided by `RestAlerts` through
/// `WatchSession`, tested on a host with fakes; this adapter only talks to the system and can be
/// checked only on a watch.
///
/// One buzz per rest (F3-01b fix round 4, a): the app buzzes at its switch when it was in front
/// since before the deadline, and removes the system's request; a notification handed to the
/// delegate while the app is frontmost (wrist up, or wrist down and inactive) is presented with
/// sound unless the app has already buzzed for that rest. The session decides; this adapter only
/// talks to the system. It keeps no mutable state, so it is `Sendable`: the system calls the
/// delegate on its own threads.
final class RestNotifier: NSObject, RestAlertScheduler, UNUserNotificationCenterDelegate, Sendable {
    /// Called on the main actor with the outcome of each `schedule`: nil when the system accepted it.
    private let report: @MainActor @Sendable (RestAlertRequest, String?) -> Void
    /// Called on the main actor when a rest notification is handed to the app in front.
    private let decide: @MainActor @Sendable (RestKey?) -> Set<ForegroundPresentation>

    init(
        report: @escaping @MainActor @Sendable (RestAlertRequest, String?) -> Void,
        decide: @escaping @MainActor @Sendable (RestKey?) -> Set<ForegroundPresentation>
    ) {
        self.report = report
        self.decide = decide
        super.init()
    }

    // MARK: RestAlertScheduler

    func schedule(_ request: RestAlertRequest) {
        let alert = request.alert
        let content = UNMutableNotificationContent()
        content.title = "Rest over"
        content.body = "Time for your next set."
        content.sound = .default
        // Time-sensitive needs an extra entitlement, so the default level is used.
        content.interruptionLevel = .active
        var info: [AnyHashable: Any] = [RestAlerts.deadlineKey: NSNumber(value: alert.fireAtMs)]
        if let attemptID = alert.attemptID {
            info[RestAlerts.attemptKey] = attemptID.uuidString
        }
        content.userInfo = info
        // An absolute date from the stored deadline, not an interval from now.
        let fireAt = Date(timeIntervalSince1970: Double(alert.fireAtMs) / 1000)
        let parts = Calendar.current.dateComponents(
            [.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second, .nanosecond], from: fireAt)
        // F3-07a fix round 2 (N1): an announcement for a rest whose end has passed goes at once.
        let trigger: UNNotificationTrigger? =
            alert.immediate ? nil : UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        // The same identifier replaces a pending request, so there is never more than one.
        let notification = UNNotificationRequest(identifier: alert.identifier, content: content, trigger: trigger)
        let report = self.report
        UNUserNotificationCenter.current().add(notification) { error in
            let failure = error?.localizedDescription
            Task { @MainActor in report(request, failure) }
        }
    }

    func cancel(identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    // MARK: Reading what the system holds

    func pendingRestAlerts() async -> [ScheduledRestAlert] {
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        return requests.map { request -> ScheduledRestAlert in
            let info = request.content.userInfo
            let deadline = (info[RestAlerts.deadlineKey] as? NSNumber)?.int64Value ?? -1
            let attemptID = (info[RestAlerts.attemptKey] as? String).flatMap { text -> UUID? in UUID(uuidString: text) }
            return ScheduledRestAlert(identifier: request.identifier, fireAtMs: deadline, attemptID: attemptID)
        }
    }

    /// Reads the current setting without asking.
    func currentPermission() async -> NotificationPermission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        default: return .granted
        }
    }

    /// Asks the person. The system shows the question only once. The app reads the setting again
    /// afterwards rather than trusting this answer, so reads stay in order.
    func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    // MARK: UNUserNotificationCenterDelegate

    /// A notification handed to the app while it is frontmost, wrist up or wrist down (scene
    /// inactive): the session decides, by the rest it carries (fix round 4, a).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        var rest: RestKey?
        if request.identifier == RestAlerts.identifier || request.identifier == RestAlerts.nowIdentifier {
            let info = request.content.userInfo
            let deadline = (info[RestAlerts.deadlineKey] as? NSNumber)?.int64Value
            let attemptID = (info[RestAlerts.attemptKey] as? String).flatMap { text -> UUID? in UUID(uuidString: text) }
            if let deadline, let attemptID {
                rest = RestKey(attemptID: attemptID, deadlineMs: deadline)
            }
        }
        let chosen = await decide(rest)
        var options: UNNotificationPresentationOptions = []
        for presentation in chosen {
            switch presentation {
            case .sound: options.insert(.sound)
            case .banner: options.insert(.banner)
            case .list: options.insert(.list)
            }
        }
        return options
    }
}

/// One rest key kept in `UserDefaults`: the last rest the person skipped (`skippedRest`), so a
/// relaunch neither buzzes it nor brings it back to the front. Used on the main actor only.
final class RestKeyDefaults: SkippedRestStore {
    private let key: String
    private let defaults = UserDefaults.standard

    init(key: String) {
        self.key = key
    }

    func load() -> RestKey? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(RestKey.self, from: data)
    }

    func save(_ rest: RestKey) {
        if let data = try? JSONEncoder().encode(rest) {
            defaults.set(data, forKey: key)
        }
    }
}

/// Fix round 5 (c): the rests something buzzed for, the newest `RestAlerts.claimLimit`, kept in
/// `UserDefaults` (`claimedRests`), so a relaunch never buzzes one again and a stale callback
/// cannot push out a newer claim. Used on the main actor only.
final class ClaimedRestDefaults: BuzzedRestStore {
    private static let key = "claimedRests"
    private let defaults = UserDefaults.standard

    func load() -> [RestKey] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([RestKey].self, from: data)) ?? []
    }

    func save(_ rests: [RestKey]) {
        if let data = try? JSONEncoder().encode(rests) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

/// F3-07a fix round 4 (1): when a workout session took the rest buzz, kept in `UserDefaults`
/// (`sessionOwnsBuzzSinceMs`), so a relaunch can tell a rest that came due while no process
/// owned it; fix round 5 (3): and the rest waiting to be announced. Used on the main actor only.
final class SessionOwnershipDefaults: SessionOwnershipStore {
    private static let key = "sessionOwnsBuzzSinceMs"
    private let defaults = UserDefaults.standard

    func load() -> Int64? {
        guard let number = defaults.object(forKey: Self.key) as? NSNumber else { return nil }
        return number.int64Value
    }

    func save(_ sinceMs: Int64?) {
        if let sinceMs {
            defaults.set(NSNumber(value: sinceMs), forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }

    /// Fix round 5 (3): the rest waiting to be announced (`unownedRest`).
    private static let unownedKey = "unownedRest"

    func loadUnowned() -> RestKey? {
        guard let data = defaults.data(forKey: Self.unownedKey) else { return nil }
        return try? JSONDecoder().decode(RestKey.self, from: data)
    }

    func saveUnowned(_ rest: RestKey?) {
        if let rest, let data = try? JSONEncoder().encode(rest) {
            defaults.set(data, forKey: Self.unownedKey)
        } else {
            defaults.removeObject(forKey: Self.unownedKey)
        }
    }
}
