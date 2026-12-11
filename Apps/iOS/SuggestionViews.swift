import SwiftUI
import TrainingSession
import TrainingStore

// F5-02: the suggestion's card above the days, the menu that marks a day, and what was and will be in the
// review. Which suggestion there is comes from the package; only `Approve` in the review changes the plan.

/// One line above the days. A tap opens the review.
struct SuggestionCard: View {
    static let symbol = "lightbulb.fill"
    let question: String
    let open: @MainActor () -> Void

    var body: some View {
        Button { open() } label: {
            HStack(spacing: Theme.space12) {
                Image(systemName: Self.symbol).foregroundStyle(Theme.suggested)
                Text(question).font(Theme.button).foregroundStyle(Theme.yours)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(Theme.footnote).foregroundStyle(Theme.quiet)
            }
            .padding(.horizontal, Theme.cardPadding)
            .frame(minHeight: Theme.minimumTarget)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.sideMargin)
        .padding(.vertical, Theme.space8)
        .accessibilityLabel("\(SuggestionText.title): \(question)")
    }
}

/// A day of the week line whose row opens the menu with its mark. The row is the week line's, with the mark under
/// its sessions.
struct MarkableDayRow: View {
    let day: PhoneBlockDay
    let mark: BlockDayMark?
    var isLater = false
    var spine: WeekSpine.Part? = nil
    let set: @MainActor (BlockDayMark?) -> Void

    var body: some View {
        Menu {
            Picker("Time", selection: Binding(get: { mark }, set: { next in set(next) })) {
                ForEach(PhoneSuggestions.markChoices, id: \.self) { choice in
                    Text(SuggestionText.mark(choice)).tag(choice)
                }
            }
            .pickerStyle(.inline)
        } label: {
            BlockDayRow(day: day, isLater: isLater, spine: spine, mark: mark, showsMenu: true)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityHint("Changes your time that day")
    }

    private var spoken: String {
        guard let mark else { return day.lineAccessibilityText }
        return "\(day.lineAccessibilityText), \(SuggestionText.mark(mark))"
    }
}

/// What was and will be, and the workouts that come with it: in the review of a suggestion, and in that of a change the
/// coach proposed (F5-04a).
struct ChangeRows: View {
    let lines: [PhoneSuggestionLine]
    let laterLines: [PhoneSuggestionLine]
    let workouts: [BlockNewWorkoutLines]

    var body: some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in row(line) }
        if !laterLines.isEmpty {
            DisclosureGroup(SuggestionText.laterWeeks) {
                ForEach(Array(laterLines.enumerated()), id: \.offset) { _, line in row(line) }
            }
        }
        ForEach(workouts) { workout in
            DisclosureGroup {
                ForEach(Array(workout.exercises.enumerated()), id: \.offset) { _, line in
                    TwoLineRow(title: line.title, detail: line.detail)
                }
            } label: {
                TwoLineRow(title: workout.name, detail: workout.detail)
            }
        }
    }

    private func row(_ line: PhoneSuggestionLine) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(line.title).font(Theme.footnote).foregroundStyle(Theme.quiet)
            Text(line.before).font(Theme.supporting).foregroundStyle(Theme.quiet)
            Label(line.after, systemImage: "arrow.right").font(Theme.supporting).foregroundStyle(Theme.yours)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.accessibilityText)
    }
}

/// The question, its reason, and what was and will be (UI2-2, design v2 S03): the question as the title, one card
/// per changed day with WAS and WILL BE in each session's sport colour, the week's planned load before and after,
/// later weeks, and the new workouts. Nothing here can be edited: the owner approves it as it is, or not. `Cancel`
/// gives no answer; `Not now` hides it.
struct SuggestionReviewView: View {
    let blocks: BlockModel
    let shown: PhoneSuggestion
    @State private var refusal: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: Theme.space8) {
                        Text(shown.question)
                            .font(Theme.figure)
                            .foregroundStyle(Theme.yours)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(shown.reason)
                            .font(Theme.supporting)
                            .foregroundStyle(Theme.quiet)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, Theme.space4)
                    .accessibilityElement(children: .combine)
                }
                .listRowBackground(Color.clear)
                ForEach(Array(shown.cards.enumerated()), id: \.offset) { _, card in
                    Section {
                        ChangeCardView(card: card)
                    }
                    .listRowBackground(Theme.surface)
                }
                Section {
                    if let load = shown.plannedLoad {
                        PlannedLoadRow(load: load)
                    }
                    if !shown.laterCards.isEmpty {
                        DisclosureGroup(SuggestionText.laterWeeks) {
                            ForEach(Array(shown.laterCards.enumerated()), id: \.offset) { _, card in
                                ChangeCardView(card: card)
                            }
                        }
                    }
                    ForEach(shown.newWorkouts) { workout in
                        DisclosureGroup {
                            ForEach(Array(workout.exercises.enumerated()), id: \.offset) { _, line in
                                TwoLineRow(title: line.title, detail: line.detail)
                            }
                        } label: {
                            TwoLineRow(title: workout.name, detail: workout.detail)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .planList()
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    BlockBar(title: "Approve", color: Theme.saved, isEnabled: true, problem: refusal) { approve() }
                    Button { decline() } label: {
                        Text(SuggestionText.notNow)
                            .font(Theme.button)
                            .foregroundStyle(Theme.yours)
                            .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
                            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, Theme.sideMargin)
                    .padding(.bottom, Theme.space8)
                }
                .background(Theme.ground)
            }
            .navigationTitle(SuggestionText.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func approve() {
        switch blocks.approve(shown) {
        case .approved: dismiss()
        case .refused(let reason): refusal = reason
        }
    }

    private func decline() {
        refusal = blocks.decline(shown)
        if refusal == nil { dismiss() }
    }
}

/// One changed day: its title, then WAS and WILL BE side by side, each session with its sport's glyph and in its colour
/// ("Free" in Quiet). At the largest text sizes WILL BE goes under WAS. Read as its line, with each sport said.
struct ChangeCardView: View {
    let card: PhoneSuggestionCard
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Text(card.line.title).font(Theme.supporting.weight(.semibold)).foregroundStyle(Theme.yours)
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.space8))
                : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.space12))
            layout {
                column("Was", card.was, isAfter: false)
                Image(systemName: "arrow.right")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .padding(.top, Theme.space20)
                column("Will be", card.willBe, isAfter: true)
            }
        }
        .padding(.vertical, Theme.space4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.accessibilityText)
    }

    private func column(_ title: String, _ parts: [PhoneChangeText], isAfter: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            Text(title.uppercased()).font(Theme.sectionHeader).foregroundStyle(Theme.quiet)
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                // The sport by its glyph too, not by colour alone: a workout's name need not say it is gym.
                HStack(alignment: .firstTextBaseline, spacing: Theme.space4) {
                    if let sport = part.sport {
                        Image(systemName: sport.symbol).font(Theme.footnote).foregroundStyle(sport.color)
                    }
                    Text(part.text)
                        .font(isAfter ? Theme.supporting.weight(.semibold) : Theme.supporting)
                        .foregroundStyle(part.sport?.color ?? Theme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Week's planned load | 1,600, unchanged", or "1,600 → 1,520" when it changes.
struct PlannedLoadRow: View {
    let load: PhoneSuggestionLoad

    var body: some View {
        LabeledContent {
            Text(load.text)
                .font(Theme.supporting.weight(.semibold).monospacedDigit())
                .foregroundStyle(load.isUnchanged ? Theme.quiet : Theme.yours)
        } label: {
            Text(load.title).font(Theme.supporting).foregroundStyle(Theme.yours)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(load.accessibilityText)
    }
}
