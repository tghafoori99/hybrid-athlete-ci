import SwiftUI
import TrainingCoach
import TrainingSession
import TrainingStore
import UIKit

/// P6 Settings, design v2 S11 (`docs/design/screens-v2.md` section 6): the Watch and Health tiles, the Runs and Coach
/// rows, `YOUR DATA` (F3-05: backup and restore) with `Typical effort` under it (UI2-5, D-V2-01), and About with
/// Diagnostics. The tiles need the store; the rest is there also when it did not open, a restore then being the way back.
struct SettingsView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var probe: ProbeModel
    @ObservedObject private var runs = RunsModel.shared
    @ObservedObject private var typical = TypicalEffortModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space16) {
                if let read = model.read {
                    // F3-07b: Health as the watch last reported it.
                    tiles(PhoneWatchFacts.make(read, link: model.link, clock: model.clock))
                }
                SettingsGroup {
                    NavigationLink { RunsSettingsView(model: runs, clock: model.clock) } label: { runsLine }
                        .buttonStyle(.plain)
                    if let coach = CoachModel.shared {
                        SettingsDivider()
                        NavigationLink { CoachTabView(coach: coach) } label: { CoachSettingsLine(coach: coach) }
                            .buttonStyle(.plain)
                    }
                }
                VStack(alignment: .leading, spacing: Theme.space8) {
                    BackupSection(model: BackupModel.shared, clock: model.clock)
                    SettingsGroup {
                        NavigationLink { TypicalEffortView(model: typical) } label: {
                            SettingsLine(
                                symbol: "speedometer", fill: Theme.raised, ink: Theme.yours,
                                title: TypicalEffortText.title, detail: nil
                            ) {
                                Text(typical.efforts.map { efforts in PhoneTypicalEffort.make(efforts).summary }
                                    ?? TypicalEffortText.couldNotRead)
                                    .font(Theme.supporting)
                                    .foregroundStyle(typical.efforts == nil ? Theme.failed : Theme.quiet)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                about
            }
            .padding(.horizontal, Theme.sideMargin)
            .padding(.bottom, Theme.space24)
        }
        .background(Theme.ground)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(BackupSheets(model: BackupModel.shared, clock: model.clock))
        .onAppear { typical.refresh() }
    }

    // MARK: Tiles

    private func tiles(_ facts: PhoneWatchFacts) -> some View {
        HStack(alignment: .top, spacing: Theme.space8 + 2) {
            SettingsTile(
                caption: "Watch", accessibilityCaption: "Watch link",
                icon: { Image(systemName: "applewatch").foregroundStyle(Theme.quiet) },
                value: facts.link,
                lines: ["Last received \(facts.lastReceived)", "Waiting to arrive: \(facts.waitingToArrive)"])
            SettingsTile(
                caption: "Health", accessibilityCaption: "Health",
                icon: { Image(systemName: "heart.fill").foregroundStyle(Theme.pulse) },
                value: facts.healthAccess, lines: ["Workouts and heart rate"])
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Rows

    /// Runs from Health: as built, with the count to check in Caution.
    private var runsLine: some View {
        let facts = runs.runs.map { runs in PhoneRunFacts.make(runs, clock: model.clock) }
        return SettingsLine(
            symbol: "figure.run", fill: Theme.running, ink: Theme.runningInk, title: "Runs",
            detail: facts?.rowDetail ?? "Could not read"
        ) {
            if let facts {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(facts.count)
                        .font(Theme.setValue)
                        .foregroundStyle(Theme.yours)
                    if let check = PhoneSettingsText.toCheck(facts.toCheck) {
                        Text(check)
                            .font(Theme.footnote.weight(.semibold))
                            .foregroundStyle(Theme.caution)
                    }
                }
            }
        }
    }

    // MARK: About

    private var about: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Caption(text: "About")
                .padding(.leading, Theme.space4)
            SettingsGroup {
                HStack {
                    Text("Version").font(Theme.row).foregroundStyle(Theme.yours)
                    Spacer(minLength: Theme.space8)
                    Text(probe.snapshot.build).font(Theme.row).foregroundStyle(Theme.quiet)
                }
                .padding(.horizontal, Theme.space12 + 2)
                .frame(minHeight: Theme.rowHeight)
                .accessibilityElement(children: .combine)
                SettingsDivider()
                NavigationLink { DiagnosticsView(model: model, probe: probe) } label: {
                    HStack {
                        Text("Diagnostics").font(Theme.row).foregroundStyle(Theme.yours)
                        Spacer(minLength: Theme.space8)
                        Image(systemName: "chevron.right")
                            .font(Theme.footnote.weight(.semibold))
                            .foregroundStyle(Theme.quiet)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, Theme.space12 + 2)
                    .frame(minHeight: Theme.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text("Warm-up rest is set on the watch.")
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
                .padding(.leading, Theme.space4)
        }
    }
}

/// The Coach row: the set-up in a few words, read again when Settings appears.
private struct CoachSettingsLine: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        SettingsLine(
            symbol: "bubble.left.and.bubble.right", fill: Theme.suggestionFill, ink: Theme.suggestionAction,
            title: "Coach", detail: CoachText.settingsLine(coach.screen.access)
        ) { EmptyView() }
            .onAppear { coach.refresh() }
    }
}

// MARK: Parts of Settings

/// A Surface card holding rows, with a separator between them.
struct SettingsGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(Theme.raised)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// One row that opens a screen: a glyph in a circle, the title and a second line, what it holds on the right, and a
/// chevron. At least 56 pt high; read as one element.
struct SettingsLine<Trailing: View>: View {
    let symbol: String
    let fill: Color
    let ink: Color
    let title: String
    let detail: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: Theme.space12) {
            Image(systemName: symbol)
                .font(.footnote.weight(.bold))
                .foregroundStyle(ink)
                .frame(width: 30, height: 30)
                .background(fill, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                if let detail {
                    Text(detail)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.space8)
            trailing
            Image(systemName: "chevron.right")
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(Theme.quiet)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.space12 + 2)
        .padding(.vertical, Theme.space8)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A tile of the top row: a caption with its glyph, the state, and a line or two under it. Read as one element.
private struct SettingsTile<Icon: View>: View {
    let caption: String
    let accessibilityCaption: String
    @ViewBuilder let icon: () -> Icon
    let value: String
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4 + 2) {
            HStack(spacing: Theme.space4 + 2) {
                icon()
                    .accessibilityHidden(true)
                Text(caption)
                    .textCase(.uppercase)
                    .foregroundStyle(Theme.quiet)
            }
            .font(Theme.sectionHeader)
            Text(value)
                .font(Theme.button)
                .foregroundStyle(Theme.yours)
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.space12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.buttonRadius + 2, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(accessibilityCaption), \(value). \(lines.joined(separator: ". "))")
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
                // UI2-5: design v2, the same two actions with a glyph each.
                Button { probe.sendPing() } label: {
                    Label("Send a test ping", systemImage: "dot.radiowaves.left.and.right")
                }
                Button {
                    UIPasteboard.general.string = text(state, refused: refused)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy diagnostics", systemImage: copied ? "checkmark" : "doc.on.doc")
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
