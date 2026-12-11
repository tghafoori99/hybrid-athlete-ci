import SwiftUI
import TrainingCoach
import TrainingSession
import TrainingStore

// F5-04a: the Coach tab. Set-up first, one step at a time; then a question, its answer, and a change to look at. Every
// word and rule is the package's.

struct CoachTabView: View {
    @ObservedObject var coach: CoachModel
    @State private var asksToTurnOff = false
    @State private var entersKey = false
    @State private var review: CoachProposal? = nil

    var body: some View {
        List {
            switch coach.screen.access.step {
            case .consent: CoachConsentSections(coach: coach)
            case .key: CoachKeySection(coach: coach, saved: {})
            case .limit: CoachLimitSection(coach: coach)
            case .ready:
                if entersKey { CoachKeySection(coach: coach, saved: { entersKey = false }) }
                CoachQuestionSection(coach: coach)
                if let exchange = coach.screen.exchange {
                    CoachExchangeSection(
                        exchange: exchange, proposal: coach.screen.proposal, open: { proposal in review = proposal })
                }
                CoachLimitSection(coach: coach)
                if coach.screen.access.summaries != .hidden { CoachSummariesSection(coach: coach) }
            case .notRead:
                Section {
                    Button(CoachText.notRead) { coach.refresh() }.foregroundStyle(Theme.failed)
                }
                .listRowBackground(Theme.surface)
            }
        }
        .planList()
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("Coach")
        .toolbar {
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
        .refusal($coach.problem)
        .onAppear { coach.refresh() }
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

/// Who gets it, what goes, what never goes, and one `Allow`.
private struct CoachConsentSections: View {
    let coach: CoachModel

    var body: some View {
        Section {
            Label(CoachText.recipient(coach.screen.provider), systemImage: "paperplane")
                .font(Theme.button)
                .foregroundStyle(Theme.yours)
        }
        .listRowBackground(Theme.surface)
        list(CoachText.sentTitle, CoachText.sent, "arrow.up.circle", Theme.caution, note: CoachText.hint)
        list(CoachText.neverTitle, CoachText.never, "lock", Theme.quiet, note: nil)
        Section {
            Button { coach.allow() } label: {
                Text(CoachText.allow)
                    .font(Theme.button)
                    .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget)
            }
        }
        .listRowBackground(Theme.surface)
    }

    private func list(_ title: String, _ items: [String], _ symbol: String, _ tint: Color, note: String?) -> some View {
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
        } footer: {
            if let note { Text(note).font(Theme.footnote).foregroundStyle(Theme.quiet) }
        }
        .listRowBackground(Theme.surface)
    }
}

/// The key goes from here to the Keychain. The field is emptied at every tap, when it goes away, and when the app does.
private struct CoachKeySection: View {
    let coach: CoachModel
    let saved: @MainActor () -> Void
    @State private var typed = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section {
            SecureField(CoachText.key, text: $typed)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onDisappear { typed = "" }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { typed = "" }
                }
            Button("Save") {
                let isSaved = coach.saveKey(typed)
                typed = ""
                if isSaved { saved() }
            }
            .disabled(typed.isEmpty)
        } header: {
            PlanHeader(text: CoachText.key)
        } footer: {
            Text(CoachText.keyMeaning(coach.screen.provider)).font(Theme.footnote).foregroundStyle(Theme.quiet)
        }
        .listRowBackground(Theme.surface)
    }
}

private struct CoachLimitSection: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        Section {
            Menu {
                ForEach(CoachMoney.limits, id: \.self) { limit in
                    Button(limit.text) { coach.setLimit(limit) }
                }
            } label: {
                LabeledContent(CoachText.limit, value: coach.screen.access.limit?.text ?? PhoneText.dash)
            }
        } footer: {
            Text(CoachText.budget(coach.screen.access)).font(Theme.footnote).foregroundStyle(Theme.quiet)
        }
        .listRowBackground(Theme.surface)
    }
}

/// F5-04c: the second consent, under the first. One switch, off by default, then what is sent and what never is.
private struct CoachSummariesSection: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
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

private struct CoachQuestionSection: View {
    @ObservedObject var coach: CoachModel

    var body: some View {
        Section {
            TextField(CoachText.prompt, text: $coach.screen.question, axis: .vertical)
                .lineLimit(1...6)
                .disabled(coach.screen.isAsking)
            ForEach(coach.screen.examples, id: \.self) { example in
                Button { coach.screen.question = example } label: {
                    Label(example, systemImage: "text.bubble").foregroundStyle(Theme.suggested)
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
                }
            } else {
                Button(CoachText.ask, systemImage: "arrow.up.circle.fill") { coach.ask() }
                    .disabled(!coach.screen.canAsk)
            }
        }
        .listRowBackground(Theme.surface)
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

/// The question, the caution if it needs one, the answer, and the card of a proposed change.
private struct CoachExchangeSection: View {
    let exchange: CoachExchange
    /// Nil when there is nothing to approve now.
    let proposal: CoachProposal?
    let open: @MainActor (CoachProposal) -> Void

    var body: some View {
        Section {
            Text(exchange.question).font(Theme.supporting).foregroundStyle(Theme.quiet)
            if let caution = exchange.caution { CoachCautionLabel(text: caution) }
            if let reply = exchange.reply {
                if let note = reply.note {
                    Label(note, systemImage: "exclamationmark.triangle")
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.caution)
                }
                if !reply.parts.isEmpty { CoachAnswerText(reply: reply) }
                if let proposal { card(proposal) }
                if reply.isApproved {
                    Label(CoachText.approved, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.saved)
                }
            }
        } footer: {
            if let reply = exchange.reply, !reply.parts.isEmpty {
                Label(CoachText.notice, systemImage: "sparkles").font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
        }
        .listRowBackground(Theme.surface)
    }

    private func card(_ proposal: CoachProposal) -> some View {
        Button { open(proposal) } label: {
            HStack(spacing: Theme.space12) {
                Image(systemName: SuggestionCard.symbol).foregroundStyle(Theme.suggested)
                Text(proposal.change.question).font(Theme.button).foregroundStyle(Theme.yours)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .frame(minHeight: Theme.minimumTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(CoachText.review): \(proposal.change.question)")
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
