import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// T2 to T5 and T8: what has to be there before a message goes out, what it costs, and that the key is in no text.
final class CoachAccessTests: XCTestCase {
    private static let question = "How was my week?"
    /// 1 January 2027 at 00:00 in UTC.
    private static let newYear: Int64 = 1_798_761_600_000

    private func well() -> ScriptedProvider { ScriptedProvider([.say { _ -> String in Say.answer(Say.words("Well.")) }]) }

    /// Asks for the block again and again.
    private func looks() -> ScriptedProvider { ScriptedProvider([.say { _ -> String in Say.calls(Say.block) }]) }

    private func ask(_ desk: CoachDesk, _ phone: CoachPhone) async -> CoachResult {
        await desk.open(Self.question, on: phone.athlete.phone).run().result
    }

    private func money(_ millionths: Int64) -> CoachMoney { CoachMoney(millionths: millionths) }

    /// The drive fails at every flush.
    private var brokenDrive: FileCalls {
        let drive = Drive()
        drive.fail(true)
        return drive.calls
    }

    private static func cancelThisTask() { withUnsafeCurrentTask { task -> Void in task?.cancel() } }

    // MARK: T2

    private typealias Preparation = (CoachPhone, CoachAccess, CoachProviderInfo) throws -> Void

    /// Everything is there but one.
    func testEachRequirementAloneStopsAQuestion() async throws {
        let other = CoachProviderInfo(id: "other", name: "Made-up AI")
        let renamed = CoachProviderInfo(id: "made-up", name: "Another AI")
        let noConsent: Preparation = { phone, access, _ -> Void in
            try access.setLimit(CoachPhone.limit)
            try phone.vault.save(try XCTUnwrap(CoachKey(CoachPhone.keyText)))
        }
        let anotherText: Preparation = { phone, access, info -> Void in
            try CoachPhone.turnOn(access, info)
            let now = "\"text\":\(CoachText.consentVersion)"
            let stored = try String(contentsOf: phone.fileURL, encoding: .utf8)
            XCTAssertTrue(stored.contains(now))
            try Data(stored.replacingOccurrences(of: now, with: "\"text\":0").utf8).write(to: phone.fileURL)
        }
        let noKey: Preparation = { _, access, info -> Void in
            try access.allow(info)
            try access.setLimit(CoachPhone.limit)
        }
        let noLimit: Preparation = { _, access, info -> Void in
            try access.allow(info)
            try access.save(try XCTUnwrap(CoachKey(CoachPhone.keyText)), for: info)
        }
        let cases: [(name: String, step: CoachStep, prepare: Preparation)] = [
            ("nothing", .consent, { _, _, _ -> Void in }),
            ("no consent", .consent, noConsent),
            ("another provider", .consent, { _, access, _ -> Void in try CoachPhone.turnOn(access, other) }),
            ("another name", .consent, { _, access, _ -> Void in try CoachPhone.turnOn(access, renamed) }),
            ("another text", .consent, anotherText),
            ("no key", .key, noKey),
            ("no limit", .limit, noLimit),
        ]
        for item in cases {
            let phone = try CoachPhone()
            let inner = well()
            let desk = phone.desk(PaidProvider(inner: inner))
            try item.prepare(phone, desk.access, desk.info)
            XCTAssertEqual(desk.state.step, item.step, item.name)
            var screen = phone.screen(desk)
            screen.question = Self.question
            XCTAssertNil(screen.ask(), item.name)
            // And without the screen.
            let result = await ask(desk, phone)
            XCTAssertEqual(result, .failed(.notAllowed), item.name)
            let count = await inner.messages.count
            XCTAssertEqual(count, 0, item.name)
            XCTAssertEqual(desk.state.spent, .zero, item.name)
        }
        let phone = try CoachPhone()
        let desk = phone.desk(PaidProvider(inner: well()))
        try CoachPhone.turnOn(desk.access, desk.info)
        XCTAssertEqual(desk.state.step, .ready)
        let result = await ask(desk, phone)
        guard case .answer = result else { return XCTFail("\(result)") }
    }

    func testWhatCannotBeReadStopsAQuestion() async throws {
        let phone = try CoachPhone()
        let inner = well()
        let desk = phone.desk(PaidProvider(inner: inner))
        try CoachPhone.turnOn(desk.access, desk.info)
        phone.vault.fail(true)
        XCTAssertEqual(desk.state.step, .notRead)
        XCTAssertTrue(desk.state.canTurnOff)
        let unread = await ask(desk, phone)
        XCTAssertEqual(unread, .failed(.costNotKept))
        phone.vault.fail(false)
        let outcome = await desk.open("My elbow hurts.", on: nil).run()
        XCTAssertEqual(outcome, CoachOutcome(caution: BlockText.caution, result: .failed(.storeNotRead)))
        let count = await inner.messages.count
        XCTAssertEqual(count, 0)
    }

    /// A key is for the provider it was entered for, and one that an earlier installation left is nobody's.
    func testConsentForAnotherProviderTakesTheKeyAway() throws {
        let phone = try CoachPhone()
        let access = phone.access()
        let first = CoachProviderInfo(id: "one", name: "One")
        let key = try XCTUnwrap(CoachKey(CoachPhone.keyText))
        XCTAssertThrowsError(try access.save(key, for: first))
        XCTAssertNil(phone.vault.stored)
        try phone.vault.save(key)
        XCTAssertTrue(access.state(for: first).canTurnOff)
        try access.allow(first)
        XCTAssertNil(phone.vault.stored)
        try access.save(key, for: first)
        // Another name asks again, and the key is still for the same one.
        try access.allow(CoachProviderInfo(id: "one", name: "One and more"))
        XCTAssertEqual(phone.vault.stored, CoachPhone.keyText)
        try access.allow(CoachProviderInfo(id: "two", name: "Two"))
        XCTAssertNil(phone.vault.stored)
    }

    /// A provider that gives another name each time it is asked. The owner saw the first one.
    func testTheNameIsReadOnce() async throws {
        let phone = try CoachPhone()
        let desk = phone.desk(RenamingProvider(PaidProvider(inner: well())))
        let screen = phone.screen(desk)
        XCTAssertEqual(screen.provider.name, "AI 1")
        try CoachPhone.turnOn(desk.access, desk.info)
        XCTAssertEqual(desk.access.state(for: screen.provider).step, .ready)
        let result = await ask(desk, phone)
        guard case .answer = result else { return XCTFail("\(result)") }
        XCTAssertEqual(desk.info, screen.provider)
    }

    // MARK: T3

    /// Turned off from another thread, between the reservation and the start. It waits until the call has begun.
    /// F5-04b: a provider without limits of its own keeps the engine's, with 60 seconds for a conversation. Claude's
    /// are in `ClaudeProviderTests`.
    func testAConversationKeepsTheEnginesLimits() throws {
        let phone = try CoachPhone()
        let desk = phone.desk(PaidProvider(inner: ScriptedProvider([])))
        XCTAssertEqual(desk.limits, CoachLimits())
        let conversation = desk.open("How was my week?", on: phone.athlete.phone)
        XCTAssertEqual(conversation.engine?.limits, CoachLimits())
        XCTAssertEqual(conversation.engine?.limits.time, .seconds(60))
    }

    /// F5-04b: a failure that provably cost nothing gives the reservation back, and the engine reads the failure inside
    /// it. Any other failure keeps the reservation.
    func testOnlyAnUnchargedFailureGivesTheReservationBack() async throws {
        let cases: [(error: any Error, failure: CoachFailure, spent: Int64)] = [
            (CoachUncharged(CoachProviderError.refusedKey), .refusedKey, 0),
            (CoachUncharged(CoachProviderError.rateLimited), .rateLimited, 0),
            (CoachUncharged(CoachProviderError.unavailable), .unavailable, 0),
            (CoachUncharged(CoachProviderError.noAnswer), .noAnswer, 0),
            (CoachProviderError.refusedKey, .refusedKey, 100), (CoachProviderError.unavailable, .unavailable, 100),
            (CoachProviderError.noAnswer, .noAnswer, 100), (CoachProviderError.declined, .declined, 100),
        ]
        for item in cases {
            let phone = try CoachPhone()
            let desk = phone.desk(FailingProvider(error: item.error))
            try CoachPhone.turnOn(desk.access, desk.info)
            let result = await ask(desk, phone)
            XCTAssertEqual(result, .failed(item.failure), "\(item.error)")
            XCTAssertEqual(desk.state.spent, money(item.spent), "\(item.error)")
            XCTAssertEqual(phone.access().state(for: desk.info).spent, money(item.spent), "kept: \(item.error)")
        }
    }

    func testNoMessageBeginsAfterTurningOffHasReturned() async throws {
        let phone = try CoachPhone()
        let access = phone.access()
        let events = Events()
        let isOff = DispatchSemaphore(value: 0)
        let ended = Signal()
        let inner = ScriptedProvider([.hang])
        var provider = PaidProvider(inner: inner)
        provider.onStart = { () -> Void in
            Thread.detachNewThread {
                do { try access.turnOff() } catch { XCTFail("\(error)") }
                events.add("off")
                isOff.signal()
                ended.give()
            }
            // Long enough for turning off, if nothing held it.
            _ = isOff.wait(timeout: .now() + .milliseconds(300))
            events.add("start")
        }
        let desk = phone.desk(provider, access)
        try CoachPhone.turnOn(access, desk.info)
        let conversation = desk.open(Self.question, on: phone.athlete.phone)
        let asking = Task { () -> CoachOutcome in
            let outcome = await conversation.run()
            // Also if nothing was started.
            ended.give()
            return outcome
        }
        await ended.wait()
        XCTAssertEqual(events.all, ["start", "off"])
        XCTAssertNil(phone.vault.stored)
        inner.release.give()
        _ = await asking.value
        // And from then on there is none.
        let next = await ask(desk, phone)
        XCTAssertEqual(next, .failed(.notAllowed))
        XCTAssertEqual(events.all, ["start", "off"])
    }

    /// Why the message did not go out, or nil.
    private static func send(_ message: CoachOutgoing, by meter: CoachMeter, isCancelled: Bool) async -> CoachFailure? {
        if isCancelled { cancelThisTask() }
        do {
            _ = try await meter.reply(to: message)
            return nil
        } catch let stop as CoachStop {
            return stop.failure
        } catch {
            return nil
        }
    }

    /// The task is cancelled before its message, or while the reservation goes to the drive.
    func testAStoppedQuestionStartsNothingAndCostsNothing() async throws {
        for isDuringTheFlush in [false, true] {
            let phone = try CoachPhone()
            let events = Events()
            var provider = PaidProvider(inner: well())
            provider.onStart = { events.add("start") }
            let info = provider.info
            try CoachPhone.turnOn(phone.access(), info)
            let drive = Drive(onFlush: { () -> Void in
                events.add("flush")
                if isDuringTheFlush { CoachAccessTests.cancelThisTask() }
            })
            let access = phone.access(drive.calls)
            let meter = CoachMeter(provider: provider, info: info, access: access, turn: access.turn)
            let message = try CoachGate.message(question: Self.question, turns: [], policy: CoachDesk.policy)
            let sending = Task { () -> CoachFailure? in
                await CoachAccessTests.send(message, by: meter, isCancelled: !isDuringTheFlush)
            }
            let failure = await sending.value
            XCTAssertEqual(failure, .cancelled)
            XCTAssertTrue(events.all.contains("flush"), "it was reserved")
            XCTAssertFalse(events.all.contains("start"))
            XCTAssertEqual(phone.access().state(for: info).spent, .zero)
        }
    }

    func testCancellingReachesTheCallThatHasBegun() async throws {
        let phone = try CoachPhone()
        let events = Events()
        let hangs = Signal()
        let inner = ScriptedProvider([.hang], onHang: { hangs.give() })
        var provider = PaidProvider(inner: inner)
        provider.onCancel = { events.add("cancel") }
        let access = phone.access()
        try CoachPhone.turnOn(access, provider.info)
        let meter = CoachMeter(provider: provider, info: provider.info, access: access, turn: access.turn)
        let message = try CoachGate.message(question: Self.question, turns: [], policy: CoachDesk.policy)
        let sending = Task { () -> Void in
            _ = try? await meter.reply(to: message)
            hangs.give()
        }
        await hangs.wait()
        XCTAssertEqual(events.all, [])
        sending.cancel()
        XCTAssertEqual(events.all, ["cancel"])
        inner.release.give()
        await sending.value
    }

    /// Neither the key nor the consent can be removed. Both work again later, and still nothing goes out before `Allow`.
    func testTurningOffThatFailsWhollyStaysOff() async throws {
        let phone = try CoachPhone()
        let drive = Drive()
        let inner = well()
        let desk = phone.desk(PaidProvider(inner: inner), phone.access(drive.calls))
        try CoachPhone.turnOn(desk.access, desk.info)
        phone.vault.fail(true)
        drive.fail(true)
        XCTAssertThrowsError(try desk.access.turnOff())
        XCTAssertEqual(desk.state.step, .consent)
        XCTAssertTrue(desk.state.canTurnOff)
        phone.vault.fail(false)
        drive.fail(false)
        XCTAssertEqual(phone.vault.stored, CoachPhone.keyText)
        XCTAssertEqual(desk.state.step, .consent)
        XCTAssertTrue(desk.state.canTurnOff, "something is left")
        let refused = await ask(desk, phone)
        XCTAssertEqual(refused, .failed(.notAllowed))
        let key = try XCTUnwrap(CoachKey("another-key"))
        XCTAssertThrowsError(try desk.access.save(key, for: desk.info))

        // An `Allow` that is not kept opens nothing.
        drive.fail(true)
        XCTAssertThrowsError(try desk.access.allow(desk.info))
        drive.fail(false)
        XCTAssertEqual(desk.state.step, .consent)
        let count = await inner.messages.count
        XCTAssertEqual(count, 0)
        try desk.access.allow(desk.info)
        XCTAssertEqual(desk.state.step, .key, "the old key is not used again")
        XCTAssertNil(phone.vault.stored)
        try desk.access.save(key, for: desk.info)
        let result = await ask(desk, phone)
        guard case .answer = result else { return XCTFail("\(result)") }
    }

    /// The coach is turned off while the first of more messages is out. It is also turned on again at once, or not.
    func testTurningOffEndsAnOpenConversation() async throws {
        for isOnAgain in [false, true] {
            let phone = try CoachPhone()
            let access = phone.access()
            let inner = looks()
            var provider = PaidProvider(inner: inner)
            let info = provider.info
            let vault = phone.vault
            provider.onMessage = { _ -> Void in
                do {
                    try access.turnOff()
                    XCTAssertNil(vault.stored)
                    XCTAssertEqual(access.state(for: info).step, .consent)
                    XCTAssertFalse(access.state(for: info).canTurnOff)
                    if isOnAgain { try CoachPhone.turnOn(access, info) }
                } catch {
                    XCTFail("\(error)")
                }
            }
            let desk = phone.desk(provider, access)
            try CoachPhone.turnOn(access, info)
            let result = await ask(desk, phone)
            XCTAssertEqual(result, .failed(.cancelled))
            let count = await inner.messages.count
            XCTAssertEqual(count, 1, "none begins after it")
            XCTAssertEqual(access.state(for: info).spent, money(40), "what was spent is kept")
            XCTAssertEqual(access.state(for: info).limit, CoachPhone.limit)
        }
    }

    /// Asked, and turned off before it ran.
    func testAQuestionFromBeforeNeverGoesOut() async throws {
        let phone = try CoachPhone()
        let inner = well()
        let desk = phone.desk(PaidProvider(inner: inner))
        try CoachPhone.turnOn(desk.access, desk.info)
        let conversation = desk.open(Self.question, on: phone.athlete.phone)
        try desk.access.turnOff()
        try CoachPhone.turnOn(desk.access, desk.info)
        let outcome = await conversation.run()
        XCTAssertEqual(outcome.result, .failed(.cancelled))
        let count = await inner.messages.count
        XCTAssertEqual(count, 0)
    }

    /// The key or the file cannot be changed. The other one goes all the same, the owner hears of it, and nothing is sent.
    func testTurningOffThatFailsStillStops() async throws {
        let phone = try CoachPhone()
        let inner = well()
        let desk = phone.desk(PaidProvider(inner: inner))
        try CoachPhone.turnOn(desk.access, desk.info)
        let first = desk.open(Self.question, on: phone.athlete.phone)
        phone.vault.fail(true)
        XCTAssertThrowsError(try desk.access.turnOff())
        phone.vault.fail(false)
        XCTAssertEqual(desk.state.step, .consent)
        XCTAssertTrue(desk.state.canTurnOff, "the key is still there")
        let firstOutcome = await first.run()
        XCTAssertEqual(firstOutcome.result, .failed(.cancelled))

        try CoachPhone.turnOn(desk.access, desk.info)
        let stuck = phone.desk(PaidProvider(inner: inner), phone.access(brokenDrive))
        let second = stuck.open(Self.question, on: phone.athlete.phone)
        XCTAssertThrowsError(try stuck.access.turnOff())
        XCTAssertNil(phone.vault.stored)
        let secondOutcome = await second.run()
        XCTAssertEqual(secondOutcome.result, .failed(.cancelled))
        let count = await inner.messages.count
        XCTAssertEqual(count, 0)
    }

    // MARK: T4

    /// While a message is out, its most is on permanent storage. Then its cost is.
    func testTheCostTakesThePlaceOfTheReservation() async throws {
        let phone = try CoachPhone()
        let seen = Amounts()
        var provider = PaidProvider(inner: ScriptedProvider([
            .say { _ -> String in Say.calls(Say.block) }, .say { _ -> String in Say.answer(Say.words("Well.")) },
        ]))
        let info = provider.info
        let restarted = phone.access()
        provider.onMessage = { key -> Void in
            XCTAssertEqual(key.reveal(), CoachPhone.keyText)
            seen.add(restarted.state(for: info).spent)
        }
        let desk = phone.desk(provider)
        try CoachPhone.turnOn(desk.access, desk.info)
        let result = await ask(desk, phone)
        guard case .answer = result else { return XCTFail("\(result)") }
        XCTAssertEqual(seen.all, [money(100), money(140)])
        XCTAssertEqual(desk.state.spent, money(80))
    }

    func testTheLimitEndsTheConversation() async throws {
        // What a message costs, the limit, and how many go out. Each can cost 100.
        let cases: [(cost: Int64, limit: Int64, count: Int)] = [(100, 99, 0), (100, 100, 1), (100, 199, 1), (40, 180, 3)]
        for item in cases {
            let phone = try CoachPhone()
            let inner = looks()
            let desk = phone.desk(PaidProvider(inner: inner, cost: money(item.cost)))
            try CoachPhone.turnOn(desk.access, desk.info)
            try desk.access.setLimit(money(item.limit))
            let result = await ask(desk, phone)
            XCTAssertEqual(result, .failed(.limitReached), "\(item)")
            let count = await inner.messages.count
            XCTAssertEqual(count, item.count, "\(item)")
            XCTAssertEqual(desk.state.spent, money(item.cost * Int64(item.count)), "\(item)")
        }
    }

    func testWithoutAKnownCostTheReservationStays() async throws {
        let replies: [(step: ScriptStep, cost: CoachMoney?)] = [
            (.fail(.unavailable), money(40)), (.fail(.refusedKey), money(40)),
            (.say { _ -> String in Say.answer(Say.words("Well.")) }, nil),
        ]
        for item in replies {
            let phone = try CoachPhone()
            let desk = phone.desk(PaidProvider(inner: ScriptedProvider([item.step]), cost: item.cost))
            try CoachPhone.turnOn(desk.access, desk.info)
            _ = await ask(desk, phone)
            XCTAssertEqual(phone.access().state(for: desk.info).spent, money(100))
        }
    }

    /// The reservation stays while nobody knows, also after the app was closed. A reply that comes late has its cost.
    func testATimeoutKeepsTheReservationUntilAReply() async throws {
        let phone = try CoachPhone()
        let clock = StillClock()
        let ended = Signal()
        var pace = clock.pace
        pace.ends = { ended.give() }
        let inner = ScriptedProvider([.hang], onHang: { clock.pass(CoachLimits().time) })
        let desk = phone.desk(PaidProvider(inner: inner), pace: pace)
        try CoachPhone.turnOn(desk.access, desk.info)
        let conversation = desk.open(Self.question, on: phone.athlete.phone)
        // The clock moves on by the usual limit; under a longer one the conversation would never end.
        guard conversation.engine?.limits == CoachLimits() else {
            return XCTFail("the conversation has \(String(describing: conversation.engine?.limits))")
        }
        let result = await conversation.run().result
        guard result == .failed(.timeout) else { return XCTFail("\(result)") }
        XCTAssertEqual(phone.access().state(for: desk.info).spent, money(100))
        // There is one line for all questions of the app.
        let next = await ask(desk, phone)
        XCTAssertEqual(next, .failed(.busy))
        inner.release.give()
        await ended.wait()
        XCTAssertEqual(phone.access().state(for: desk.info).spent, money(40))
    }

    /// What could not be kept was not sent.
    func testNothingIsSentBeforeTheReservationIsKept() async throws {
        let phone = try CoachPhone()
        let inner = well()
        let provider = PaidProvider(inner: inner)
        try CoachPhone.turnOn(phone.access(), provider.info)
        let result = await ask(phone.desk(provider, phone.access(brokenDrive)), phone)
        XCTAssertEqual(result, .failed(.costNotKept))
        let count = await inner.messages.count
        XCTAssertEqual(count, 0)
    }

    func testAMonthIsOneOfTheCalendarInUTC() {
        XCTAssertEqual(CoachAccess.month(Self.newYear), 2_027 * 12)
        XCTAssertEqual(CoachAccess.month(Self.newYear - 1_000), 2_026 * 12 + 11)
        XCTAssertEqual(CoachAccess.month(0), 1_970 * 12)
    }

    func testANewMonthBeginsAtZeroAndAClockSetBackGivesNothingBack() throws {
        let phone = try CoachPhone()
        let access = phone.access()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        try CoachPhone.turnOn(access, info)
        func spend(_ most: Int64) throws -> CoachPass {
            try access.pass(access.turn, for: info, most: { () -> CoachMoney in CoachMoney(millionths: most) })
        }
        phone.time.set(Self.newYear - 1_000)
        let december = try spend(900)
        XCTAssertThrowsError(try spend(101))
        phone.time.set(Self.newYear)
        XCTAssertEqual(access.state(for: info).spent, .zero)
        _ = try spend(300)
        // A reply from before the month's end.
        access.settle(december, money(500))
        XCTAssertEqual(access.state(for: info).spent, money(300))
        phone.time.set(Self.newYear - 1_000)
        XCTAssertEqual(access.state(for: info).spent, money(800))
        XCTAssertThrowsError(try spend(201))
        _ = try spend(200)
        phone.time.set(Self.newYear)
        XCTAssertEqual(access.state(for: info).spent, money(300))
    }

    /// Any order of messages, costs, lost replies, launches and clocks, against a list of every message.
    func testTheLimitHoldsInAnyOrder() throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        var access = phone.access()
        try CoachPhone.turnOn(access, info)
        var chance = SmallRandom(state: 7)
        var sent: [SentOne] = []
        var refused = 0
        for step in 0..<400 {
            switch chance.next(10) {
            case 0: access = phone.access()
            case 1:
                let days = Int64(chance.next(120)) - 60
                phone.time.set(Self.newYear + days * 86_400_000)
            case 2, 3, 4:
                guard let index = sent.lastIndex(where: { item -> Bool in item.isOpen }) else { continue }
                sent[index].isOpen = false
                // Some replies never come.
                guard chance.next(3) > 0 else { continue }
                let cost = Int64(chance.next(Int(sent[index].pass.most.millionths) + 1))
                access.settle(sent[index].pass, money(cost))
                sent[index].counts = cost
            default:
                let most = Int64(chance.next(300))
                let month = CoachAccess.month(phone.time.now)
                var before: Int64 = 0
                for item in sent where item.pass.month >= month { before += item.counts }
                XCTAssertEqual(access.state(for: info).spent, money(before), "step \(step)")
                let pass = try? access.pass(
                    access.turn, for: info, most: { () -> CoachMoney in CoachMoney(millionths: most) })
                XCTAssertEqual(pass != nil, before + most <= CoachPhone.limit.millionths, "step \(step)")
                if let pass { sent.append(SentOne(pass: pass, counts: most)) } else { refused += 1 }
            }
        }
        XCTAssertGreaterThan(sent.count, 10)
        XCTAssertGreaterThan(refused, 10)
    }

    /// Nothing comes back with a file that is damaged.
    func testADamagedFileCountsAsSpent() throws {
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        let texts = [
            "", "{}", "{\"format\":2,\"months\":[]}", "{\"format\":1,\"months\":[{\"number\":24323,\"spent\":-5}]}",
        ]
        for text in texts {
            let phone = try CoachPhone()
            try CoachPhone.turnOn(phone.access(), info)
            try Data(text.utf8).write(to: phone.fileURL)
            let access = phone.access()
            XCTAssertEqual(access.state(for: info).step, .consent, text)
            try CoachPhone.turnOn(access, info)
            XCTAssertThrowsError(
                try access.pass(access.turn, for: info, most: { () -> CoachMoney in CoachMoney.zero }), text)
            phone.time.set(Self.newYear)
            XCTAssertEqual(access.state(for: info).spent, .zero, "the next month is a new one")
        }
    }

    /// The damage is seen in December. The owner allows it again in January, which is a month like any other.
    func testDamageCountsForTheMonthItWasSeenIn() throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")
        try CoachPhone.turnOn(phone.access(), info)
        try Data("{".utf8).write(to: phone.fileURL)
        XCTAssertEqual(phone.access().state(for: info).spent, money(CoachMoney.most))
        phone.time.set(Self.newYear)
        let access = phone.access()
        try CoachPhone.turnOn(access, info)
        XCTAssertEqual(access.state(for: info).spent, .zero)
        _ = try access.pass(access.turn, for: info, most: { () -> CoachMoney in CoachPhone.limit })
    }

    func testTheLimitIsAtMostTheLargestChoice() throws {
        let phone = try CoachPhone()
        let access = phone.access()
        let largest = try XCTUnwrap(CoachMoney.limits.last)
        try access.setLimit(largest)
        XCTAssertThrowsError(try access.setLimit(money(largest.millionths + 1)))
        XCTAssertThrowsError(try access.setLimit(money(CoachMoney.most)))
        XCTAssertEqual(access.state(for: CoachProviderInfo(id: "made-up", name: "Made-up AI")).limit, largest)
    }

    func testMoney() {
        XCTAssertEqual(money(-1), .zero)
        XCTAssertEqual(money(Int64.max) + money(Int64.max), money(Int64.max))
        let amounts: [Int64] = [0, 1, 10_000, 10_001, 990_001, 5_000_000, 12_340_000]
        XCTAssertEqual(
            amounts.map { amount -> String in money(amount).text },
            ["$0", "$0.01", "$0.01", "$0.02", "$1", "$5", "$12.34"])
        XCTAssertEqual(CoachMoney.limits.map { limit -> String in limit.text }, ["$1", "$2", "$5", "$10", "$20", "$50"])
    }

    // MARK: T5

    func testABackupAndARestoreLeaveTheCoachAlone() throws {
        let phone = try CoachPhone()
        let info = CoachProviderInfo(id: "made-up-provider", name: "Made-up AI")
        let access = phone.access()
        try CoachPhone.turnOn(access, info)

        // As `StoreLocation` has it.
        let folder = phone.support.appendingPathComponent("HybridStore", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(phone.fileURL.pathComponents.contains("HybridStore"), "not in the store's folder")
        let files = StoreFiles(folder: folder)
        let cipher = PlainCipher()
        let code = try RecoveryCode.make(with: cipher)
        let store = try AppDatabase(path: try files.pathAtLaunch(), role: .phone, nowMs: 1)
        try store.saveExercise(ExerciseDetails(id: "press", name: "Press"), nowMs: 2)
        let backup = try files.makeBackup(of: store, code: code, cipher: cipher, app: "1.0 (1)", nowMs: 3).data
        // The cipher hides nothing, so anything in the backup would be found.
        XCTAssertNotNil(backup.range(of: Data("Press".utf8)))
        for text in [CoachPhone.keyText, info.id, info.name, "HybridCoach"] {
            XCTAssertNil(backup.range(of: Data(text.utf8)), text)
        }

        // Since the backup something was spent.
        _ = try access.pass(access.turn, for: info, most: { () -> CoachMoney in CoachMoney(millionths: 70) })
        let before = try Data(contentsOf: phone.fileURL)
        let prepared = try files.prepareRestore(backup, code: code, cipher: cipher, replacing: store)
        _ = try files.install(prepared, closing: store, nowMs: 4)
        let restored = try AppDatabase(path: try files.pathAtLaunch(), role: .phone, nowMs: 5)
        XCTAssertNotNil(try restored.planLibrary().exercise("press"))
        XCTAssertEqual(try Data(contentsOf: phone.fileURL), before)
        XCTAssertEqual(phone.vault.stored, CoachPhone.keyText)
        let state = phone.access().state(for: info)
        XCTAssertEqual(state.step, .ready)
        XCTAssertEqual(state.spent, money(70))

        // And a coach that is off stays off.
        try phone.access().turnOff()
        let second = try files.prepareRestore(backup, code: code, cipher: cipher, replacing: restored)
        _ = try files.install(second, closing: restored, nowMs: 6)
        XCTAssertEqual(phone.access().state(for: info).step, .consent)
        XCTAssertNil(phone.vault.stored)
    }

    // MARK: T8

    func testWhatCanBeAKey() {
        XCTAssertEqual(CoachKey("  made-up-key\n")?.reveal(), CoachPhone.keyText)
        for text in ["", "  ", "two words", "two\nlines", "k\u{00E9}y", String(repeating: "a", count: 501)] {
            XCTAssertNil(CoachKey(text), text)
        }
    }

    func testTheKeyIsInNoText() async throws {
        let key = try XCTUnwrap(CoachKey(CoachPhone.keyText))
        let values: [Any] = [key, [key], ["a": key], Result<CoachKey, CoachFailure>.success(key)]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertFalse(text.contains(CoachPhone.keyText), text)
            }
        }
        XCTAssertEqual(Mirror(reflecting: key).children.count, 0)

        // Nor in what is kept in the file, in a message, or on the screen.
        let phone = try CoachPhone()
        let screen = try await phone.ask(Self.question, [.fail(.refusedKey)])
        XCTAssertEqual(screen.exchange?.reply?.note, "Your key was refused. Enter a new one.")
        var dumped = ""
        dump(screen, to: &dumped)
        XCTAssertFalse(dumped.contains(CoachPhone.keyText))
        let file = try String(contentsOf: phone.fileURL, encoding: .utf8)
        XCTAssertFalse(file.contains(CoachPhone.keyText))
        let inner = well()
        _ = await ask(phone.desk(PaidProvider(inner: inner)), phone)
        let messages = await inner.messages
        XCTAssertEqual(messages.count, 1)
        for message in messages { XCTAssertNil(message.range(of: Data(CoachPhone.keyText.utf8))) }
    }
}

private struct RenamingProvider: CoachPaidProvider {
    private let paid: PaidProvider
    private let asked = Events()

    init(_ paid: PaidProvider) { self.paid = paid }

    var info: CoachProviderInfo {
        asked.add("name")
        return CoachProviderInfo(id: "made-up", name: "AI \(asked.all.count)")
    }

    func mostCost(of message: CoachOutgoing) -> CoachMoney { paid.mostCost(of: message) }

    func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall { paid.start(message, key: key) }
}

/// A message that was let through.
private struct SentOne {
    let pass: CoachPass
    /// Its cost, or the most it can cost.
    var counts: Int64
    var isOpen = true
}

private final class Amounts: @unchecked Sendable {
    private let lock = NSLock()
    private var amounts: [CoachMoney] = []

    func add(_ amount: CoachMoney) {
        lock.lock()
        defer { lock.unlock() }
        amounts.append(amount)
    }

    var all: [CoachMoney] {
        lock.lock()
        defer { lock.unlock() }
        return amounts
    }
}

/// The same numbers at every run.
private struct SmallRandom {
    var state: UInt64

    mutating func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
}

/// Hides nothing, so a test can search a backup. It only has the form of a cipher.
private struct PlainCipher: BackupCipher {
    private func sum(_ parts: [Data], _ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for part in parts {
            for (index, byte) in part.enumerated() { bytes[index % count] = bytes[index % count] &* 31 &+ byte }
        }
        return Data(bytes)
    }

    func randomBytes(_ count: Int) throws -> Data {
        Data((0..<count).map { _ -> UInt8 in UInt8.random(in: 0...255) })
    }

    func hash(_ data: Data) -> Data { sum([data], 32) }

    func keyCheck(secret: Data, salt: Data) -> Data { sum([secret, salt], 16) }

    func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        plain + sum([plain, secret, salt, header], 16)
    }

    func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        let plain = Data(sealed.prefix(max(0, sealed.count - 16)))
        guard Data(sealed.suffix(16)) == sum([plain, secret, salt, header], 16) else { throw BackupProblem.damaged }
        return plain
    }
}

/// Every call fails with its one error; each reply could cost 100 millionths.
private struct FailingProvider: CoachPaidProvider {
    struct Call: CoachPaidCall {
        let error: any Error

        func reply() async throws -> CoachPaidReply { throw error }
        func cancel() {}
    }

    let error: any Error
    let info = CoachProviderInfo(id: "made-up", name: "Made-up AI")

    func mostCost(of message: CoachOutgoing) -> CoachMoney { CoachMoney(millionths: 100) }
    func start(_ message: CoachOutgoing, key: CoachKey) -> any CoachPaidCall { Call(error: error) }
}
