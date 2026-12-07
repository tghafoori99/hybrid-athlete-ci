import SwiftUI

/// The design tokens of `docs/design/screens-v1.md` section 2 for the phone, in one place. Dark only
/// (decision D1). Each colour means one thing: blue is the tint and what the app proposes, green
/// is a tap that writes or a tick after a write, orange is "not final", red is failure.
/// Computed properties, so no global state is shared across threads.
enum Theme {
    // MARK: Colour roles (section 2.1)

    /// Every screen's background.
    static var ground: Color { .black }
    /// Fields, list rows, cards.
    static var surface: Color { rgb(0x1C1C1E) }
    /// Grey buttons, chips, banners. No red text on it.
    static var raised: Color { rgb(0x2C2C2E) }
    static var separator: Color { rgb(0x38383A) }
    /// Numbers received from the watch, titles.
    static var yours: Color { .white }
    /// Labels, units, planned values, waiting, dashes.
    static var quiet: Color { rgb(0xAEAEB2) }
    /// Label of a button that cannot act.
    static var offLabel: Color { rgb(0xA1A1A6) }
    /// The tint: links and the selected tab.
    static var suggested: Color { rgb(0x64D2FF) }
    static var saved: Color { rgb(0x30D158) }
    /// Not final: not complete yet, in progress, incomplete.
    static var caution: Color { rgb(0xFF9F0A) }
    /// Blocked, could not read.
    static var failed: Color { rgb(0xFF453A) }

    // F4-04: one colour per sport, the same on every chart and never for anything else. Checked on Surface:
    // contrast at least 5:1, and told apart with protan, deutan and tritan vision. Always with a name or a
    // symbol beside it; text keeps the text colours.
    static var gym: Color { rgb(0x9085E9) }
    static var running: Color { rgb(0xB39B00) }
    static var bjj: Color { rgb(0x199E8F) }

    private static func rgb(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }

    // MARK: Type, phone (section 2.3)

    /// Workout name on a card.
    static var cardTitle: Font { .system(.title, design: .rounded).bold() }
    /// Duration, average heart rate, energy.
    static var metric: Font { .system(.title2, design: .rounded).bold().monospacedDigit() }
    /// "28 kg × 10".
    static var setValue: Font { .system(.body, design: .rounded).weight(.semibold).monospacedDigit() }
    static var button: Font { .headline }
    static var row: Font { .body }
    static var supporting: Font { .subheadline }
    static var footnote: Font { .footnote }
    /// Group headers and captions, set in capitals.
    static var sectionHeader: Font { .footnote.weight(.semibold) }

    // MARK: Spacing, corners and targets (section 2.4)

    static let space4: CGFloat = 4
    static let space8: CGFloat = 8
    static let space12: CGFloat = 12
    static let space16: CGFloat = 16
    static let space20: CGFloat = 20
    static let space24: CGFloat = 24
    static let sideMargin: CGFloat = 16
    static let cardRadius: CGFloat = 20
    static let cardPadding: CGFloat = 16
    static let buttonHeight: CGFloat = 50
    static let buttonRadius: CGFloat = 14
    static let minimumTarget: CGFloat = 44
    static let rowHeight: CGFloat = 48
    static let rowHeightWithSecondLine: CGFloat = 60
}

// MARK: Shared parts of the phone's screens

/// A card on a black ground: Surface fill, radius 20, padding 16.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) { content }
            .padding(Theme.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

/// A caption in capitals: `NEXT UP`, `LAST WORKOUT`.
struct Caption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.sectionHeader)
            .textCase(.uppercase)
            .foregroundStyle(Theme.quiet)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A small capsule naming a workout's state.
struct Chip: View {
    let text: String
    let systemImage: String
    let tint: Color

    var body: some View {
        Label {
            Text(text).foregroundStyle(Theme.yours)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(tint)
        }
        .font(Theme.footnote.weight(.semibold))
        .padding(.horizontal, Theme.space12)
        .padding(.vertical, Theme.space4 + 2)
        .background(Theme.raised, in: Capsule())
    }
}

/// A banner: a glyph in the banner's colour, a title and one sentence. Read as one element.
struct BannerView: View {
    let title: String
    let detail: String
    let failed: Bool
    let accessibilityText: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space12) {
            Image(systemName: failed ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(failed ? Theme.failed : Theme.caution)
            VStack(alignment: .leading, spacing: Theme.space4) {
                Text(title).font(Theme.button).foregroundStyle(Theme.yours)
                Text(detail).font(Theme.supporting).foregroundStyle(Theme.quiet)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }
}

/// One figure with its label; a dash in Quiet until the phone holds it.
struct MetricView: View {
    let label: String
    let value: String
    let received: Bool
    /// What VoiceOver says for a dash.
    var missing = "not received"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            Text(value)
                .font(Theme.metric)
                .foregroundStyle(received ? Theme.yours : Theme.quiet)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(received ? value : missing)")
    }
}

/// The full-width grey button for a secondary step such as View workout.
struct SecondaryButtonLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Theme.button)
            .foregroundStyle(Theme.suggested)
            .frame(maxWidth: .infinity, minHeight: Theme.minimumTarget)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
    }
}

/// The screen shown in place of any content when the store cannot be read: no stale numbers.
struct StoreProblemView<Destination: View>: View {
    @ViewBuilder var diagnostics: Destination

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(Theme.failed)
            Text("Could not read the store")
                .font(Theme.cardTitle)
                .foregroundStyle(Theme.yours)
            Text("Nothing is lost on the watch. Close and reopen the app; if this stays, open Diagnostics.")
                .font(Theme.supporting)
                .foregroundStyle(Theme.quiet)
            NavigationLink { diagnostics } label: { SecondaryButtonLabel(title: "Diagnostics") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
