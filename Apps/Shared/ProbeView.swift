import SwiftUI
import TrainingStore

/// The F1 diagnostic screen, shared by the phone and the watch. It shows what the store and the
/// link report; it is not a product screen and holds no training data. The app's root handles
/// coming to the front, so this screen can be opened from the workout screens.
struct ProbeView: View {
    @ObservedObject var model: ProbeModel
    /// The watch's end-of-rest line (F3-01b fix round 3, b); nil on the phone.
    var restTick: (@MainActor () -> String)?
    /// The watch's workout session lines (F3-07a): state, start or error, recovery and the Health
    /// save. Never a heart-rate or energy value. Nil on the phone.
    var sessionLines: (@MainActor () -> [String])?

    var body: some View {
        let state = model.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Synthetic test build")
                    .font(.headline)

                Button("Send ping") { model.sendPing() }
                    .buttonStyle(.borderedProminent)

                if let problem = state.problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if let probe = state.probe {
                    row("Pings", "\(probe.acknowledged) of \(probe.sent) acknowledged")
                    row("Received", "\(probe.received)")
                    if let roundTrip = probe.lastRoundTripMs {
                        row("Last round trip", "\(roundTrip) ms")
                    }
                    if let peer = probe.peerInstallationID, let epoch = probe.peerEpoch {
                        row("Acknowledged by", "\(short(peer)) · epoch \(short(epoch))")
                    }
                }
                if let pending = state.pendingOperations, let blocked = state.blockedOperations {
                    row("Workout operations", "\(pending) pending · \(blocked) blocked")
                }
                ForEach(Array(state.lastBlocked.enumerated()), id: \.offset) { _, operation in
                    row("Blocked", operation.line(time: ProbeModel.dayAndTime))
                }
                if let count = state.setsReturned, let atMs = state.setsReturnedAtMs {
                    row("Returned by the phone", "\(count) · at \(time(atMs))")
                }
                if let commit = state.lastCommitMs {
                    row("Last commit", String(format: "%.1f ms", commit))
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    row("Last flush", model.flushStatus?.line ?? "none")
                }

                row("Link", "\(state.link.activation) · \(state.link.reachable ? "reachable" : "not reachable")")
                row("Counterpart", state.link.counterpart)
                if let error = state.link.lastError {
                    row("Last link error", state.link.lastErrorAtMs.map { "\(error) · at \(time($0))" } ?? error)
                }

                if let restTick {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        row("Rest tick", restTick())
                    }
                }
                if let sessionLines {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(sessionLines().enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.footnote)
                            }
                        }
                    }
                }

                row("Build", state.build)
                if let launches = state.launches {
                    row("Launches", "\(launches.launchCount) · builds \(launches.builds.joined(separator: ", "))")
                    row("Schema", launches.appliedMigrations.last ?? "none")
                }
                if let durability = state.durability {
                    row("Store", "\(durability.journalMode) · sync \(durability.synchronous) · fullfsync \(durability.fullFsync) · SQLite \(durability.sqliteVersion)")
                }
                if let identity = state.identity {
                    row("This \(identity.role.rawValue)", "\(short(identity.installationID)) · epoch \(short(identity.databaseEpoch))")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.footnote)
        }
    }

    private func time(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .standard)
    }

    private func short(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }
}
