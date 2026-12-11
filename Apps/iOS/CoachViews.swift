import SwiftUI
import TrainingCoach
import TrainingSession
import TrainingStore

// F5-04a: the Coach tab. Set-up first, one step at a time; then a question, its answer, and a change to look at. Every
// word and rule is the package's. UI2-5, design v2 S09: the title with the monthly meter as a pill and More; the last
// exchange, the question as a bubble on the right and the answer as a card; at the bottom the summaries row, the
// example chips and the field with its round Ask button. The set-up steps keep their order and words, as cards. Nothing
// here changes what the coach may read or send: that is CoachGate's, its tools' and the consent's.

struct CoachTabView: View {
    @ObservedObject var coach: CoachModel
    @State private var asksToTurnOff = false
    @State private var entersKey = false
    @State private var review: CoachProposal? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space16) {
                switch coach.screen.access.step {
                case .consent: CoachConsentCards(coach: coach)
                case .key: CoachKeyCard(coach: coach, saved: {})
                case .limit: CoachLimitCard(coach: coach)
                case .ready:
                    if entersKey { CoachKeyCard(coach: coach, saved: { entersKey = false }) }
                    if let exchange = coach.screen.exchange {
                        CoachExchangeView(
                            exchange: exchange, proposal: coach.screen.proposal, open: { proposal in review = proposal })
                    }
                case .notRead:
                    Card {
                        Button(CoachText.notRead) { coach.refresh() }
                            .foregroundStyle(Theme.failed)
                            .frame(minHeight: Theme.minimumTarget)
                    }
                }
            }
            .padding(.horizontal, Theme.sideMargin)
            .padding(.vertical, Theme.space12)
        }
        .scrollDismissesKeyboard(.immediately)
        .background(Theme.ground)
        .safeAreaInset(edge: .bottom) {
            if coach.screen.access.step == .ready { CoachAskBar(coach: coach) }
        }
        .navigationTitle("Coach")
        .toolbar {
            if coach.screen.access.step == .ready {
                ToolbarItem(placement: .topBarTrailing) { meter }
            }
            if coach.screen.access.canTurnOff {
                ToolbarItem(placement: .topBarTrailing) { menu }
            }
        }
        .confirmationDialog(CoachText.turnOffQuestion, isPresented: $asksToTurnOff, titleVisibility: .visible) {
            Button(CoachText.turnOff, role: .destructive) {
                entersKey = false
                coach.turnOff()
            }
        } message: {
            Text(CoachText.turnOffMeaning)
        }
        .sheet(item: $review) { proposal in
            CoachReviewView(coach: coach, proposal: proposal)
                .interactiveDismissDisabled()
        }
        // While the summaries screen is on top, it shows a refusal itself: one alert, on the screen that is seen.
        .refusal(coach.showsSummaries ? .constant(nil) : $coach.problem)
        .onAppear { coach.refresh() }
    }

    /// The monthly meter as a pill: what this month cost against the limit. A tap changes the limit, as the limit's row
    /// did.
    private var meter: some View {
        Menu {
            Section(CoachText.limit) {
                ForEach(CoachMoney.limits, id: \.self) { limit in
                    // The chosen one has a tick, as the limit's row showed it.
                    Button { coach.setLimit(limit) } label: {
                        if limit == coach.screen.access.limit {
                            Label(limit.text, systemImage: "checkmark")
                        } else {
                            Text(limit.text)
                        }
                    }
                }
            }
        } label: {
            Text(CoachText.meter(coach.screen.access))
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(Theme.quiet)
                .lineLimit(1)
                .padding(.horizontal, Theme.space8 + 2)
                .padding(.vertical, Theme.space4 + 2)
                .background(Theme.surface, in: Capsule())
        }
        .accessibilityLabel("\(CoachText.limit), \(coach.screen.access.limit?.text ?? PhoneText.dash)")
        .accessibilityValue(CoachText.meter(coach.screen.access))
    }

    private var menu: some View {
        Menu {
            if coach.screen.access.step == .ready {
                Button(CoachText.newKey, systemImage: "key") { entersKey = true }
            }
            Button(CoachText.turnOff, systemImage: "power", role: .destructive) { asksToTurnOff = true }
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel("More")
        }
    }
}

// MARK: Set-up

/// Who gets it, what goes, what never goes, and one `Allow`, which writes the consent: green.
private struct CoachConsentCards: View {
    let coach: CoachModel

    var body: some View {
        Card {
            Label(CoachText.recipient(coach.screen.provider), systemImage: "paperplane")
                .font(Theme.button)
                .foregroundStyle(Theme.yours)
        }
        CoachItemsCard(
            title: CoachText.sentTitle, items: CoachText.sent, symbol: "arrow.up.circle", tint: Theme.caution,
            note: CoachText.hint)
        CoachItemsCard(title: CoachText.neverTitle, items: CoachText.never, symbol: "lock", tint: Theme.quiet, note: nil)
        Button { coach.allow() } label: { WriteButtonLabel(title: CoachText.allow) }
            .buttonStyle(.plain)
    }
}

/// A list under a heading in words, not only icons, and a note under it.
private struct CoachItemsCard: View {
    let title: String
    let items: [String]
    let symbol: String
    let tint: Color
    let note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Caption(text: title)
                .padding(.leading, Theme.space4)
            Card {
                ForEach(items, id: \.self) { item in
                    Label {
                        Text(item).foregroundStyle(Theme.yours)
                    } icon: {
                        Image(systemName: symbol).foregroundStyle(tint)
                    }
                    .font(Theme.row)
                }
            }
            if let note {
                Text(note)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .padding(.leading, Theme.space4)
            }
        }
    }
}

/// The key goes from here to the Keychain. The field is emptied at every tap, when it goes away, and when the app does.
private struct CoachKeyCard: View {
    let coach: CoachModel
    let saved: @MainActor () -> Void
    @State private var typed = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Caption(text: CoachText.key)
                .padding(.leading, Theme.space4)
            Card {
                SecureField(CoachText.key, text: $typed)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(Theme.space12)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .onDisappear { typed = "" }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .background { typed = "" }
                    }
                Button {
                    let isSaved = coach.saveKey(typed)
                    typed = ""
                    if isSaved { saved() }
                } label: {
                    WriteButtonLabel(title: "Save", isEnabled: !typed.isEmpty)
                }
                .buttonStyle(.plain)
                .disabled(typed.isEmpty)
            }
            Text(CoachText.keyMeaning(coach.screen.provider))
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
                .padding(.leading, Theme.space4)
        }
    }
}

/// The limit step: the monthly limit to choose, and what it means.
private struct CoachLimitCard: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Card {
                Menu {
                    ForEach(CoachMoney.limits, id: \.self) { limit in
                        Button(limit.text) { coach.setLimit(limit) }
                    }
                } label: {
                    HStack(spacing: Theme.space8) {
                        Text(CoachText.limit)
                            .font(Theme.row)
                            .foregroundStyle(Theme.yours)
                        Spacer(minLength: Theme.space8)
                        Text(coach.screen.access.limit?.text ?? PhoneText.dash)
                            .font(Theme.row)
                            .foregroundStyle(Theme.quiet)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(Theme.footnote)
                            .foregroundStyle(Theme.quiet)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: Theme.minimumTarget)
                    .contentShape(Rectangle())
                }
            }
            Text(CoachText.budget(coach.screen.access))
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
                .padding(.leading, Theme.space4)
        }
    }
}

/// F5-04c: the second consent, under the first. One switch, off by default, then what is sent and what never is.
/// Opened from the summaries row.
private struct CoachSummariesView: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(
                    get: { coach.screen.access.summaries == .on },
                    set: { isOn in coach.setSummaries(isOn) })
                ) {
                    Label(CoachText.summariesTitle, systemImage: "figure.run")
                }
                if coach.screen.access.summaries == .notStopped {
                    Button(CoachText.notTurnedOff) { coach.setSummaries(false) }.foregroundStyle(Theme.failed)
                }
            } footer: {
                Text(CoachText.summariesNote).font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
            items(CoachText.summariesSentTitle, CoachText.summariesSent, "arrow.up.circle", Theme.caution)
            items(CoachText.summariesNeverTitle, CoachText.summariesNever, "lock", Theme.quiet)
        }
        .planList()
        .navigationTitle(CoachText.summariesTitle)
        .navigationBarTitleDisplayMode(.inline)
        // UI2-5 fix round 1: a grant or a revocation that was not kept says so here, where the switch is.
        .refusal($coach.problem)
        .onAppear {
            coach.showsSummaries = true
            coach.refresh()
        }
        .onDisappear { coach.showsSummaries = false }
    }

    /// Under a heading in words, not only icons.
    private func items(_ title: String, _ items: [String], _ symbol: String, _ tint: Color) -> some View {
        Section {
            ForEach(items, id: \.self) { item in
                Label {
                    Text(item).foregroundStyle(Theme.yours)
                } icon: {
                    Image(systemName: symbol).foregroundStyle(tint)
                }
            }
        } header: {
            PlanHeader(text: title)
        }
        .listRowBackground(Theme.surface)
    }
}

// MARK: Asking

/// At the bottom of the tab: the summaries row (its state and what it sends), the example chips, the caution for the
/// question in the field, and the field with its round Ask button; while a question is answered, Stop.
private struct CoachAskBar: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            if coach.screen.access.summaries != .hidden { CoachSummariesSection(coach: coach) }
            if !coach.screen.examples.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.space8) {
                        ForEach(coach.screen.examples, id: \.self) { example in
                            Button { coach.screen.question = example } label: {
                                Text(example)
                                    .font(Theme.supporting.weight(.medium))
                                    .foregroundStyle(Theme.yours)
                                    .padding(.horizontal, Theme.space12)
                                    .frame(minHeight: Theme.minimumTarget)
                                    .overlay { Capsule().strokeBorder(Theme.separator, lineWidth: 1) }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if let caution = coach.screen.caution { CoachCautionLabel(text: caution) }
            if coach.screen.isAsking {
                HStack(spacing: Theme.space12) {
                    ProgressView()
                    Text(CoachText.thinking).font(Theme.supporting).foregroundStyle(Theme.quiet)
                    Spacer(minLength: 0)
                    Button(CoachText.stop, systemImage: "stop.circle") { coach.stop() }
                        .buttonStyle(.borderless)
                        .frame(minHeight: Theme.minimumTarget)
                }
            }
            HStack(alignment: .bottom, spacing: Theme.space8) {
                TextField(CoachText.prompt, text: $coach.screen.question, axis: .vertical)
                    .lineLimit(1...6)
                    .disabled(coach.screen.isAsking)
                    .accessibilityLabel(CoachText.prompt)
                    .padding(.horizontal, Theme.space16)
                    .padding(.vertical, Theme.space12)
                    .frame(minHeight: 46)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 23, style: .continuous))
                Button { coach.ask() } label: {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.bold))
                        .foregroundStyle(coach.screen.canAsk ? Theme.ground : Theme.offLabel)
                        .frame(width: 46, height: 46)
                        .background(coach.screen.canAsk ? Theme.suggested : Theme.raised, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!coach.screen.canAsk)
                .accessibilityLabel(CoachText.ask)
            }
        }
        .padding(.horizontal, Theme.sideMargin)
        .padding(.vertical, Theme.space8)
        .background(Theme.ground)
    }
}

/// F5-04c: the summaries row, only where the switch is offered: its state and what it sends, opening the second
/// consent.
private struct CoachSummariesSection: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        if let line = CoachText.summariesLine(coach.screen.access.summaries) {
            NavigationLink { CoachSummariesView(coach: coach) } label: { row(line) }
                .buttonStyle(.plain)
        }
    }

    private func row(_ line: String) -> some View {
        HStack(spacing: Theme.space8 + 2) {
            Image(systemName: "figure.run")
                .font(.footnote.weight(.bold))
                .foregroundStyle(Theme.running)
                .frame(width: 28, height: 28)
                .background(Theme.runningInk, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(CoachText.summariesTitle)
                    .font(Theme.supporting.weight(.semibold))
                    .foregroundStyle(Theme.yours)
                Text(line)
                    .font(.caption)
                    .foregroundStyle(coach.screen.access.summaries == .notStopped ? Theme.failed : Theme.quiet)
            }
            Spacer(minLength: Theme.space8)
            Image(systemName: "chevron.right")
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(Theme.quiet)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.space12)
        .padding(.vertical, Theme.space8 + 2)
        .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct CoachCautionLabel: View {
    let text: String

    var body: some View {
        Label {
            Text(text).foregroundStyle(Theme.yours)
        } icon: {
            Image(systemName: "cross.case").foregroundStyle(Theme.caution)
        }
        .font(Theme.supporting)
    }
}

/// The question as a bubble on the right, the caution if it needs one, then the answer card: the AI's words in Quiet,
/// facts from the records bold and white, and the suggestion strip when the answer proposes a change. Under it the
/// notice. While the question is answered only the bubble is there.
private struct CoachExchangeView: View {
    let exchange: CoachExchange
    /// Nil when there is nothing to approve now.
    let proposal: CoachProposal?
    let open: @MainActor (CoachProposal) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space12) {
            HStack {
                Spacer(minLength: Theme.space24 * 2)
                Text(exchange.question)
                    .font(Theme.row)
                    .foregroundStyle(Theme.yours)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.space12 + 2)
                    .padding(.vertical, Theme.space8 + 2)
                    .background(
                        Theme.raised,
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 18, bottomLeadingRadius: 18, bottomTrailingRadius: 4, topTrailingRadius: 18,
                            style: .continuous))
            }
            if let caution = exchange.caution { CoachCautionLabel(text: caution) }
            if let reply = exchange.reply {
                VStack(alignment: .leading, spacing: Theme.space8 + 2) {
                    if let note = reply.note {
                        Label(note, systemImage: "exclamationmark.triangle")
                            .font(Theme.supporting)
                            .foregroundStyle(Theme.caution)
                    }
                    if !reply.parts.isEmpty { CoachAnswerText(reply: reply) }
                    if let proposal {
                        SuggestionStrip(question: proposal.change.question, title: CoachText.review) { open(proposal) }
                    }
                    if reply.isApproved {
                        Label(CoachText.approved, systemImage: "checkmark.circle.fill")
                            .font(Theme.supporting.weight(.semibold))
                            .foregroundStyle(Theme.saved)
                    }
                }
                .padding(Theme.space12 + 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Theme.surface,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: 18, bottomLeadingRadius: 4, bottomTrailingRadius: 18, topTrailingRadius: 18,
                        style: .continuous))
                if !reply.parts.isEmpty {
                    Label(CoachText.notice, systemImage: "sparkles")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                        .padding(.leading, Theme.space4)
                }
            }
        }
    }
}

/// One text in which the AI's words are grey and a fact is bold. For VoiceOver each piece is an element of its own, whose
/// label says whose it is.
private struct CoachAnswerText: View {
    let reply: CoachShownReply

    var body: some View {
        reply.parts.reduce(Text(verbatim: "")) { (text: Text, part: CoachShownPart) -> Text in text + piece(part) }
            .font(Theme.row)
            .accessibilityChildren {
                VStack {
                    ForEach(Array(reply.spoken.enumerated()), id: \.offset) { _, part in
                        Text(verbatim: part.text)
                            .accessibilityLabel(part.voice.rawValue)
                            .accessibilityValue(part.text)
                    }
                }
            }
    }

    private func piece(_ part: CoachShownPart) -> Text {
        let text = Text(verbatim: part.text)
        switch part.voice {
        case .ai: return text.foregroundStyle(Theme.quiet)
        case .record: return text.bold().foregroundStyle(Theme.yours)
        case .app: return text.foregroundStyle(Theme.yours)
        }
    }
}

// MARK: The review

/// The layout of `SuggestionReviewView`, for a change the coach proposed. It is approved as it is, or not.
private struct CoachReviewView: View {
    @ObservedObject var coach: CoachModel
    let proposal: CoachProposal
    @State private var refusal: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(proposal.change.question).font(Theme.button).foregroundStyle(Theme.yours)
                }
                .listRowBackground(Theme.surface)
                Section {
                    ChangeRows(lines: proposal.change.lines, laterLines: [], workouts: proposal.change.workouts)
                }
                .listRowBackground(Theme.surface)
            }
            .planList()
            .safeAreaInset(edge: .bottom) {
                BlockBar(
                    title: CoachText.approve, color: Theme.saved, isEnabled: coach.screen.canApprove(proposal.id),
                    problem: refusal
                ) { approve() }
            }
            .navigationTitle(CoachText.review)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(SuggestionText.notNow) {
                        coach.decline()
                        dismiss()
                    }
                }
            }
        }
    }

    private func approve() {
        switch coach.approve(proposal.id) {
        case .approved: dismiss()
        case .refused(let reason): refusal = reason
        }
    }
}
