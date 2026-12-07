import Foundation
import XCTest
@testable import TrainingStore

/// F3-05, fix round 1: which store is in use when the switch is not certain, when the list of stores is
/// damaged, and with more than one restore prepared. A power failure is played by putting files back.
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
        phone.hook.set { step in
            if step == .switchMade { throw Injected() }
        }
        let result = try phone.files.install(prepared, closing: phone.store, nowMs: 6_000)
        XCTAssertEqual(result, .unknown)
        XCTAssertTrue(exists(phone.files.unsettledURL))
        XCTAssertThrowsError(try logSession(phone.store), "closed: what it took now could be lost")

        // As long as it cannot be settled, nothing is opened and nothing goes.
        let paths = phone.paths.filter { path -> Bool in path != "work" }
        phone.hook.set { step in
            if step == .settling { throw Injected() }
        }
        for _ in 0..<2 {
            XCTAssertThrowsError(try phone.files.pathAtLaunch())
            XCTAssertTrue(exists(phone.files.unsettledURL))
            XCTAssertEqual(phone.paths, paths)
        }
        phone.hook.set(nil)
        try phone.relaunch()
        XCTAssertFalse(exists(phone.files.unsettledURL))
        XCTAssertNotEqual(phone.store.identity.databaseEpoch, epoch)
        XCTAssertEqual(try phone.store.contents().bjjSessions, 1)
        XCTAssertEqual(try phone.files.keptStores().map(\.name), [StoreFiles.originalName])
        let first = try AppDatabase(path: phone.files.databaseURL(StoreFiles.originalName).path, role: .phone)
        XCTAssertEqual(try dumpAll(first), old)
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

    // MARK: A damaged list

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
