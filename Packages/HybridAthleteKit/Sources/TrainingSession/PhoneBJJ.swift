import Foundation
import TrainingStore

// F4-03: logging BJJ on the iPhone, as values (design `docs/design/screens-v1.md`, P1, P3 and section
// 8). What the sheet holds, when it may be saved and what the screens say is decided here; the views
// only lay it out. What the owner did not answer is a dash, never a zero (J2).

public enum BJJText {
    public static let emptyTitle = "No BJJ yet"
    public static let emptyDetail = "Log a class on Today."
    /// What each part means, on the sheet.
    public static let classMeaning = "Warm-up, technique, drills"
    public static let sparringMeaning = "Live rounds, not in class time"
    public static let effortMeaning = "Whole session. 1 easy, 10 all out. Can stay empty."
    /// The store did not take it. Never the store's own words: they could quote the notes (J6).
    public static let notSaved = "Not saved. Try again."
    public static let notDeleted = "Not deleted. Try again."
    /// Another version was saved, or the session was deleted, since it was opened: trying again cannot help.
    public static let changed = "The session changed. Open it again."
    public static let changedNotDeleted = "The session changed. Not deleted."
    public static let couldNotRead = "Could not read BJJ"

    public static func style(_ style: BJJStyle) -> String {
        switch style {
        case .noGi: return "No-Gi"
        case .gi: return "Gi"
        }
    }

    public static func soreness(_ soreness: BJJSoreness) -> String {
        switch soreness {
        case .notSore: return "None"
        case .light: return "Light"
        case .medium: return "Medium"
        case .strong: return "Strong"
        }
    }

    /// Why a save was refused (J4).
    public static func problem(_ problem: BJJProblem) -> String {
        switch problem {
        case .notWholeMinutes: return "Use whole minutes."
        case .noMinutes: return "Add minutes."
        case .negativeMinutes: return "Minutes cannot be negative."
        case .tooManyMinutes: return "At most \(BJJEntry.maximumMinutes) minutes."
        case .effortOutOfRange: return "Effort is 1 to 10."
        case .startInFuture: return "The start is in the future."
        }
    }

    static func title(_ entry: BJJEntry) -> String { "\(style(entry.style)) BJJ" }

    static func number(_ value: Int64?) -> String {
        guard let value else { return PhoneText.dash }
        return "\(value)"
    }
}

// MARK: The sheet

public enum BJJSaveOutcome: Equatable, Sendable {
    case saved
    /// Nothing was stored: why, in a few words.
    case refused(String)
}

/// What the Log BJJ sheet holds. Only `save` stores anything (J1).
public struct BJJDraft: Equatable, Identifiable, Sendable {
    /// Made once, when the sheet opens, so a second tap on Save is the same save (J1).
    public let sessionID: UUID
    /// The version being edited; nil for a new session.
    public let editedRevision: Int64?
    /// When the sheet opened, in whole minutes, as the date picker shows it. The default start counts
    /// back from here, not from the moment of Save, so what is on screen is what is stored.
    private let openedAtMs: Int64
    private var chosenStartMs: Int64?

    public var style: BJJStyle
    /// As typed. Empty is no time in that part.
    public var classText: String
    public var sparringText: String
    /// Nil until the owner chooses one (J2).
    public var effort: Int64?
    public var soreness: BJJSoreness?
    public var notes: String

    public var id: UUID { sessionID }
    public var isEdit: Bool { editedRevision != nil }

    /// A new session.
    public init(sessionID: UUID = UUID(), nowMs: Int64) {
        self.sessionID = sessionID
        editedRevision = nil
        openedAtMs = nowMs - nowMs % 60_000
        chosenStartMs = nil
        style = .noGi
        classText = ""
        sparringText = ""
        effort = nil
        soreness = nil
        notes = ""
    }

    /// A change to a stored session. Its start stays where it is when the minutes change.
    public init(editing session: BJJSession) {
        let entry = session.entry
        sessionID = session.sessionID
        editedRevision = session.current.revision
        openedAtMs = entry.startedAtMs
        chosenStartMs = entry.startedAtMs
        style = entry.style
        classText = entry.classMinutes == 0 ? "" : "\(entry.classMinutes)"
        sparringText = entry.sparringMinutes == 0 ? "" : "\(entry.sparringMinutes)"
        effort = entry.effort
        soreness = entry.soreness
        notes = entry.notes ?? ""
    }

    private static func minutes(_ text: String) throws -> Int64 {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty { return 0 }
        guard let minutes = Int64(typed) else { throw BJJProblem.notWholeMinutes }
        return minutes
    }

    /// Class and sparring together, or nil while what is typed cannot be a session's minutes.
    public var totalMinutes: Int64? {
        let allowed = 0...BJJEntry.maximumMinutes
        guard let classMinutes = try? Self.minutes(classText), allowed.contains(classMinutes),
              let sparringMinutes = try? Self.minutes(sparringText), allowed.contains(sparringMinutes),
              allowed.contains(classMinutes + sparringMinutes)
        else { return nil }
        return classMinutes + sparringMinutes
    }

    /// "75 min", or a dash.
    public var totalText: String {
        guard let totalMinutes, totalMinutes > 0 else { return PhoneText.dash }
        return "\(totalMinutes) min"
    }

    /// The start the owner chose; until then, the minutes entered before the sheet opened.
    public var startedAtMs: Int64 {
        chosenStartMs ?? openedAtMs - (totalMinutes ?? 0) * 60_000
    }

    /// For the date picker. Setting the start it already shows chooses nothing.
    public var startDate: Date {
        get { Date(timeIntervalSince1970: Double(startedAtMs) / 1000) }
        set {
            let ms = Int64((newValue.timeIntervalSince1970 * 1000).rounded())
            if ms != startedAtMs { chosenStartMs = ms }
        }
    }

    /// A tap on an effort target: chooses it, or clears it when it was chosen.
    public mutating func tapEffort(_ value: Int64) {
        effort = effort == value ? nil : value
    }

    /// Stores the session or the change; `store` is nil when it did not open. The same draft again
    /// stores nothing more.
    public func save(to store: AppDatabase?, nowMs: Int64 = WallClock.nowMs()) -> BJJSaveOutcome {
        guard let store else { return .refused(BJJText.notSaved) }
        do {
            let entry = BJJEntry(
                startedAtMs: startedAtMs, style: style, classMinutes: try Self.minutes(classText),
                sparringMinutes: try Self.minutes(sparringText), effort: effort, soreness: soreness, notes: notes)
            if let editedRevision {
                try store.editBJJSession(sessionID, from: editedRevision, to: entry, nowMs: nowMs)
            } else {
                try store.logBJJSession(sessionID, entry, nowMs: nowMs)
            }
            return .saved
        } catch let problem as BJJProblem {
            return .refused(BJJText.problem(problem))
        } catch StoreError.conflict(_) {
            return .refused(BJJText.changed)
        } catch {
            return .refused(BJJText.notSaved)
        }
    }
}

// MARK: UI2-3. The sheet in design v2 (S07)

/// The two parts of a session's minutes.
public enum BJJPart: Equatable, Sendable {
    case lesson
    case sparring
}

extension BJJDraft {
    /// What − and + change a part's minutes by.
    public static let minuteStep: Int64 = 5

    /// The minutes as typed for a part.
    public func text(_ part: BJJPart) -> String {
        part == .sparring ? sparringText : classText
    }

    /// − or + on a part: five minutes fewer or more, never below 0 nor above the most a session can have. Empty is 0,
    /// and 0 is shown empty, as when the sheet opens. They act only on whole minutes a part can have (0 to 300): any
    /// other text (not whole, negative, above 300, too big for a number) stays exactly as typed, for Save to say why.
    /// Nothing is added or taken away before that check.
    public mutating func step(_ part: BJJPart, up: Bool) {
        let typed = text(part).trimmingCharacters(in: .whitespacesAndNewlines)
        let steppable = 0...BJJEntry.maximumMinutes
        let current: Int64
        if typed.isEmpty {
            current = 0
        } else if let value = Int64(typed), steppable.contains(value) {
            current = value
        } else {
            return
        }
        let next = up ? min(current + Self.minuteStep, BJJEntry.maximumMinutes) : max(current - Self.minuteStep, 0)
        let shown = next == 0 ? "" : "\(next)"
        switch part {
        case .lesson: classText = shown
        case .sparring: sparringText = shown
        }
    }

    /// A tap on one of the four soreness toggles: chooses it, or clears it when it was chosen (J2: not given).
    public mutating func tapSoreness(_ value: BJJSoreness) {
        soreness = soreness == value ? nil : value
    }
}

/// The line above Save (V1): the minutes, the effort and the load they make, once. The sum itself ("Load 180 = 3 × 60
/// min") is beside the effort picker (`EffortText.loadLine`, spec section 4).
public struct PhoneBJJSaveLine: Equatable, Sendable {
    /// "60 min · effort 3 · load 180", with a dash for what is not given or cannot be worked out yet (J2).
    public let text: String
    /// "60 min, effort 3, load 180".
    public let accessibilityText: String

    public static func make(_ draft: BJJDraft) -> PhoneBJJSaveLine {
        var load: Int64?
        var spokenLoad: String?
        if let minutes = draft.totalMinutes, minutes > 0 {
            if let value = SessionLoad.make(minutes: minutes, effort: draft.effort)?.value {
                load = value
                spokenLoad = "load \(RingText.number(value))"
            } else {
                spokenLoad = "no load until effort is rated"
            }
        }
        let loadText = load.map { value -> String in HistoryText.load(value) } ?? HistoryText.noLoad
        let text = "\(draft.totalText) · effort \(BJJText.number(draft.effort)) · \(loadText)"
        let minutes = draft.totalMinutes.flatMap { value -> String? in value > 0 ? "\(value) min" : nil }
        var spoken = [minutes ?? "no minutes", draft.effort.map { value -> String in "effort \(value)" } ?? "no effort"]
        if let spokenLoad { spoken.append(spokenLoad) }
        return PhoneBJJSaveLine(text: text, accessibilityText: spoken.joined(separator: ", "))
    }
}

// MARK: Delete

public enum BJJDeleteOutcome: Equatable, Sendable {
    case deleted
    /// Nothing was deleted: why, in a few words.
    case refused(String)
}

/// The question whether to delete a session, about the version on screen when it was asked. When the
/// session has changed since, the answer deletes nothing (J3).
public struct BJJDeletion: Equatable, Sendable {
    public let sessionID: UUID
    public let revision: Int64

    public init(_ session: BJJSession) {
        sessionID = session.sessionID
        revision = session.current.revision
    }

    public func confirm(on store: AppDatabase?, nowMs: Int64 = WallClock.nowMs()) -> BJJDeleteOutcome {
        guard let store else { return .refused(BJJText.notDeleted) }
        do {
            try store.deleteBJJSession(sessionID, from: revision, nowMs: nowMs)
            return .deleted
        } catch StoreError.conflict(_) {
            return .refused(BJJText.changedNotDeleted)
        } catch {
            return .refused(BJJText.notDeleted)
        }
    }
}

// MARK: P3. History

public struct PhoneBJJRow: Equatable, Sendable {
    public let sessionID: UUID
    /// "No-Gi BJJ".
    public let title: String
    /// "Mon 30 Nov · 75 min · effort 7", with a dash for an effort not given.
    public let subtitle: String
    public let accessibilityText: String

    static func make(_ session: BJJSession, clock: PhoneClock) -> PhoneBJJRow {
        let entry = session.entry
        let title = BJJText.title(entry)
        let facts = "\(clock.day(entry.startedAtMs)) · \(entry.totalMinutes) min"
        let spoken = entry.effort.map { effort -> String in "effort \(effort)" } ?? "no effort given"
        return PhoneBJJRow(
            sessionID: session.sessionID, title: title, subtitle: "\(facts) · effort \(BJJText.number(entry.effort))",
            accessibilityText: "\(title), \(facts), \(spoken)")
    }

    /// `sessions` among the other rows, both newest start first; the other row first when equal.
    static func merge(
        _ sessions: [BJJSession], into dated: [(startedAtMs: Int64, item: PhoneHistoryItem)], clock: PhoneClock
    ) -> [(startedAtMs: Int64, item: PhoneHistoryItem)] {
        var merged: [(startedAtMs: Int64, item: PhoneHistoryItem)] = []
        var next = 0
        func takeSessions(after startedAtMs: Int64) {
            while next < sessions.count, sessions[next].entry.startedAtMs > startedAtMs {
                let session = sessions[next]
                merged.append((session.entry.startedAtMs, .bjj(make(session, clock: clock))))
                next += 1
            }
        }
        for other in dated {
            takeSessions(after: other.startedAtMs)
            merged.append(other)
        }
        takeSessions(after: .min)
        return merged
    }
}

// MARK: A session

/// What a session's screen shows. `sessions` is nil when they could not be read: that says nothing
/// about whether the session is stored.
public enum PhoneBJJScreen: Equatable, Sendable {
    case couldNotRead
    case notOnThisPhone
    case session(BJJSession)

    public static func make(_ sessionID: UUID, sessions: [BJJSession]?) -> PhoneBJJScreen {
        guard let sessions else { return .couldNotRead }
        guard let session = sessions.first(where: { item -> Bool in item.sessionID == sessionID }) else {
            return .notOnThisPhone
        }
        return .session(session)
    }
}

public struct PhoneBJJDetail: Equatable, Sendable {
    public let title: String
    /// "Mon 30 Nov · 18:30". No end: only the minutes are known.
    public let chip: String
    /// Total, effort and load.
    public let main: [PhoneMetric]
    /// Class and sparring.
    public let parts: [PhoneMetric]
    /// "Light", or a dash.
    public let soreness: String
    public let notes: String?
    /// The versions before the last edit, newest first: when each was saved, and its values.
    public let earlier: [PhoneLine]

    public static let loadMeaning = "Load is effort × minutes, in arbitrary units (AU)."

    public static func make(_ session: BJJSession, clock: PhoneClock) -> PhoneBJJDetail {
        let entry = session.entry
        return PhoneBJJDetail(
            title: BJJText.title(entry), chip: "\(clock.day(entry.startedAtMs)) · \(clock.time(entry.startedAtMs))",
            main: [
                PhoneMetric(label: "Total", value: "\(entry.totalMinutes) min"),
                PhoneMetric(label: "Effort", value: BJJText.number(entry.effort)),
                PhoneMetric(label: "Load", value: entry.load.map { load -> String in "\(load.value) AU" } ?? PhoneText.dash),
            ],
            parts: [
                PhoneMetric(label: "Class", value: "\(entry.classMinutes) min"),
                PhoneMetric(label: "Sparring", value: "\(entry.sparringMinutes) min"),
            ],
            soreness: entry.soreness.map { soreness -> String in BJJText.soreness(soreness) } ?? PhoneText.dash,
            notes: entry.notes,
            earlier: session.earlier.reversed().map { saved -> PhoneLine in
                PhoneLine(
                    title: "Saved \(clock.day(saved.savedAtMs)), \(clock.time(saved.savedAtMs))",
                    detail: values(saved.entry, clock: clock))
            })
    }

    /// "Mon 30 Nov, 18:30 · No-Gi · class 45 · sparring 30 · effort 7 · soreness light · notes".
    private static func values(_ entry: BJJEntry, clock: PhoneClock) -> String {
        var parts = [
            "\(clock.day(entry.startedAtMs)), \(clock.time(entry.startedAtMs))", BJJText.style(entry.style),
            "class \(entry.classMinutes)", "sparring \(entry.sparringMinutes)",
            "effort \(BJJText.number(entry.effort))",
        ]
        if let soreness = entry.soreness { parts.append("soreness \(BJJText.soreness(soreness).lowercased())") }
        if let notes = entry.notes { parts.append(notes) }
        return parts.joined(separator: " · ")
    }
}
