import Foundation
import HealthKit
import SwiftUI
import TrainingSession
import TrainingStore
import TrainingSync

/// F3-07b, `Start on watch`. `PhoneStartAsk` (package, host-tested) decides what is shown and when
/// a request is made. This class passes it the taps, the clock and the store, sends the request
/// over the link and asks the system to open the watch app. That the app opened, or that a message
/// was sent, is never shown as a start.
@MainActor
final class PhoneStartModel: ObservableObject {
    static let shared = PhoneStartModel()

    @Published private(set) var ask = PhoneStartAsk()
    /// How the system's last opening of the watch app went, for Diagnostics: an error's domain and
    /// code, no health data. Also says when a request could not be stored, so none was sent.
    @Published private(set) var lastOpen: String?

    private let healthStore = HKHealthStore()
    private var waitTask: Task<Void, Never>?

    private init() {
        ProbeModel.shared.addListener { [weak self] in self?.storeChanged() }
    }

    /// `Start on watch` or `Try again`.
    func start(_ plannedSessionID: UUID) {
        guard let store = ProbeModel.shared.store else { return }
        var next = ask
        let made: StartRequest?
        do {
            made = try next.begin(
                plannedSessionID: plannedSessionID, store: store, wallMs: WallClock.nowMs(),
                monotonicMs: MonotonicClock.nowMs())
        } catch {
            lastOpen = "request not stored, nothing sent"
            PhoneModel.shared.play([.noAnswer])
            return
        }
        guard let request = made else { return }
        ask = next
        ProbeModel.shared.askToStart(request)
        openWatchApp()
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            // A live message can fail while the watch app is still opening, so it is sent again
            // during the wait; the watch answers a request once.
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(PhoneStartAsk.answerMs / 5 + 10))
                guard !Task.isCancelled else { return }
                ProbeModel.shared.offerPending()
            }
            self?.checkAnswer()
        }
    }

    /// The app came to the front.
    func cameToFront() {
        ask.cameToFront(monotonicMs: MonotonicClock.nowMs())
        checkAnswer()
    }

    private func checkAnswer() {
        storeChanged()
        if ask.checkAnswer(monotonicMs: MonotonicClock.nowMs()) {
            PhoneModel.shared.play([.noAnswer])
        }
    }

    private func storeChanged() {
        guard ask.phase != .ready, let store = ProbeModel.shared.store else { return }
        var next = ask
        let seen = (try? next.settle(with: store)) ?? false
        if next != ask { ask = next }
        if seen {
            waitTask?.cancel()
            ProbeModel.shared.withdrawStartRequest()
        }
    }

    /// Asks the system to launch or wake the watch app. The configuration names a strength workout
    /// indoors, as the watch's own session does; the watch only opens on it.
    private func openWatchApp() {
        guard HKHealthStore.isHealthDataAvailable() else {
            lastOpen = "Health is not available"
            return
        }
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        healthStore.startWatchApp(with: configuration) { success, error in
            let result: String
            if let error {
                let failure = error as NSError
                result = "\(failure.domain) \(failure.code)"
            } else {
                result = success ? "opened" : "not opened"
            }
            Task { @MainActor in PhoneStartModel.shared.lastOpen = result }
        }
    }
}

/// The next-up card's one button: green `Start on watch`, `Starting on watch…` with a spinner, or
/// grey `Try again`.
struct StartOnWatchView: View {
    let button: PhoneStartButton
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.space8) {
                if button.isAsking {
                    ProgressView()
                } else {
                    Image(systemName: "applewatch")
                }
                Text(button.title)
            }
            .font(Theme.button)
            .foregroundStyle(label)
            .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
            .background(
                button.isProminent ? Theme.saved : Theme.raised,
                in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!button.isEnabled)
        .accessibilityLabel(button.title)
    }

    private var label: Color {
        if button.isProminent { return .black }
        return button.isEnabled ? Theme.suggested : Theme.offLabel
    }
}
