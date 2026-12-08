import Foundation
import TrainingSession
import TrainingStore

// F5-04a: what the Coach tab shows, as a value. The app draws it and forwards taps. Questions and answers are only here,
// so they are gone when the app closes.

extension CoachRemark {
    /// The question is not complete yet.
    var asksBack: Bool {
        switch self {
        case .whichExercise, .whichPeriod, .howManyMinutes: return true
        case .cannotAssess: return false
        }
    }
}

/// A piece of an answer, and whose it is.
public struct CoachShownPart: Equatable, Sendable {
    public enum Voice: String, CaseIterable, Sendable {
        case ai = "AI"
        /// Only for a fact of the answer.
        case record = "Your records"
        /// The app's fixed words.
        case app = "App"
    }

    public let voice: Voice
    /// With the spaces around it: all parts together are the text.
    public let text: String

    /// In the order of the answer, with the text that the engine checked.
    static func parts(_ answer: CoachAnswer) -> [CoachShownPart] {
        var pieces: [CoachWords.Piece] = []
        var length = 0
        return answer.parts.map { part -> CoachShownPart in
            let voice: Voice
            switch part {
            case .words: voice = .ai
            case .fact: voice = .record
            case .remark, .replacement: voice = .app
            }
            pieces.append(CoachWords.Piece(isWords: voice == .ai, text: part.text))
            // `join` only ever adds to the end. By scalars: a name can begin with a sign that joins the one before it.
            let all = CoachWords.join(pieces).unicodeScalars
            let added = String(String.UnicodeScalarView(all.dropFirst(length)))
            length = all.count
            return CoachShownPart(voice: voice, text: added)
        }
    }

    /// "AI: You did. Your records: Press." Signs between two facts are left out.
    static func spoken(_ parts: [CoachShownPart]) -> String {
        parts.compactMap { part -> String? in
            let words = part.text.drop { sign -> Bool in !sign.isLetter && !sign.isNumber }
            guard !words.isEmpty else { return nil }
            let text = part.voice == .ai ? String(words) : part.text
            let sentence = "\(part.voice.rawValue): \(text.trimmingCharacters(in: .whitespaces))"
            return ".?!".contains(sentence.last ?? " ") ? sentence : sentence + "."
        }.joined(separator: " ")
    }
}

/// What came of a question.
public struct CoachShownReply: Equatable, Sendable {
    /// Empty without an answer.
    public let parts: [CoachShownPart]
    /// One sentence of the app: why there is no answer, or that the records changed.
    public let note: String?
    /// To look at and approve.
    public fileprivate(set) var proposal: CoachProposal?
    public fileprivate(set) var isApproved = false

    public var accessibilityText: String { CoachShownPart.spoken(parts) }

    /// After a caution there is no change to approve, whatever the outcome has (T7).
    init(_ outcome: CoachOutcome, hasCaution: Bool) {
        switch outcome.result {
        case .answer(let answer):
            parts = CoachShownPart.parts(answer)
            note = answer.isStale ? CoachAnswer.staleText : nil
            proposal = hasCaution ? nil : answer.proposal
        case .noAnswer(let reason):
            parts = []
            note = CoachText.problem(reason)
        case .failed(let failure):
            parts = []
            note = CoachText.problem(failure)
        }
    }
}

/// A question that was asked. One at a time.
public struct CoachExchange: Equatable, Identifiable, Sendable {
    /// Another one for every question.
    public let id: Int
    /// As typed.
    public let question: String
    /// There at once: it needs no provider.
    public let caution: String?
    /// Nil while it is being answered.
    public fileprivate(set) var reply: CoachShownReply?
}

public struct CoachScreen: Equatable, Sendable {
    public let provider: CoachProviderInfo
    public private(set) var access: CoachAccessState
    /// The field.
    public var question = ""
    public private(set) var exchange: CoachExchange?
    private var lastID = 0

    public init(provider: CoachProviderInfo, access: CoachAccessState) {
        self.provider = provider
        self.access = access
    }

    public mutating func update(_ access: CoachAccessState) { self.access = access }

    private var isEmpty: Bool { question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public var isAsking: Bool { exchange.map { exchange -> Bool in exchange.reply == nil } ?? false }

    public var canAsk: Bool { access.step == .ready && !isAsking && !isEmpty }

    /// To tap into the field while it is empty.
    public var examples: [String] { isEmpty && !isAsking ? CoachText.examples : [] }

    /// For the question in the field, before it is asked. One that was asked has its own.
    public var caution: String? {
        exchange?.question == question ? nil : CoachEngine.caution(for: question)
    }

    /// The question to send, or nil when none can be asked now. It stays in the field until there is an answer, and takes
    /// the place of the last question and its answer.
    public mutating func ask() -> CoachExchange? {
        guard canAsk else { return nil }
        lastID += 1
        let asked = CoachExchange(
            id: lastID, question: question, caution: CoachEngine.caution(for: question), reply: nil)
        exchange = asked
        return asked
    }

    /// Nothing is shown for a question that was stopped, replaced, or asked before the coach was turned off (T3).
    public mutating func arrived(_ outcome: CoachOutcome, for id: Int) {
        guard var asked = exchange, asked.id == id, isAsking else { return }
        asked.reply = CoachShownReply(outcome, hasCaution: asked.caution != nil)
        exchange = asked
        // After anything else the question stays, to complete it or to ask it again.
        guard case .answer(let answer) = outcome.result, !answer.isStale else { return }
        let asksBack = answer.parts.contains { part -> Bool in
            if case .remark(let remark) = part { return remark.asksBack }
            return false
        }
        if !asksBack { question = "" }
    }

    /// The question is still in the field.
    public mutating func stop() {
        if isAsking { exchange = nil }
    }

    /// Nothing that was asked or answered is left.
    public mutating func turnOff() {
        exchange = nil
        question = ""
    }

    // MARK: A proposed change

    /// `Not now`. Nothing is stored.
    public mutating func decline() { exchange?.reply?.proposal = nil }

    /// `Approve`, for the change that is on the screen. A second tap does nothing.
    public mutating func approve(
        on store: AppDatabase?,
        now: () -> (ms: Int64, timeZone: TimeZone) = { (ms: WallClock.nowMs(), timeZone: TimeZone.current) }
    ) -> BlockApproveOutcome {
        guard let proposal = exchange?.reply?.proposal else {
            return exchange?.reply?.isApproved == true ? .approved : .refused(CoachText.changed)
        }
        let outcome = proposal.approve(on: store, now: now)
        if outcome == .approved {
            exchange?.reply?.proposal = nil
            exchange?.reply?.isApproved = true
        }
        return outcome
    }
}
