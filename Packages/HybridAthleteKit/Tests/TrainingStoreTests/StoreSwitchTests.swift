import Foundation
import XCTest
@testable import TrainingStore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// F3-05: which store is in use when the switch is not certain, when the list of stores is damaged, and with
/// more than one restore prepared. A power failure is played by putting files back.
final class StoreSwitchTests: XCTestCase {
    private var dir: PlanFolder!
    private var phone: BackupPhone!

    override func setUpWithError() throws {
        dir = try PlanFolder()
        phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        try logSession(phone.store)
    }

    override func tearDownWithError() throws {
        phone = nil
        dir = nil
    }

    private func logSession(_ store: AppDatabase) throws {
        _ = try store.logBJJSession(
            UUID(), BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 20), nowMs: 10_000_000)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func problem(_ body: () throws -> Void) -> BackupProblem? {
        do {
            try body()
            return nil
        } catch {
            return error as? BackupProblem
        }
    }

    // MARK: The switch

    func testACertainSwitchIsReportedAsRestored() throws {
        let prepared = try phone.prepare(try phone.backup())
        let result = try phone.files.install(prepared, closing: phone.store, nowMs: 6_000)
        XCTAssertEqual(result, .restored)
        XCTAssertFalse(exists(phone.files.unsettledURL))
    }

    func testAnUncertainSwitchIsNoSuccessAndIsSettledBeforeAnyStoreIsOpened() throws {
        let file = try phone.backup()
        try logSession(phone.store)
        let old = try dumpAll(phone.store)
        let epoch = phone.store.identity.databaseEpoch
        let prepared = try phone.prepare(file)
        let system = phone.system
        phone.hook.set { step in
            if step == .switchMade { system.set { _, _ in EIO } }
        }
        let result = try phone.files.install(prepared, closing: phone.store, nowMs: 6_000)
        XCTAssertEqual(result, .unknown)
        XCTAssertEqual(system.flushes, ["full folder"], "a real error is the end, not a reason for a weaker flush")
        XCTAssertTrue(exists(phone.files.unsettledURL))
        XCTAssertThrowsError(try logSession(phone.store), "closed: what it took now could be lost")

        // As long as it cannot be settled, nothing is opened and nothing goes.
        let paths = phone.paths.filter { path -> Bool in path != "work" }
        for _ in 0..<2 {
            XCTAssertThrowsError(try phone.files.pathAtLaunch())
            XCTAssertTrue(exists(phone.files.unsettledURL))
            XCTAssertEqual(phone.paths, paths)
        }
        phone.hook.set(nil)
        system.set(nil)
        try phone.relaunch()
        XCTAssertFalse(exists(phone.files.unsettledURL))
        XCTAssertNotEqual(phone.store.identity.databaseEpoch, epoch)
        XCTAssertEqual(try phone.store.contents().bjjSessions, 1)
        XCTAssertEqual(try phone.files.keptStores().map(\.name), [StoreFiles.originalName])
        let first = try AppDatabase(path: phone.files.databaseURL(StoreFiles.originalName).path, role: .phone)
        XCTAssertEqual(try dumpAll(first), old)
    }

    /// The flush after the switch, in every way it can go.
    func testOnlyAFlushThatWorkedMakesTheSwitchCertain() throws {
        let fallback = ["full folder", "plain folder", "full file"]
        let cases: [(name: String, failures: [Int32], flushes: [String], result: RestoreResult)] = [
            (name: "works", failures: [], flushes: ["full folder"], result: .restored),
            (name: "interrupted", failures: [EINTR, EINTR], flushes: ["full folder", "full folder", "full folder"],
             result: .restored),
            (name: "an error after an interruption", failures: [EINTR, EIO], flushes: ["full folder", "full folder"],
             result: .unknown),
            (name: "a full disk", failures: [ENOSPC], flushes: ["full folder"], result: .unknown),
            (name: "not supported", failures: [ENOTSUP], flushes: fallback, result: .restored),
            (name: "and the plain flush fails", failures: [ENOTSUP, EIO], flushes: ["full folder", "plain folder"],
             result: .unknown),
            (name: "and the barrier fails", failures: [ENOTSUP, 0, EIO], flushes: fallback, result: .unknown),
            (name: "and the barrier is not supported", failures: [ENOTSUP, 0, ENOTSUP], flushes: fallback,
             result: .unknown),
        ]
        for item in cases {
            let phone = try BackupPhone(dir.url.appendingPathComponent(item.name))
            let prepared = try phone.prepare(try phone.backup())
            let system = phone.system
            let failures = item.failures
            phone.hook.set { step in
                if step == .switchMade { system.set { _, number in number < failures.count ? failures[number] : 0 } }
            }
            let result = try phone.files.install(prepared, closing: phone.store, nowMs: 6_000)
            XCTAssertEqual(result, item.result, item.name)
            XCTAssertEqual(system.flushes, item.flushes, item.name)
            XCTAssertEqual(exists(phone.files.unsettledURL), item.result == .unknown, item.name)
            phone.hook.set(nil)
            system.set(nil)
            try phone.relaunch()
            XCTAssertEqual(phone.store.identity.databaseEpoch, prepared.epoch, item.name)
            XCTAssertFalse(exists(phone.files.unsettledURL), item.name)
        }
    }

    /// Before the switch a flush that fails, any of them, leaves the old store in use.
    func testAFlushThatFailsBeforeTheSwitchMeansNoSwitch() throws {
        let file = try phone.backup()
        let before = try dumpAll(phone.store)
        let system = phone.system
        var number = 0
        while number < 40 {
            let failing = number
            let prepared = try phone.prepare(file)
            let switched = StepHook()
            phone.hook.set { step in if step == .switchMade { try switched.run(step) } }
            try? FileManager.default.removeItem(at: phone.files.recordURL)
            system.set { _, number in number == failing ? EIO : 0 }
            let found = problem { _ = try phone.files.install(prepared, closing: phone.store, nowMs: 6_000) }
            if !switched.steps.isEmpty { break }
            XCTAssertEqual(found, .failed, "flush \(number)")
            XCTAssertEqual(system.flushes.count, number + 1, "nothing after it")
            XCTAssertEqual(try phone.files.record().current, StoreFiles.originalName, "flush \(number)")
            XCTAssertEqual(try phone.files.keptStores(), [], "flush \(number)")
            XCTAssertEqual(try dumpAll(phone.store), before, "flush \(number)")
            number += 1
        }
        XCTAssertEqual(number, 10, "every flush before the switch")
    }

    /// A power failure took the rename back. The first restore of a phone is the hardest: there was no list
    /// before it.
    func testALostSwitchOpensTheOldStoreAndKeepsTheNewOne() throws {
        let file = try phone.backup()
        try logSession(phone.store)
        let old = try dumpAll(phone.store)
        let list = phone.files.recordURL
        XCTAssertFalse(exists(list))
        let before = dir.url.appendingPathComponent("list before")
        let prepared = try phone.prepare(file)
        phone.hook.set { step in
            if step == .installReady { try FileManager.default.copyItem(at: list, to: before) }
            if step == .switchMade { throw Injected() }
        }
        let result = try phone.files.install(prepared, closing: phone.store, nowMs: 6_000)
        XCTAssertEqual(result, .unknown)
        phone.hook.set(nil)
        try Data(contentsOf: before).write(to: list)

        try phone.relaunch()
        XCTAssertEqual(try dumpAll(phone.store), old)
        XCTAssertFalse(exists(phone.files.unsettledURL))
        let kept = try phone.files.keptStores()
        XCTAssertEqual(kept.map(\.name), ["store-\(prepared.epoch.uuidString)"], "it is here, so it can be put back")
        try phone.relaunch()
        let again = try phone.files.prepareRestore(try XCTUnwrap(kept.first), replacing: phone.store)
        XCTAssertEqual(again.contents.bjjSessions, 1)
        XCTAssertEqual(again.onThisPhone?.bjjSessions, 2)
    }

    // MARK: Two preparations

    func testEachPreparationHasItsOwnCopyAndReplacesOnlyTheStoreItWasMadeFor() throws {
        let file = try phone.backup()
        try logSession(phone.store)
        let later = try phone.backup(nowMs: 5_500)
        let first = try phone.prepare(file)
        let second = try phone.prepare(later)
        let third = try phone.prepare(file)
        phone.files.discard(first)
        XCTAssertFalse(exists(first.work))
        let refused = problem { _ = try phone.prepare(Data("text".utf8)) }
        XCTAssertEqual(refused, .notABackup)
        _ = try phone.backup()
        XCTAssertTrue(exists(second.candidate))
        XCTAssertTrue(exists(third.candidate))

        let result = try phone.files.install(second, closing: phone.store, nowMs: 6_000)
        XCTAssertEqual(result, .restored)
        XCTAssertTrue(exists(third.candidate), "only its own copy goes")
        for other in [third, first] {
            let found = problem { _ = try phone.files.install(other, closing: phone.store, nowMs: 7_000) }
            XCTAssertEqual(found, .failed)
        }
        try phone.relaunch()
        XCTAssertEqual(phone.store.identity.databaseEpoch, second.epoch)
        XCTAssertEqual(try phone.store.contents().bjjSessions, 2)
        XCTAssertEqual(try phone.files.keptStores().map(\.replacedAtMs), [6_000])
    }

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var value: BackupProblem?

        func set(_ error: any Error) {
            lock.lock()
            value = error as? BackupProblem
            lock.unlock()
        }

        var problem: BackupProblem? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// The second is confirmed while the first is between its look at the store in use and its switch.
    func testOfTwoRestoresConfirmedAtOnceOneWaitsAndIsThenRefused() throws {
        let file = try phone.backup()
        let first = try phone.prepare(file)
        let second = try phone.prepare(file)
        let files = phone.files
        let store: AppDatabase = phone.store
        let hook = phone.hook
        let found = Found()
        let finished = DispatchSemaphore(value: 0)
        let waiting = DispatchSemaphore(value: 0)
        phone.system.onWait { waiting.signal() }
        hook.set { step in
            guard step == .installFolderMade else { return }
            hook.set(nil)
            Thread.detachNewThread {
                do {
                    try files.install(second, closing: store, nowMs: 6_500)
                } catch {
                    found.set(error)
                }
                finished.signal()
            }
            XCTAssertEqual(waiting.wait(timeout: .now() + 10), .success, "it found this one being made")
        }
        let result = try files.install(first, closing: store, nowMs: 6_000)
        XCTAssertEqual(result, .restored)
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(found.problem, .failed)
        XCTAssertEqual(hook.steps.filter { step -> Bool in step == .installFolderMade }.count, 1)
        try phone.relaunch()
        XCTAssertEqual(phone.store.identity.databaseEpoch, first.epoch)
        XCTAssertEqual(try phone.files.keptStores().map(\.replacedAtMs), [6_000])
    }

    // MARK: Plain copies

    private var copies: [String] { phone.paths.filter { path -> Bool in path.hasSuffix(".sqlite") && path.hasPrefix("work/") } }

    /// A copy that could not be removed goes at the next chance, whichever it is. One that waits for the
    /// owner's answer stays.
    func testAPlainCopyThatCouldNotBeRemovedIsRemovedAtTheNextChance() throws {
        let file = try phone.backup()
        let waiting = try phone.prepare(file)
        let own = copies
        XCTAssertEqual(own.count, 1)
        let files = phone.files
        let chances: [(name: String, run: () throws -> Void)] = [
            (name: "the phone is unlocked", run: { files.removePlainCopies() }),
            (name: "a backup", run: { _ = try self.phone.backup() }),
            (name: "a restore", run: { files.discard(try self.phone.prepare(file)) }),
            (name: "a launch", run: { _ = try files.pathAtLaunch() }),
        ]
        for chance in chances {
            phone.system.keepCopies(true)
            _ = try phone.backup()
            files.discard(try phone.prepare(file))
            XCTAssertGreaterThan(copies.count, 2, chance.name)
            phone.system.keepCopies(false)
            try chance.run()
            XCTAssertEqual(copies, own, chance.name)
        }
        let result = try files.install(waiting, closing: phone.store)
        XCTAssertEqual(result, .restored)
        XCTAssertEqual(copies, [])
    }

    /// While the folder cannot be listed nobody knows what is in it, so it stays, empty or not.
    func testAFolderOfCopiesThatCannotBeListedIsLeftAlone() throws {
        let waiting = try phone.prepare(try phone.backup())
        phone.system.hideCopies(true)
        phone.files.removePlainCopies()
        XCTAssertTrue(exists(waiting.candidate))
        phone.files.discard(waiting)
        phone.files.removePlainCopies()
        XCTAssertTrue(exists(phone.files.workURL))
        phone.system.hideCopies(false)
        phone.files.removePlainCopies()
        XCTAssertFalse(exists(phone.files.workURL))
    }

    /// `Cancel` needs no look at where the stores are. What it could not remove is a leftover like any other.
    func testAPreparationIsDiscardedByItsOwnPath() throws {
        let prepared = try phone.prepare(try phone.backup())
        prepared.discard()
        XCTAssertFalse(exists(prepared.work))
        // As if it had still been there.
        try FileManager.default.createDirectory(at: prepared.work, withIntermediateDirectories: true)
        phone.files.removePlainCopies()
        XCTAssertFalse(exists(prepared.work), "nobody works with it any more")
    }

    // MARK: A damaged list

    /// A store twice in the list, or in use and kept, is no list this app wrote.
    func testAListThatNamesAStoreTwiceIsADamagedOne() throws {
        try phone.restore(try phone.backup())
        let good = try phone.files.record()
        let kept = try XCTUnwrap(good.kept.first)
        for (name, list) in [
            ("in use and kept", [KeptStore(name: good.current, replacedAtMs: 1), kept]),
            ("kept twice", [kept, KeptStore(name: kept.name, replacedAtMs: 2)]),
        ] {
            let bad = StoreFiles.Record(current: good.current, kept: list)
            try JSONEncoder().encode(bad).write(to: phone.files.recordURL)
            XCTAssertNil(try phone.files.recordIfWhole(), name)
            XCTAssertThrowsError(try phone.files.pathAtLaunch(), name)
        }
        try JSONEncoder().encode(good).write(to: phone.files.recordURL)
        XCTAssertEqual(try phone.files.recordIfWhole(), good)
    }

    /// With a damaged list the open store is among those that could be put back. It is not read through a
    /// copy of its files while it is written.
    func testTheOpenStoreIsNeverPutBack() throws {
        try phone.restore(try phone.backup())
        let name = try phone.files.record().current
        try Data().write(to: phone.files.recordURL)
        let kept = try phone.files.keptStores()
        XCTAssertEqual(kept.count, 2)
        for item in kept {
            let found = problem { phone.files.discard(try phone.files.prepareRestore(item, replacing: phone.store)) }
            XCTAssertEqual(found, item.name == name ? .failed : nil)
        }
        XCTAssertEqual(copies, [])
    }

    private func bytes(under folder: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? [] {
            let url = folder.appendingPathComponent(path)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            found[path] = try Data(contentsOf: url)
        }
        return found
    }

    /// The app stopped while it ran, so part of the store in use is only in its log.
    func testADamagedOrLostListIsRecoveredByARestoreAndEveryStoreStaysAsItWas() throws {
        let file = try phone.backup()
        let original = phone.store.identity.databaseEpoch
        try phone.restore(file)
        let used = phone.store.identity.databaseEpoch
        let usedName = "store-\(used.uuidString)"
        try logSession(phone.store)
        let bad = Data("{\"format\":".utf8)
        for isLost in [true, false] {
            let name = isLost ? "lost" : "damaged"
            let files = StoreFiles(folder: dir.url.appendingPathComponent(name))
            try FileManager.default.copyItem(at: phone.folder, to: files.folder)
            if isLost {
                try FileManager.default.removeItem(at: files.recordURL)
            } else {
                try bad.write(to: files.recordURL)
            }
            let stores = try bytes(under: files.folder).filter { item -> Bool in item.key.contains("hybrid.sqlite") }
            XCTAssertNotNil(stores["\(usedName)/hybrid.sqlite-wal"], name)
            XCTAssertThrowsError(try files.pathAtLaunch(), name)
            XCTAssertEqual(try files.keptStores().count, 2, "each can be put back, \(name)")

            let refused = try files.prepareRestore(file, code: phone.code, cipher: phone.cipher, replacing: nil)
            XCTAssertTrue(refused.isListDamaged, name)
            XCTAssertNil(refused.onThisPhone, name)
            files.discard(refused)
            XCTAssertThrowsError(try files.pathAtLaunch(), "nothing before the owner confirms, \(name)")

            let prepared = try files.prepareRestore(file, code: phone.code, cipher: phone.cipher, replacing: nil)
            let result = try files.install(prepared, closing: nil, nowMs: 7_000)
            XCTAssertEqual(result, .restored, name)
            let after = try bytes(under: files.folder)
            for (path, data) in stores { XCTAssertEqual(after[path], data, "\(path), \(name)") }
            let copies = after.filter { item -> Bool in item.key.hasPrefix("current-damaged-") }
            XCTAssertEqual(Array(copies.values), isLost ? [] : [bad], name)

            let store = try BackupPhone.launch(files)
            XCTAssertEqual(store.identity.databaseEpoch, prepared.epoch, name)
            XCTAssertEqual(try store.contents().bjjSessions, 1, name)
            let replaced = try XCTUnwrap(try store.phoneHoldings()).replacedEpochs
            XCTAssertEqual(Set(replaced), Set([original, used]), name)
            let kept = try files.keptStores()
            XCTAssertEqual(Set(kept.map(\.name)), Set([StoreFiles.originalName, usedName]), name)
            let last = try XCTUnwrap(kept.first { item -> Bool in item.name == usedName })
            let back = try files.prepareRestore(last, replacing: store)
            XCTAssertEqual(back.contents.bjjSessions, 2, "with what was only in its log, \(name)")
            let later = try bytes(under: files.folder)
            for (path, data) in stores { XCTAssertEqual(later[path], data, "\(path), put back, \(name)") }
        }
    }

    /// A list that cannot be read now, as on a phone that was not unlocked yet, is no damaged list.
    func testAListThatCannotBeReadNowIsNotReplaced() throws {
        let file = try phone.backup()
        try FileManager.default.createDirectory(at: phone.files.recordURL, withIntermediateDirectories: true)
        let found = problem { _ = try phone.prepare(file) }
        XCTAssertEqual(found, .failed)
        XCTAssertThrowsError(try phone.files.pathAtLaunch())
        XCTAssertEqual(phone.paths.filter { path -> Bool in path.hasPrefix("store-") }, [])
    }

    /// A list that is whole again after the question is not replaced by the answer.
    func testTheAnswerAboutADamagedListDoesNotReplaceAWholeOne() throws {
        let file = try phone.backup()
        try phone.restore(file)
        let good = try Data(contentsOf: phone.files.recordURL)
        try Data().write(to: phone.files.recordURL)
        let prepared = try phone.prepare(file)
        XCTAssertTrue(prepared.isListDamaged)
        try good.write(to: phone.files.recordURL)
        let found = problem { _ = try phone.files.install(prepared, closing: phone.store) }
        XCTAssertEqual(found, .failed)
        XCTAssertEqual(try Data(contentsOf: phone.files.recordURL), good)
    }

    /// The watch must follow also when the store it used cannot say any more who it was.
    func testARestoredStoreThatBecameUnreadableIsStillReplacedByItsEpoch() throws {
        let file = try phone.backup()
        let original = phone.store.identity.databaseEpoch
        try phone.restore(file)
        let used = phone.store.identity.databaseEpoch
        let path = try phone.files.currentPath()
        phone.store = try dir.open("elsewhere", .phone)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        try Data(repeating: 65, count: 8_192).write(to: URL(fileURLWithPath: path))
        let prepared = try phone.files.prepareRestore(file, code: phone.code, cipher: phone.cipher, replacing: nil)
        XCTAssertFalse(prepared.isListDamaged)
        try phone.files.install(prepared, closing: nil)
        try phone.relaunch()
        let replaced = try XCTUnwrap(try phone.store.phoneHoldings()).replacedEpochs
        XCTAssertEqual(Set(replaced), Set([original, used]))
    }
}
