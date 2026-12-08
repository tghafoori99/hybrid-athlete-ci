import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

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
    /// When a message has come, before there is a reply.
    var onMessage: @Sendable (CoachKey) -> Void = { _ -> Void in }

    func mostCost(of message: CoachOutgoing) -> CoachMoney { most }

    func reply(to message: CoachOutgoing, key: CoachKey) async throws -> CoachPaidReply {
        onMessage(key)
        return CoachPaidReply(data: try await inner.reply(to: message), cost: cost)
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

    func desk(_ provider: PaidProvider, _ access: CoachAccess? = nil, pace: CoachPace = CoachPace()) -> CoachDesk {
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
