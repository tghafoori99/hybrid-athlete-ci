import SwiftUI
import TrainingSession
import TrainingStore
import UIKit

/// P6 Settings: the watch link as the phone sees it, Health (the watch's access and the runs), and
/// About with Diagnostics. F3-05: backup and restore under `YOUR DATA`.
struct SettingsView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel

    var body: some View {
        List {
            if let read = model.read {
                let facts = PhoneWatchFacts.make(read, link: model.link, clock: model.clock)
                Section {
                    LabeledContent("Link", value: facts.link)
                    LabeledContent("Last received", value: facts.lastReceived)
                    LabeledContent("Waiting to arrive", value: facts.waitingToArrive)
                } header: {
                    PlanHeader(text: "Watch")
                }
                .listRowBackground(Theme.surface)
            }
            Section {
                // F3-07b: as the watch last reported it.
                if let read = model.read {
                    LabeledContent(
                        "Workouts and heart rate",
                        value: PhoneWatchFacts.make(read, link: model.link, clock: model.clock).healthAccess)
                }
                RunsSettingsRow(model: RunsModel.shared, clock: model.clock)
            } header: {
                PlanHeader(text: "Health")
            }
            .listRowBackground(Theme.surface)
            BackupSection(model: BackupModel.shared, clock: model.clock)
            Section {
                LabeledContent("Version", value: probe.snapshot.build)
                NavigationLink("Diagnostics") { DiagnosticsView(model: model, probe: probe) }
            } header: {
                PlanHeader(text: "About")
            } footer: {
                Text("Warm-up rest is set on the watch.")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(BackupSheets(model: BackupModel.shared, clock: model.clock))
    }
}

/// P6 Diagnostics: the facts the F1 diagnostic screen showed, grouped This phone and Link, with
/// Send a test ping and Copy diagnostics (plain text, no health data).
struct DiagnosticsView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @State private var copied = false
    /// F3-07c fix round 1 (9): read again every second while this screen is visible.
    @State private var flush: StoreFlushStatus? = nil

    private struct Fact {
        let label: String
        let value: String
        var failed = false
    }

    var body: some View {
        let state = probe.snapshot
        let refused = model.read?.sync.refusedCount ?? 0
        List {
            if refused > 0 {
                Section {
                    BannerView(
                        title: "\(refused) \(refused == 1 ? "update is" : "updates are") blocked",
                        detail: "This phone refused an update from the watch. The watch keeps it; nothing here changed.",
                        failed: true,
                        accessibilityText: "\(refused) blocked, this phone refused an update from the watch")
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            if let problem = state.problem ?? model.problem {
                Section {
                    Text(problem).foregroundStyle(Theme.failed)
                }
                .listRowBackground(Theme.surface)
            }
            factSection("This phone", phoneFacts(state, flush: flush ?? probe.flushStatus))
            factSection("Link", linkFacts(state, refused: refused))
            Section {
                Button("Send a test ping") { probe.sendPing() }
                Button(copied ? "Copied" : "Copy diagnostics") {
                    UIPasteboard.general.string = text(state, refused: refused)
                    copied = true
                }
            }
            .listRowBackground(Theme.surface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {
                flush = probe.flushStatus
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func factSection(_ title: String, _ facts: [Fact]) -> some View {
        Section {
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                LabeledContent {
                    Text(fact.value)
                        .foregroundStyle(fact.failed ? Theme.failed : Theme.quiet)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Text(fact.label)
                }
            }
        } header: {
            PlanHeader(text: title)
        }
        .listRowBackground(Theme.surface)
    }

    private func phoneFacts(_ state: ProbeModel.Snapshot, flush: StoreFlushStatus?) -> [Fact] {
        var facts = [Fact(label: "Build", value: state.build)]
        if let identity = state.identity {
            facts.append(Fact(
                label: "This \(identity.role.rawValue)",
                value: "\(short(identity.installationID)) · epoch \(short(identity.databaseEpoch))"))
        }
        if let launches = state.launches {
            facts.append(Fact(label: "Launches", value: "\(launches.launchCount) · builds \(launches.builds.joined(separator: ", "))"))
            facts.append(Fact(label: "Schema", value: launches.appliedMigrations.last ?? "none"))
        }
        if let durability = state.durability {
            facts.append(Fact(
                label: "Store",
                value: "\(durability.journalMode) · sync \(durability.synchronous) · fullfsync \(durability.fullFsync) · SQLite \(durability.sqliteVersion)"))
        }
        if let commit = state.lastCommitMs {
            facts.append(Fact(label: "Last commit", value: String(format: "%.1f ms", commit)))
        }
        if let flush {
            facts.append(Fact(label: "Last flush", value: flush.line, failed: flush.failures > 0))
        }
        return facts
    }

    private func linkFacts(_ state: ProbeModel.Snapshot, refused: Int64) -> [Fact] {
        var facts = [
            Fact(label: "Link", value: "\(state.link.activation) · \(state.link.reachable ? "reachable" : "not reachable")"),
            Fact(label: "Counterpart", value: state.link.counterpart),
        ]
        if let probe = state.probe {
            facts.append(Fact(label: "Pings", value: "\(probe.acknowledged) of \(probe.sent) acknowledged"))
            facts.append(Fact(label: "Received", value: "\(probe.received)"))
            if let roundTrip = probe.lastRoundTripMs {
                facts.append(Fact(label: "Last round trip", value: "\(roundTrip) ms"))
            }
            if let peer = probe.peerInstallationID, let epoch = probe.peerEpoch {
                facts.append(Fact(label: "Acknowledged by", value: "\(short(peer)) · epoch \(short(epoch))"))
            }
        }
        if let pending = state.pendingOperations, let blocked = state.blockedOperations {
            facts.append(Fact(label: "Workout operations", value: "\(pending) pending · \(blocked) blocked", failed: blocked > 0))
        }
        if let sync = model.read?.sync {
            facts.append(Fact(
                label: "Updates from the watch",
                value: "\(sync.missingCount) missing · \(sync.deferredCount) waiting · \(refused) refused",
                failed: refused > 0))
        }
        // F3-07c (R5): why, for the last five.
        for update in state.lastRefused {
            facts.append(Fact(label: "Refused", value: update.line(time: ProbeModel.dayAndTime), failed: true))
        }
        if let opened = PhoneStartModel.shared.lastOpen {
            facts.append(Fact(label: "Open watch app", value: opened))
        }
        if let error = state.link.lastError {
            facts.append(Fact(
                label: "Last link error",
                value: state.link.lastErrorAtMs.map { "\(error) · at \(time($0))" } ?? error, failed: true))
        }
        return facts
    }

    /// Plain text of the facts on screen. No health data and no workout numbers.
    private func text(_ state: ProbeModel.Snapshot, refused: Int64) -> String {
        var lines = ["Hybrid Athlete diagnostics (phone)"]
        for (title, facts) in [("This phone", phoneFacts(state, flush: probe.flushStatus)), ("Link", linkFacts(state, refused: refused))] {
            lines.append("")
            lines.append(title)
            for fact in facts { lines.append("\(fact.label): \(fact.value)") }
        }
        return lines.joined(separator: "\n")
    }

    private func time(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .standard)
    }

    private func short(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }
}
