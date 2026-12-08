import Foundation
import TrainingSession
import TrainingStore

// F5-03: one question to a coach. The engine reads the store once, lets a provider call the tools, checks the answer
// and gives back a value. It writes nothing, and nothing in the rest of the package knows of it.

/// Whoever answers. There is none in this package: F5-04 decides on one.
public protocol CoachProvider: Sendable {
    /// One message to one reply, in the form of `CoachReply`.
    func reply(to message: CoachOutgoing) async throws -> Data
}

public enum CoachProviderError: Error, Equatable, Sendable {
    case refusedKey
    case rateLimited
    case unavailable
}

public struct CoachLimits: Equatable, Sendable {
    /// Messages to the provider.
    public var rounds = 8
    /// Tool calls over the whole conversation.
    public var calls = 12
    /// Of one message, in either direction.
    public var messageBytes = 64_000
    /// For the whole conversation.
    public var time: Duration = .seconds(60)
    public var questionBytes = 2_000

    public init() {}
}

/// Why a conversation ended before an answer.
public enum CoachFailure: String, Error, CaseIterable, Sendable {
    case noProvider
    /// The question is the owner's words, and the policy does not allow those.
    case notAllowed
    /// Empty or too long.
    case badQuestion
    case tooManyRounds, tooManyCalls, messageTooLarge, timeout
    case refusedKey, rateLimited, unavailable, brokenMessage
    case cancelled
    case storeNotRead
}

public enum CoachNoAnswer: Equatable, Sendable {
    /// Refused, asked for once more, and refused again.
    case refused(CoachRefusal)
    /// The change does not fit what was trained. Asking again would tell the provider so.
    case changeDoesNotFit(BlockStepProblem)
}

public enum CoachAnswerPart: Equatable, Sendable {
    case words(String)
    case fact(CoachFact)
}

/// For a later review screen. Only F5-01's approval can store the draft, and it checks it again.
public struct CoachProposal: Equatable, Sendable {
    public let before: BlockPlan
    public let draft: BlockDraft
}

public struct CoachAnswer: Equatable, Sendable {
    public static let staleText = "Your records changed while this was made. Ask again."

    public let parts: [CoachAnswerPart]
    /// As the app writes it: the words are the provider's, every figure, date and name is a fact's.
    public let text: String
    /// Never with `isStale`.
    public let proposal: CoachProposal?
    /// The store, the day or the time zone changed since the facts were read.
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

public struct CoachEngine: Sendable {
    private let store: AppDatabase
    private let provider: (any CoachProvider)?
    private let policy: CoachPolicy
    private let limits: CoachLimits
    private let timeZone: @Sendable () -> TimeZone
    private let nowMs: @Sendable () -> Int64

    public init(
        store: AppDatabase, provider: (any CoachProvider)?, policy: CoachPolicy = CoachPolicy(),
        limits: CoachLimits = CoachLimits(), timeZone: @escaping @Sendable () -> TimeZone = { .current },
        nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() }
    ) {
        self.store = store
        self.provider = provider
        self.policy = policy
        self.limits = limits
        self.timeZone = timeZone
        self.nowMs = nowMs
    }

    /// F5-01's fixed text when the question names pain, dizziness, chest trouble or an injury. It needs no provider,
    /// so a screen can show it at once.
    public static func caution(for question: String) -> String? {
        CoachWords.needsCaution(question) ? BlockText.caution : nil
    }

    /// Never throws and never waits longer than the limit: whatever goes wrong is a value.
    public func ask(_ question: String) async -> CoachOutcome {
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
        let asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty, asked.utf8.count <= limits.questionBytes else { throw CoachFailure.badQuestion }
        let deadline = ContinuousClock.now.advanced(by: limits.time)
        let read = try store.coachRead(timeZone: timeZone(), nowMs: nowMs())

        var turns: [CoachToolResult] = []
        var given: [String: CoachFact] = [:]
        var refusal: CoachRefusal?
        for _ in 0..<limits.rounds {
            let message = try CoachGate.message(question: asked, turns: turns, refusal: refusal, policy: policy)
            guard message.data.count <= limits.messageBytes else { throw CoachFailure.messageTooLarge }
            for turn in turns {
                for fact in CoachGate.open(turn.facts, policy) { given[fact.id] = fact }
            }
            let data = try await Self.reply(from: provider, to: message, before: deadline)
            guard data.count <= limits.messageBytes, let reply = CoachReply(data) else { throw CoachFailure.brokenMessage }
            switch reply {
            case .calls(let calls):
                guard !calls.isEmpty else { throw CoachFailure.brokenMessage }
                guard turns.count + calls.count <= limits.calls else { throw CoachFailure.tooManyCalls }
                for call in calls {
                    turns.append(CoachTools.run(call, number: turns.count + 1, read: read, given: given))
                }
            case .answer(let parts, let change):
                do {
                    let proposal = try Self.check(parts, change, read: read, given: given, takesChange: takesChange)
                    return .answer(try finish(parts, proposal, read: read, given: given))
                } catch let problem as BlockStepProblem {
                    guard let reason = CoachRefusal(problem) else { return .noAnswer(.changeDoesNotFit(problem)) }
                    guard refusal == nil else { return .noAnswer(.refused(reason)) }
                    refusal = reason
                } catch let reason as CoachRefusal {
                    guard refusal == nil else { return .noAnswer(.refused(reason)) }
                    refusal = reason
                }
            }
        }
        throw CoachFailure.tooManyRounds
    }

    // MARK: An answer

    /// Throws a `CoachRefusal` or a `BlockStepProblem`.
    static func check(
        _ parts: [CoachPart], _ change: CoachChange?, read: CoachRead, given: [String: CoachFact], takesChange: Bool
    ) throws -> CoachProposal? {
        if let problem = CoachWords.problem(parts) { throw problem }
        var facts: [CoachFact] = []
        for case .fact(let id) in parts {
            guard let fact = given[id] else { throw CoachRefusal.unknownFact }
            facts.append(fact)
        }
        if CoachWords.speaksOfSubstitute(parts) {
            let named = facts.filter { fact -> Bool in fact.kind == .exercise || fact.kind == .alternative }
            let calls = Set(named.map { fact -> Int in fact.call })
            let isListed = calls.allSatisfy { call -> Bool in
                given.values.contains { fact -> Bool in fact.call == call && fact.kind == .alternativeCount }
            }
            guard calls.count <= 1, isListed else { throw CoachRefusal.substitute }
        }
        guard let change else { return nil }
        guard takesChange else { throw CoachRefusal.changeAfterCaution }
        let steps = try change.steps.map { step -> BlockStep in try Self.step(step, given) }
        guard let current = read.block else { throw CoachRefusal.notPossible }
        return CoachProposal(before: current.block.plan, draft: try current.draft(steps, version: change.version))
    }

    private static func step(_ step: CoachChange.Step, _ given: [String: CoachFact]) throws -> BlockStep {
        func place(_ id: String) throws -> BlockSessionPlace {
            guard case .session(let place)? = given[id]?.link else { throw CoachRefusal.unknownFact }
            return place
        }
        switch step {
        case .move(session: let id, weekday: let weekday): return .move(try place(id), toWeekday: weekday)
        case .takeOut(session: let id): return .takeOut(try place(id))
        case .shortenRun(session: let id, minutes: let minutes): return .shortenRun(try place(id), minutes: minutes)
        case .useWorkout(session: let id, workout: let workout):
            guard case .workout(let workoutID)? = given[workout]?.link else { throw CoachRefusal.unknownFact }
            return .useWorkout(try place(id), workoutID)
        }
    }

    /// Reads the store again, as of the same moment. The answer is not asked for again when something changed: that
    /// would tell the provider so.
    private func finish(
        _ parts: [CoachPart], _ proposal: CoachProposal?, read: CoachRead, given: [String: CoachFact]
    ) throws -> CoachAnswer {
        let zone = timeZone()
        let isSame = zone == read.timeZone && TrainingDay(nowMs(), timeZone: zone) == read.today
        let isStale = try !isSame || store.coachRead(timeZone: read.timeZone, nowMs: read.nowMs) != read
        let text = CoachWords.join(parts) { id -> String in given[id]?.shown ?? "" }
        return CoachAnswer(
            parts: parts.compactMap { part -> CoachAnswerPart? in
                switch part {
                case .words(let words): return .words(words)
                case .fact(let id): return given[id].map { fact -> CoachAnswerPart in .fact(fact) }
                }
            },
            text: isStale ? "\(CoachAnswer.staleText) \(text)" : text, proposal: isStale ? nil : proposal,
            isStale: isStale)
    }

    // MARK: The provider

    /// The first of a reply, the deadline and the end of this task. A provider that does not stop when it is cancelled
    /// is left behind: nobody waits for it.
    private static func reply(
        from provider: any CoachProvider, to message: CoachOutgoing, before deadline: ContinuousClock.Instant
    ) async throws -> Data {
        // The message goes out from a task of its own, so it would also go out after the end.
        guard !Task.isCancelled else { throw CoachFailure.cancelled }
        guard ContinuousClock.now < deadline else { throw CoachFailure.timeout }
        let (stream, continuation) = AsyncStream.makeStream(
            of: Result<Data, CoachFailure>.self, bufferingPolicy: .bufferingOldest(1))
        let asking = Task {
            do {
                continuation.yield(.success(try await provider.reply(to: message)))
            } catch {
                continuation.yield(.failure(failure(error)))
            }
        }
        let waiting = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            continuation.yield(.failure(.timeout))
        }
        defer {
            asking.cancel()
            waiting.cancel()
            continuation.finish()
        }
        for await first in stream {
            guard !Task.isCancelled else { break }
            return try first.get()
        }
        // The stream ends by itself only when this task is cancelled.
        throw CoachFailure.cancelled
    }

    /// Without the error's own text, which can quote what was sent.
    private static func failure(_ error: any Error) -> CoachFailure {
        switch error {
        case CoachProviderError.refusedKey: return .refusedKey
        case CoachProviderError.rateLimited: return .rateLimited
        default: return .unavailable
        }
    }
}
