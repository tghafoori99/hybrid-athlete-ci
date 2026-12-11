import Foundation
import TrainingSession
import TrainingStore

// F5-03: one question to a coach. The engine reads the store once, lets a provider call the tools, checks the answer
// and gives back a value. It writes nothing, and nothing in the rest of the package knows of it.

/// Whoever answers. There is none in this package: F5-04 decides on one.
public protocol CoachProvider: Sendable {
    /// One message to one reply, in the form of `CoachReply`. It has to end soon after its task is cancelled: until it
    /// has ended, the engine sends nothing more.
    func reply(to message: CoachOutgoing) async throws -> Data
}

public enum CoachProviderError: Error, Equatable, Sendable {
    case refusedKey
    case rateLimited
    case unavailable
    /// F5-04b: the AI declined the question, also after its fallback.
    case declined
    /// F5-04b: the reply did not end within its most tokens.
    case tooLong
    /// F5-04b: any other error of the service, or a reply that is none.
    case noAnswer
}

/// A number outside its range becomes the nearest one inside.
public struct CoachLimits: Equatable, Sendable {
    static let longestQuestion = 4_000

    /// Messages to the provider.
    public let rounds: Int
    /// Tool calls over the whole conversation.
    public let calls: Int
    /// Of one message, in either direction.
    public let messageBytes: Int
    /// For the whole conversation.
    public let time: Duration
    public let questionBytes: Int

    public init(
        rounds: Int = 8, calls: Int = 12, messageBytes: Int = 64_000, time: Duration = .seconds(60),
        questionBytes: Int = 2_000
    ) {
        self.rounds = min(max(rounds, 1), 20)
        self.calls = min(max(calls, 0), 40)
        self.messageBytes = min(max(messageBytes, 0), 1_000_000)
        self.time = min(max(time, .zero), .seconds(300))
        self.questionBytes = min(max(questionBytes, 0), Self.longestQuestion)
    }
}

/// Why a conversation ended before an answer.
public enum CoachFailure: String, Error, CaseIterable, Sendable {
    case noProvider
    /// The question is the owner's words, and the policy does not allow those.
    case notAllowed
    /// Empty or too long.
    case badQuestion
    /// An earlier call of this engine has not ended yet.
    case busy
    case tooManyRounds, tooManyCalls, messageTooLarge, timeout
    case refusedKey, rateLimited, unavailable, brokenMessage
    case cancelled
    case storeNotRead
    /// F5-04a: the next message could cost more than is left of the month's limit. It was not sent.
    case limitReached
    /// F5-04a: consent, key and spending could not be read, or what the next message can cost could not be kept. It was
    /// not sent.
    case costNotKept
    /// F5-04b: the AI declined the question.
    case declined
    /// F5-04b: the service gave no answer.
    case noAnswer
}

/// F5-04a: `CoachMeter` did not let a message through. Nothing outside this package can throw it.
struct CoachStop: Error {
    let failure: CoachFailure
}

public enum CoachNoAnswer: Equatable, Sendable {
    /// Refused, asked for once more, and refused again.
    case refused(CoachRefusal)
    /// The change does not fit the runs, or what was trained. The provider does not hear of it.
    case changeDoesNotFit(BlockStepProblem)
}

public enum CoachAnswerPart: Equatable, Sendable {
    case words(String)
    case fact(CoachFact)
    case remark(CoachRemark)
    /// The second one is listed as an alternative of the first.
    case replacement(of: CoachFact, with: CoachFact)

    /// As the app writes it.
    var text: String {
        switch self {
        case .words(let words): return words
        case .fact(let fact): return fact.shown
        case .remark(let remark): return remark.text
        case .replacement(of: let exercise, with: let other): return "\(other.shown) instead of \(exercise.shown)"
        }
    }
}

/// For a later review screen. An approval has to make it again from the records as they are then, inside its own
/// transaction, and to store it only if the two are equal (`again`).
public struct CoachProposal: Equatable, Sendable {
    public let blockID: UUID
    /// The number of the version the steps are for.
    public let version: Int64
    public let steps: [BlockStep]
    public let before: BlockPlan
    /// What the steps came to when the answer was given. To look at.
    public let draft: BlockDraft
    /// The library's workouts on the days that change, before or after, as in a suggestion of F5-02.
    public let workouts: [WorkoutDetails]
    /// F5-04a: what the card and the review show. A part of the proposal, so that an approval also needs the same words
    /// on the screen.
    public let change: PhoneBlockChange

    /// Throws a `BlockStepProblem`.
    init(
        _ steps: [BlockStep], of blockID: UUID, version: Int64, facts: BlockFacts, versionID: UUID = UUID()
    ) throws {
        let made = try facts.draft(steps, of: blockID, version: version, versionID: versionID)
        self.blockID = blockID
        self.version = version
        self.steps = steps
        before = facts.block.plan
        draft = made
        workouts = facts.library.details(changing: facts.block.plan, to: made.plan)
        change = PhoneBlockChange(from: facts.block.plan, to: made.plan, library: facts.library)
    }

    /// The same steps with other facts. Throws a `BlockStepProblem` if they are no longer possible.
    public func again(_ facts: BlockFacts) throws -> CoachProposal {
        try CoachProposal(steps, of: blockID, version: version, facts: facts, versionID: draft.versionID)
    }
}

public struct CoachAnswer: Equatable, Sendable {
    public static let staleText = "Your records changed while this was made. Ask again."

    public let parts: [CoachAnswerPart]
    /// As the app writes it: the words are the provider's, every fact, remark and replacement the app's.
    public let text: String
    /// Never with `isStale`.
    public let proposal: CoachProposal?
    /// Something was stored since the facts were read, or it is another day or time zone.
    public let isStale: Bool
}

public enum CoachResult: Equatable, Sendable {
    case answer(CoachAnswer)
    case noAnswer(CoachNoAnswer)
    case failed(CoachFailure)
}

public struct CoachOutcome: Equatable, Sendable {
    /// To show before anything else.
    public let caution: String?
    public let result: CoachResult
}

/// The time of a conversation. Its values are test seams: the apps never set one.
struct CoachPace: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    var wait: @Sendable (ContinuousClock.Instant) async throws -> Void = { end -> Void in
        try await Task.sleep(until: end, clock: .continuous)
    }
    /// The task of a call has begun and did nothing yet.
    var begins: @Sendable () async -> Void = {}
    /// The task of a call has made room for the next one.
    var ends: @Sendable () -> Void = {}

    func check(_ deadline: ContinuousClock.Instant) throws {
        guard !Task.isCancelled else { throw CoachFailure.cancelled }
        guard now() < deadline else { throw CoachFailure.timeout }
    }
}

public struct CoachEngine: Sendable {
    private let store: AppDatabase
    private let provider: (any CoachProvider)?
    private let policy: CoachPolicy
    let limits: CoachLimits
    private let timeZone: @Sendable () -> TimeZone
    private let nowMs: @Sendable () -> Int64
    private let pace: CoachPace
    private let line: CoachLine
    /// F5-04c: the summaries are read only through this, while the owner's second consent still holds as it did when
    /// the conversation began. Without it, or when it does not hold, a policy that allows the summaries reads nothing of
    /// them, and the conversation ends.
    private let summaryGuard: CoachSummaryGuard?

    public init(
        store: AppDatabase, provider: (any CoachProvider)?, policy: CoachPolicy = CoachPolicy(),
        limits: CoachLimits = CoachLimits(), timeZone: @escaping @Sendable () -> TimeZone = { .current },
        nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() }
    ) {
        self.init(
            store: store, provider: provider, policy: policy, limits: limits, timeZone: timeZone, nowMs: nowMs,
            pace: CoachPace())
    }

    init(
        store: AppDatabase, provider: (any CoachProvider)?, policy: CoachPolicy, limits: CoachLimits,
        timeZone: @escaping @Sendable () -> TimeZone, nowMs: @escaping @Sendable () -> Int64, pace: CoachPace,
        line: CoachLine = CoachLine(), summaryGuard: CoachSummaryGuard? = nil
    ) {
        self.summaryGuard = summaryGuard
        self.store = store
        self.provider = provider
        self.policy = policy
        self.limits = limits
        self.timeZone = timeZone
        self.nowMs = nowMs
        self.pace = pace
        self.line = line
    }

    /// F5-01's fixed text when the question names pain, dizziness, chest trouble or an injury. It needs no provider,
    /// so a screen can show it at once. Nil for a question that is too long for any engine.
    public static func caution(for question: String) -> String? {
        guard question.utf8.count <= CoachLimits.longestQuestion else { return nil }
        return CoachWords.needsCaution(question) ? BlockText.caution : nil
    }

    /// Never throws: whatever goes wrong is a value. Nothing is waited for longer than the limit, except for a read of
    /// the store that has begun.
    public func ask(_ question: String) async -> CoachOutcome {
        guard question.utf8.count <= limits.questionBytes else {
            return CoachOutcome(caution: nil, result: .failed(.badQuestion))
        }
        let caution = Self.caution(for: question)
        do {
            return CoachOutcome(caution: caution, result: try await converse(question, takesChange: caution == nil))
        } catch let failure as CoachFailure {
            return CoachOutcome(caution: caution, result: .failed(failure))
        } catch {
            return CoachOutcome(caution: caution, result: .failed(.storeNotRead))
        }
    }

    private func converse(_ question: String, takesChange: Bool) async throws -> CoachResult {
        guard let provider else { throw CoachFailure.noProvider }
        guard policy.allows([.words]) else { throw CoachFailure.notAllowed }
        let isEmpty = question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !isEmpty else { throw CoachFailure.badQuestion }
        // Before the read, which would be for nothing. The line is taken with the message.
        guard line.isFree else { throw CoachFailure.busy }
        let deadline = pace.now().advanced(by: limits.time)
        try pace.check(deadline)
        // F5-04c: runs and the figures of workouts only with the second consent, and only while it still holds.
        let summaries = policy.allows([.summaries])
        if summaries, summaryGuard == nil { throw CoachFailure.cancelled }
        let read = try store.coachRead(timeZone: timeZone(), nowMs: nowMs(), summaries: summaries, guarded: summaryGuard)
        if summaries, read.summaries == nil { throw CoachFailure.cancelled }

        var turns: [CoachToolResult] = []
        var given: [String: CoachFact] = [:]
        var refusal: CoachRefusal?
        for _ in 0..<limits.rounds {
            // F5-04c: the summaries never take the room of the answer. The results stay whole, and each message has
            // what fits of them then: a row left out once can come back. What was sent stays given as it was sent.
            let sent = try Self.fitted(
                turns, question: question, refusal: refusal, policy: policy, limit: limits.messageBytes)
            let message = try CoachGate.message(question: question, turns: sent, refusal: refusal, policy: policy)
            guard message.data.count <= limits.messageBytes else { throw CoachFailure.messageTooLarge }
            for turn in sent {
                for fact in CoachGate.open(turn.facts, policy) { given[fact.id] = fact }
            }
            let data = try await self.reply(from: provider, to: message, before: deadline)
            guard data.count <= limits.messageBytes, let reply = CoachReply(data) else { throw CoachFailure.brokenMessage }
            switch reply {
            case .calls(let calls):
                guard !calls.isEmpty else { throw CoachFailure.brokenMessage }
                guard turns.count + calls.count <= limits.calls else { throw CoachFailure.tooManyCalls }
                for call in calls {
                    try pace.check(deadline)
                    // F5-04c: a tool that was not offered is refused, and nothing is worked out for it.
                    guard CoachGate.offers(call.tool, policy) else {
                        turns.append(CoachToolResult(call: call, facts: [], isValid: false))
                        continue
                    }
                    turns.append(CoachTools.run(call, number: turns.count + 1, read: read, given: given))
                }
            case .answer(let parts, let change):
                let checked: Checked
                do {
                    checked = try Self.check(parts, change, read: read, given: given, takesChange: takesChange)
                } catch let reason as CoachRefusal {
                    guard refusal == nil else { return .noAnswer(.refused(reason)) }
                    refusal = reason
                    continue
                }
                // The provider gets no message after this one, so nothing below can tell it anything.
                return try finish(checked, read: read, before: deadline)
            }
        }
        throw CoachFailure.tooManyRounds
    }

    // MARK: Room for the summaries (F5-04c)

    /// Left free in a message after the summaries: for a refusal and the calls of a later round.
    static let summaryMargin = 2_000

    /// Before each message, from the whole results: every summary turn of the conversation keeps its newest whole
    /// rows, as many as let the message stay `summaryMargin` bytes under `limit`. First one number of rows for all, then
    /// each, the latest turn first, as many more as still fit, so that each keeps what fits. Older rows are left out,
    /// and nothing says so. The facts that stay keep their IDs. Every other turn stays as it is. If even no row fits, none is kept, and the
    /// message is as small as it can be.
    static func fitted(
        _ turns: [CoachToolResult], question: String, refusal: CoachRefusal?, policy: CoachPolicy, limit: Int
    ) throws -> [CoachToolResult] {
        let all = Dictionary(uniqueKeysWithValues: turns.indices.compactMap { index -> (Int, Int)? in
            let rows = CoachTools.rows(turns[index])
            return turns[index].call.tool.isSummary && rows > 0 ? (index, rows) : nil
        })
        func kept(_ rows: [Int: Int]) -> [CoachToolResult] {
            turns.indices.map { index -> CoachToolResult in
                rows[index].map { count -> CoachToolResult in CoachTools.newest(turns[index], rows: count) } ?? turns[index]
            }
        }
        func fits(_ rows: [Int: Int]) throws -> Bool {
            let message = try CoachGate.message(question: question, turns: kept(rows), refusal: refusal, policy: policy)
            return message.data.count <= limit - summaryMargin
        }
        guard !all.isEmpty, try !fits(all) else { return turns }
        func capped(_ most: Int) -> [Int: Int] { all.mapValues { rows -> Int in min(rows, most) } }
        // One number for all: `low` fits, or is 0, and `high` does not.
        var low = 0
        var high = all.values.max() ?? 0
        while high - low > 1 {
            let middle = (low + high) / 2
            if try fits(capped(middle)) { low = middle } else { high = middle }
        }
        var rows = capped(low)
        // Then each, the latest first, as many more as still fit.
        for index in all.keys.sorted(by: >) {
            var fitting = rows[index] ?? 0
            var over = (all[index] ?? 0) + 1
            while over - fitting > 1 {
                let middle = (fitting + over) / 2
                var tried = rows
                tried[index] = middle
                if try fits(tried) { fitting = middle } else { over = middle }
            }
            rows[index] = fitting
        }
        return kept(rows)
    }

    // MARK: An answer

    /// An answer that can be shown, and a change that still has to be checked with everything that is stored.
    struct Checked {
        struct Change {
            let blockID: UUID
            let version: Int64
            let steps: [BlockStep]
        }

        let parts: [CoachAnswerPart]
        let text: String
        let change: Change?
    }

    /// With what the provider may know. Throws a `CoachRefusal`.
    static func check(
        _ parts: [CoachPart], _ change: CoachChange?, read: CoachRead, given: [String: CoachFact], takesChange: Bool
    ) throws -> Checked {
        if let problem = CoachWords.problem(parts) { throw problem }
        func fact(_ id: String) throws -> CoachFact {
            guard let fact = given[id] else { throw CoachRefusal.unknownFact }
            return fact
        }
        let written = try parts.map { part -> CoachAnswerPart in
            switch part {
            case .words(let words): return .words(words)
            case .fact(let id): return .fact(try fact(id))
            case .remark(let remark): return .remark(remark)
            case .replacement(of: let id, with: let otherID):
                let exercise = try fact(id)
                let other = try fact(otherID)
                guard other.kind == .alternative, other.about == exercise.id else { throw CoachRefusal.substitute }
                return .replacement(of: exercise, with: other)
            }
        }
        let text = CoachWords.join(written.map { part -> CoachWords.Piece in
            if case .words(let words) = part { return CoachWords.Piece(isWords: true, text: words) }
            return CoachWords.Piece(isWords: false, text: part.text)
        })
        guard let change else { return Checked(parts: written, text: text, change: nil) }
        guard takesChange else { throw CoachRefusal.changeAfterCaution }
        // Before the block is looked at: otherwise the reason would tell whether there is one.
        guard case .version(blockID: let blockID, number: let number)? = try fact(change.version).link else {
            throw CoachRefusal.unknownFact
        }
        let steps = try change.steps.map { step -> BlockStep in try Self.step(step, given) }
        guard let active = read.block else { throw CoachRefusal.notPossible }
        do {
            try active.check(steps, library: read.library, today: read.today)
        } catch let problem as BlockStepProblem {
            throw CoachRefusal(problem)
        }
        return Checked(
            parts: written, text: text, change: Checked.Change(blockID: blockID, version: number, steps: steps))
    }

    private static func step(_ step: CoachChange.Step, _ given: [String: CoachFact]) throws -> BlockStep {
        func place(_ id: String) throws -> BlockSessionPlace {
            guard case .session(let place)? = given[id]?.link else { throw CoachRefusal.unknownFact }
            return place
        }
        switch step {
        case .move(session: let id, weekday: let weekday): return .move(try place(id), toWeekday: weekday)
        case .takeOut(session: let id): return .takeOut(try place(id))
        case .useWorkout(session: let id, workout: let workout):
            guard case .workout(let workoutID)? = given[workout]?.link else { throw CoachRefusal.unknownFact }
            return .useWorkout(try place(id), workoutID)
        }
    }

    /// The only place that reads runs, once and only for a change. An answer from before a change in the store is not
    /// asked for again: that would tell the provider so.
    private func finish(
        _ answer: Checked, read: CoachRead, before deadline: ContinuousClock.Instant
    ) throws -> CoachResult {
        try pace.check(deadline)
        let proposal = Result { () throws -> CoachProposal? in
            try answer.change.map { change -> CoachProposal in try propose(change, read) }
        }
        let zone = timeZone()
        let isSameDay = zone == read.timeZone && TrainingDay(nowMs(), timeZone: zone) == read.today
        let isStale = try !isSameDay || store.changeToken() != read.token
        try pace.check(deadline)
        if isStale {
            return .answer(CoachAnswer(
                parts: answer.parts, text: "\(CoachAnswer.staleText) \(answer.text)", proposal: nil, isStale: true))
        }
        do {
            return .answer(CoachAnswer(
                parts: answer.parts, text: answer.text, proposal: try proposal.get(), isStale: false))
        } catch let problem as BlockStepProblem {
            return .noAnswer(.changeDoesNotFit(problem))
        }
    }

    private func propose(_ change: Checked.Change, _ read: CoachRead) throws -> CoachProposal {
        guard let facts = try store.blockFacts(timeZone: read.timeZone, nowMs: read.nowMs) else {
            throw BlockStepProblem.oldVersion
        }
        return try CoachProposal(change.steps, of: change.blockID, version: change.version, facts: facts)
    }

    // MARK: The provider

    /// The first of a reply, the deadline and the end of this task. A provider that does not stop when it is cancelled
    /// is left behind, and the line stays taken until it does.
    private func reply(
        from provider: any CoachProvider, to message: CoachOutgoing, before deadline: ContinuousClock.Instant
    ) async throws -> Data {
        let line = self.line
        let pace = self.pace
        try pace.check(deadline)
        guard line.take() else { throw CoachFailure.busy }
        let (stream, continuation) = AsyncStream.makeStream(
            of: Result<Data, CoachFailure>.self, bufferingPolicy: .bufferingOldest(1))
        let asking = Task {
            let result: Result<Data, CoachFailure>
            await pace.begins()
            do {
                // This task can begin long after it was made, when nobody waits for it any more.
                try pace.check(deadline)
                result = .success(try await provider.reply(to: message))
            } catch {
                result = .failure(Self.failure(error))
            }
            line.leave()
            pace.ends()
            continuation.yield(result)
        }
        let waiting = Task {
            try await pace.wait(deadline)
            continuation.yield(.failure(.timeout))
        }
        defer {
            asking.cancel()
            waiting.cancel()
            continuation.finish()
        }
        for await first in stream {
            try pace.check(deadline)
            return try first.get()
        }
        // The stream ends by itself only when this task is cancelled.
        throw CoachFailure.cancelled
    }

    /// Without the error's own text, which can quote what was sent.
    private static func failure(_ error: any Error) -> CoachFailure {
        if let stop = error as? CoachStop { return stop.failure }
        switch error {
        case CoachProviderError.refusedKey: return .refusedKey
        case CoachProviderError.rateLimited: return .rateLimited
        case CoachProviderError.declined: return .declined
        case CoachProviderError.tooLong: return .messageTooLarge
        case CoachProviderError.noAnswer: return .noAnswer
        default: return .unavailable
        }
    }
}

/// At most one call of an engine and its copies is open.
final class CoachLine: @unchecked Sendable {
    private let lock = NSLock()
    private var isTaken = false

    var isFree: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isTaken
    }

    /// False while an earlier call has not ended.
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isTaken else { return false }
        isTaken = true
        return true
    }

    func leave() {
        lock.lock()
        defer { lock.unlock() }
        isTaken = false
    }
}
