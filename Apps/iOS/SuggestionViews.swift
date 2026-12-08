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

/// A day of the week view whose row opens the menu with its mark.
struct MarkableDayRow: View {
    let day: PhoneBlockDay
    let mark: BlockDayMark?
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
            VStack(alignment: .leading, spacing: Theme.space4) {
                HStack(alignment: .top, spacing: Theme.space8) {
                    BlockDayRow(day: day)
                    Image(systemName: "ellipsis")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                        .padding(.top, Theme.space12)
                }
                if let mark {
                    Label(SuggestionText.mark(mark), systemImage: mark == .cannotTrain ? "nosign" : "clock")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.caution)
                }
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityHint("Changes your time that day")
    }

    private var spoken: String {
        guard let mark else { return day.accessibilityText }
        return "\(day.accessibilityText), \(SuggestionText.mark(mark))"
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

/// The question, its reason, and what was and will be. Nothing here can be edited: the owner approves it as it
/// is, or not. `Cancel` gives no answer.
struct SuggestionReviewView: View {
    let blocks: BlockModel
    let shown: PhoneSuggestion
    @State private var refusal: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: Theme.space4) {
                        Text(shown.question).font(Theme.button).foregroundStyle(Theme.yours)
                        Text(shown.reason).font(Theme.supporting).foregroundStyle(Theme.quiet)
                    }
                    .accessibilityElement(children: .combine)
                }
                .listRowBackground(Theme.surface)
                Section {
                    ChangeRows(lines: shown.lines, laterLines: shown.laterLines, workouts: shown.newWorkouts)
                }
                .listRowBackground(Theme.surface)
            }
            .planList()
            .safeAreaInset(edge: .bottom) {
                BlockBar(title: "Approve", color: Theme.saved, isEnabled: true, problem: refusal) { approve() }
            }
            .navigationTitle(SuggestionText.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(SuggestionText.notNow) { decline() }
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
