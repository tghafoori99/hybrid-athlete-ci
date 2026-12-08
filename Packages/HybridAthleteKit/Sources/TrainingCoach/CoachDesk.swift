import Foundation
import TrainingStore

// F5-04a: from a question to an outcome, with every message let through by `CoachAccess` first. There is still no
// provider in this package or in the app: F5-04b connects one, once the owner has approved it.

/// Whoever answers, for money.
public protocol CoachPaidProvider: Sendable {
    var info: CoachProviderInfo { get }
    /// The most that a reply to this message can cost. It answers at once and calls nothing else.
    func mostCost(of message: CoachOutgoing) -> CoachMoney
    /// As `CoachProvider.reply`: it has to end soon after its task is cancelled, and sends nothing once it is.
    func reply(to message: CoachOutgoing, key: CoachKey) async throws -> CoachPaidReply
}

public struct CoachPaidReply: Sendable {
    /// In the form of `CoachReply`.
    public let data: Data
    /// Nil when it is not known.
    public let cost: CoachMoney?

    public init(data: Data, cost: CoachMoney?) {
        self.data = data
        self.cost = cost
    }
}

/// Between the engine and a provider. For one conversation.
struct CoachMeter: CoachProvider {
    let provider: any CoachPaidProvider
    let access: CoachAccess
    /// `CoachAccess.turn` when the question was asked.
    let turn: Int

    func reply(to message: CoachOutgoing) async throws -> Data {
        let pass = try access.pass(turn, for: provider.info, most: { () -> CoachMoney in provider.mostCost(of: message) })
        // After a failure or without a cost the most it can cost stays counted.
        let reply = try await provider.reply(to: message, key: pass.key)
        if let cost = reply.cost { access.settle(pass, cost) }
        return reply.data
    }
}

/// One question on its own: nothing of an earlier one is sent along.
public struct CoachConversation: Sendable {
    let question: String
    /// Nil when the store did not open.
    let engine: CoachEngine?

    /// Never throws, and ends soon after its task is cancelled.
    public func run() async -> CoachOutcome {
        guard let engine else {
            return CoachOutcome(caution: CoachEngine.caution(for: question), result: .failed(.storeNotRead))
        }
        return await engine.ask(question)
    }
}

/// One for the app.
public final class CoachDesk: Sendable {
    /// The time around a conversation. Test seams: the app never sets one.
    struct Clock: Sendable {
        var timeZone: @Sendable () -> TimeZone = { .current }
        var nowMs: @Sendable () -> Int64 = { WallClock.nowMs() }
        var pace = CoachPace()
    }

    /// Consent is for all three at once.
    static let policy = CoachPolicy(allowing: Set(CoachPolicy.Allowed.allCases))

    public let access: CoachAccess
    private let provider: any CoachPaidProvider
    private let clock: Clock
    /// For every conversation: a provider that does not stop gets nothing more before it has ended.
    private let line = CoachLine()

    public convenience init(provider: any CoachPaidProvider, access: CoachAccess) {
        self.init(provider: provider, access: access, clock: Clock())
    }

    init(provider: any CoachPaidProvider, access: CoachAccess, clock: Clock) {
        self.provider = provider
        self.access = access
        self.clock = clock
    }

    public var info: CoachProviderInfo { provider.info }

    public var state: CoachAccessState { access.state(for: provider.info) }

    /// At the tap, so that turning off later also ends a conversation that has not run yet.
    public func open(_ question: String, on store: AppDatabase?) -> CoachConversation {
        let meter = CoachMeter(provider: provider, access: access, turn: access.turn)
        let engine = store.map { store -> CoachEngine in
            CoachEngine(
                store: store, provider: meter, policy: Self.policy, limits: CoachLimits(), timeZone: clock.timeZone,
                nowMs: clock.nowMs, pace: clock.pace, line: line)
        }
        return CoachConversation(question: question, engine: engine)
    }
}
