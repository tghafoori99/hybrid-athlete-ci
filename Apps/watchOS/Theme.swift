import SwiftUI
import TrainingSession
import WatchKit

/// The watch's design tokens (screens v1, section 2) in one place: colour roles with their exact
/// hex values, type, spacing and sizes. Views use these names and nothing else.
enum Theme {
    // MARK: Colour roles (2.1)

    static var ground: Color { Color.black }
    static var surface: Color { Color(hex: 0x1C1C1E) }
    static var raised: Color { Color(hex: 0x2C2C2E) }
    static var separator: Color { Color(hex: 0x38383A) }
    static var yours: Color { Color.white }
    static var quiet: Color { Color(hex: 0xAEAEB2) }
    static var offLabel: Color { Color(hex: 0xA1A1A6) }
    static var suggested: Color { Color(hex: 0x64D2FF) }
    static var saved: Color { Color(hex: 0x30D158) }
    static var caution: Color { Color(hex: 0xFF9F0A) }
    static var failed: Color { Color(hex: 0xFF453A) }
    static var pulse: Color { Color(hex: 0xFF375F) }
    static var onFill: Color { Color.black }

    static func color(_ tone: FieldTone) -> Color {
        switch tone {
        case .suggested: return suggested
        case .yours: return yours
        case .missing: return quiet
        }
    }

    static func color(_ tone: LineTone) -> Color {
        switch tone {
        case .suggested: return suggested
        case .quiet: return quiet
        case .failed: return failed
        case .saved: return saved
        }
    }

    // MARK: Type, watch (2.2)

    static var countdown: Font { Font.system(size: 64, weight: .bold, design: .rounded).monospacedDigit() }
    static var entryNumber: Font { Font.system(size: 40, weight: .bold, design: .rounded).monospacedDigit() }
    static var metric: Font { Font.system(.title3, design: .rounded).bold().monospacedDigit() }
    static var primaryLabel: Font { Font.system(size: 18, weight: .bold) }
    static var title: Font { Font.headline }
    static var row: Font { Font.body.weight(.semibold) }
    static var label: Font { Font.footnote.weight(.medium) }
    static var caption: Font { Font.caption2.weight(.semibold) }
    static var clock: Font { Font.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit() }
    static var restOverMark: Font { Font.system(size: 12, weight: .heavy, design: .rounded) }
    static var setValue: Font { Font.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit() }

    // MARK: Spacing, corners and sizes (2.4), 46 mm values

    static let sideMargin: CGFloat = 8
    static let gap: CGFloat = 6
    static let zoneGap: CGFloat = 5
    static let primaryHeight: CGFloat = 54
    static let fieldHeight: CGFloat = 74
    static let weightFieldWidth: CGFloat = 112
    static let fieldRadius: CGFloat = 14
    static let cellHeight: CGFloat = 70
    static let cellRadius: CGFloat = 16
    static let rowRadius: CGFloat = 12
    static let minTarget: CGFloat = 44
    static let focusRing: CGFloat = 3
    /// The band at the bottom of the Now page kept clear for the page dots.
    static let pageDotsBand: CGFloat = 12
}

extension Color {
    /// An sRGB colour from a 24-bit hex value, so the roles are exact on the watch.
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1)
    }
}

/// The haptic for an event (2.5).
extension WatchHapticEvent {
    var hapticType: WKHapticType {
        switch self {
        case .start: return .start
        case .success: return .success
        case .failure: return .failure
        case .directionDown: return .directionDown
        case .stop: return .stop
        }
    }
}
