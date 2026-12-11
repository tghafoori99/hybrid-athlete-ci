import Foundation
import TrainingStore

// F5-04a: from a question to an outcome, with every message let through by `CoachAccess` first. There is still no
// provider in this package or in the app: F5-04b connects one, once the owner has approved it.

/// Whoever answers, for money.
public protocol CoachPaidProvider: Sendable {
    var info: CoachProviderInfo { get }
    /// The most that a reply to this message can cost. It answers at once and calls nothing else.
    func mostCost(of message: CoachOutgoing) -> CoachMoney
    /// Begins the call and returns at once. It waits for nothing and does not go to `CoachAccess`, which holds its lock
    /// meanwhile. The key is only for signing in.
    func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall
    /// For each of its conversations. A slower provider may need more time than the engine's 60 seconds.
    var limits: CoachLimits { get }
}

public extension CoachPaidProvider {
    /// The engine's own.
    var limits: CoachLimits { CoachLimits() }
}

/// A call that has begun.
public protocol CoachPaidCall: Sendable {
    /// Asked for once. It has to end soon after `cancel`.
    func reply() async throws -> CoachPaidReply
    /// At any time, from any thread, and more than once. Nothing more is sent after it.
    func cancel()
}

/// F5-04b: a failure of a call that provably cost nothing, such as one that was never sent. The meter gives the
/// reservation back and passes on the failure inside. Any other failure keeps the reservation.
public struct CoachUncharged: Error {
    /// What the engine reads.
    public let error: any Error

    public init(_ error: any Error) {
        self.error = error
    }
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
    /// As the owner saw it.
    let info: CoachProviderInfo
    let access: CoachAccess
    /// `CoachAccess.turn` when the question was asked.
    let turn: Int
    /// F5-04c: the second consent as it was at the tap, or nil. A message with anything of the summaries goes only
    /// while it still holds.
    var grant: CoachSummaryGrant? = nil

    func reply(to message: CoachOutgoing) async throws -> Data {
        let pass = try access.pass(
            turn, for: info, sending: message, grant: grant,
            most: { () -> CoachMoney in provider.mostCost(of: message) },
            start: { key -> any CoachPaidCall in provider.start(message, key: key) })
        // After a failure or without a cost the most it can cost stays counted, unless the call cost nothing.
        let reply: CoachPaidReply
        do {
            reply = try await withTaskCancellationHandler {
                try await pass.call.reply()
            } onCancel: {
                pass.call.cancel()
            }
        } catch let uncharged as CoachUncharged {
            access.settle(pass, .zero)
            throw uncharged.error
        }
        if let cost = reply.cost { access.settle(pass, cost) }
        return reply.data
    }
}

/// One question on its own: nothing of an earlier one is sent along.
public struct CoachConversation: Sendable {
    let question: String
    /// Nil when the store did not open.
    let engine: CoachEngine?
    /// UI2-5 fix round 2: it began with the second consent's grant, so its answer may hold a figure of a summary. The
    /// screen keeps this with the question (`CoachScreen.opened`), and nothing else decides it.
    public internal(set) var hasSummaryGrant = false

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
    /// F5-04c: with the second consent too.
    static let withSummaries = CoachPolicy(allowing: Set(CoachPolicy.Allowed.allCases), summaries: true)

    public let access: CoachAccess
    /// Read once, so that what the owner sees, allows and enters a key for is also what the messages go to.
    public let info: CoachProviderInfo
    /// The provider's, read once like `info`.
    let limits: CoachLimits
    private let provider: any CoachPaidProvider
    private let clock: Clock
    /// For every conversation: a provider that does not stop gets nothing more before it has ended.
    private let line = CoachLine()

    public convenience init(provider: any CoachPaidProvider, access: CoachAccess) {
        self.init(provider: provider, access: access, clock: Clock())
    }

    init(provider: any CoachPaidProvider, access: CoachAccess, clock: Clock) {
        self.provider = provider
        info = provider.info
        limits = provider.limits
        self.access = access
        self.clock = clock
    }

    public var state: CoachAccessState { access.state(for: info) }

    /// At the tap, so that turning off later also ends a conversation that has not run yet.
    public func open(_ question: String, on store: AppDatabase?) -> CoachConversation {
        // F5-04c: as the switch is at the tap, read with the turn. Once it is turned off, this conversation reads and
        // sends nothing of the summaries, also if it is turned on again.
        let (turn, grant) = access.opening(for: info)
        let meter = CoachMeter(provider: provider, info: info, access: access, turn: turn, grant: grant)
        let policy = grant == nil ? Self.policy : Self.withSummaries
        let held = access
        let engine = store.map { store -> CoachEngine in
            CoachEngine(
                store: store, provider: meter, policy: policy, limits: limits, timeZone: clock.timeZone,
                nowMs: clock.nowMs, pace: clock.pace, line: line,
                summaryGuard: { read -> CoachSummaryRead? in try held.whileHolding(grant, read) })
        }
        return CoachConversation(question: question, engine: engine, hasSummaryGrant: grant != nil)
    }
}
