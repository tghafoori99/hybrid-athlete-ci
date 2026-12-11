import SwiftUI
import TrainingSession
import TrainingStore

// F5-05: the block review and the rows that lead to it. Colour is the sport, the glyph is the state, and
// VoiceOver reads both in words. Every figure and text comes from the package. UI2-4 restyles the review itself in
// design v2; the rows that lead to it belong to the Plan tab and its block week, and are as they were.

extension ReviewMarkState {
    var symbol: String {
        switch self {
        case .done: return PhoneBlockState.done.symbol
        case .missed: return PhoneBlockState.missed.symbol
        case .leftOut: return PhoneBlockState.leftOut.symbol
        case .extra: return PhoneBlockState.extra.symbol
        case .unknown: return "questionmark.circle"
        }
    }
}

extension LiftChange {
    /// UI2-4: ▲ up and ▼ down (screens v2, S10); same and mixed keep their glyphs.
    var symbol: String {
        switch self {
        case .up: return "arrowtriangle.up.fill"
        case .down: return "arrowtriangle.down.fill"
        case .same: return "equal"
        case .mixed: return "arrow.up.arrow.down"
        }
    }

    /// Up or down: white, as a change that is not "improved" in green (rule V3). Same and mixed are Quiet.
    var isMove: Bool { self == .up || self == .down }
}

// MARK: The ways in

/// On Plan, in the block's section: the review that is open now, and the blocks before.
struct ReviewRows: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject private var reviews = ReviewModel.shared

    var body: some View {
        if let shown = reviews.reviews(model) {
            if let block = shown.toReview {
                NavigationLink {
                    ReviewScreen(model: model, blockID: block.id)
                } label: {
                    Label {
                        TwoLineRow(title: ReviewText.title, detail: "\(block.name) · \(block.dates)")
                    } icon: {
                        Image(systemName: "checklist").foregroundStyle(Theme.suggested)
                    }
                }
            }
            if !shown.past.isEmpty {
                NavigationLink {
                    PastBlocksView(model: model)
                } label: {
                    LabeledContent(ReviewText.pastBlocks, value: "\(shown.past.count)")
                }
            }
        }
    }
}

/// In the week view of a running block, once a week is over.
struct SoFarSection: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject private var reviews = ReviewModel.shared

    var body: some View {
        if let blockID = reviews.reviews(model)?.soFar {
            Section {
                NavigationLink {
                    ReviewScreen(model: model, blockID: blockID)
                } label: {
                    Label(ReviewText.soFar, systemImage: "checklist")
                }
            }
            .listRowBackground(Theme.surface)
        }
    }
}

/// Above the questions for a new block: what was to be tried. It changes no answer.
struct TryNextReminder: View {
    @ObservedObject private var reviews = ReviewModel.shared

    var body: some View {
        if !reviews.reminder.isEmpty {
            Section {
                ForEach(reviews.reminder) { line in TryNextLabel(line: line) }
            } header: {
                PlanHeader(text: ReviewText.tryNext)
            }
            .listRowBackground(Theme.surface)
        }
    }
}

struct PastBlocksView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject private var reviews = ReviewModel.shared

    var body: some View {
        List {
            Section {
                ForEach(reviews.reviews(model)?.past ?? []) { block in
                    NavigationLink {
                        ReviewScreen(model: model, blockID: block.id)
                    } label: {
                        HStack {
                            TwoLineRow(title: block.name, detail: block.dates)
                            if block.isClosed {
                                Spacer(minLength: Theme.space8)
                                Image(systemName: "checkmark").foregroundStyle(Theme.saved)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(block.accessibilityText)
                    }
                }
            }
            .listRowBackground(Theme.surface)
        }
        .planList()
        .navigationTitle(ReviewText.pastBlocks)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: The review

/// UI2-4, design v2 (`docs/design/screens-v2.md` section 6, S10): the block line, DONE WEEK BY WEEK with a ring per
/// week, Gym, Running, Effort, Tried last block, then the decisions of a block that is over. Every text, state and
/// tap of F5-05 stays.
struct ReviewScreen: View {
    @ObservedObject var model: PhoneModel
    let blockID: UUID
    @ObservedObject private var reviews = ReviewModel.shared
    // UI2-4: the planned load of each week needs the plan's workouts.
    @ObservedObject private var plan = PlanModel.shared
    @State private var showsAllLifts = false
    @State private var writing: TryNextSheet? = nil
    @State private var problem: String? = nil

    var body: some View {
        Group {
            if reviews.shownID != blockID {
                Theme.ground
            } else if let read = reviews.shown {
                if let review = PhoneReview.make(read, nowMs: model.nowMs, clock: model.clock) {
                    content(
                        review,
                        rings: PhoneReviewRing.all(read, library: plan.library, nowMs: model.nowMs, clock: model.clock))
                } else {
                    ContentUnavailableView(ReviewText.nothingYet, systemImage: "checklist")
                }
            } else {
                ContentUnavailableView {
                    Label(ReviewText.couldNotRead, systemImage: "exclamationmark.triangle.fill")
                } actions: {
                    Button(ReviewText.readAgain) { reviews.reload() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.large)
        .onAppear { reviews.show(blockID) }
        .onDisappear { reviews.hide(blockID) }
        .sheet(item: $writing) { sheet in TryNextFormView(form: sheet.form, blockID: blockID) }
        .refusal($problem)
    }

    private func content(_ review: PhoneReview, rings: [PhoneReviewRing]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space16) {
                blockLine(review)
                doneCard(review, rings: rings)
                liftCard(review)
                if review.running != nil || review.runsAreUnknown { runningCard(review) }
                Card {
                    Caption(text: ReviewText.effort)
                    if let load = review.load {
                        WeekPartView(part: load, chart: PhoneLoadChart.make(load, isLastCurrent: false))
                    } else {
                        QuietLine(text: review.noLoad)
                    }
                }
                if !review.tried.isEmpty { triedCard(review) }
                if let decisions = review.decisions { decisionCards(decisions) }
            }
            .padding(.horizontal, Theme.sideMargin)
            .padding(.bottom, Theme.space24)
        }
        .navigationTitle(review.decisions == nil ? ReviewText.soFar : ReviewText.title)
    }

    // MARK: Parts

    /// The block's name, the days counted, and whether they are whole weeks or the block was ended early.
    private func blockLine(_ review: PhoneReview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(review.name).font(Theme.button).foregroundStyle(Theme.yours)
            QuietLine(text: review.dates)
            if let note = review.note { QuietLine(text: note) }
        }
        .accessibilityElement(children: .combine)
    }

    private func doneCard(_ review: PhoneReview, rings: [PhoneReviewRing]) -> some View {
        Card {
            Caption(text: ReviewText.weekByWeek)
            if !rings.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 52), spacing: Theme.space4, alignment: .top)],
                    alignment: .leading, spacing: Theme.space8
                ) {
                    ForEach(rings) { ring in ReviewRingView(ring: ring) }
                }
            }
            Divider().overlay(Theme.raised)
            HStack(alignment: .top, spacing: Theme.space8) {
                ForEach(review.sports, id: \.sport) { sport in sportCount(sport) }
            }
            VStack(alignment: .leading, spacing: Theme.space8) {
                ForEach(review.weeks) { week in weekRow(week) }
            }
            .padding(.top, Theme.space4)
        }
    }

    /// The core sessions done of a sport: its glyph in its colour and its name, then "7 of 9", and any besides.
    private func sportCount(_ sport: PhoneReviewSport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Theme.space4) {
                Image(systemName: sport.sport.symbol).foregroundStyle(sport.sport.color)
                Text(ProgressText.sport(sport.sport)).foregroundStyle(Theme.quiet)
            }
            .font(.caption.weight(.semibold))
            Text(sport.core)
                .font(Theme.figureSized(.title3))
                .foregroundStyle(sport.core == PhoneText.dash ? Theme.quiet : Theme.yours)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let besides = sport.besides { QuietLine(text: besides) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sport.accessibilityText)
    }

    /// What happened to each session of a week, in the order of its days: the glyph is the state, the colour and the
    /// letter beside it the sport, so no mark is its sport by colour alone.
    private func weekRow(_ week: PhoneReviewWeek) -> some View {
        HStack(spacing: Theme.space4) {
            Text("\(week.number)")
                .font(Theme.footnote.monospacedDigit())
                .foregroundStyle(Theme.quiet)
                .frame(minWidth: 16, alignment: .leading)
            ForEach(Array(week.marks.enumerated()), id: \.offset) { _, mark in
                HStack(spacing: 1) {
                    Image(systemName: mark.state.symbol)
                    Text(ProgressChartText.letter(mark.sport))
                        .fontWeight(.bold)
                }
                .font(.caption2)
                .foregroundStyle(mark.sport.color)
            }
            if week.isLighter {
                Image(systemName: "leaf").font(.caption2).foregroundStyle(Theme.quiet)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(week.accessibilityText)
    }

    private func liftCard(_ review: PhoneReview) -> some View {
        let shown = showsAllLifts ? review.lifts : Array(review.lifts.prefix(PhoneReview.shownLifts))
        return Card {
            SportHeading(sport: .gym)
            if review.lifts.isEmpty { QuietLine(text: ReviewText.noLifts) }
            ForEach(shown) { lift in
                Divider().overlay(Theme.raised)
                liftRow(lift)
            }
            if shown.count < review.lifts.count {
                Button(ReviewText.allLifts) { showsAllLifts = true }
                    .font(Theme.button)
                    .foregroundStyle(Theme.suggested)
                    .frame(minHeight: Theme.minimumTarget)
            }
        }
    }

    /// Before → after, and ▲ up, same or ▼ down: white, never green (rule V3), always with its word.
    private func liftRow(_ lift: PhoneReviewLift) -> some View {
        HStack(alignment: .top, spacing: Theme.space12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(lift.title).font(Theme.row).foregroundStyle(Theme.yours)
                Text(lift.sets).font(Theme.setValue).foregroundStyle(Theme.yours)
                QuietLine(text: lift.reserve)
            }
            Spacer(minLength: Theme.space8)
            Label(lift.changeText, systemImage: lift.change.symbol)
                .font(Theme.footnote.weight(.bold))
                .foregroundStyle(lift.change.isMove ? Theme.yours : Theme.quiet)
        }
        .padding(.vertical, Theme.space4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(lift.accessibilityText)
    }

    private func runningCard(_ review: PhoneReview) -> some View {
        Card {
            SportHeading(sport: .running)
            if let running = review.running {
                VStack(alignment: .leading, spacing: Theme.space8) {
                    ForEach(running.weeks) { week in RunWeekRow(week: week, most: running.mostMinutes) }
                }
                Divider().overlay(Theme.raised)
                Text(running.longest).font(Theme.row).foregroundStyle(Theme.yours)
                QuietLine(text: running.pace)
            } else {
                QuietLine(text: ReviewText.runsUnknown)
            }
        }
    }

    private func triedCard(_ review: PhoneReview) -> some View {
        Card {
            Caption(text: ReviewText.triedLast)
            ForEach(review.tried) { item in
                VStack(alignment: .leading, spacing: Theme.space8) {
                    VStack(alignment: .leading, spacing: 2) {
                        SportTitle(sport: item.sport, text: item.words)
                        QuietLine(text: item.measure)
                        Text(item.result).font(Theme.setValue).foregroundStyle(Theme.yours)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.accessibilityText)
                    if let decisions = review.decisions {
                        ChoiceRow(
                            choices: FollowUpAnswer.allCases, chosen: item.answer,
                            isEnabled: { answer in !decisions.isClosed && item.choices.contains(answer) },
                            title: { answer in ReviewText.followUp(answer) },
                            choose: { answer in store(.followUp(item.id, answer)) })
                    }
                }
                .padding(.vertical, Theme.space4)
            }
            QuietLine(text: ReviewText.triedNote)
        }
    }

    // MARK: Decisions

    @ViewBuilder
    private func decisionCards(_ decisions: PhoneReviewDecisions) -> some View {
        if let goal = decisions.goal {
            Card {
                Caption(text: ReviewText.goalQuestion)
                Text(goal).font(Theme.row).foregroundStyle(Theme.yours)
                ChoiceRow(
                    choices: GoalAnswer.allCases, chosen: decisions.goalAnswer, isEnabled: { _ in !decisions.isClosed },
                    title: { answer in ReviewText.goal(answer) }, choose: { answer in store(.goal(answer)) })
            }
        }
        if !decisions.lines.isEmpty || (!decisions.isClosed && decisions.form != nil) { tryNextCard(decisions) }
        Card {
            if decisions.isClosed {
                Button(ReviewText.openAgain) { store(.isClosed(false)) }
                    .font(Theme.button)
                    .foregroundStyle(Theme.suggested)
                    .frame(minHeight: Theme.minimumTarget)
            } else {
                Button { store(.isClosed(true)) } label: {
                    Label(ReviewText.close, systemImage: "checkmark")
                        .font(Theme.button)
                        .foregroundStyle(Theme.saved)
                        .frame(minHeight: Theme.minimumTarget)
                }
            }
            if decisions.canPlanNext {
                Button { BlockModel.shared.openSetup() } label: {
                    Label(ReviewText.planNext, systemImage: "calendar.badge.plus")
                        .font(Theme.button)
                        .foregroundStyle(Theme.suggested)
                        .frame(minHeight: Theme.minimumTarget)
                }
            }
        }
    }

    private func tryNextCard(_ decisions: PhoneReviewDecisions) -> some View {
        Card {
            Caption(text: ReviewText.tryNextBlock)
            ForEach(decisions.lines) { line in
                HStack {
                    TryNextLabel(line: line)
                    if line.canRemove, !decisions.isClosed {
                        Spacer(minLength: Theme.space8)
                        Button { store(.removed(line.id)) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.quiet)
                                .frame(minWidth: Theme.minimumTarget, minHeight: Theme.minimumTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(ReviewText.remove) \(line.words)")
                    }
                }
            }
            if !decisions.isClosed {
                ForEach(decisions.candidates, id: \.draft) { candidate in
                    Button { problem = reviews.add(candidate.draft, after: blockID) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                SportTitle(sport: candidate.draft.sport, text: candidate.draft.words)
                                QuietLine(text: candidate.fact)
                            }
                            Spacer(minLength: Theme.space8)
                            Image(systemName: "plus").foregroundStyle(Theme.suggested)
                        }
                        .frame(minHeight: Theme.minimumTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                }
                if let empty = decisions.form {
                    Button { writing = TryNextSheet(form: empty) } label: {
                        Label(ReviewText.writeOne, systemImage: "pencil")
                            .font(Theme.button)
                            .foregroundStyle(Theme.suggested)
                            .frame(minHeight: Theme.minimumTarget)
                    }
                }
            }
        }
    }

    private func store(_ answer: ReviewAnswer) {
        problem = reviews.answer(answer, in: blockID)
    }
}

// MARK: Shared

private struct QuietLine: View {
    let text: String

    var body: some View {
        Text(text).font(Theme.footnote).foregroundStyle(Theme.quiet)
    }
}

/// A card's sport heading: the glyph in the sport's colour and its name in white.
private struct SportHeading: View {
    let sport: Sport

    var body: some View {
        HStack(spacing: Theme.space8) {
            Image(systemName: sport.symbol)
                .foregroundStyle(sport.color)
                .accessibilityHidden(true)
            Text(ProgressText.sport(sport))
                .font(Theme.button)
                .foregroundStyle(Theme.yours)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct SportTitle: View {
    let sport: Sport
    let text: String

    var body: some View {
        HStack(spacing: Theme.space8) {
            Image(systemName: sport.symbol)
                .foregroundStyle(sport.color)
                .accessibilityLabel(ProgressText.sport(sport))
            Text(text).font(Theme.row).foregroundStyle(Theme.yours)
        }
    }
}

private struct TryNextLabel: View {
    let line: PhoneTryNext

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            SportTitle(sport: line.sport, text: line.words)
            QuietLine(text: line.measure)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A week's 46 pt ring: done load over planned load. A week done is Quiet, this week white, a week to come a dashed
/// track; the lighter week has a leaf. Read as one sentence.
private struct ReviewRingView: View {
    let ring: PhoneReviewRing

    private static let diameter: CGFloat = 46
    private static let stroke: CGFloat = 7

    var body: some View {
        VStack(spacing: Theme.space4) {
            ZStack {
                Circle()
                    .stroke(
                        Theme.raised,
                        style: StrokeStyle(lineWidth: Self.stroke, dash: ring.kind == .planned ? [3, 4] : []))
                if let fraction = ring.fraction, fraction > 0 {
                    Circle()
                        .trim(from: 0, to: CGFloat(fraction))
                        .stroke(tint, style: StrokeStyle(lineWidth: Self.stroke, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: Self.diameter - Self.stroke, height: Self.diameter - Self.stroke)
            .frame(width: Self.diameter, height: Self.diameter)
            HStack(spacing: 2) {
                Text(ring.label)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ring.kind == .now ? Theme.yours : Theme.quiet)
                if ring.isLighter {
                    Image(systemName: "leaf").font(.caption2).foregroundStyle(Theme.quiet)
                }
            }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ring.accessibilityText)
    }

    private var tint: Color { ring.kind == .now ? Theme.yours : Theme.quiet }
}

/// A few answers beside each other. The one that stands is white; none is chosen beforehand.
private struct ChoiceRow<Choice: Hashable>: View {
    let choices: [Choice]
    let chosen: Choice?
    let isEnabled: (Choice) -> Bool
    let title: (Choice) -> String
    let choose: (Choice) -> Void

    var body: some View {
        HStack(spacing: Theme.space8) {
            ForEach(choices, id: \.self) { choice in
                let isOn = choice == chosen
                Button { choose(choice) } label: {
                    Text(title(choice))
                        .font(Theme.supporting.weight(.semibold))
                        .foregroundStyle(isOn ? Theme.ground : (isEnabled(choice) ? Theme.suggested : Theme.offLabel))
                        .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget)
                        .background(
                            isOn ? Theme.yours : Theme.raised,
                            in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled(choice))
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}

/// One week's running: the bar is what was done, the line what was planned.
private struct RunWeekRow: View {
    let week: PhoneRunWeek
    let most: Int64

    var body: some View {
        HStack(spacing: Theme.space8) {
            Text("\(week.number)")
                .font(Theme.footnote.monospacedDigit())
                .foregroundStyle(Theme.quiet)
                .frame(minWidth: 16, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.raised)
                    Capsule()
                        .fill(Theme.running)
                        .frame(width: geometry.size.width * share(week.minutes ?? 0))
                    if week.planned > 0 {
                        Rectangle()
                            .fill(Theme.yours)
                            .frame(width: 2)
                            .offset(x: max(0, geometry.size.width * share(week.planned) - 2))
                    }
                }
            }
            .frame(height: 10)
            Text(week.text)
                .font(Theme.footnote.monospacedDigit())
                .foregroundStyle(Theme.yours)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(week.accessibilityText)
    }

    private func share(_ minutes: Int64) -> CGFloat { CGFloat(minutes) / CGFloat(most) }
}

private struct TryNextSheet: Identifiable {
    let id = UUID()
    let form: PhoneTryNextForm
}

/// A line in the owner's words.
private struct TryNextFormView: View {
    @State var form: PhoneTryNextForm
    let blockID: UUID
    @State private var problem: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField(ReviewText.whatToChange, text: $form.words)
                    Picker(ReviewText.sportLabel, selection: Binding(
                        get: { form.sport }, set: { sport in form.choose(sport) })
                    ) {
                        ForEach(Sport.allCases, id: \.self) { sport in
                            Text(ProgressText.sport(sport)).tag(sport)
                        }
                    }
                    Picker(ReviewText.measureLabel, selection: $form.measure) {
                        ForEach(form.measures, id: \.self) { measure in
                            Text(measure.title).tag(measure)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .planList()
            .navigationTitle(ReviewText.tryNext)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ReviewText.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ReviewText.add) {
                        problem = ReviewModel.shared.add(form.draft, after: blockID)
                        if problem == nil { dismiss() }
                    }
                }
            }
            .refusal($problem)
        }
    }
}
