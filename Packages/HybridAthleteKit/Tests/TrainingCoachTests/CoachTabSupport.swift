import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// F5-04a: a phone with the Coach tab, a made-up provider and a made-up key.

/// A Keychain in memory, which can fail.
final class MemoryVault: CoachKeyVault, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private var key: CoachKey?
    private var fails = false

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// From now on every call fails, or none.
    func fail(_ isFailing: Bool) { locked { () -> Void in fails = isFailing } }

    /// What is in it, also while it fails.
    var stored: String? { locked { () -> String? in key?.reveal() } }

    func load() throws -> CoachKey? {
        try locked { () throws -> CoachKey? in
            if fails { throw Failure() }
            return key
        }
    }

    func save(_ key: CoachKey) throws {
        try locked { () throws -> Void in
            if fails { throw Failure() }
            self.key = key
        }
    }

    func remove() throws {
        try locked { () throws -> Void in
            if fails { throw Failure() }
            key = nil
        }
    }
}

/// A drive whose flushes can fail, or do something more.
final class Drive: @unchecked Sendable {
    private let lock = NSLock()
    private var fails = false
    private let onFlush: @Sendable () -> Void

    init(onFlush: @escaping @Sendable () -> Void = {}) { self.onFlush = onFlush }

    /// From now on every flush fails, or none.
    func fail(_ isFailing: Bool) {
        lock.lock()
        defer { lock.unlock() }
        fails = isFailing
    }

    private var isFailing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fails
    }

    var calls: FileCalls {
        var calls = FileCalls()
        let real = calls.fullFlush
        calls.fullFlush = { descriptor -> Int32 in
            self.onFlush()
            guard self.isFailing else { return real(descriptor) }
            errno = EIO
            return -1
        }
        return calls
    }
}

/// What happened, in order, from any thread.
final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func add(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        events.append(event)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

final class SetTime: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64

    init(_ ms: Int64) { self.ms = ms }

    var now: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return ms
    }

    func set(_ ms: Int64) {
        lock.lock()
        defer { lock.unlock() }
        self.ms = ms
    }
}

/// A scripted provider that costs something.
struct PaidProvider: CoachPaidProvider {
    let inner: any CoachProvider
    var info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
    var most = CoachMoney(millionths: 100)
    var cost: CoachMoney? = CoachMoney(millionths: 40)
    /// The call is about to begin. `CoachAccess` has its lock.
    var onStart: @Sendable () -> Void = {}
    /// When a message has come, before there is a reply.
    var onMessage: @Sendable (CoachKey) -> Void = { _ -> Void in }
    var onCancel: @Sendable () -> Void = {}

    func mostCost(of message: CoachOutgoing) -> CoachMoney { most }

    func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall {
        onStart()
        return PaidCall(provider: self, message: message, key: key)
    }
}

struct PaidCall: CoachPaidCall {
    let provider: PaidProvider
    let message: CoachOutgoing
    let key: CoachKey

    func reply() async throws -> CoachPaidReply {
        provider.onMessage(key)
        return CoachPaidReply(data: try await provider.inner.reply(to: message), cost: provider.cost)
    }

    func cancel() { provider.onCancel() }
}

/// For tests in which only the amounts count.
struct NoCall: CoachPaidCall {
    func reply() async throws -> CoachPaidReply { throw CoachProviderError.unavailable }
    func cancel() {}
}

extension CoachAccess {
    func pass(_ turn: Int, for provider: CoachProviderInfo, most: () -> CoachMoney) throws -> CoachPass {
        try pass(turn, for: provider, most: most, start: { _ -> any CoachPaidCall in NoCall() })
    }
}

/// An athlete's phone, with the coach's file beside its store.
final class CoachPhone {
    static let keyText = "made-up-key"
    static let limit = CoachMoney(millionths: 1_000)

    let athlete: CoachAthlete
    let vault = MemoryVault()
    let time: SetTime
    let support: URL

    init(_ setup: CoachSetup = CoachSetup()) throws {
        let athlete = try CoachAthlete(setup)
        self.athlete = athlete
        time = SetTime(athlete.nowMs)
        support = athlete.url.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    var fileURL: URL { CoachAccess.url(in: support) }

    /// As the app has it after a launch.
    func access(_ calls: FileCalls = FileCalls()) -> CoachAccess {
        let time = self.time
        return CoachAccess(file: DurableFile(fileURL, calls: calls), vault: vault, nowMs: { () -> Int64 in time.now })
    }

    func desk(
        _ provider: any CoachPaidProvider, _ access: CoachAccess? = nil, pace: CoachPace = CoachPace()
    ) -> CoachDesk {
        let nowMs = athlete.nowMs
        let clock = CoachDesk.Clock(
            timeZone: { () -> TimeZone in CoachAthlete.utc }, nowMs: { () -> Int64 in nowMs }, pace: pace)
        return CoachDesk(provider: provider, access: access ?? self.access(), clock: clock)
    }

    static func turnOn(_ access: CoachAccess, _ info: CoachProviderInfo) throws {
        try access.allow(info)
        try access.save(try XCTUnwrap(CoachKey(keyText)), for: info)
        try access.setLimit(limit)
    }

    func screen(_ desk: CoachDesk) -> CoachScreen { CoachScreen(provider: desk.info, access: desk.state) }

    /// The time of an approval, so many days from today.
    func now(_ days: Int = 0) -> () -> (ms: Int64, timeZone: TimeZone) {
        let nowMs = CoachAthlete.noon(athlete.setup.today + days)
        return { () -> (ms: Int64, timeZone: TimeZone) in (ms: nowMs, timeZone: CoachAthlete.utc) }
    }

    /// Everything is set up, and one question was answered.
    func ask(_ question: String, _ steps: [ScriptStep]) async throws -> CoachScreen {
        let desk = self.desk(PaidProvider(inner: ScriptedProvider(steps)))
        try Self.turnOn(desk.access, desk.info)
        var screen = self.screen(desk)
        screen.question = question
        let asked = try XCTUnwrap(screen.ask())
        let outcome = await desk.open(asked.question, on: athlete.phone).run()
        screen.arrived(outcome, for: asked.id)
        return screen
    }

    /// With the change from Saturday to Friday, to approve.
    func askForChange() async throws -> CoachScreen {
        let screen = try await ask("Move my Saturday workout to Friday.", [
            .say { _ -> String in Say.calls(Say.block) },
            .say { sent -> String in
                let saturday = try sent.id(.session, sport: .gym, on: "Sat 12 Dec")
                return try Say.change("Like this.", sent, Say.move(saturday, to: "friday"))
            },
        ])
        XCTAssertNotNil(screen.exchange?.reply?.proposal)
        return screen
    }
}
