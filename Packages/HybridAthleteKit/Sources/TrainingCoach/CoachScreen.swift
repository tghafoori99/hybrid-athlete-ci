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
        let voices = answer.parts.map { part -> Voice in
            switch part {
            case .words: return .ai
            case .fact: return .record
            case .remark, .replacement: return .app
            }
        }
        let pieces = zip(voices, answer.parts).map { voice, part -> CoachWords.Piece in
            CoachWords.Piece(isWords: voice == .ai, text: part.text)
        }
        return zip(voices, CoachWords.written(pieces)).map { voice, text -> CoachShownPart in
            CoachShownPart(voice: voice, text: text)
        }
    }

    /// For VoiceOver: each is an element of its own, with its voice as the label, so that no words of the AI can sound
    /// like the start of a fact. Signs between two facts are left out.
    static func spoken(_ parts: [CoachShownPart]) -> [CoachShownPart] {
        parts.compactMap { part -> CoachShownPart? in
            let words = part.text.drop { sign -> Bool in !sign.isLetter && !sign.isNumber }
            guard !words.isEmpty else { return nil }
            let text = part.voice == .ai ? String(words) : part.text
            return CoachShownPart(voice: part.voice, text: text.trimmingCharacters(in: .whitespaces))
        }
    }
}

/// What came of a question.
public struct CoachShownReply: Equatable, Sendable {
    /// Empty without an answer.
    public let parts: [CoachShownPart]
    /// One sentence of the app: why there is no answer, or that the records changed.
    public let note: String?
    /// `CoachScreen.proposal` says whether it can be looked at now.
    fileprivate(set) var proposal: CoachProposal?
    fileprivate(set) var approvedID: UUID?

    public var isApproved: Bool { approvedID != nil }

    public var spoken: [CoachShownPart] { CoachShownPart.spoken(parts) }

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
    /// UI2-5 fix round 2: its conversation began with the second consent's grant (`CoachConversation.hasSummaryGrant`),
    /// so its answer may hold a figure of a summary. Only that decides it: not what the screen last read.
    public fileprivate(set) var mayHoldSummaries = false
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

    /// UI2-5 fix rounds 1 and 2: once the summaries are not on, an exchange whose conversation had their grant goes from
    /// the screen (rule V5), also one still being answered: what arrives for it is then not shown. Returns true when that
    /// one was still being answered, so that the app ends its call as `Stop` does. Any other exchange stays.
    @discardableResult
    public mutating func update(_ access: CoachAccessState) -> Bool {
        self.access = access
        guard access.summaries != .on, let held = exchange, held.mayHoldSummaries else { return false }
        exchange = nil
        return held.reply == nil
    }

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

    /// UI2-5 fix round 2: the question's conversation was opened, with or without the second consent's grant.
    public mutating func opened(_ conversation: CoachConversation, for id: Int) {
        guard exchange?.id == id else { return }
        exchange?.mayHoldSummaries = conversation.hasSummaryGrant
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

    /// To look at and approve. None while the question in the field shows a caution (T7).
    public var proposal: CoachProposal? { caution == nil ? exchange?.reply?.proposal : nil }

    public func canApprove(_ id: UUID) -> Bool { proposal?.id == id }

    /// `Not now`. Nothing is stored.
    public mutating func decline() { exchange?.reply?.proposal = nil }

    /// `Approve`, for the change that is displayed. A second tap does nothing. After a refusal because something changed
    /// there is nothing to approve any more, also if it changes back: the owner was told to ask again.
    public mutating func approve(
        _ id: UUID, on store: AppDatabase?,
        now: () -> (ms: Int64, timeZone: TimeZone) = { (ms: WallClock.nowMs(), timeZone: TimeZone.current) }
    ) -> BlockApproveOutcome {
        if exchange?.reply?.approvedID == id { return .approved }
        guard let proposal, proposal.id == id else { return .refused(CoachText.changed) }
        let outcome = proposal.approve(on: store, now: now)
        if outcome == .approved { exchange?.reply?.approvedID = id }
        if outcome == .approved || outcome == .refused(CoachText.changed) { exchange?.reply?.proposal = nil }
        return outcome
    }
}
