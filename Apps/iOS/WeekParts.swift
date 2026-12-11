import SwiftUI
import TrainingSession
import TrainingStore

// UI2-1: the shared parts of design v2 (`docs/design/screens-v2.md` section 4): the week ring and its legend, the day
// node and the week line, the suggestion strip, the metric tile and the Later tile. Every figure, text and VoiceOver
// label comes from the package (`PhoneWeekRing`, `PhoneLineDay`); these views only draw them. Built once, used on
// every screen that has them.

extension Sport {
    /// Glyphs and text on the sport's fill.
    var ink: Color {
        switch self {
        case .gym: return Theme.gymInk
        case .running: return Theme.runningInk
        case .bjj: return Theme.bjjInk
        }
    }
}

// MARK: Week ring

/// Done load as one arc per sport, gym then running then BJJ from 12 o'clock clockwise, against the planned load, with
/// a white tick at plan by today. Without a plan: a full grey track and the done figure. Keeps its size at every text
/// size; read by VoiceOver as one sentence.
struct WeekRingView: View {
    let ring: PhoneWeekRing
    /// 148 on Today, 96 in the block week, 72 on the Plan card.
    var diameter: CGFloat = 148
    /// Surface on the ground, Raised on a card.
    var track: Color = Theme.surface

    private var stroke: CGFloat { (diameter * 0.12).rounded() }
    /// The ring's centre line.
    private var inner: CGFloat { diameter - stroke }
    /// Between two arcs, in points.
    private static let gap: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle()
                .stroke(track, lineWidth: stroke)
                .frame(width: inner, height: inner)
            ForEach(Array(ring.geometry.arcs.enumerated()), id: \.offset) { _, arc in
                Circle()
                    .trim(from: from(arc), to: to(arc))
                    .stroke(arc.sport.color, style: StrokeStyle(lineWidth: stroke, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
                    .frame(width: inner, height: inner)
            }
            if let tick = ring.geometry.tick {
                Capsule()
                    .fill(Theme.yours)
                    .frame(width: 3, height: stroke + 8)
                    .offset(y: -inner / 2)
                    .rotationEffect(.degrees(tick * 360))
            }
            VStack(spacing: 0) {
                Text(ring.done)
                    .font(Theme.figure)
                    .foregroundStyle(Theme.yours)
                if let planned = ring.planned {
                    Text(planned)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.quiet)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, stroke + Theme.space4)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ring.accessibilityLabel)
    }

    /// Half a gap off each end, when there is more than one arc.
    private var halfGap: Double {
        ring.geometry.arcs.count > 1 ? Double(Self.gap / 2) / (Double.pi * Double(inner)) : 0
    }

    private func from(_ arc: PhoneRingArc) -> CGFloat {
        CGFloat(min(arc.start + halfGap, arc.start + arc.length / 2))
    }

    private func to(_ arc: PhoneRingArc) -> CGFloat {
        CGFloat(max(arc.start + arc.length - halfGap, arc.start + arc.length / 2))
    }
}

/// Beside or under the ring: behind or ahead of plan, one row per sport, plan by today, and how many are rated.
struct RingLegendView: View {
    let ring: PhoneWeekRing

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            if let pace = ring.pace {
                Text(pace.text)
                    .font(Theme.supporting.weight(.semibold))
                    .foregroundStyle(pace.isCaution ? Theme.caution : Theme.quiet)
            }
            ForEach(ring.sports, id: \.sport) { row in
                HStack(spacing: Theme.space8) {
                    Circle()
                        .fill(row.sport.color)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(row.name)
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.yours)
                    Spacer(minLength: Theme.space8)
                    Text(row.load)
                        .font(Theme.setValue)
                        .foregroundStyle(row.load == PhoneText.dash ? Theme.quiet : Theme.yours)
                }
                .accessibilityElement(children: .combine)
            }
            if let byToday = ring.planByToday {
                HStack(spacing: Theme.space8) {
                    Capsule()
                        .fill(Theme.yours)
                        .frame(width: 3, height: 12)
                        .frame(width: 8)
                        .accessibilityHidden(true)
                    Text(RingText.planByToday)
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.quiet)
                    Spacer(minLength: Theme.space8)
                    Text(byToday)
                        .font(Theme.setValue)
                        .foregroundStyle(Theme.yours)
                }
                .accessibilityElement(children: .combine)
            }
            if let rated = ring.rated {
                Text(rated)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Day node and week line

/// A day's sport and state: a 44 × 28 capsule, or a 36 pt circle in History. Done: sport fill and the glyph in its ink.
/// To do: Ground fill, sport outline and glyph. Missed: dashed Caution outline and glyph. Free: Surface and a dash.
/// Today: sport fill and a white ring outside a Ground gap. Its row says it in words, so the node is not read.
struct DayNodeView: View {
    let sport: Sport?
    let state: PhoneNodeState
    let isToday: Bool
    var width: CGFloat = 44
    var height: CGFloat = 28

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: min(width, height) / 2, style: .continuous)
    }

    var body: some View {
        ZStack {
            shape.fill(fill)
            if let outline {
                shape.strokeBorder(outline, style: StrokeStyle(lineWidth: 1.5, dash: state == .missed ? [3, 2] : []))
            }
            glyph
        }
        .frame(width: width, height: height)
        .padding(isToday ? 6 : 0)
        .background {
            // The Ground gap between the node and its ring.
            if isToday {
                RoundedRectangle(cornerRadius: (min(width, height) + 12) / 2, style: .continuous)
                    .fill(Theme.ground)
            }
        }
        .overlay {
            if isToday {
                RoundedRectangle(cornerRadius: (min(width, height) + 12) / 2, style: .continuous)
                    .strokeBorder(Theme.yours, lineWidth: 2)
            }
        }
        .accessibilityHidden(true)
    }

    private var isFilled: Bool { sport != nil && (state == .done || isToday) }

    private var fill: Color {
        guard let sport else { return Theme.surface }
        if isFilled { return sport.color }
        return state == .free ? Theme.surface : Theme.ground
    }

    private var outline: Color? {
        guard let sport, !isFilled else { return nil }
        switch state {
        case .toDo: return sport.color
        case .missed: return Theme.caution
        case .done, .free: return nil
        }
    }

    @ViewBuilder private var glyph: some View {
        if let sport, state != .free || isFilled {
            Image(systemName: sport.symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(isFilled ? sport.ink : (state == .missed ? Theme.caution : sport.color))
        } else {
            Text(PhoneText.dash)
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(Theme.quiet)
        }
    }
}

/// The week line's sizes. Apart from `WeekLineView`, because a generic type cannot hold a stored static property.
enum WeekLineMetrics {
    /// The node column: the widest node, today's, with its ring.
    static let nodeColumn: CGFloat = 56
    /// Today's node with its ring.
    static let todayNode: CGFloat = 40
}

/// The days down the screen on a 2 pt Raised spine: node, weekday, title, and a figure or state on the right. Today's
/// row opens into `card`, edged in its sport's colour. Rows after today have Quiet titles. At large text sizes the
/// title wraps, never the figure, and when the figure or state does not fit beside the title it goes under it.
struct WeekLineView<TodayCard: View>: View {
    let days: [PhoneLineDay]
    /// 38 on Today, 52 in the block week.
    var rowHeight: CGFloat = 38
    /// The block week shows the date beside the weekday.
    var showsDate = false
    /// False leaves today a row like the others.
    var opensToday = true
    @ViewBuilder let card: () -> TodayCard

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                let nodeHeight = day.isToday ? max(rowHeight, WeekLineMetrics.todayNode) : rowHeight
                HStack(alignment: .top, spacing: Theme.space12) {
                    DayNodeView(sport: day.sport, state: day.state, isToday: day.isToday)
                        .frame(width: WeekLineMetrics.nodeColumn, height: nodeHeight)
                    if day.isToday && opensToday {
                        todayCard(day)
                            .padding(.vertical, Theme.space4)
                    } else {
                        label(day)
                            .frame(minHeight: rowHeight)
                    }
                }
                .background(alignment: .topLeading) {
                    spine(middle: nodeHeight / 2, isFirst: index == 0, isLast: index == days.count - 1)
                        .frame(width: WeekLineMetrics.nodeColumn)
                }
            }
        }
    }

    /// Behind the nodes, down the whole row; it starts at the first node and ends at the last.
    private func spine(middle: CGFloat, isFirst: Bool, isLast: Bool) -> some View {
        GeometryReader { space in
            let top = isFirst ? middle : 0
            let bottom = isLast ? min(middle, space.size.height) : space.size.height
            Rectangle()
                .fill(Theme.raised)
                .frame(width: 2, height: max(0, bottom - top))
                .offset(x: space.size.width / 2 - 1, y: top)
        }
        .accessibilityHidden(true)
    }

    private func label(_ day: PhoneLineDay) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
            Text(showsDate ? "\(day.weekday) \(day.date)" : day.weekday)
                .font(Theme.footnote.weight(day.isToday ? .bold : .regular))
                .foregroundStyle(day.isToday ? Theme.yours : Theme.quiet)
                .frame(minWidth: showsDate ? 72 : 34, alignment: .leading)
            // Beside the title when both fit on the line, at any text size; otherwise the state goes under the title.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.space8) {
                    title(day)
                    Spacer(minLength: Theme.space8)
                    trailing(day)
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: Theme.space4) {
                    title(day)
                    if !day.trailing.isEmpty {
                        // A figure is short and stays on one line; a long state wraps rather than leave the row.
                        trailing(day)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, Theme.space8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.accessibilityText)
    }

    private func title(_ day: PhoneLineDay) -> some View {
        Text(day.title)
            .font(Theme.row)
            .foregroundStyle(day.isLater || day.state == .free ? Theme.quiet : Theme.yours)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func trailing(_ day: PhoneLineDay) -> some View {
        Text(day.trailing)
            .font(Theme.footnote.weight(.semibold))
            .foregroundStyle(day.state == .missed ? Theme.caution : Theme.quiet)
    }

    private func todayCard(_ day: PhoneLineDay) -> some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            label(day)
            card()
        }
        .padding(.horizontal, Theme.cardPadding)
        .padding(.bottom, Theme.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(day.sport?.color ?? Theme.raised, lineWidth: 1.5)
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: Suggestion strip

/// The plan's one suggestion as a line and `Review`, which opens the suggestion sheet. At most one on a screen.
struct SuggestionStrip: View {
    static let review = "Review"

    let question: String
    /// What VoiceOver calls it. UI2-5: the coach's answer says "Proposed change".
    var title = SuggestionText.title
    let open: @MainActor () -> Void

    var body: some View {
        Button { open() } label: {
            HStack(spacing: Theme.space12) {
                Image(systemName: SuggestionCard.symbol)
                    .foregroundStyle(Theme.suggestionAction)
                    .accessibilityHidden(true)
                Text(question)
                    .font(Theme.supporting.weight(.semibold))
                    .foregroundStyle(Theme.suggestionText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.space8)
                Text(Self.review)
                    .font(Theme.supporting.weight(.semibold))
                    .foregroundStyle(Theme.suggestionAction)
                    .fixedSize()
            }
            .padding(.horizontal, Theme.cardPadding)
            .padding(.vertical, Theme.space8)
            .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget, alignment: .leading)
            .background(Theme.suggestionFill, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title): \(question)")
        .accessibilityHint("Opens it to review")
    }
}

// MARK: Tiles

/// One figure in its own tile: label in Quiet, value in Figure, a dash until the phone holds it (R7). Heart rate
/// carries the Pulse heart.
struct MetricTile: View {
    let label: String
    let value: String
    let received: Bool
    var isHeartRate = false
    /// Surface on the ground, Raised on a card.
    var fill: Color = Theme.surface
    /// What VoiceOver says for a dash.
    var missing = "not received"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            HStack(spacing: Theme.space4) {
                if isHeartRate {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(Theme.pulse)
                }
                Text(label)
                    .foregroundStyle(Theme.quiet)
            }
            .font(.caption)
            Text(value)
                .font(Theme.figureSized(.title2))
                .foregroundStyle(received ? Theme.yours : Theme.quiet)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .padding(Theme.space12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(received ? value : missing)")
    }
}

/// A figure the app cannot know yet (V2): a dashed tile with its title and the item that brings it. Never a value.
struct LaterTile: View {
    let title: String
    /// The work item that will fill it.
    var item = "F6-01"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            Text(title)
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            // UI2-3 fix round 1: the kit's text, the one the tests check.
            Text(PhoneLater(title: title, item: item).line)
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
        .padding(Theme.space12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous)
                .strokeBorder(Theme.raised, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), later, with \(item)")
    }
}
